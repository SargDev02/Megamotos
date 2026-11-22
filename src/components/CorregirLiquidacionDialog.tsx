import { useEffect, useState } from 'react'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from './ui/dialog'
import { corregirTrabajos, listarTrabajosCorreccion, type TrabajoCorreccion } from '../services/liquidaciones'
import { listarMecanicos, type Mecanico } from '../services/ordenes'

export function CorregirLiquidacionDialog({ ordenId, placa, open, onOpenChange, onSaved }: {
  ordenId: number; placa: string; open: boolean;
  onOpenChange: (open: boolean) => void; onSaved: () => Promise<void>
}) {
  const [trabajos, setTrabajos] = useState<TrabajoCorreccion[]>([])
  const [originales, setOriginales] = useState<TrabajoCorreccion[]>([])
  const [mecanicos, setMecanicos] = useState<Mecanico[]>([])
  const [todos, setTodos] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  useEffect(() => {
    if (!open) return
    let active = true
    void Promise.all([listarTrabajosCorreccion(ordenId), listarMecanicos()]).then(
      ([t, m]) => { if (active) { setTrabajos(t); setOriginales(t); setMecanicos(m) } },
      (e: unknown) => { if (active) setError(e instanceof Error ? e.message : 'No fue posible cargar los trabajos') },
    )
    return () => { active = false }
  }, [open, ordenId])
  function cambiar(id: number, key: 'precio_final' | 'mecanico_id', value: string) {
    setTrabajos((items) => items.map((item) => item.id === id
      ? { ...item, [key]: key === 'precio_final' ? Number(value) : value } : item))
  }
  async function guardar() {
    const cambios = trabajos.filter((t) => !t.liquidado && originales.some((o) =>
      o.id === t.id && (o.precio_final !== t.precio_final || o.mecanico_id !== t.mecanico_id)))
    if (cambios.length === 0) { onOpenChange(false); return }
    if (cambios.some((t) => !Number.isSafeInteger(t.precio_final) || t.precio_final < 0 ||
      !mecanicos.some((m) => m.id === t.mecanico_id))) {
      setError('Cada trabajo necesita un precio entero COP y un mecánico activo')
      return
    }
    setBusy(true); setError('')
    try {
      await corregirTrabajos(ordenId, cambios.map((t) => ({
        trabajo_id: t.id, precio_final: t.precio_final, mecanico_id: t.mecanico_id,
      })))
      await onSaved()
      onOpenChange(false)
    } catch (e) { setError(e instanceof Error ? e.message : 'No fue posible guardar') }
    finally { setBusy(false) }
  }
  return <Dialog open={open} onOpenChange={onOpenChange}>
    <DialogContent className="max-h-[90vh] max-w-2xl overflow-y-auto">
      <DialogHeader><DialogTitle>Corregir trabajos · {placa}</DialogTitle></DialogHeader>
      <div className="flex flex-wrap items-end gap-2 rounded-xl bg-zinc-50 p-3">
        <label className="flex-1 text-sm">Aplicar mecánico a todos los pendientes
          <select className="mt-1 w-full rounded-lg border p-2" value={todos} onChange={(e) => setTodos(e.target.value)}>
            <option value="">Selecciona mecánico</option>
            {mecanicos.map((m) => <option key={m.id} value={m.id}>{m.nombre}</option>)}
          </select>
        </label>
        <button type="button" disabled={!todos} className="rounded-lg border px-3 py-2 disabled:opacity-50" onClick={() =>
          setTrabajos((items) => items.map((t) => t.liquidado ? t : { ...t, mecanico_id: todos }))}>Aplicar a todos</button>
      </div>
      <div className="space-y-3">
        {trabajos.map((t) => <div key={t.id} className="rounded-xl border p-3">
          <div className="mb-2 flex justify-between gap-2"><strong>{t.nombre_trabajo}</strong>
            <span className="text-xs font-bold">{t.liquidado ? 'LIQUIDADO · solo lectura' : 'PENDIENTE'}</span></div>
          <div className="grid gap-2 sm:grid-cols-2">
            <label className="text-sm">Precio final COP
              <input type="number" min="0" step="1" disabled={t.liquidado} value={t.precio_final}
                onChange={(e) => cambiar(t.id, 'precio_final', e.target.value)} className="mt-1 w-full rounded-lg border p-2" /></label>
            <label className="text-sm">Mecánico
              <select disabled={t.liquidado} value={t.mecanico_id}
                onChange={(e) => cambiar(t.id, 'mecanico_id', e.target.value)} className="mt-1 w-full rounded-lg border p-2">
                {!mecanicos.some((m) => m.id === t.mecanico_id) &&
                  <option value={t.mecanico_id}>Mecánico histórico</option>}
                {mecanicos.map((m) => <option key={m.id} value={m.id}>{m.nombre}</option>)}
              </select></label>
          </div>
        </div>)}
      </div>
      {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
      <div className="flex justify-end gap-2">
        <button type="button" className="rounded-lg border px-4 py-2" onClick={() => onOpenChange(false)}>Cancelar</button>
        <button type="button" disabled={busy || !trabajos.some((t) => !t.liquidado)}
          className="rounded-lg bg-zinc-950 px-4 py-2 font-semibold text-white disabled:opacity-50"
          onClick={() => void guardar()}>{busy ? 'Guardando...' : 'Guardar cambios'}</button>
      </div>
    </DialogContent>
  </Dialog>
}
