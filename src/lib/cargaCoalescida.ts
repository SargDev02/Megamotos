/**
 * Evita recargas solapadas: mientras una carga está en curso, todas las
 * solicitudes nuevas se agrupan en una única carga posterior. Así una
 * respuesta antigua nunca sobrescribe a una más reciente.
 */
export function crearCargaCoalescida<Clave>(
  cargar: (
    claves: ReadonlySet<Clave>,
    sigueVigente: () => boolean,
  ) => Promise<void>,
) {
  let acumuladas = new Set<Clave>()
  let enCurso: Promise<void> | null = null
  let siguiente: Promise<void> | null = null
  let version = 0

  function lanzar(): Promise<void> {
    const claves = acumuladas
    acumuladas = new Set()
    const versionInicial = version

    const carga: Promise<void> = cargar(
      claves,
      () => versionInicial === version,
    ).finally(() => {
      if (enCurso === carga) {
        enCurso = null
      }
    })

    enCurso = carga
    return carga
  }

  return {
    /** Se resuelve cuando termina una carga iniciada después de esta llamada. */
    solicitar(claves: Iterable<Clave>): Promise<void> {
      for (const clave of claves) {
        acumuladas.add(clave)
      }

      if (siguiente) {
        return siguiente
      }

      if (!enCurso) {
        return lanzar()
      }

      siguiente = enCurso
        .catch(() => undefined)
        .then(() => {
          siguiente = null
          return lanzar()
        })

      return siguiente
    },

    /**
     * Ignora el resultado de la carga en curso (se pidió antes de un cambio
     * hecho aquí). Quien la llame debe solicitar de nuevo esas claves.
     */
    descartarEnCurso() {
      version += 1
    },
  }
}

/** Mantiene la referencia anterior si los datos no cambiaron. */
export function conservarSiIgual<Valor>(
  anterior: Valor,
  nuevo: Valor,
): Valor {
  return JSON.stringify(anterior) === JSON.stringify(nuevo)
    ? anterior
    : nuevo
}
