import { supabase } from '../lib/supabase'

export interface TrabajoPago {
  id: number
  nombre_trabajo: string
  precio_final?: number
  pago_mecanico?: number
  porcentaje_mecanico_snapshot?: number
}

export interface PagoPendiente {
  orden_id: number

  mecanico_id: string
  mecanico_nombre: string

  moto_placa: string
  moto_marca: string
  moto_modelo: string | null

  total_cobrado: number
  pago_mecanico: number

  completed_at: string | null
  observaciones: string | null

  trabajos: TrabajoPago[]
}

export interface PagoHistorial {
  liquidacion_id: number

  fecha_pago: string
  created_at: string

  mecanico_id: string
  mecanico_nombre: string

  total_pagado: number
  descuento_prestamos: number
  total_entregado: number
  total_cobrado: number

  moto_placa: string
  moto_marca: string
  moto_modelo: string | null
  observaciones: string | null

  monto_pagado: number

  trabajos: TrabajoPago[]
}

export interface ResultadoLiquidacion {
  liquidacion_id: number
  total_pagado: number
  descuento_prestamos: number
  total_entregado: number
  cantidad_ordenes: number
  fecha_pago: string
}

export async function listarPagosPendientes():
Promise<PagoPendiente[]> {
  const { data, error } =
    await supabase.rpc(
      'listar_pagos_pendientes',
    )

  if (error) {
    throw new Error(error.message)
  }

  return (
    (data ?? []) as unknown as PagoPendiente[]
  ).map((item) => ({
    ...item,

    total_cobrado:
      Number(item.total_cobrado),

    pago_mecanico:
      Number(item.pago_mecanico),

    trabajos:
      item.trabajos ?? [],
  }))
}

export async function listarHistorialPagos():
Promise<PagoHistorial[]> {
  const { data, error } =
    await supabase.rpc(
      'listar_historial_pagos',
    )

  if (error) {
    throw new Error(error.message)
  }

  return (
    (data ?? []) as unknown as PagoHistorial[]
  ).map((item) => ({
    ...item,

    total_pagado:
      Number(item.total_pagado),

    descuento_prestamos:
      Number(item.descuento_prestamos),

    total_entregado:
      Number(item.total_entregado),

    total_cobrado:
      Number(item.total_cobrado),

    monto_pagado:
      Number(item.monto_pagado),

    trabajos:
      item.trabajos ?? [],
  }))
}

export async function registrarPagoMecanico(
  mecanicoId: string,
  trabajoIds: number[],
): Promise<ResultadoLiquidacion> {
  const { data, error } =
    await supabase.rpc(
      'liquidar_trabajos_mecanico',
      {
        p_mecanico_id:
          mecanicoId,

        p_trabajo_ids:
          trabajoIds,
      },
    )

  if (error) {
    throw new Error(error.message)
  }

  const resultado = data?.[0]

  if (!resultado) {
    throw new Error(
      'No fue posible registrar el pago',
    )
  }

  return {
    liquidacion_id:
      Number(
        resultado.liquidacion_id,
      ),

    total_pagado:
      Number(
        resultado.total_pagado,
      ),

    descuento_prestamos:
      Number(
        resultado.descuento_prestamos,
      ),

    total_entregado:
      Number(
        resultado.total_entregado,
      ),

    cantidad_ordenes:
      Number(
        resultado.cantidad_ordenes,
      ),

    fecha_pago:
      resultado.fecha_pago,
  }
}

export interface TrabajoCorreccion {
  id: number
  nombre_trabajo: string
  precio_final: number
  mecanico_id: string
  porcentaje_mecanico_snapshot: number
  liquidado: boolean
}

export async function listarTrabajosCorreccion(ordenId: number): Promise<TrabajoCorreccion[]> {
  const { data, error } = await supabase.from('trabajos_orden')
    .select('id,nombre_trabajo,precio_final,mecanico_id,porcentaje_mecanico_snapshot,liquidacion_trabajos(id)')
    .eq('orden_id', ordenId).order('id')
  if (error) throw new Error(error.message)
  return (data ?? []).map((row) => ({
    id: Number(row.id), nombre_trabajo: row.nombre_trabajo,
    precio_final: Number(row.precio_final), mecanico_id: row.mecanico_id,
    porcentaje_mecanico_snapshot: Number(row.porcentaje_mecanico_snapshot),
    liquidado: (row.liquidacion_trabajos ?? []).length > 0,
  }))
}

export async function corregirTrabajos(ordenId: number, cambios: Array<{
  trabajo_id: number; precio_final: number; mecanico_id: string
}>): Promise<void> {
  const { error } = await supabase.rpc('corregir_trabajos_liquidacion', {
    p_orden_id: ordenId, p_cambios: cambios,
  })
  if (error) throw new Error(error.message)
}

export async function ingresoRapido(datos: {
  placa: string; nombreCliente: string; documentoCliente: string;
  telefonoCliente: string; marcaId: number | null; modelo: string;
  fecha: string; observaciones: string;
  trabajos: Array<{ tipo_trabajo_id: number; precio_final: number; mecanico_id: string }>
}): Promise<number> {
  const { data, error } = await supabase.rpc('ingreso_rapido_liquidacion', {
    p_placa: datos.placa, p_nombre_cliente: datos.nombreCliente,
    p_documento_cliente: datos.documentoCliente, p_telefono_cliente: datos.telefonoCliente,
    p_marca_id: datos.marcaId, p_modelo: datos.modelo,
    p_fecha: datos.fecha, p_observaciones: datos.observaciones,
    p_trabajos: datos.trabajos,
  })
  if (error) throw new Error(error.message)
  return Number(data)
}
