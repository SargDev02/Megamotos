-- New settlements are per work. Legacy settlement rows are deliberately untouched.
alter table public.trabajos_orden
  add column mecanico_id uuid references public.perfiles(id) on delete restrict,
  add column porcentaje_mecanico_snapshot numeric(5,2);

-- The existing UPDATE guard rejects legacy-paid work. This one-time metadata
-- backfill must not rewrite prices, order totals or historical updated_at values.
-- One DO statement is atomic: on failure its trigger changes also roll back.
-- Foreign keys and the DELETE guard remain enabled.
do $$
begin
  execute 'alter table public.trabajos_orden disable trigger trabajos_orden_prepare';
  execute 'alter table public.trabajos_orden disable trigger trabajos_orden_recalculate';
  execute 'alter table public.trabajos_orden disable trigger trabajos_orden_set_updated_at';

  update public.trabajos_orden t
  set mecanico_id = o.mecanico_id,
      porcentaje_mecanico_snapshot = o.porcentaje_mecanico
  from public.ordenes o
  where o.id = t.orden_id;

  if exists (select 1 from public.trabajos_orden where mecanico_id is null or porcentaje_mecanico_snapshot is null) then
    raise exception 'No se pudo completar el backfill de los trabajos';
  end if;
  execute 'alter table public.trabajos_orden enable trigger trabajos_orden_prepare';
  execute 'alter table public.trabajos_orden enable trigger trabajos_orden_recalculate';
  execute 'alter table public.trabajos_orden enable trigger trabajos_orden_set_updated_at';
end $$;

create function public.corregir_trabajos_liquidacion(p_orden_id bigint, p_cambios jsonb)
returns void language plpgsql security invoker set search_path = '' as $$
declare v_item jsonb; v_id bigint; v_precio numeric; v_mecanico uuid; v_actual public.trabajos_orden%rowtype;
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede corregir trabajos';
  end if;
  if jsonb_typeof(p_cambios) <> 'array' or jsonb_array_length(p_cambios) = 0 then
    raise exception 'Selecciona trabajos para corregir';
  end if;
  perform 1 from public.ordenes where id = p_orden_id and estado = 'TERMINADA' for update;
  if not found then raise exception 'La orden no esta terminada'; end if;
  if exists (select 1 from public.liquidacion_ordenes where orden_id = p_orden_id) then
    raise exception 'Una orden liquidada en el historial no puede corregirse';
  end if;
  if exists (select 1 from jsonb_array_elements(p_cambios) e
             where jsonb_typeof(e) <> 'object' or e->>'trabajo_id' is null
                or e->>'precio_final' is null or e->>'mecanico_id' is null) then
    raise exception 'Datos de correccion incompletos';
  end if;
  if (select count(*) from jsonb_array_elements(p_cambios)) <>
     (select count(distinct e->>'trabajo_id') from jsonb_array_elements(p_cambios) e) then
    raise exception 'Hay trabajos duplicados en la correccion';
  end if;
  -- Lock all selected rows in stable order before making any change.
  perform t.id from public.trabajos_orden t
    where t.id in (select (e->>'trabajo_id')::bigint from jsonb_array_elements(p_cambios) e)
    order by t.id for update;
  for v_item in select value from jsonb_array_elements(p_cambios) order by (value->>'trabajo_id')::bigint loop
    v_id := (v_item->>'trabajo_id')::bigint;
    if jsonb_typeof(v_item->'precio_final') <> 'number'
       or (v_item->>'precio_final') !~ '^[0-9]+$' then
      raise exception 'El precio debe ser un entero COP no negativo';
    end if;
    v_precio := (v_item->>'precio_final')::numeric;
    if v_precio > 99999999999999 then raise exception 'El precio excede el limite permitido'; end if;
    v_mecanico := (v_item->>'mecanico_id')::uuid;
    select * into v_actual from public.trabajos_orden where id = v_id and orden_id = p_orden_id;
    if not found then raise exception 'Un trabajo no pertenece a esta orden'; end if;
    if exists (select 1 from public.liquidacion_trabajos where trabajo_orden_id = v_id) then
      raise exception 'Este trabajo ya fue liquidado y no puede modificarse desde pendientes.';
    end if;
    if not exists (select 1 from public.perfiles where id = v_mecanico and rol = 'MECANICO'
                   and activo = true and porcentaje_mecanico is not null) then
      raise exception 'Selecciona un mecanico activo con porcentaje';
    end if;
    update public.trabajos_orden
       set precio_final = v_precio, mecanico_id = v_mecanico
       where id = v_id;
  end loop;
end $$;
revoke all on function public.corregir_trabajos_liquidacion(bigint,jsonb) from public, anon;
grant execute on function public.corregir_trabajos_liquidacion(bigint,jsonb) to authenticated;

create function public.liquidar_trabajos_mecanico(p_mecanico_id uuid, p_trabajo_ids bigint[])
returns table (liquidacion_id bigint, total_pagado numeric, descuento_prestamos numeric,
               total_entregado numeric, cantidad_ordenes integer, fecha_pago date)
language plpgsql security definer set search_path = '' as $$
declare v_ids bigint[]; v_count integer; v_valid integer; v_liq bigint;
        v_total numeric(14,0); v_descuento numeric(14,0) := 0; v_restante numeric(14,0);
        v_aplicar numeric(14,0); v_prestamo record;
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede registrar pagos';
  end if;
  if coalesce(cardinality(p_trabajo_ids),0) = 0 or array_position(p_trabajo_ids,null) is not null then
    raise exception 'Selecciona trabajos validos para liquidar';
  end if;
  select array_agg(distinct id order by id), count(*) into v_ids, v_count
    from unnest(p_trabajo_ids) as x(id);
  if cardinality(v_ids) <> v_count then raise exception 'Hay trabajos duplicados'; end if;
  perform 1 from public.perfiles where id = p_mecanico_id and rol = 'MECANICO'
    and activo = true for update;
  if not found then raise exception 'El mecanico no existe o esta inactivo'; end if;
  perform o.id from public.ordenes o
    where o.id in (select distinct t.orden_id from public.trabajos_orden t where t.id = any(v_ids))
    order by o.id for update;
  perform t.id from public.trabajos_orden t where t.id = any(v_ids) order by t.id for update;
  if exists (
    select 1 from public.trabajos_orden t
    join public.liquidacion_ordenes lo on lo.orden_id = t.orden_id
    where t.id = any(v_ids)
  ) then
    raise exception 'Uno o mas trabajos ya pertenecen a una orden liquidada anteriormente';
  end if;
  select count(*) into v_valid from public.trabajos_orden t
    join public.ordenes o on o.id = t.orden_id
    where t.id = any(v_ids) and o.estado = 'TERMINADA'
      and t.mecanico_id = p_mecanico_id and t.precio_final >= 0
      and t.porcentaje_mecanico_snapshot between 0 and 100
      and not exists (select 1 from public.liquidacion_trabajos lt where lt.trabajo_orden_id = t.id)
      and not exists (select 1 from public.liquidacion_ordenes lo where lo.orden_id = o.id);
  if v_valid <> v_count then
    raise exception 'Un trabajo no existe, no pertenece al mecanico, no esta terminado o ya fue liquidado';
  end if;
  select coalesce(sum(round(t.precio_final * t.porcentaje_mecanico_snapshot / 100.0,0)),0)
    into v_total from public.trabajos_orden t where t.id = any(v_ids);
  insert into public.liquidaciones
    (mecanico_id,fecha_pago,total_pagado,descuento_prestamos,total_entregado,created_by)
    values (p_mecanico_id,(now() at time zone 'America/Bogota')::date,v_total,0,v_total,auth.uid())
    returning id into v_liq;
  insert into public.liquidacion_trabajos
    (liquidacion_id,trabajo_orden_id,mecanico_id,precio_final_snapshot,porcentaje_mecanico_snapshot,monto_pagado)
    select v_liq,t.id,t.mecanico_id,t.precio_final,t.porcentaje_mecanico_snapshot,
           round(t.precio_final * t.porcentaje_mecanico_snapshot / 100.0,0)
    from public.trabajos_orden t where t.id = any(v_ids) order by t.id;
  perform pm.id from public.prestamos_mecanicos pm
    where pm.mecanico_id = p_mecanico_id order by pm.created_at,pm.id for update;
  v_restante := v_total;
  for v_prestamo in
    select pm.id, pm.monto_original - coalesce(sum(lp.monto_aplicado),0) saldo
      from public.prestamos_mecanicos pm
      left join public.liquidacion_prestamos lp on lp.prestamo_id = pm.id
      where pm.mecanico_id = p_mecanico_id
      group by pm.id,pm.monto_original,pm.created_at
      having pm.monto_original - coalesce(sum(lp.monto_aplicado),0) > 0
      order by pm.created_at,pm.id
  loop
    exit when v_restante <= 0;
    v_aplicar := least(v_prestamo.saldo,v_restante);
    insert into public.liquidacion_prestamos(liquidacion_id,prestamo_id,monto_aplicado)
      values(v_liq,v_prestamo.id,v_aplicar);
    v_descuento := v_descuento + v_aplicar;
    v_restante := v_restante - v_aplicar;
  end loop;
  update public.liquidaciones l set descuento_prestamos = v_descuento,
    total_entregado = greatest(v_total-v_descuento,0),updated_at = now() where l.id = v_liq;
  return query select l.id,l.total_pagado,l.descuento_prestamos,l.total_entregado,
    (select count(distinct t.orden_id)::integer from public.trabajos_orden t where t.id = any(v_ids)),l.fecha_pago
    from public.liquidaciones l where l.id = v_liq;
end $$;
revoke all on function public.liquidar_trabajos_mecanico(uuid,bigint[]) from public, anon;
grant execute on function public.liquidar_trabajos_mecanico(uuid,bigint[]) to authenticated;

alter table public.trabajos_orden
  alter column mecanico_id set not null,
  alter column porcentaje_mecanico_snapshot set not null,
  add constraint trabajos_porcentaje_snapshot_check check (porcentaje_mecanico_snapshot between 0 and 100);
create index trabajos_orden_mecanico_orden_idx on public.trabajos_orden (mecanico_id, orden_id);

alter table public.ordenes
  add column origen text not null default 'RECEPCION'
    check (origen in ('RECEPCION', 'LIQUIDACION_RAPIDA'));

create table public.liquidacion_trabajos (
  id bigint generated by default as identity primary key,
  liquidacion_id bigint not null references public.liquidaciones(id) on delete restrict,
  trabajo_orden_id bigint not null unique references public.trabajos_orden(id) on delete restrict,
  mecanico_id uuid not null references public.perfiles(id) on delete restrict,
  precio_final_snapshot numeric(14,0) not null check (precio_final_snapshot >= 0),
  porcentaje_mecanico_snapshot numeric(5,2) not null check (porcentaje_mecanico_snapshot between 0 and 100),
  monto_pagado numeric(14,0) not null check (monto_pagado >= 0),
  created_at timestamptz not null default now()
);
create index liquidacion_trabajos_liquidacion_idx on public.liquidacion_trabajos (liquidacion_id);

create table public.auditoria_liquidacion_correcciones (
  id bigint generated by default as identity primary key,
  orden_id bigint not null references public.ordenes(id) on delete restrict,
  trabajo_orden_id bigint not null references public.trabajos_orden(id) on delete restrict,
  usuario_id uuid not null references public.perfiles(id) on delete restrict,
  fecha timestamptz not null default now(),
  tipo_cambio text not null check (tipo_cambio in ('PRECIO','MECANICO','PRECIO_Y_MECANICO')),
  valores_anteriores jsonb not null,
  valores_nuevos jsonb not null
);
create index auditoria_correcciones_orden_idx on public.auditoria_liquidacion_correcciones (orden_id, fecha desc);

alter table public.liquidacion_trabajos enable row level security;
alter table public.auditoria_liquidacion_correcciones enable row level security;
revoke all on public.liquidacion_trabajos, public.auditoria_liquidacion_correcciones from public, anon, authenticated;
revoke all on sequence public.liquidacion_trabajos_id_seq, public.auditoria_liquidacion_correcciones_id_seq from public, anon, authenticated;
grant select on public.liquidacion_trabajos, public.auditoria_liquidacion_correcciones to authenticated;
create policy liquidacion_trabajos_admin_select on public.liquidacion_trabajos
  for select to authenticated using ((select private.current_user_role()) = 'ADMIN');
create policy auditoria_correcciones_admin_select on public.auditoria_liquidacion_correcciones
  for select to authenticated using ((select private.current_user_role()) = 'ADMIN');

create function private.guard_liquidacion_trabajo() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_liq_mecanico uuid; v_trabajo public.trabajos_orden%rowtype; v_estado text;
begin
  if tg_op <> 'INSERT' then
    raise exception 'Los trabajos liquidados son inmutables';
  end if;
  select mecanico_id into v_liq_mecanico from public.liquidaciones where id = new.liquidacion_id;
  select * into v_trabajo from public.trabajos_orden where id = new.trabajo_orden_id;
  select estado into v_estado from public.ordenes where id = v_trabajo.orden_id;
  if v_liq_mecanico is null or v_trabajo.id is null or v_estado <> 'TERMINADA'
     or v_liq_mecanico <> v_trabajo.mecanico_id
     or exists (select 1 from public.liquidacion_ordenes where orden_id = v_trabajo.orden_id)
     or exists (select 1 from public.liquidacion_ordenes where liquidacion_id = new.liquidacion_id)
     or new.mecanico_id <> v_trabajo.mecanico_id
     or new.precio_final_snapshot <> v_trabajo.precio_final
     or new.porcentaje_mecanico_snapshot <> v_trabajo.porcentaje_mecanico_snapshot
     or new.monto_pagado <> round(v_trabajo.precio_final*v_trabajo.porcentaje_mecanico_snapshot/100.0,0) then
    raise exception 'Liquidacion de trabajo inconsistente';
  end if;
  return new;
end $$;
revoke all on function private.guard_liquidacion_trabajo() from public, anon, authenticated;
create trigger liquidacion_trabajos_guard before insert or update or delete on public.liquidacion_trabajos
  for each row execute function private.guard_liquidacion_trabajo();

-- Last trigger in name order adds the per-work assignment and freezes paid work.
create function private.prepare_work_assignment() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_order public.ordenes%rowtype; v_pct numeric(5,2);
begin
  select * into v_order from public.ordenes where id = new.orden_id;
  if tg_op = 'UPDATE' then
    if exists (select 1 from public.liquidacion_trabajos where trabajo_orden_id = old.id) then
      if new is distinct from old then
        raise exception 'Este trabajo ya fue liquidado y no puede modificarse desde pendientes.';
      end if;
      return new;
    end if;
    if new.mecanico_id is distinct from old.mecanico_id and private.current_user_role() is distinct from 'ADMIN' then
      raise exception 'Solo ADMIN puede reasignar un trabajo';
    end if;
    if new.mecanico_id is not distinct from old.mecanico_id then
      if new.porcentaje_mecanico_snapshot is distinct from old.porcentaje_mecanico_snapshot then
        raise exception 'El porcentaje solo cambia al reasignar el mecanico';
      end if;
      return new;
    end if;
  else
    new.mecanico_id := coalesce(new.mecanico_id, v_order.mecanico_id);
    if new.mecanico_id = v_order.mecanico_id then
      if not exists (select 1 from public.perfiles where id = new.mecanico_id
                     and rol = 'MECANICO' and activo = true) then
        raise exception 'Selecciona un mecanico activo para el nuevo trabajo';
      end if;
      new.porcentaje_mecanico_snapshot := v_order.porcentaje_mecanico;
      return new;
    end if;
    if private.current_user_role() is distinct from 'ADMIN' then
      raise exception 'Solo ADMIN puede asignar otro mecanico';
    end if;
  end if;
  select porcentaje_mecanico into v_pct from public.perfiles
    where id = new.mecanico_id and rol = 'MECANICO' and activo = true;
  if v_pct is null then raise exception 'Selecciona un mecanico activo con porcentaje'; end if;
  new.porcentaje_mecanico_snapshot := v_pct;
  return new;
end $$;
revoke all on function private.prepare_work_assignment() from public, anon, authenticated;
create trigger zz_trabajos_assignment before insert or update on public.trabajos_orden
  for each row execute function private.prepare_work_assignment();

create function private.audit_work_correction() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (old.precio_final, old.mecanico_id, old.porcentaje_mecanico_snapshot)
     is distinct from (new.precio_final, new.mecanico_id, new.porcentaje_mecanico_snapshot)
     and exists (select 1 from public.ordenes where id = new.orden_id and estado = 'TERMINADA') then
    insert into public.auditoria_liquidacion_correcciones
      (orden_id, trabajo_orden_id, usuario_id, tipo_cambio, valores_anteriores, valores_nuevos)
    values (new.orden_id, new.id, auth.uid(),
      case when old.precio_final is distinct from new.precio_final
             and old.mecanico_id is distinct from new.mecanico_id then 'PRECIO_Y_MECANICO'
           when old.precio_final is distinct from new.precio_final then 'PRECIO'
           else 'MECANICO' end,
      jsonb_build_object('precio_final',old.precio_final,'mecanico_id',old.mecanico_id,'porcentaje_mecanico_snapshot',old.porcentaje_mecanico_snapshot),
      jsonb_build_object('precio_final',new.precio_final,'mecanico_id',new.mecanico_id,'porcentaje_mecanico_snapshot',new.porcentaje_mecanico_snapshot));
  end if;
  return new;
end $$;
revoke all on function private.audit_work_correction() from public, anon, authenticated;
create trigger zz_trabajos_audit after update on public.trabajos_orden
  for each row execute function private.audit_work_correction();

-- Existing order totals remain useful to the active-order screens, but finance uses each work.
create function private.sum_work_totals() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then
    if exists (
      select 1 from public.liquidacion_trabajos lt
      join public.trabajos_orden t on t.id = lt.trabajo_orden_id
      where t.orden_id = old.id
    ) and (new.estado, new.moto_id, new.cliente_id) is distinct from
          (old.estado, old.moto_id, old.cliente_id) then
      raise exception 'Una orden con trabajos liquidados no puede cambiar de estado o moto';
    end if;
    select coalesce(sum(t.precio_final),0),
           coalesce(sum(round(t.precio_final * t.porcentaje_mecanico_snapshot / 100.0,0)),0)
      into new.total, new.pago_mecanico
    from public.trabajos_orden t where t.orden_id = new.id;
  end if;
  return new;
end $$;
revoke all on function private.sum_work_totals() from public, anon, authenticated;
create trigger zz_ordenes_work_totals before insert or update on public.ordenes
  for each row execute function private.sum_work_totals();

-- Retain the active-order rules, but an unchanged principal may be inactive:
-- pending work corrections must still be able to refresh the order totals.
create or replace function private.prepare_order() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_actor text; v_pct numeric(5,2); v_cliente bigint; v_necesita_pct boolean;
        v_necesita_vendedor boolean;
begin
  v_actor := private.current_user_role();
  if tg_op = 'INSERT' and auth.uid() is not null then
    if v_actor not in ('ADMIN','VENDEDOR') then raise exception 'Solo ADMIN o VENDEDOR puede crear ordenes'; end if;
    new.vendedor_id := auth.uid();
  end if;
  if tg_op = 'INSERT' then
    v_necesita_vendedor := true;
  else
    v_necesita_vendedor := new.vendedor_id is distinct from old.vendedor_id;
  end if;
  if v_necesita_vendedor and not exists
    (select 1 from public.perfiles p where p.id = new.vendedor_id
     and p.rol in ('ADMIN','VENDEDOR') and p.activo = true) then
    raise exception 'El usuario receptor no es un ADMIN/VENDEDOR activo';
  end if;
  if tg_op = 'INSERT' then
    v_necesita_pct := true;
  else
    v_necesita_pct := new.mecanico_id is distinct from old.mecanico_id;
  end if;
  if v_necesita_pct then
    select p.porcentaje_mecanico into v_pct from public.perfiles p
      where p.id = new.mecanico_id and p.rol = 'MECANICO' and p.activo = true;
    if v_pct is null then raise exception 'El mecanico asignado no existe, no esta activo o no tiene porcentaje'; end if;
  end if;
  select m.cliente_id into v_cliente from public.motos m where m.id = new.moto_id;
  if v_cliente is null then raise exception 'La moto indicada no existe'; end if;
  if v_cliente <> new.cliente_id then raise exception 'La moto no pertenece al cliente indicado'; end if;
  if tg_op = 'INSERT' then
    new.porcentaje_mecanico := v_pct;
    new.total := 0; new.pago_mecanico := 0;
    if new.estado = 'TERMINADA' then new.completed_at := coalesce(new.completed_at,now());
    else new.completed_at := null; end if;
  else
    if exists (select 1 from public.liquidacion_ordenes where orden_id = old.id) then
      raise exception 'Una orden liquidada no puede modificarse';
    end if;
    if old.estado = 'TERMINADA' and auth.uid() is not null and v_actor <> 'ADMIN' then
      raise exception 'Una orden terminada solo puede ser corregida por un ADMIN';
    end if;
    if new.mecanico_id is distinct from old.mecanico_id then
      new.porcentaje_mecanico := v_pct;
    else new.porcentaje_mecanico := old.porcentaje_mecanico; end if;
    if new.estado is distinct from old.estado then
      if auth.uid() is not null and v_actor = 'VENDEDOR' then
        if not ((old.estado = 'RECIBIDA' and new.estado = 'EN_PROCESO')
             or (old.estado = 'EN_PROCESO' and new.estado = 'TERMINADA')) then
          raise exception 'Transicion de estado no permitida para VENDEDOR';
        end if;
      elsif auth.uid() is not null and v_actor <> 'ADMIN' then
        raise exception 'Solo ADMIN o VENDEDOR puede cambiar el estado';
      end if;
      if new.estado = 'TERMINADA' then new.completed_at := now();
      elsif old.estado = 'TERMINADA' then new.completed_at := null; end if;
    end if;
    select coalesce(sum(t.precio_final),0),
           coalesce(sum(round(t.precio_final*t.porcentaje_mecanico_snapshot/100.0,0)),0)
      into new.total,new.pago_mecanico from public.trabajos_orden t where t.orden_id = old.id;
  end if;
  new.updated_at := now();
  return new;
end $$;
revoke all on function private.prepare_order() from public, anon, authenticated;

create or replace function private.guard_order_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede eliminar ordenes';
  end if;
  if old.estado = 'TERMINADA' then
    raise exception 'Las ordenes terminadas no pueden eliminarse desde esta opcion.';
  end if;
  if exists (select 1 from public.liquidacion_ordenes where orden_id = old.id)
     or exists (select 1 from public.liquidacion_trabajos lt join public.trabajos_orden t on t.id = lt.trabajo_orden_id where t.orden_id = old.id) then
    raise exception 'Esta orden ya tiene informacion financiera y no puede eliminarse.';
  end if;
  return old;
end $$;
revoke all on function private.guard_order_delete() from public, anon, authenticated;

create function public.eliminar_orden_no_realizada(p_orden_id bigint) returns void
language plpgsql security invoker set search_path = '' as $$
declare v_orden public.ordenes%rowtype;
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede eliminar ordenes';
  end if;
  select * into v_orden from public.ordenes where id = p_orden_id for update;
  if not found then raise exception 'La orden no existe'; end if;
  if v_orden.estado = 'TERMINADA' then
    raise exception 'Las ordenes terminadas no pueden eliminarse desde esta opcion.';
  end if;
  if exists (select 1 from public.liquidacion_ordenes where orden_id = p_orden_id)
     or exists (select 1 from public.liquidacion_trabajos lt join public.trabajos_orden t on t.id = lt.trabajo_orden_id where t.orden_id = p_orden_id) then
    raise exception 'Esta orden ya tiene informacion financiera y no puede eliminarse.';
  end if;
  delete from public.trabajos_orden where orden_id = p_orden_id;
  delete from public.ordenes where id = p_orden_id;
end $$;
revoke all on function public.eliminar_orden_no_realizada(bigint) from public, anon;
grant execute on function public.eliminar_orden_no_realizada(bigint) to authenticated;

-- Prevent the old, order-based RPC from paying any order partially settled by work.
create function private.guard_legacy_settlement_overlap() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.liquidacion_trabajos lt
             join public.trabajos_orden t on t.id = lt.trabajo_orden_id
             where t.orden_id = new.orden_id)
     or exists (select 1 from public.liquidacion_trabajos
                where liquidacion_id = new.liquidacion_id) then
    raise exception 'La orden ya tiene trabajos liquidados; usa liquidacion por trabajos';
  end if;
  return new;
end $$;
revoke all on function private.guard_legacy_settlement_overlap() from public, anon, authenticated;
create trigger zz_legacy_settlement_overlap before insert or update on public.liquidacion_ordenes
  for each row execute function private.guard_legacy_settlement_overlap();

-- Keep the old functions for database compatibility, but remove client access so
-- no new settlement can bypass the work-based flow.
revoke execute on function public.liquidar_ordenes_mecanico(uuid,bigint[]) from authenticated;
revoke execute on function public.liquidar_mecanico(uuid) from authenticated;

create or replace function public.listar_pagos_pendientes()
returns table (orden_id bigint, mecanico_id uuid, mecanico_nombre text,
  moto_placa text, moto_marca text, moto_modelo text, total_cobrado numeric,
  pago_mecanico numeric, completed_at timestamptz, observaciones text, trabajos jsonb)
language plpgsql security invoker set search_path = '' as $$
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede consultar pagos pendientes';
  end if;
  return query
  select o.id,t.mecanico_id,p.nombre,m.placa,mm.nombre,m.modelo,
    sum(t.precio_final),
    sum(round(t.precio_final * t.porcentaje_mecanico_snapshot / 100.0,0)),
    o.completed_at,o.observaciones,
    jsonb_agg(jsonb_build_object('id',t.id,'nombre_trabajo',t.nombre_trabajo,
      'precio_final',t.precio_final,'porcentaje_mecanico_snapshot',t.porcentaje_mecanico_snapshot,
      'pago_mecanico',round(t.precio_final * t.porcentaje_mecanico_snapshot / 100.0,0)) order by t.id)
  from public.trabajos_orden t
  join public.ordenes o on o.id = t.orden_id
  join public.perfiles p on p.id = t.mecanico_id
  join public.motos m on m.id = o.moto_id
  join public.marcas_moto mm on mm.id = m.marca_id
  where o.estado = 'TERMINADA' and p.activo = true
    and not exists (select 1 from public.liquidacion_ordenes lo where lo.orden_id = o.id)
    and not exists (select 1 from public.liquidacion_trabajos lt where lt.trabajo_orden_id = t.id)
  group by o.id,t.mecanico_id,p.nombre,m.id,mm.nombre
  order by p.nombre,o.completed_at,o.id;
end $$;
revoke all on function public.listar_pagos_pendientes() from public, anon;
grant execute on function public.listar_pagos_pendientes() to authenticated;

create or replace function public.listar_historial_pagos()
returns table (liquidacion_id bigint,fecha_pago date,created_at timestamptz,
  mecanico_id uuid,mecanico_nombre text,total_pagado numeric,descuento_prestamos numeric,
  total_entregado numeric,total_cobrado numeric,moto_placa text,moto_marca text,
  moto_modelo text,observaciones text,monto_pagado numeric,trabajos jsonb)
language plpgsql security invoker set search_path = '' as $$
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede consultar el historial de pagos';
  end if;
  return query
  select l.id,l.fecha_pago,l.created_at,l.mecanico_id,p.nombre,
    l.total_pagado,l.descuento_prestamos,l.total_entregado,o.total,
    m.placa,mm.nombre,m.modelo,o.observaciones,lo.monto_pagado,
    coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'nombre_trabajo',x.nombre_trabajo) order by x.id)
              from public.trabajos_orden x where x.orden_id = o.id),'[]'::jsonb)
  from public.liquidaciones l
  join public.perfiles p on p.id = l.mecanico_id
  join public.liquidacion_ordenes lo on lo.liquidacion_id = l.id
  join public.ordenes o on o.id = lo.orden_id
  join public.motos m on m.id = o.moto_id
  join public.marcas_moto mm on mm.id = m.marca_id
  union all
  select l.id,l.fecha_pago,l.created_at,l.mecanico_id,p.nombre,
    l.total_pagado,l.descuento_prestamos,l.total_entregado,
    sum(lt.precio_final_snapshot),m.placa,mm.nombre,m.modelo,o.observaciones,
    sum(lt.monto_pagado),
    jsonb_agg(jsonb_build_object('id',t.id,'nombre_trabajo',t.nombre_trabajo,
      'precio_final',lt.precio_final_snapshot,'monto_pagado',lt.monto_pagado) order by t.id)
  from public.liquidaciones l
  join public.perfiles p on p.id = l.mecanico_id
  join public.liquidacion_trabajos lt on lt.liquidacion_id = l.id
  join public.trabajos_orden t on t.id = lt.trabajo_orden_id
  join public.ordenes o on o.id = t.orden_id
  join public.motos m on m.id = o.moto_id
  join public.marcas_moto mm on mm.id = m.marca_id
  group by l.id,p.nombre,o.id,m.id,mm.nombre
  order by 3 desc,1 desc,10;
end $$;
revoke all on function public.listar_historial_pagos() from public, anon;
grant execute on function public.listar_historial_pagos() to authenticated;

create function public.ingreso_rapido_liquidacion(
  p_placa text, p_nombre_cliente text, p_documento_cliente text, p_telefono_cliente text,
  p_marca_id bigint, p_modelo text, p_fecha date, p_observaciones text, p_trabajos jsonb
) returns bigint
language plpgsql security invoker set search_path = '' as $$
declare v_placa text; v_moto public.motos%rowtype; v_cliente public.clientes%rowtype;
        v_orden_id bigint; v_item jsonb; v_principal uuid; v_precio numeric;
        v_tipo bigint; v_mecanico uuid;
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede realizar ingreso rapido';
  end if;
  v_placa := upper(regexp_replace(btrim(coalesce(p_placa,'')),'\s+','','g'));
  if v_placa = '' then raise exception 'Ingresa la placa'; end if;
  if p_fecha is null or p_fecha > (now() at time zone 'America/Bogota')::date then
    raise exception 'Selecciona una fecha de trabajo valida';
  end if;
  if jsonb_typeof(p_trabajos) <> 'array' or jsonb_array_length(p_trabajos) = 0 then
    raise exception 'Agrega al menos un trabajo';
  end if;
  for v_item in select value from jsonb_array_elements(p_trabajos) loop
    if jsonb_typeof(v_item) <> 'object' or jsonb_typeof(v_item->'precio_final') <> 'number'
       or (v_item->>'precio_final') !~ '^[0-9]+$' then
      raise exception 'Cada precio debe ser un entero COP no negativo';
    end if;
    v_precio := (v_item->>'precio_final')::numeric;
    if v_precio > 99999999999999 then raise exception 'El precio excede el limite permitido'; end if;
    v_tipo := (v_item->>'tipo_trabajo_id')::bigint;
    v_mecanico := (v_item->>'mecanico_id')::uuid;
    if not exists (select 1 from public.tipos_trabajo where id = v_tipo and activo = true) then
      raise exception 'Selecciona un tipo de trabajo activo';
    end if;
    if not exists (select 1 from public.perfiles where id = v_mecanico and rol = 'MECANICO'
                   and activo = true and porcentaje_mecanico is not null) then
      raise exception 'Selecciona un mecanico activo con porcentaje';
    end if;
  end loop;
  v_principal := (p_trabajos->0->>'mecanico_id')::uuid;
  select * into v_moto from public.motos where placa = v_placa for update;
  if not found then
    if nullif(btrim(coalesce(p_nombre_cliente,'')),'') is null
       or nullif(btrim(coalesce(p_telefono_cliente,'')),'') is null then
      raise exception 'Ingresa nombre y telefono reales del cliente';
    end if;
    if not exists (select 1 from public.marcas_moto where id = p_marca_id and activo = true) then
      raise exception 'Selecciona una marca activa';
    end if;
    if nullif(btrim(coalesce(p_documento_cliente,'')),'') is not null then
      select * into v_cliente from public.clientes
        where lower(btrim(documento)) = lower(btrim(p_documento_cliente)) for update;
      if found and translate(lower(regexp_replace(btrim(v_cliente.nombre),'\s+',' ','g')),
                             'áéíóúüñ','aeiouun') <>
                   translate(lower(regexp_replace(btrim(p_nombre_cliente),'\s+',' ','g')),
                             'áéíóúüñ','aeiouun') then
        raise exception 'El documento ya esta registrado a nombre de otro cliente; no se modifico ningun dato';
      end if;
    end if;
    if v_cliente.id is null then
      insert into public.clientes(nombre,documento,telefono)
      values(regexp_replace(btrim(p_nombre_cliente),'\s+',' ','g'),
             nullif(btrim(coalesce(p_documento_cliente,'')),''),btrim(p_telefono_cliente))
      returning * into v_cliente;
    end if;
    insert into public.motos(cliente_id,placa,marca_id,modelo)
      values(v_cliente.id,v_placa,p_marca_id,nullif(btrim(coalesce(p_modelo,'')),''))
      returning * into v_moto;
  end if;
  if exists (select 1 from public.ordenes where moto_id = v_moto.id
             and estado in ('RECIBIDA','EN_PROCESO')) then
    raise exception 'Esta motocicleta ya tiene una orden activa; revisala antes de crear otra';
  end if;
  insert into public.ordenes(cliente_id,moto_id,vendedor_id,mecanico_id,estado,observaciones,
                            completed_at,origen)
  values(v_moto.cliente_id,v_moto.id,auth.uid(),v_principal,'TERMINADA',
         nullif(btrim(coalesce(p_observaciones,'')),''),
         (p_fecha::timestamp + interval '12 hours') at time zone 'America/Bogota',
         'LIQUIDACION_RAPIDA') returning id into v_orden_id;
  for v_item in select value from jsonb_array_elements(p_trabajos) loop
    insert into public.trabajos_orden(orden_id,tipo_trabajo_id,precio_final,mecanico_id)
      values(v_orden_id,(v_item->>'tipo_trabajo_id')::bigint,
             (v_item->>'precio_final')::numeric,(v_item->>'mecanico_id')::uuid);
  end loop;
  return v_orden_id;
end $$;
revoke all on function public.ingreso_rapido_liquidacion(text,text,text,text,bigint,text,date,text,jsonb) from public, anon;
grant execute on function public.ingreso_rapido_liquidacion(text,text,text,text,bigint,text,date,text,jsonb) to authenticated;

-- Realtime publication is changed only for this new table.
do $$ begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public'
                   and tablename = 'liquidacion_trabajos') then
    alter publication supabase_realtime add table public.liquidacion_trabajos;
  end if;
end $$;
