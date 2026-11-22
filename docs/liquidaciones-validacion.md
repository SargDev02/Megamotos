# Validación de Liquidaciones por trabajo

La migración `20261122152412_liquidaciones_por_trabajo_y_ordenes_no_realizadas.sql` ya está aplicada. La ampliación de borrado de órdenes terminadas pendientes está en `20261122161309_asignacion_mecanico_por_trabajo_en_ordenes.sql`, aún local. Ejecutar las pruebas nuevas en un entorno de prueba con usuarios ADMIN, VENDEDOR y MECANICO reales.

| Caso | Prueba y comprobación |
| --- | --- |
| A | Crear orden normal con tres trabajos; todos heredan mecánico y porcentaje, una tarjeta y suma de pagos por trabajo. |
| B | Corregir todos los trabajos terminados de Carlos a Andrés; pasan de sección, mantienen precio y crean auditoría con nuevo porcentaje. |
| C | Asignar A a Carlos y B a Andrés; la orden aparece una vez para cada uno, con solo su trabajo. |
| D | Cambiar 100000 a 80000; cambian los totales pendientes y existe auditoría anterior/nuevo. |
| E | Liquidar solo A de Carlos; A desaparece, B de Andrés permanece pendiente. |
| F | Llamar de nuevo al RPC con A; falla y no aparece otra liquidación. |
| G | Ingreso rápido con placa existente; usa moto y cliente originales, crea orden TERMINADA con origen rápido y aparece en historial y pendientes. |
| H | Ingreso rápido con placa nueva; crea cliente y moto reales, sin documento ficticio, con marca válida. |
| I | Intentar ingreso rápido con orden activa; interfaz advierte y RPC rechaza. |
| J | Liquidar varios trabajos con dos préstamos; comprobar aplicación FIFO única sobre bruto total y total_entregado >= 0. |
| K | Comparar liquidaciones legacy antes/después; ningún importe, fecha, descuento ni lista de trabajos debe cambiar. |
| L | Dos sesiones ADMIN: corregir en una; la otra actualiza pendientes sin refresco manual. |
| M | Mecánico inactivo ausente de destinos y pendientes normales; historial preservado. |
| N | Eliminar orden RECIBIDA; borrar orden y trabajos, conservar moto/cliente, desaparecer de historial y de Mis motos. |
| O | Eliminar orden EN_PROCESO sin pago; mismo resultado. |
| P | Con la migración de ampliación aplicada, eliminar una TERMINADA sin pagos; desaparecen orden, trabajos y auditorías de corrección, y permanecen moto y cliente. |
| Q | Intentar eliminar una orden con liquidacion_ordenes o liquidacion_trabajos; falla sin cambios. |
| R | Tras N, crear nueva orden para la misma placa; funciona y solo aparece el nuevo historial. |
| S | Corte legacy/nuevo: al aplicar, las 340 órdenes TERMINADA y sus 356 trabajos legacy siguen fuera de pendientes. Crear una orden nueva terminada: solo su trabajo aparece pendiente; pagarlo crea `liquidacion_trabajos` sin cambiar `liquidacion_ordenes`. |
| T | Orden pendiente con trabajos de Carlos y Andrés: eliminar desde la tarjeta de Carlos; desaparecen ambas tarjetas. |
| U | Orden parcialmente pagada: intentar eliminar desde interfaz y RPC; ambos reciben rechazo y no se borra nada. |

## Corte histórico: consultas de solo lectura

Ejecutar 1, 2 y 5 en el SQL editor después de aplicar. Ejecutar 3 y 4 desde una sesión autenticada ADMIN porque `listar_pagos_pendientes()` verifica el rol. Antes de crear órdenes nuevas, se esperan **340**, **356**, **0**, **0** y **0** respectivamente. Si hubo operaciones reales entre la medición y la aplicación, actualizar los dos primeros valores de referencia; los ceros siguen siendo obligatorios.

```sql
-- 1. Órdenes liquidadas por el modelo legacy.
select count(distinct orden_id) as ordenes_legacy
from public.liquidacion_ordenes;

-- 2. Trabajos contenidos en esas órdenes.
select count(*) as trabajos_legacy
from public.trabajos_orden t
join public.liquidacion_ordenes lo on lo.orden_id = t.orden_id;

-- 3. Trabajos legacy que el RPC nuevo ofrece como pendientes: debe ser 0.
with pendientes as (
  select (jsonb_array_elements(p.trabajos)->>'id')::bigint as trabajo_id
  from public.listar_pagos_pendientes() p
)
select count(*) as trabajos_legacy_reabiertos
from pendientes p
join public.trabajos_orden t on t.id = p.trabajo_id
join public.liquidacion_ordenes lo on lo.orden_id = t.orden_id;

-- 4. Trabajos ofrecidos como pagables pese a estar pagados en cualquiera
--    de los dos modelos: debe ser 0.
with pendientes as (
  select (jsonb_array_elements(p.trabajos)->>'id')::bigint as trabajo_id
  from public.listar_pagos_pendientes() p
)
select count(*) as trabajos_duplicadamente_pagables
from pendientes p
join public.trabajos_orden t on t.id = p.trabajo_id
where exists (select 1 from public.liquidacion_trabajos lt where lt.trabajo_orden_id = t.id)
   or exists (select 1 from public.liquidacion_ordenes lo where lo.orden_id = t.orden_id);

-- 5. Trabajos representados como pagados en ambos modelos: debe ser 0.
select count(*) as trabajos_pagados_en_ambos_modelos
from public.liquidacion_trabajos lt
join public.trabajos_orden t on t.id = lt.trabajo_orden_id
join public.liquidacion_ordenes lo on lo.orden_id = t.orden_id;
```

En la misma sesión ADMIN, antes de crear una orden nueva, comprobar `select coalesce(sum(jsonb_array_length(trabajos)),0) from public.listar_pagos_pendientes();`: debe ser **0** si no hay otros pendientes reales.

**Prueba backend de doble pago legacy:** tomar el ID de un trabajo obtenido mediante `trabajos_orden join liquidacion_ordenes` y llamar directamente a `liquidar_trabajos_mecanico` como ADMIN, sin pasar por la UI. Debe responder «Uno o mas trabajos ya pertenecen a una orden liquidada anteriormente». Comparar antes y después las filas de `liquidaciones`, `liquidacion_trabajos` y `liquidacion_prestamos`; ninguna debe incrementarse. Repetir con una selección mixta de trabajo legacy y nuevo para verificar que falla toda la transacción.

Comprobar además el rol VENDEDOR/MECANICO contra los nuevos RPC y tablas: todos los cambios de Liquidaciones y el borrado deben rechazarse. Revisar `pg_policies`, `information_schema.role_table_grants`, `pg_proc.proacl`, la publicación `supabase_realtime`, la restricción única de `liquidacion_trabajos.trabajo_orden_id` y advisors después de aplicar en pruebas.
