'use client'

import { useEffect, useRef, useState, type FormEvent } from 'react'
import { Check, ChefHat, Clock3, Play } from 'lucide-react'
import type { KitchenStation, KitchenTicket, KitchenWorkspaceData, TicketAction } from '@/lib/kitchen/types'
import LocalDateTime from '@/components/ui/LocalDateTime'
import { pollVisible } from '@/lib/utils/poll'
import './kitchen.css'

type Command = { type: 'ticket'; id: string; version: number; action: TicketAction }
  | { type: 'portions'; id: string; version: number; quantity: number }
  | { type: 'station'; id: string | null; name: string; capacity: number; accepting: boolean }
  | { type: 'route'; product: string; station: string | null }
  | { type: 'duration'; station: string; minutes: number | null }
  | { type: 'plan'; id: string; version: number; priority: boolean; dependency: string | null }
  | { type: 'step'; id: string; version: number; position: number }
  | { type: 'recipe_steps'; product: string; steps: string[]; previous: string[] }
  | { type: 'hours'; station: string; zone: string | null; opens: string | null; closes: string | null }
  | { type: 'coverage'; station: string; required: boolean }

const columns = [
  { state: 'queued', title: 'Up next', Icon: Clock3 },
  { state: 'preparing', title: 'Preparing', Icon: ChefHat },
  { state: 'ready', title: 'Ready for handover', Icon: Check },
] as const

const sample: KitchenWorkspaceData = {
  access: 'admin', planning: true, preparation_steps: true, station_hours: true, serving_progress: true,
  stations: [{ id: 'sample-main', name: 'Main kitchen', capacity: 1, accepting_work: true, is_default: true },
    { id: 'sample-oven', name: 'Pizza oven', capacity: 2, accepting_work: true, is_default: false }],
  products: [{ id: 'sample-burger', name: 'Chicken burger', station_id: null },
    { id: 'sample-pizza', name: 'Margherita pizza', station_id: 'sample-oven', steps: ['Bake pizza', 'Slice and box'] }],
  tickets: [
    { id: 'sample-1', station_id: 'sample-main', order_id: 'sample-10482D', dish: 'Chicken burger', quantity: 2,
      variant: null, extras: ['Extra cheese'], note: 'Sauce on the side', status: 'queued', version: 1,
      queued_at: '2026-12-19T14:10:00Z', started_at: null, ready_at: null, served_at: null, order_type: 'dine_in', table_number: '03' },
    { id: 'sample-2', station_id: 'sample-oven', order_id: 'sample-10495A', dish: 'Margherita pizza', quantity: 1,
      variant: 'Large', extras: [], note: null, status: 'preparing', version: 2,
      queued_at: '2026-12-19T14:12:00Z', started_at: '2026-12-19T14:14:00Z', ready_at: null, served_at: null, order_type: 'takeaway', table_number: null,
      steps: [{ position: 1, label: 'Bake pizza', started_at: '2026-12-19T14:14:00Z', completed_at: null },
        { position: 2, label: 'Slice and box', started_at: null, completed_at: null }] },
  ],
}

export default function KitchenBoard({ preview = false }: { preview?: boolean }) {
  const [data, setData] = useState<KitchenWorkspaceData | null>(preview ? sample : null)
  const [installed, setInstalled] = useState(true)
  const [stationId, setStationId] = useState('')
  const [busy, setBusy] = useState(false)
  const [loadError, setLoadError] = useState('')
  const [actionError, setActionError] = useState('')
  const [notice, setNotice] = useState('')
  const [observed, setObserved] = useState<string>()
  const requests = useRef(0)

  async function refresh(station: string, signal?: AbortSignal) {
    const request = ++requests.current
    try {
      const response = await fetch(`/api/kitchen${station ? `?station=${encodeURIComponent(station)}` : ''}`,
        { cache: 'no-store', signal })
      const result = await response.json()
      if (!response.ok) throw new Error(result.error || 'The kitchen board could not be loaded.')
      if (request !== requests.current || signal?.aborted) return
      setInstalled(result.installed); setData(result.data); setLoadError(''); setObserved(new Date().toISOString())
    } catch (error) {
      if (request === requests.current && !signal?.aborted) setLoadError(error instanceof Error ? error.message : 'The kitchen board is unavailable.')
    }
  }

  useEffect(() => {
    if (preview) return
    const controller = new AbortController()
    const stop = pollVisible(() => refresh(stationId, controller.signal), 5000)
    return () => { controller.abort(); stop() }
  }, [preview, stationId])

  async function command(input: Command) {
    setBusy(true); setActionError(''); setNotice('')
    try {
      if (preview) {
        setData(current => current && applySampleCommand(current, input))
      } else {
        const response = await fetch('/api/kitchen', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(input) })
        const result = await response.json()
        if (!response.ok) throw new Error(result.error || 'This change could not be saved.')
        await refresh(stationId)
      }
      setNotice(input.type === 'ticket' ? { start: 'Preparation started.', ready: 'Dish marked ready.', serve: 'Handover recorded.' }[input.action]
        : { station: 'Station saved.', route: 'Dish routing saved for new tickets.', duration: 'Prep estimate saved.', plan: 'Ticket plan saved.',
          step: 'Prep step completed.', recipe_steps: 'Prep steps saved for new tickets.', hours: 'Station hours saved.',
          coverage: 'Station coverage rule saved.', portions: 'Portions recorded.' }[input.type])
    } catch (error) {
      setActionError(error instanceof Error ? error.message : 'This change could not be saved.')
      if (!preview) await refresh(stationId)
    } finally { setBusy(false) }
  }

  const station = data?.stations.find(value => value.id === stationId)
  const visible = data?.tickets.filter(ticket => (!stationId || ticket.station_id === stationId) && ticket.status !== 'served') ?? []
  const visibleTickets = visible.slice(0, 150)
  return <div className="kitchen-workspace">
    <div className="workspace-title"><div><h1>Kitchen board</h1><p>Start dishes, mark them ready, and record when they leave the kitchen.</p></div>
      {!preview && <button className="btn btn-secondary" onClick={() => void refresh(stationId)}>Refresh</button>}
    </div>
    {loadError && <p className="notice inventory-error" role="alert">{loadError}{data && ' The board may be out of date.'}</p>}
    {actionError && <p className="notice inventory-error" role="alert">{actionError}</p>}
    {notice && <p className="notice" role="status">{notice}</p>}
    {!installed && <p className="notice">The kitchen board is waiting for database setup. Existing kitchen receipts are available from orders.</p>}
    {!data && installed && !loadError && <p role="status">Opening the kitchen board…</p>}
    {data && installed && <>
      <div className="kitchen-toolbar">
        <label className="input-group"><span className="input-label">Station</span><select className="input" value={stationId} disabled={busy} onChange={event => setStationId(event.target.value)}>
          <option value="">All stations</option>{data.stations.map(value => <option key={value.id} value={value.id}>{value.name}</option>)}
        </select></label>
        {observed && <p>Last checked <LocalDateTime value={observed}/></p>}
        {station && !station.accepting_work && <span className="badge badge-orange">Station paused</span>}
        {station?.accepting_work && station.within_hours === false && <span className="badge badge-orange">Outside prep hours</span>}
      </div>
      {station && data.access !== 'service' && <p className="kitchen-station-summary">
        {preview ? data.tickets.filter(ticket => ticket.station_id === station.id && ticket.status === 'preparing').length : station.busy_slots ?? 0} of {station.capacity} slots in use.
        {' '}{station.mean_prep_seconds != null ? `Average prep ${Math.round(station.mean_prep_seconds / 60)} min across ${station.timing_samples} recent tickets.` : 'No completed prep timings yet.'}
        {station.require_qualified_cook && ` Qualified managers on shift: ${station.qualified_on_shift ?? 0}.`}
      </p>}
      {visible.length > 150 && <p className="notice">Showing the first 150 tickets. Choose a station to narrow the queue.</p>}
      <div className="kitchen-columns">{columns.map(({ state, title, Icon }) => {
        const tickets = visibleTickets.filter(ticket => ticket.status === state)
        if (state === 'queued') tickets.sort((a, b) => {
          const expedited = (ticket: KitchenTicket) => Boolean(ticket.priority || (observed && Date.parse(observed) - Date.parse(ticket.queued_at) >= 20 * 60000))
          return Number(expedited(b)) - Number(expedited(a)) || Date.parse(a.queued_at) - Date.parse(b.queued_at)
        })
        return <section className="panel kitchen-column" key={state}>
          <div className="panel-heading"><div><h2><Icon size={17}/> {title}</h2></div><span className="badge">{tickets.length}</span></div>
          <div className="kitchen-ticket-list">{tickets.length ? tickets.map(ticket => <Ticket key={ticket.id} ticket={ticket}
            station={data.stations.find(item => item.id === ticket.station_id)} allowPrep={data.access !== 'service'}
            planning={data.planning === true} orderTickets={data.tickets.filter(other => other.order_id === ticket.order_id && other.id !== ticket.id)}
            onPlan={(priority, dependency) => void command({ type: 'plan', id: ticket.id, version: ticket.version, priority, dependency })}
            onStep={position => void command({ type: 'step', id: ticket.id, version: ticket.version, position })}
            onPortions={data.serving_progress ? quantity => void command({ type: 'portions', id: ticket.id, version: ticket.version, quantity }) : undefined}
            occupied={preview ? data.tickets.filter(item => item.station_id === ticket.station_id && item.status === 'preparing').length : undefined}
            busy={busy || Boolean(loadError)} onAction={action => void command({ type: 'ticket', id: ticket.id, version: ticket.version, action })}/>)
            : <p className="muted">No dishes {state === 'queued' ? 'waiting' : state === 'preparing' ? 'in preparation' : 'ready'}.</p>}</div>
        </section>
      })}</div>
      {data.access === 'admin' && <KitchenSettings data={data} busy={busy} onSave={command}/>}
    </>}
  </div>
}

function Ticket({ ticket, station, allowPrep, occupied, busy, planning, orderTickets, onPlan, onStep, onPortions, onAction }: {
  ticket: KitchenTicket; station?: KitchenStation; allowPrep: boolean; occupied?: number; busy: boolean;
  planning: boolean; orderTickets: KitchenTicket[]; onPlan: (priority: boolean, dependency: string | null) => void;
  onStep: (position: number) => void;
  onPortions?: (quantity: number) => void;
  onAction: (action: TicketAction) => void
}) {
  const place = ticket.table_number ? `Table ${ticket.table_number}` : { dine_in: 'Dine in', takeaway: 'Takeaway', delivery: 'Delivery' }[ticket.order_type]
  const action = ticket.status === 'ready' ? 'serve' : ticket.status === 'preparing' ? 'ready' : 'start'
  const label = action === 'serve' ? (ticket.order_type === 'dine_in' ? 'Mark served' : 'Handed over') : action === 'ready' ? 'Mark ready' : 'Start prep'
  const timestamp = ticket.ready_at ?? ticket.started_at ?? ticket.queued_at
  const timeLabel = ticket.ready_at ? 'Ready' : ticket.started_at ? 'Started' : 'Queued'
  const paused = action === 'start' && station?.accepting_work === false
  const closed = action === 'start' && station?.within_hours === false
  const needsCook = action === 'start' && station?.can_start_with_coverage === false
  const full = action === 'start' && station && (occupied ?? station.busy_slots ?? 0) >= station.capacity
  const blocked = action === 'start' && ticket.dependency_pending === true
  const step = ticket.steps?.find(item => !item.completed_at)
  const prepared = ticket.prepared_quantity ?? 0
  const trackPortions = onPortions && ticket.quantity > 1 && action === 'ready'
  return <article className="kitchen-ticket">
    <div className="kitchen-ticket-meta"><span>{place}</span><span>#{ticket.order_id.slice(-6).toUpperCase()}</span></div>
    <h3>{ticket.quantity} × {ticket.dish}</h3>
    {ticket.priority && <span className="badge badge-orange">Priority</span>}
    {(ticket.variant || ticket.extras.length > 0) && <p>{[ticket.variant, ...ticket.extras].filter(Boolean).join(' · ')}</p>}
    {ticket.note && <p className="kitchen-ticket-note">{ticket.note}</p>}
    <p className="kitchen-ticket-meta"><span>{station?.name || 'Kitchen'}</span><span>{timeLabel} <LocalDateTime value={timestamp}/></span></p>
    {ticket.status !== 'ready' && planning && (ticket.status === 'queued' && station?.require_qualified_cook && station.qualified_on_shift === 0
      ? <p className="kitchen-forecast">Ready time unavailable until a qualified manager is on shift.</p> : <TicketForecast ticket={ticket}/>)}
    {!!ticket.steps?.length && <ol className="kitchen-steps" aria-label="Preparation steps">{ticket.steps.map(item =>
      <li key={item.position}>{item.label} · {item.completed_at ? 'Done' : item.started_at ? 'In progress' : 'Waiting'}</li>)}</ol>}
    {allowPrep && action === 'ready' && step && <button className="btn btn-primary" disabled={busy || !step.started_at} onClick={() => onStep(step.position)}>
      <Check size={15}/> Complete {step.label}</button>}
    {allowPrep && trackPortions && <form className="kitchen-plan-form" key={ticket.version} onSubmit={event => {
      event.preventDefault()
      onPortions(Number(new FormData(event.currentTarget).get('prepared')))
    }}>
      <label className="input-group"><span className="input-label">Total portions prepared ({prepared} of {ticket.quantity} saved)</span>
        <input className="input" type="number" name="prepared" required min={prepared + 1}
          max={step ? ticket.quantity - 1 : ticket.quantity} defaultValue={Math.min(prepared + 1, ticket.quantity)}
          disabled={busy || (Boolean(step) && prepared === ticket.quantity - 1)}/></label>
      <button className="btn btn-secondary" disabled={busy || (Boolean(step) && prepared === ticket.quantity - 1)}>Save portions</button>
    </form>}
    {(allowPrep || action === 'serve') && !(action === 'ready' && (step || trackPortions)) && <button className="btn btn-primary" disabled={busy || paused || closed || full || blocked || needsCook} onClick={() => onAction(action)}>
      {action === 'start' ? <Play size={15}/> : <Check size={15}/>} {blocked ? 'Waiting for prerequisite' : paused ? 'Station paused' : closed ? 'Outside prep hours' : full ? 'Station busy' : needsCook ? 'Qualified manager needed' : label}
    </button>}
    {planning && allowPrep && ticket.status === 'queued' && <details><summary>Plan this dish</summary>
      <form className="kitchen-plan-form" key={ticket.version} onSubmit={event => {
        event.preventDefault(); const fields = new FormData(event.currentTarget)
        onPlan(fields.get('priority') === 'on', String(fields.get('dependency')) || null)
      }}>
        <label><input name="priority" type="checkbox" defaultChecked={ticket.priority}/> Priority dish</label>
        <label className="input-group"><span className="input-label">Wait until this dish is ready</span>
          <select className="input" name="dependency" defaultValue={ticket.depends_on ?? ''}>
            <option value="">No prerequisite</option>
            {ticket.depends_on && !orderTickets.some(other => other.id === ticket.depends_on) && <option value={ticket.depends_on}>{ticket.dependency_dish ?? 'Existing prerequisite'}</option>}
            {orderTickets.map(other => <option key={other.id} value={other.id}>{other.quantity} × {other.dish}{other.variant ? ` · ${other.variant}` : ''}</option>)}
          </select>
        </label>
        <button className="btn btn-secondary" disabled={busy}>Save plan</button>
      </form>
    </details>}
  </article>
}

function TicketForecast({ ticket }: { ticket: KitchenTicket }) {
  if (ticket.dependency_pending) return <p className="kitchen-forecast">Waiting for {ticket.dependency_dish ?? 'another dish'}.</p>
  const estimate = ticket.forecast
  if (!estimate) return <p className="kitchen-forecast">Ready time unavailable.</p>
  if (!estimate.ready_from || !estimate.ready_by) {
    const labels = { measured: 'Ready time unavailable.', configured: 'Ready time unavailable.', station_paused: 'Station paused.',
      dependency: 'Waiting for prerequisite.', no_timings: 'Not enough preparation timings.', prep_overrun: 'Preparation is taking longer than expected.',
      staff_coverage: 'Ready time unavailable until the station has enough qualified staff.' }
    return <p className="kitchen-forecast">{labels[estimate.basis]}</p>
  }
  return <div className="kitchen-forecast"><p>Estimated ready <LocalDateTime value={estimate.ready_from}/>–<LocalDateTime value={estimate.ready_by}/></p>
    <small>{estimate.basis === 'measured' ? `${estimate.sample_count} recent station timings` : 'Station estimate'} · Updated <LocalDateTime value={estimate.forecast_at}/></small></div>
}

function KitchenSettings({ data, busy, onSave }: { data: KitchenWorkspaceData; busy: boolean; onSave: (command: Command) => Promise<void> }) {
  const [editing, setEditing] = useState('')
  const [productId, setProductId] = useState('')
  const station = data.stations.find(item => item.id === editing)
  const product = data.products.find(item => item.id === productId)

  function saveStation(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = new FormData(event.currentTarget)
    void onSave({ type: 'station', id: station?.id ?? null, name: String(form.get('name')),
      capacity: Number(form.get('capacity')), accepting: form.get('accepting') === 'on' })
  }

  function saveRoute(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!product) return
    const form = new FormData(event.currentTarget)
    void onSave({ type: 'route', product: product.id, station: String(form.get('station')) || null })
  }

  return <details className="panel kitchen-settings"><summary>Set up stations and dish routing</summary>
    <div className="kitchen-settings-grid">
      <div><h2>Stations</h2>
        <label className="input-group"><span className="input-label">Station to edit</span><select className="input" value={editing} onChange={event => setEditing(event.target.value)}>
          <option value="">Add a station</option>{data.stations.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
        </select></label>
        <form onSubmit={saveStation} key={`${editing}:${station?.name}:${station?.capacity}:${station?.accepting_work}`}>
          <label className="input-group"><span className="input-label">Station name</span><input className="input" name="name" required maxLength={60} defaultValue={station?.name}/></label>
          <label className="input-group"><span className="input-label">Simultaneous preparation slots</span><input className="input" name="capacity" type="number" min={1} max={20} required defaultValue={station?.capacity ?? 1}/></label>
          <label><input name="accepting" type="checkbox" defaultChecked={station?.accepting_work ?? true}/> Accept new preparation</label>
          <button className="btn btn-secondary" disabled={busy}>{station ? 'Save station' : 'Add station'}</button>
        </form>
        {station && data.planning && <form key={`${station.id}:${station.fallback_prep_minutes}`} onSubmit={event => {
          event.preventDefault(); const minutes = String(new FormData(event.currentTarget).get('minutes'))
          void onSave({ type: 'duration', station: station.id, minutes: minutes === '' ? null : Number(minutes) })
        }}><label className="input-group"><span className="input-label">Prep estimate when timings are scarce (minutes)</span>
          <input className="input" type="number" name="minutes" min={1} max={240} defaultValue={station.fallback_prep_minutes ?? ''}/></label>
          <button className="btn btn-secondary" disabled={busy}>Save prep estimate</button>
        </form>}
        {station && data.station_hours && <form key={`${station.id}:${station.schedule_zone}:${station.opens_at}:${station.closes_at}`} onSubmit={event => {
          event.preventDefault(); const fields = new FormData(event.currentTarget)
          void onSave({type:'hours',station:station.id,zone:String(fields.get('zone')).trim() || null,
            opens:String(fields.get('opens')) || null,closes:String(fields.get('closes')) || null})
        }}><h3>Daily preparation hours</h3>
          <label className="input-group"><span className="input-label">Timezone</span><input className="input" name="zone" maxLength={80} placeholder="Asia/Karachi" defaultValue={station.schedule_zone ?? ''}/></label>
          <label className="input-group"><span className="input-label">Opens at</span><input className="input" type="time" name="opens" defaultValue={station.opens_at?.slice(0,5) ?? ''}/></label>
          <label className="input-group"><span className="input-label">Closes at</span><input className="input" type="time" name="closes" defaultValue={station.closes_at?.slice(0,5) ?? ''}/></label>
          <p>Leave all three fields blank for 24-hour availability.</p><button className="btn btn-secondary" disabled={busy}>Save hours</button>
        </form>}
        {station && data.coverage && <form key={`${station.id}:${station.require_qualified_cook}`} onSubmit={event => {
          event.preventDefault()
          void onSave({ type: 'coverage', station: station.id, required: new FormData(event.currentTarget).get('required') === 'on' })
        }}>
          <label><input name="required" type="checkbox" defaultChecked={station.require_qualified_cook}/> Require a qualified manager on shift</label>
          <p>Set station qualifications in Team tasks. Administrators can start preparation with an audited override.</p>
          <button className="btn btn-secondary" disabled={busy}>Save coverage rule</button>
        </form>}
      </div>
      <div><h2>Dish routing</h2><p>Choose where new tickets for each dish should appear.</p>
        <label className="input-group"><span className="input-label">Dish to route</span><select className="input" value={productId} onChange={event => setProductId(event.target.value)}>
          <option value="">Choose dish</option>{data.products.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
        </select></label>
        {product && <form key={`${product.id}:${product.station_id}`} onSubmit={saveRoute}>
          <label className="input-group"><span className="input-label">Preparation station</span><select className="input" name="station" defaultValue={product.station_id ?? ''}>
            <option value="">Default kitchen station</option>{data.stations.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
          </select></label><button className="btn btn-secondary" disabled={busy}>Save routing</button>
        </form>}
        {product && data.preparation_steps && <form key={`${product.id}:${JSON.stringify(product.steps)}`} onSubmit={event => {
          event.preventDefault(); const steps = String(new FormData(event.currentTarget).get('steps')).split('\n').map(value => value.trim()).filter(Boolean)
          void onSave({ type: 'recipe_steps', product: product.id, steps, previous: product.steps ?? [] })
        }}><label className="input-group"><span className="input-label">Preparation steps, one per line</span>
          <textarea className="input" rows={4} name="steps" maxLength={972} defaultValue={product.steps?.join('\n')}/></label>
          <button className="btn btn-secondary" disabled={busy}>Save prep steps</button>
        </form>}
      </div>
    </div>
  </details>
}

function applySampleCommand(data: KitchenWorkspaceData, input: Command): KitchenWorkspaceData {
  if (input.type === 'portions') {
    const ticket = data.tickets.find(item => item.id === input.id)
    if (ticket && input.quantity === ticket.quantity) return applySampleCommand(data, { type: 'ticket', id: input.id, version: input.version, action: 'ready' })
    return { ...data, tickets: data.tickets.map(item => item.id === input.id
      ? { ...item, prepared_quantity: input.quantity, version: item.version + 1 } : item) }
  }
  if (input.type === 'coverage') return data
  if (input.type === 'hours') return { ...data, stations:data.stations.map(item=>item.id===input.station ? { ...item,schedule_zone:input.zone,opens_at:input.opens,closes_at:input.closes } : item) }
  if (input.type === 'recipe_steps') return { ...data, products: data.products.map(item => item.id === input.product ? { ...item, steps: input.steps } : item) }
  if (input.type === 'step') {
    const now = new Date().toISOString()
    return { ...data, tickets: data.tickets.map(item => item.id === input.id ? { ...item, version: item.version+1,
      steps: item.steps?.map(step => step.position === input.position ? { ...step, completed_at: now }
        : step.position === input.position+1 ? { ...step, started_at: now } : step) } : item) }
  }
  if (input.type === 'duration') return { ...data, stations: data.stations.map(item => item.id === input.station ? { ...item, fallback_prep_minutes: input.minutes } : item) }
  if (input.type === 'plan') {
    const dependency = data.tickets.find(item => item.id === input.dependency)
    return { ...data, tickets: data.tickets.map(item => item.id === input.id ? { ...item, priority: input.priority,
      depends_on: input.dependency, dependency_dish: dependency?.dish,
      dependency_pending: Boolean(dependency && !['ready', 'served'].includes(dependency.status)), version: item.version + 1 } : item) }
  }
  if (input.type === 'route') return { ...data, products: data.products.map(item => item.id === input.product ? { ...item, station_id: input.station } : item) }
  if (input.type === 'station') {
    const station = data.stations.find(item => item.id === input.id)
    const next = { id: station?.id ?? crypto.randomUUID(), name: input.name, capacity: input.capacity,
      accepting_work: input.accepting, is_default: station?.is_default ?? false }
    return { ...data, stations: station ? data.stations.map(item => item.id === next.id ? next : item) : [...data.stations, next] }
  }
  const now = new Date().toISOString()
  const status = { start: 'preparing', ready: 'ready', serve: 'served' } as const
  return { ...data, tickets: data.tickets.map(item => item.id === input.id ? { ...item, status: status[input.action], version: item.version + 1,
    started_at: input.action === 'start' ? now : item.started_at, ready_at: input.action === 'ready' ? now : item.ready_at,
    prepared_quantity: input.action === 'ready' ? item.quantity : item.prepared_quantity,
    served_at: input.action === 'serve' ? now : item.served_at } : (input.action !== 'start' && item.depends_on === input.id)
      ? { ...item, dependency_pending: false } : item) }
}
