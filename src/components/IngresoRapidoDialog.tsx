import { useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from './ui/dialog'
import { ingresoRapido } from '../services/liquidaciones'
import { listarMecanicos, type Mecanico } from '../services/ordenes'
import { buscarMotoPorPlaca, listarHistorialMoto, listarMarcas, normalizarPlaca,
  type HistorialOrden, type MarcaMoto, type MotoConCliente } from '../services/recepcion'
import { listarTrabajosActivos, type TipoTrabajo } from '../services/trabajos'

type Fila = { tipo_trabajo_id: number; precio: string; mecanico_id: string }
const formatoFechaISO = new Intl.DateTimeFormat('en-CA', {
  year: 'numeric', month: '2-digit', day: '2-digit', timeZone: 'America/Bogota',
})
const hoyColombia = () => formatoFechaISO.format(new Date())
const filaVacia = (): Fila => ({ tipo_trabajo_id: 0, precio: '', mecanico_id: '' })

export function IngresoRapidoDialog({ open, onOpenChange, onSaved }: {
  open: boolean; onOpenChange: (open: boolean) => void; onSaved: (id: number) => void
}) {
  const [placa, setPlaca] = useState('')
  const [moto, setMoto] = useState<MotoConCliente | null>(null)
  const [buscada, setBuscada] = useState(false)
  const [historial, setHistorial] = useState<HistorialOrden[]>([])
  const [reciente, setReciente] = useState(false)
  const [marcas, setMarcas] = useState<MarcaMoto[]>([])
  const [tipos, setTipos] = useState<TipoTrabajo[]>([])
  const [mecanicos, setMecanicos] = useState<Mecanico[]>([])
  const [nombre, setNombre] = useState('')
  const [documento, setDocumento] = useState('')
  const [telefono, setTelefono] = useState('')
  const [marcaId, setMarcaId] = useState('')
  const [modelo, setModelo] = useState('')
  const [fecha, setFecha] = useState(hoyColombia)
  const [observaciones, setObservaciones] = useState('')
  const [filas, setFilas] = useState<Fila[]>(() => [filaVacia()])
  const [busy, setBusy] = useState(false)
  const [guardando, setGuardando] = useState(false)
  const [error, setError] = useState('')
  useEffect(() => {
    if (!open) return
    let active = true
    void Promise.all([listarMarcas(), listarTrabajosActivos(), listarMecanicos()]).then(
      ([a, b, c]) => { if (active) { setMarcas(a); setTipos(b); setMecanicos(c) } },
      (e: unknown) => { if (active) setError(e instanceof Error ? e.message : 'No fue posible cargar catálogos') },
    )
    return () => { active = false }
  }, [open])
  async function buscar() {
    setBusy(true); setError('')
    try {
      const found = await buscarMotoPorPlaca(placa)
      setMoto(found); setBuscada(true)
      const registros = found ? await listarHistorialMoto(found.id) : []
      setHistorial(registros)
      setReciente(registros.some((h) => h.estado === 'TERMINADA' && h.completed_at &&
        Date.now() - new Date(h.completed_at).getTime() < 7 * 86400000))
    } catch (e) { setError(e instanceof Error ? e.message : 'No fue posible buscar la placa') }
    finally { setBusy(false) }
  }
  const activa = historial.find((h) => h.estado !== 'TERMINADA')
  function cambiarFila(index: number, key: keyof Fila, value: string) {
    setFilas((items) => items.map((f, i) => i === index
      ? { ...f, [key]: key === 'tipo_trabajo_id' ? Number(value) : value } : f))
  }
  // Tras guardar se vacía el formulario para no repetir la orden por error.
  function limpiar() {
    setPlaca(''); setMoto(null); setBuscada(false); setHistorial([]); setReciente(false)
    setNombre(''); setDocumento(''); setTelefono(''); setMarcaId(''); setModelo('')
    setFecha(hoyColombia()); setObservaciones(''); setFilas([filaVacia()])
  }
  async function guardar() {
    if (!buscada) { setError('Busca primero la placa'); return }
    if (activa) { setError('Esta moto ya tiene una orden activa'); return }
    if (!fecha || fecha > hoyColombia()) { setError('Selecciona una fecha válida'); return }
    if (!moto && (!nombre.trim() || !telefono.trim() || !marcaId)) {
      setError('Ingresa nombre, teléfono y marca reales'); return
    }
    if (filas.some((f) => !f.tipo_trabajo_id || !f.mecanico_id ||
      !/^\d+$/.test(f.precio) || !Number.isSafeInteger(Number(f.precio)))) {
      setError('Completa cada trabajo con precio entero COP y mecánico'); return
    }
    setBusy(true); setGuardando(true); setError('')
    try {
      const id = await ingresoRapido({ placa: normalizarPlaca(placa),
        nombreCliente: nombre, documentoCliente: documento, telefonoCliente: telefono,
        marcaId: moto ? null : Number(marcaId), modelo, fecha, observaciones,
        trabajos: filas.map((f) => ({ tipo_trabajo_id: f.tipo_trabajo_id,
          precio_final: Number(f.precio), mecanico_id: f.mecanico_id })) })
      // El diálogo se cierra ya; la página actualiza la lista en segundo plano.
      limpiar(); onOpenChange(false); onSaved(id)
    } catch (e) { setError(e instanceof Error ? e.message : 'No fue posible guardar') }
    finally { setBusy(false); setGuardando(false) }
  }
  return <Dialog open={open} onOpenChange={onOpenChange}>
    <DialogContent className="max-h-[90vh] max-w-2xl overflow-y-auto">
      <DialogHeader><DialogTitle>Ingreso rápido desde Liquidaciones</DialogTitle></DialogHeader>
      <div className="flex gap-2"><label className="flex-1 text-sm">Placa
        <input value={placa} onChange={(e) => { setPlaca(e.target.value); setBuscada(false); setMoto(null); setHistorial([]) }}
          className="mt-1 w-full rounded-lg border p-2 uppercase" /></label>
        <button type="button" disabled={busy || !placa.trim()} onClick={() => void buscar()}
          className="self-end rounded-lg border px-4 py-2 disabled:opacity-50">Buscar</button></div>
      {buscada && (moto ? <div className="rounded-xl bg-zinc-50 p-3 text-sm">
        <strong>{moto.placa} · {moto.marca.nombre} {moto.modelo ?? ''}</strong>
        <p>Cliente: {moto.cliente.nombre}</p>
        {activa && <p className="mt-2 text-red-700">Orden activa: <Link className="underline" to={`/orden/${activa.id}/editar`}>revisar orden #{activa.id}</Link>. No se creará otra.</p>}
        {reciente && <p className="mt-2 text-amber-700">Hay una orden terminada en los últimos 7 días. Revisa antes de duplicar.</p>}
        <div className="mt-2 space-y-1">{historial.slice(0, 5).map((h) => <p key={h.id}>
          {new Date(h.completed_at ?? h.created_at).toLocaleDateString('es-CO')} · {h.estado} · {h.trabajos.map((t) => t.nombre_trabajo).join(', ')}
        </p>)}</div>
      </div> : <div className="space-y-2 rounded-xl bg-zinc-50 p-3 text-sm">
        <p>Placa nueva. Registra el cliente y la moto.</p>
        <input aria-label="Nombre cliente" placeholder="Nombre del cliente" value={nombre} onChange={(e) => setNombre(e.target.value)} className="w-full rounded-lg border p-2" />
        <input aria-label="Documento cliente" placeholder="Documento (opcional)" value={documento} onChange={(e) => setDocumento(e.target.value)} className="w-full rounded-lg border p-2" />
        <input aria-label="Teléfono cliente" placeholder="Teléfono" value={telefono} onChange={(e) => setTelefono(e.target.value)} className="w-full rounded-lg border p-2" />
        <select aria-label="Marca" value={marcaId} onChange={(e) => setMarcaId(e.target.value)} className="w-full rounded-lg border p-2">
          <option value="">Selecciona marca</option>{marcas.map((m) => <option key={m.id} value={m.id}>{m.nombre}</option>)}
        </select>
        <input aria-label="Modelo" placeholder="Modelo (opcional)" value={modelo} onChange={(e) => setModelo(e.target.value)} className="w-full rounded-lg border p-2" />
      </div>)}
      {buscada && !activa && <>
        <label className="text-sm">Fecha del trabajo / terminación
          <input type="date" max={hoyColombia()} value={fecha} onChange={(e) => setFecha(e.target.value)} className="mt-1 w-full rounded-lg border p-2" /></label>
        <div className="space-y-3">{filas.map((f, i) => <div key={i} className="grid gap-2 rounded-xl border p-3 sm:grid-cols-3">
          <select aria-label={`Tipo de trabajo ${i + 1}`} value={f.tipo_trabajo_id || ''}
            onChange={(e) => { const id = Number(e.target.value); cambiarFila(i, 'tipo_trabajo_id', e.target.value);
              const tipo = tipos.find((t) => t.id === id); if (tipo) cambiarFila(i, 'precio', String(tipo.precio_base)) }} className="rounded-lg border p-2">
            <option value="">Trabajo</option>{tipos.map((t) => <option key={t.id} value={t.id}>{t.nombre}</option>)}</select>
          <input aria-label={`Precio ${i + 1}`} type="number" min="0" step="1" placeholder="Precio COP" value={f.precio}
            onChange={(e) => cambiarFila(i, 'precio', e.target.value)} className="rounded-lg border p-2" />
          <select aria-label={`Mecánico ${i + 1}`} value={f.mecanico_id} onChange={(e) => cambiarFila(i, 'mecanico_id', e.target.value)} className="rounded-lg border p-2">
            <option value="">Mecánico</option>{mecanicos.map((m) => <option key={m.id} value={m.id}>{m.nombre}</option>)}</select>
          {filas.length > 1 && <button type="button" className="text-sm text-red-700" onClick={() => setFilas((items) => items.filter((_, n) => n !== i))}>Quitar</button>}
        </div>)}</div>
        <button type="button" className="rounded-lg border px-3 py-2 text-sm" onClick={() => setFilas((items) => [...items, filaVacia()])}>+ Agregar trabajo</button>
        <label className="text-sm">Observaciones
          <textarea value={observaciones} onChange={(e) => setObservaciones(e.target.value)} className="mt-1 w-full rounded-lg border p-2" /></label>
      </>}
      {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
      <div className="flex justify-end gap-2"><button type="button" className="rounded-lg border px-4 py-2" onClick={() => onOpenChange(false)}>Cancelar</button>
        <button type="button" disabled={busy || !buscada || Boolean(activa)} onClick={() => void guardar()}
          className="rounded-lg bg-zinc-950 px-4 py-2 font-semibold text-white disabled:opacity-50">{guardando ? 'Guardando...' : 'Guardar y agregar a liquidación'}</button></div>
    </DialogContent>
  </Dialog>
}
