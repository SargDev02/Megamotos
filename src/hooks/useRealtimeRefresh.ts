import {
  useEffect,
  useRef,
} from 'react'

import type { RealtimeChannel } from '@supabase/supabase-js'

import { supabase } from '../lib/supabase'

interface UseRealtimeRefreshOptions {
  channelName: string
  tables: readonly string[]
  /**
   * Recibe las tablas que cambiaron desde la última recarga, para que cada
   * página consulte solo lo necesario. El broadcast cuenta como `ordenes`.
   */
  onChange: (
    tablas: ReadonlySet<string>,
  ) => void | Promise<void>
  debounceMs?: number
  broadcast?: {
    topic: string
    event: string
  }
}

interface Difusion {
  oyentes: Set<() => void>
  cerrar: () => void
}

// El topic de un broadcast privado es fijo, así que todas las páginas comparten
// un único canal. `supabase.channel()` devuelve el canal existente mientras el
// anterior todavía se está cerrando; por eso se espera el cierre antes de abrir.
const difusiones = new Map<string, Difusion>()
const cierres = new Map<string, Promise<unknown>>()
let secuenciaCanales = 0

function avisarEstado(nombreCanal: string) {
  let notificado = false

  return (status: string) => {
    if (status === 'SUBSCRIBED') {
      notificado = false
      return
    }

    if (
      !notificado &&
      (status === 'CHANNEL_ERROR' ||
        status === 'TIMED_OUT')
    ) {
      notificado = true

      console.warn(
        `Realtime no disponible para ${nombreCanal}. La actualización manual continúa activa.`,
      )
    }
  }
}

function crearDifusion(
  topic: string,
  event: string,
): Difusion {
  const oyentes = new Set<() => void>()
  let canal: RealtimeChannel | null = null
  let descartada = false

  const apertura = (
    cierres.get(topic) ?? Promise.resolve()
  ).then(() => {
    if (descartada) {
      return
    }

    canal = supabase
      .channel(topic, {
        config: { private: true },
      })
      .on('broadcast', { event }, () => {
        for (const oyente of oyentes) {
          oyente()
        }
      })

    canal.subscribe(avisarEstado(topic))
  })

  return {
    oyentes,
    cerrar: () => {
      descartada = true
      cierres.set(
        topic,
        apertura
          .then(() =>
            canal
              ? supabase.removeChannel(canal)
              : undefined,
          )
          .catch(() => undefined),
      )
    },
  }
}

function escucharDifusion(
  topic: string,
  event: string,
  oyente: () => void,
) {
  const clave = `${topic}|${event}`
  const difusion =
    difusiones.get(clave) ??
    crearDifusion(topic, event)

  difusiones.set(clave, difusion)
  difusion.oyentes.add(oyente)

  return () => {
    difusion.oyentes.delete(oyente)

    if (difusion.oyentes.size === 0) {
      difusiones.delete(clave)
      difusion.cerrar()
    }
  }
}

export function useRealtimeRefresh({
  channelName,
  tables,
  onChange,
  debounceMs = 300,
  broadcast,
}: UseRealtimeRefreshOptions) {
  const onChangeRef =
    useRef(onChange)

  const tablesKey =
    tables.join(',')
  const broadcastTopic = broadcast?.topic
  const broadcastEvent = broadcast?.event

  useEffect(() => {
    onChangeRef.current = onChange
  }, [onChange])

  useEffect(() => {
    let temporizador:
      | ReturnType<
          typeof setTimeout
        >
      | undefined

    let activo = true
    let recargando = false
    const cambios = new Set<string>()

    const refrescar = async () => {
      temporizador = undefined

      // Si ya hay una recarga en curso, al terminar programa la siguiente.
      if (!activo || recargando) {
        return
      }

      const lote = new Set(cambios)
      cambios.clear()
      recargando = true

      try {
        await onChangeRef.current(lote)
      } catch {
        // La actualización manual sigue disponible.
      } finally {
        recargando = false

        if (cambios.size > 0) {
          programar()
        }
      }
    }

    function programar() {
      if (!activo) {
        return
      }

      if (temporizador) {
        clearTimeout(temporizador)
      }

      temporizador = setTimeout(
        () => void refrescar(),
        debounceMs,
      )
    }

    const registrar = (tabla: string) => {
      cambios.add(tabla)
      programar()
    }

    // Nombre único: un canal recién cerrado no puede reutilizarse.
    secuenciaCanales += 1
    const nombreCanal = `${channelName}:${secuenciaCanales}`

    let channel =
      supabase.channel(nombreCanal)

    for (
      const table of
        tablesKey.split(',')
    ) {
      channel = channel.on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table,
        },
        () => registrar(table),
      )
    }

    channel.subscribe(
      avisarEstado(channelName),
    )

    const dejarDeEscuchar =
      broadcastTopic && broadcastEvent
        ? escucharDifusion(
            broadcastTopic,
            broadcastEvent,
            () => registrar('ordenes'),
          )
        : null

    return () => {
      activo = false

      if (temporizador) {
        clearTimeout(temporizador)
      }

      void supabase.removeChannel(
        channel,
      )
      dejarDeEscuchar?.()
    }
  }, [
    channelName,
    debounceMs,
    tablesKey,
    broadcastTopic,
    broadcastEvent,
  ])
}
