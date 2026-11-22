-- Keep the existing RPC signatures. JSON work items may now contain mecanico_id.
-- The trigger remains the only writer of porcentaje_mecanico_snapshot.
create or replace function private.prepare_work_assignment() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_order public.ordenes%rowtype;
  v_pct numeric(5,2);
  v_actor text;
begin
  select * into v_order from public.ordenes where id = new.orden_id;
  if not found then raise exception 'La orden no existe'; end if;
  v_actor := private.current_user_role();

  if tg_op = 'UPDATE' then
    if exists (select 1 from public.liquidacion_trabajos where trabajo_orden_id = old.id) then
      if new is distinct from old then
        raise exception 'Este trabajo ya fue liquidado y no puede modificarse desde pendientes.';
      end if;
      return new;
    end if;
    if new.mecanico_id is not distinct from old.mecanico_id then
      if new.porcentaje_mecanico_snapshot is distinct from old.porcentaje_mecanico_snapshot then
        raise exception 'El porcentaje solo cambia al reasignar el mecanico';
      end if;
      return new;
    end if;
  else
    new.mecanico_id := coalesce(new.mecanico_id, v_order.mecanico_id);
  end if;

  if v_order.estado = 'TERMINADA' then
    if v_actor is distinct from 'ADMIN' then
      raise exception 'Una orden terminada solo puede ser corregida por ADMIN';
    end if;
  elsif v_actor is distinct from 'ADMIN' and v_actor is distinct from 'VENDEDOR' then
    raise exception 'Solo ADMIN o VENDEDOR puede asignar trabajos de una orden activa';
  end if;

  select porcentaje_mecanico into v_pct from public.perfiles
    where id = new.mecanico_id and rol = 'MECANICO' and activo = true
      and porcentaje_mecanico between 0 and 100;
  if v_pct is null then
    raise exception 'Selecciona un mecanico activo con porcentaje valido';
  end if;

  if tg_op = 'INSERT' and new.mecanico_id = v_order.mecanico_id then
    new.porcentaje_mecanico_snapshot := v_order.porcentaje_mecanico;
  else
    new.porcentaje_mecanico_snapshot := v_pct;
  end if;
  return new;
end $$;
revoke all on function private.prepare_work_assignment() from public, anon, authenticated;

create or replace function public.crear_orden(
  p_moto_id bigint, p_mecanico_id uuid, p_observaciones text, p_trabajos jsonb
) returns table(id bigint, estado text, total numeric, pago_mecanico numeric, porcentaje_mecanico numeric)
language plpgsql security invoker set search_path = '' as $$
declare
  v_cliente_id bigint;
  v_orden_id bigint;
  v_item jsonb;
  v_tipo bigint;
  v_precio numeric;
  v_mecanico uuid;
begin
  if auth.uid() is null or (private.current_user_role() is distinct from 'ADMIN'
     and private.current_user_role() is distinct from 'VENDEDOR') then
    raise exception 'Solo ADMIN o VENDEDOR puede crear ordenes';
  end if;
  if jsonb_typeof(p_trabajos) is distinct from 'array'
     or jsonb_array_length(p_trabajos) = 0 then
    raise exception 'La orden debe tener al menos un trabajo';
  end if;
  if (select count(*) <> count(distinct value->>'tipo_trabajo_id')
      from jsonb_array_elements(p_trabajos)) then
    raise exception 'No se puede repetir el mismo trabajo en la orden';
  end if;
  perform 1 from public.perfiles where id = p_mecanico_id
    and rol = 'MECANICO' and activo = true and porcentaje_mecanico between 0 and 100;
  if not found then raise exception 'Selecciona un mecanico principal activo'; end if;

  -- Validate the complete payload before the first INSERT. The trigger repeats
  -- mechanic validation at write time and freezes the applicable percentage.
  for v_item in select value from jsonb_array_elements(p_trabajos) loop
    if jsonb_typeof(v_item) <> 'object'
       or (v_item ? 'mecanico_id' and jsonb_typeof(v_item->'mecanico_id') <> 'string') then
      raise exception 'Trabajo o mecanico invalido';
    end if;
    v_tipo := (v_item->>'tipo_trabajo_id')::bigint;
    if v_tipo is null then raise exception 'Tipo de trabajo obligatorio'; end if;
    if v_item ? 'precio_final' and v_item->'precio_final' <> 'null'::jsonb then
      if jsonb_typeof(v_item->'precio_final') <> 'number'
         or (v_item->>'precio_final') !~ '^[0-9]+$' then
        raise exception 'El precio debe ser un entero COP no negativo';
      end if;
      v_precio := (v_item->>'precio_final')::numeric;
      if v_precio > 99999999999999 then raise exception 'El precio excede el limite permitido'; end if;
    end if;
    v_mecanico := coalesce((v_item->>'mecanico_id')::uuid, p_mecanico_id);
    perform 1 from public.perfiles where id = v_mecanico
      and rol = 'MECANICO' and activo = true and porcentaje_mecanico between 0 and 100;
    if not found then raise exception 'Cada trabajo requiere un mecanico activo con porcentaje valido'; end if;
  end loop;

  select m.cliente_id into v_cliente_id from public.motos m where m.id = p_moto_id for update;
  if v_cliente_id is null then raise exception 'La moto no existe'; end if;
  if exists (select 1 from public.ordenes o where o.moto_id = p_moto_id
             and o.estado in ('RECIBIDA','EN_PROCESO')) then
    raise exception 'Esta moto ya tiene una orden activa';
  end if;
  insert into public.ordenes(cliente_id,moto_id,vendedor_id,mecanico_id,observaciones)
  values(v_cliente_id,p_moto_id,auth.uid(),p_mecanico_id,
         nullif(btrim(coalesce(p_observaciones,'')),''))
  returning public.ordenes.id into v_orden_id;

  for v_item in select value from jsonb_array_elements(p_trabajos) loop
    insert into public.trabajos_orden(orden_id,tipo_trabajo_id,precio_final,mecanico_id)
    values(v_orden_id,(v_item->>'tipo_trabajo_id')::bigint,
           (v_item->>'precio_final')::numeric,
           coalesce((v_item->>'mecanico_id')::uuid,p_mecanico_id));
  end loop;
  return query select o.id,o.estado,o.total,o.pago_mecanico,o.porcentaje_mecanico
    from public.ordenes o where o.id = v_orden_id;
end $$;
revoke all on function public.crear_orden(bigint,uuid,text,jsonb) from public, anon;
grant execute on function public.crear_orden(bigint,uuid,text,jsonb) to authenticated, service_role;

create or replace function public.actualizar_orden(
  p_orden_id bigint, p_mecanico_id uuid, p_observaciones text, p_trabajos jsonb
) returns table(id bigint, estado text, total numeric, pago_mecanico numeric, porcentaje_mecanico numeric)
language plpgsql security invoker set search_path = '' as $$
declare
  v_estado text;
  v_item jsonb;
  v_id bigint;
  v_tipo bigint;
  v_precio numeric;
  v_mecanico uuid;
  v_keep_ids bigint[];
begin
  if auth.uid() is null or (private.current_user_role() is distinct from 'ADMIN'
     and private.current_user_role() is distinct from 'VENDEDOR') then
    raise exception 'Solo ADMIN o VENDEDOR puede editar ordenes';
  end if;
  select o.estado into v_estado from public.ordenes o where o.id = p_orden_id for update;
  if v_estado is null then raise exception 'La orden no existe'; end if;
  if v_estado = 'TERMINADA' then
    raise exception 'Una orden terminada no puede editarse desde esta pantalla';
  end if;
  if jsonb_typeof(p_trabajos) is distinct from 'array'
     or jsonb_array_length(p_trabajos) = 0 then
    raise exception 'La orden debe tener al menos un trabajo';
  end if;
  if (select count(*) <> count(distinct value->>'tipo_trabajo_id')
      from jsonb_array_elements(p_trabajos)) then
    raise exception 'No se puede repetir el mismo trabajo en la orden';
  end if;
  perform 1 from public.perfiles where id = p_mecanico_id
    and rol = 'MECANICO' and activo = true and porcentaje_mecanico between 0 and 100;
  if not found then raise exception 'Selecciona un mecanico principal activo'; end if;

  v_keep_ids := array[]::bigint[];
  for v_item in select value from jsonb_array_elements(p_trabajos) loop
    if jsonb_typeof(v_item) <> 'object'
       or (v_item ? 'mecanico_id' and jsonb_typeof(v_item->'mecanico_id') <> 'string') then
      raise exception 'Trabajo o mecanico invalido';
    end if;
    v_tipo := (v_item->>'tipo_trabajo_id')::bigint;
    if v_tipo is null then raise exception 'Tipo de trabajo obligatorio'; end if;
    if jsonb_typeof(v_item->'precio_final') <> 'number'
       or (v_item->>'precio_final') !~ '^[0-9]+$' then
      raise exception 'El precio debe ser un entero COP no negativo';
    end if;
    v_precio := (v_item->>'precio_final')::numeric;
    if v_precio > 99999999999999 then raise exception 'El precio excede el limite permitido'; end if;
    if nullif(v_item->>'id','') is not null then
      v_id := (v_item->>'id')::bigint;
      if v_id = any(v_keep_ids) then raise exception 'Hay trabajos duplicados'; end if;
      v_keep_ids := array_append(v_keep_ids,v_id);
      select t.mecanico_id into v_mecanico from public.trabajos_orden t
        where t.id = v_id and t.orden_id = p_orden_id and t.tipo_trabajo_id = v_tipo;
      if not found then raise exception 'Uno de los trabajos existentes no pertenece a esta orden'; end if;
    else
      v_mecanico := p_mecanico_id;
    end if;
    if v_item ? 'mecanico_id' then v_mecanico := (v_item->>'mecanico_id')::uuid; end if;
    perform 1 from public.perfiles where id = v_mecanico
      and rol = 'MECANICO' and activo = true and porcentaje_mecanico between 0 and 100;
    if not found then raise exception 'Cada trabajo requiere un mecanico activo con porcentaje valido'; end if;
  end loop;

  delete from public.trabajos_orden t where t.orden_id = p_orden_id
    and not (t.id = any(v_keep_ids));
  update public.ordenes set mecanico_id = p_mecanico_id,
    observaciones = nullif(btrim(coalesce(p_observaciones,'')),'')
    where public.ordenes.id = p_orden_id;

  for v_item in select value from jsonb_array_elements(p_trabajos) loop
    v_tipo := (v_item->>'tipo_trabajo_id')::bigint;
    v_precio := (v_item->>'precio_final')::numeric;
    if nullif(v_item->>'id','') is not null then
      v_id := (v_item->>'id')::bigint;
      update public.trabajos_orden t
        set precio_final = v_precio,
            mecanico_id = coalesce((v_item->>'mecanico_id')::uuid,t.mecanico_id)
        where t.id = v_id and t.orden_id = p_orden_id;
    else
      insert into public.trabajos_orden(orden_id,tipo_trabajo_id,precio_final,mecanico_id)
      values(p_orden_id,v_tipo,v_precio,
             coalesce((v_item->>'mecanico_id')::uuid,p_mecanico_id));
    end if;
  end loop;
  return query select o.id,o.estado,o.total,o.pago_mecanico,o.porcentaje_mecanico
    from public.ordenes o where o.id = p_orden_id;
end $$;
revoke all on function public.actualizar_orden(bigint,uuid,text,jsonb) from public, anon;
grant execute on function public.actualizar_orden(bigint,uuid,text,jsonb) to authenticated, service_role;

-- An unpaid TERMINADA order can now be withdrawn. Both payment models remain
-- hard barriers, including a partially paid multi-mechanic order.
create or replace function private.guard_order_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede eliminar ordenes';
  end if;
  if exists (select 1 from public.liquidacion_ordenes where orden_id = old.id)
     or exists (
       select 1 from public.liquidacion_trabajos lt
       join public.trabajos_orden t on t.id = lt.trabajo_orden_id
       where t.orden_id = old.id
     ) then
    raise exception 'Esta orden ya tiene uno o mas trabajos pagados y no puede eliminarse.';
  end if;
  -- This trigger runs before the existing order -> works CASCADE. The audit
  -- table has restrictive FKs to both, and clients have no DELETE grant on it.
  delete from public.auditoria_liquidacion_correcciones where orden_id = old.id;
  return old;
end $$;
revoke all on function private.guard_order_delete() from public, anon, authenticated;

-- The guarded order DELETE invokes the audit cleanup above, then the already
-- existing trabajos_orden_orden_id_fkey cascades only the order's works.
create or replace function public.eliminar_orden_no_realizada(p_orden_id bigint) returns void
language plpgsql security invoker set search_path = '' as $$
declare v_orden public.ordenes%rowtype;
begin
  if auth.uid() is null or private.current_user_role() is distinct from 'ADMIN' then
    raise exception 'Solo ADMIN puede eliminar ordenes';
  end if;
  select * into v_orden from public.ordenes where id = p_orden_id for update;
  if not found then raise exception 'La orden no existe'; end if;
  if exists (select 1 from public.liquidacion_ordenes where orden_id = p_orden_id)
     or exists (
       select 1 from public.liquidacion_trabajos lt
       join public.trabajos_orden t on t.id = lt.trabajo_orden_id
       where t.orden_id = p_orden_id
     ) then
    raise exception 'Esta orden ya tiene uno o mas trabajos pagados y no puede eliminarse.';
  end if;
  delete from public.ordenes where id = p_orden_id;
end $$;
revoke all on function public.eliminar_orden_no_realizada(bigint) from public, anon;
grant execute on function public.eliminar_orden_no_realizada(bigint) to authenticated;
