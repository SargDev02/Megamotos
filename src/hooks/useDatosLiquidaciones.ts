import {
  useCallback,
  useEffect,
  useRef,
  useState,
} from 'react'

import {
  conservarSiIgual,
  crearCargaCoalescida,
} from '../lib/cargaCoalescida'
import {
  listarHistorialPagos,
  listarPagosPendientes,
  type PagoHistorial,
  type PagoPendiente,
} from '../services/liquidaciones'
import {
  listarAplicacionesPrestamos,
  listarMecanicosParaPrestamos,
  listarPrestamosMecanicos,
  type AplicacionPrestamo,
  type MecanicoPrestamo,
  type PrestamoMecanico,
} from '../services/prestamos'
import { useRealtimeRefresh } from './useRealtimeRefresh'

interface DatosLiquidaciones {
  pendientes: PagoPendiente[]
  historial: PagoHistorial[]
  prestamos: PrestamoMecanico[]
  aplicaciones: AplicacionPrestamo[]
  mecanicos: MecanicoPrestamo[]
}

export type ParteLiquidaciones = keyof DatosLiquidaciones

const consultas: {
  [Parte in ParteLiquidaciones]: () => Promise<DatosLiquidaciones[Parte]>
} = {
  pendientes: listarPagosPendientes,
  historial: listarHistorialPagos,
  prestamos: listarPrestamosMecanicos,
  aplicaciones: listarAplicacionesPrestamos,
  mecanicos: listarMecanicosParaPrestamos,
}

const TODAS = Object.keys(consultas) as ParteLiquidaciones[]

const PARTES_POR_TABLA: Record<string, readonly ParteLiquidaciones[]> = {
  ordenes: ['pendientes'],
  trabajos_orden: ['pendientes'],
  perfiles: ['pendientes', 'prestamos', 'mecanicos'],
  liquidaciones: TODAS,
  liquidacion_ordenes: TODAS,
  liquidacion_trabajos: TODAS,
  prestamos_mecanicos: ['prestamos'],
  liquidacion_prestamos: ['historial', 'prestamos', 'aplicaciones'],
}

const TABLAS = Object.keys(PARTES_POR_TABLA)

const VACIO: DatosLiquidaciones = {
  pendientes: [],
  historial: [],
  prestamos: [],
  aplicaciones: [],
  mecanicos: [],
}

/** Trabajos marcados para pagar: id del trabajo -> id de su mecánico. */
export type Seleccion = ReadonlyMap<number, string>

/**
 * Quita de la selección solo lo que ya no se puede pagar: trabajos que dejaron
 * de estar pendientes o que pasaron a otro mecánico.
 */
function depurarSeleccion(
  seleccion: Seleccion,
  pendientes: PagoPendiente[],
): Seleccion {
  const vigentes = new Map<number, string>()

  for (const pago of pendientes) {
    for (const trabajo of pago.trabajos) {
      vigentes.set(trabajo.id, pago.mecanico_id)
    }
  }

  const siguiente = new Map(
    [...seleccion].filter(
      ([trabajoId, mecanicoId]) =>
        vigentes.get(trabajoId) === mecanicoId,
    ),
  )

  return siguiente.size === seleccion.size ? seleccion : siguiente
}

export function useDatosLiquidaciones() {
  const [datos, setDatos] = useState(VACIO)
  const [seleccion, setSeleccion] = useState<Seleccion>(() => new Map())
  const [cargando, setCargando] = useState(true)
  const [recargas, setRecargas] = useState(0)
  const [errorCarga, setErrorCarga] = useState('')

  // Copia al día para leer los datos justo después de esperar una recarga.
  const datosRef = useRef(VACIO)

  const modificar = useCallback(
    (cambio: (actual: DatosLiquidaciones) => DatosLiquidaciones) => {
      datosRef.current = cambio(datosRef.current)
      setDatos(datosRef.current)
    },
    [],
  )

  const cargaRef = useRef<ReturnType<
    typeof crearCargaCoalescida<ParteLiquidaciones>
  > | null>(null)

  // Se crea al primer uso, siempre desde un efecto o un manejador.
  const obtenerCarga = useCallback(
    () =>
      (cargaRef.current ??= crearCargaCoalescida<ParteLiquidaciones>(
        async (partes, sigueVigente) => {
          const resultados = await Promise.all(
            [...partes].map(
              async (parte) => [parte, await consultas[parte]()] as const,
            ),
          )

          if (!sigueVigente()) {
            return
          }

          modificar((actual) => {
            const siguiente = { ...actual }

            for (const [parte, valor] of resultados) {
              Object.assign(siguiente, {
                [parte]: conservarSiIgual<unknown>(actual[parte], valor),
              })
            }

            return siguiente
          })

          const pendientes = datosRef.current.pendientes
          setSeleccion((actual) => depurarSeleccion(actual, pendientes))
        },
    )),
    [modificar],
  )

  useEffect(() => {
    void obtenerCarga().solicitar(TODAS).then(
      () => setCargando(false),
      (error: unknown) => {
        setErrorCarga(
          error instanceof Error
            ? error.message
            : 'No fue posible cargar las liquidaciones',
        )
        setCargando(false)
      },
    )
  }, [obtenerCarga])

  /** Recarga con indicador visible. Conserva la selección. */
  const recargar = useCallback(
    async (partes: readonly ParteLiquidaciones[] = TODAS) => {
      setRecargas((total) => total + 1)

      try {
        await obtenerCarga().solicitar(partes)
        setErrorCarga('')
      } finally {
        setRecargas((total) => total - 1)
      }
    },
    [obtenerCarga],
  )

  /** Retira de inmediato lo que acaba de pagarse o eliminarse. */
  const quitarPendientes = useCallback(
    (quitar: (pago: PagoPendiente) => boolean) => {
      obtenerCarga().descartarEnCurso()
      modificar((actual) => ({
        ...actual,
        pendientes: actual.pendientes.filter((pago) => !quitar(pago)),
      }))

      const pendientes = datosRef.current.pendientes
      setSeleccion((actual) => depurarSeleccion(actual, pendientes))
    },
    [obtenerCarga, modificar],
  )

  useRealtimeRefresh({
    channelName: 'liquidaciones',
    tables: TABLAS,
    onChange: (tablas) =>
      obtenerCarga().solicitar(
        [...tablas].flatMap((tabla) => PARTES_POR_TABLA[tabla] ?? []),
      ),
    broadcast: { topic: 'megamotos:ordenes', event: 'ordenes_changed' },
  })

  return {
    ...datos,
    datosRef,
    seleccion,
    setSeleccion,
    cargando,
    actualizando: recargas > 0,
    errorCarga,
    recargar,
    quitarPendientes,
  }
}
