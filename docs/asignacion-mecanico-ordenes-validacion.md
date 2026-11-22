# Validación de mecánico por trabajo en órdenes

La migración `20261122161309_asignacion_mecanico_por_trabajo_en_ordenes.sql` está preparada localmente. Ejecutar estos casos en un entorno de pruebas después de aplicarla; no se han probado contra producción.

| Caso | Acción | Resultado esperado |
| --- | --- | --- |
| A | Crear tres trabajos con Carlos como principal. | Los tres heredan Carlos. Al terminar, Liquidaciones muestra una tarjeta de Carlos. |
| B | Crear aceite y frenos para Carlos, electricidad para Andrés; cerrar y reabrir Edición. | Se conservan las tres asignaciones. Al terminar, Liquidaciones separa Carlos y Andrés. |
| C | Con aceite para Carlos y electricidad para Andrés, cambiar principal a Pedro sin aplicar a todos; agregar frenos. | Aceite y electricidad no cambian; frenos hereda Pedro. |
| D | Pulsar «Aplicar a todos» con Pedro principal. | Todos los trabajos editables quedan asignados a Pedro. |
| E | Desactivar un mecánico. | No aparece en los selectores activos; una asignación antigua se muestra para revisión, sin cambiar el historial. |
| F | Guardar trabajos con dos mecánicos con porcentajes distintos. | Cada fila de `trabajos_orden` tiene el mecánico y porcentaje snapshot correctos. |
| G | Terminar una orden compartida. | Liquidaciones la muestra agrupada por mecánico, sin usar «Corregir». |
| P1 | Crear A para Carlos y B para Andrés; consultar `trabajos_orden` antes de terminar. | Los dos `mecanico_id` son distintos y correctos; al terminar aparecen separados en Liquidaciones. |
| P2 | Abrir una orden compartida y guardar sin cambios. | Se mantienen las asignaciones y snapshots individuales. |
| P3 | Cambiar solo B de Andrés a Pedro. | A permanece con Carlos; B usa Pedro y su porcentaje actual como nuevo snapshot. |
| P4 | Cambiar solo el principal, sin aplicar a todos. | Los trabajos existentes conservan sus mecánicos; los nuevos heredan el principal nuevo. |
| P5 | Eliminar una TERMINADA pendiente sin pagos. | Orden, trabajos y auditorías desaparecen; moto y cliente permanecen. |
| P6 | Eliminar una pendiente con trabajos de dos mecánicos desde una tarjeta. | Desaparecen ambas tarjetas y la orden completa. |
| P7 | Intentar eliminar una orden con al menos un trabajo pagado. | Interfaz y RPC rechazan la operación sin cambiar datos. |
| P8 | Intentar eliminar una orden legacy en `liquidacion_ordenes`. | RPC rechaza la operación; historial intacto. |

**Pruebas backend:** llamar a `crear_orden` y `actualizar_orden` directamente con un `mecanico_id` inexistente, inactivo o con rol distinto de `MECANICO`; comprobar que la llamada falla y no quedan orden ni trabajos parciales. Repetir con un precio decimal o negativo. Intentar reasignar un trabajo de una orden `TERMINADA` como VENDEDOR; debe rechazarse. Confirmar que el antiguo contrato JSON sin `mecanico_id` sigue heredando el principal al crear y conserva el mecánico del trabajo existente al editar.

Consulta de lectura para el caso F, con el ID de la orden de prueba:

```sql
select t.id, t.nombre_trabajo, t.mecanico_id, p.nombre,
       t.porcentaje_mecanico_snapshot, p.porcentaje_mecanico as porcentaje_actual
from public.trabajos_orden t
join public.perfiles p on p.id = t.mecanico_id
where t.orden_id = :orden_id
order by t.id;
```
