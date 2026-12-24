'use client'

import { useState } from 'react'
import Link from 'next/link'
import { Activity, CircleAlert, Clock3, RefreshCw, ShieldCheck } from 'lucide-react'
import LocalDateTime from '@/components/ui/LocalDateTime'
import { RestaurantDataCheck } from './RestaurantDataCheck'
import { OutcomeReport } from './OutcomeReport'
import { operationsOverviewSchema, workerHealth, type OperationsState } from '@/lib/operations/contracts'

const featureLabels: Record<string, string> = {
  event_capture: 'Change history', kitchen: 'Kitchen planning', staff_tasks: 'Team task planning', floor: 'Seating and cleaning',
  procurement: 'Purchasing suggestions', semantic_ingestion: 'Document reading', graph_reads: 'Connected restaurant facts',
  seven_agent_actions: 'Coordinated agent plans', automatic_execution: 'Automatic actions', model_use: 'AI explanations',
}
const eventLabels: Record<string, string> = {
  order: 'Order', order_item: 'Order item', payment: 'Payment', ingredient: 'Ingredient', stock_movement: 'Stock movement',
  qr_request: 'Guest order request', table: 'Table', shift: 'Shift', task: 'Task',
  kitchen_ticket: 'Kitchen ticket', preparation_step: 'Preparation step', floor_party: 'Waiting party',
  floor_visit: 'Table visit', supplier_offer: 'Supplier offer', purchase: 'Purchase', purchase_receipt: 'Stock delivery',
  approved_action: 'Approved action', action_outcome: 'Action outcome',
}
const pilotStatus = { scheduled: 'Scheduled', open: 'Open', ended: 'Ended' }

export default function OperationsWorkspace({ initial, preview = false }: { initial: OperationsState; preview?: boolean }) {
  const [data, setData] = useState(initial)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const overview = data.overview
  const health = overview ? workerHealth(overview.workers, overview.observed_at) : 'missing'
  const capture = overview?.features.find(feature => feature.key === 'event_capture')?.enabled === true

  async function refresh() {
    const response = await fetch('/api/operations', { cache: 'no-store' })
    const result = await response.json()
    if (!response.ok) throw new Error('Could not check system status. Please try again.')
    const next = result.data as OperationsState
    setData({ ...next, overview: next.overview ? operationsOverviewSchema.parse(next.overview) : null })
  }
  async function command(action?: 'capture' | 'replay') {
    setBusy(true); setError(''); setNotice('')
    try {
      if (preview) { setNotice('This is a practice view. No live restaurant records were changed.'); return }
      if (action) {
        const response = await fetch('/api/operations', { method: 'POST', headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(action === 'capture' ? { action, enabled: !capture } : { action, after: 0, limit: 100 }) })
        const result = await response.json()
        if (!response.ok) throw new Error('Could not update system controls. Please try again.')
        setNotice(action === 'capture' ? (capture ? 'New changes will not be recorded while history is paused.' : 'New restaurant changes will be recorded.')
          : `${result.data} saved updates queued again. This does not repeat orders, payments or stock deductions.`)
      }
      await refresh()
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not check system status.') }
    finally { setBusy(false) }
  }

  return <div className="operations-workspace">
    <div className="page-heading"><div><span className="eyebrow">Restaurant health</span><h1>System status</h1><p>See whether changes are being saved and background work is running.</p></div>
      <button className="btn btn-secondary" disabled={busy} onClick={() => void command()}><RefreshCw size={15}/> {busy ? 'Checking…' : 'Refresh'}</button></div>
    <div aria-live="polite">{notice && <p className="operations-notice">{notice}</p>}</div>
    {error && <p role="alert" className="operations-notice operations-warning">{error}</p>}
    {preview && <p className="operations-notice">Practice view with sample records. This is not a live service check.</p>}
    {data.setupRequired ? <section className="panel operations-section"><CircleAlert size={24}/><h2>One setup step is needed</h2>
      <p>The new change history is not installed in this database yet. Your existing restaurant screens remain available.</p>
      <details><summary>Setup details for the system owner</summary><p>Apply migration 019 after migrations 001–018, then start the separate operations worker. Follow docs/OPERATIONS_FOUNDATION.md.</p></details>
    </section> : overview && <>
      <div className="metric-grid">
        {[{ label: 'Waiting updates', value: overview.queue.pending, Icon: Clock3 }, { label: 'Being processed', value: overview.queue.processing, Icon: Activity },
          { label: 'Needs another try', value: overview.queue.dead, Icon: CircleAlert },
          { label: 'Background service', value: health === 'running' ? 'Running' : health === 'missing' ? 'Not started' : 'Not running', Icon: ShieldCheck }]
          .map(({ label, value, Icon }) => <div key={label} className="metric-card"><div className="metric-top">{label}<Icon size={17}/></div><div className="metric-value">{value}</div></div>)}
      </div>
      {health !== 'running' && <p className="operations-notice operations-warning">The background service has no recent running check-in. Saved changes will wait safely until it is started.</p>}
      <section className="panel operations-section"><div className="operations-row"><div><h2>Change history is {capture ? 'on' : 'paused'}</h2>
        <p>Records guest requests, orders, payments, stock, tables and shifts. Pausing affects new history only; it does not pause sales or stock updates.</p></div>
        <button className="btn btn-secondary" disabled={busy} onClick={() => void command('capture')}>{capture ? 'Pause history' : 'Resume history'}</button></div>
        <p className="operations-caption">Last checked: <LocalDateTime value={overview.observed_at} mode="date"/> · <LocalDateTime value={overview.observed_at}/></p>
        {overview.queue.oldest_pending_at && <p className="operations-caption">Oldest waiting update: <LocalDateTime value={overview.queue.oldest_pending_at} mode="date"/> · <LocalDateTime value={overview.queue.oldest_pending_at}/></p>}
      </section>
      <section className="panel operations-section"><h2>Latest recorded changes</h2><p>Showing the latest {overview.events.length} changes. Older records stay saved. Recording starts when this feature is installed.</p>
        {overview.events.length ? <div className="operations-table"><table><thead><tr><th>Change</th><th>What happened</th><th>Recorded observation</th></tr></thead><tbody>
          {overview.events.map(event => <tr key={event.sequence}><td>{eventLabels[event.entity_type] || 'Restaurant record'}</td>
            <td>{event.event_type.endsWith('.insert') ? 'Created' : event.event_type.endsWith('.delete') ? 'Removed' : 'Updated'}</td>
            <td><LocalDateTime value={event.occurred_at} mode="date"/> · <LocalDateTime value={event.occurred_at}/></td></tr>)}
        </tbody></table></div> : <p className="operations-empty">No changes recorded yet. New activity will appear here after ordinary restaurant work.</p>}
      </section>
      {!preview && <RestaurantDataCheck />}
      {!preview && <OutcomeReport />}
      {data.pilot && <section className="panel operations-section">
        <h2>AI review pilot</h2>
        <p>{pilotStatus[data.pilot.status]} · Ends <LocalDateTime value={data.pilot.ends_at} mode="date"/> at <LocalDateTime value={data.pilot.ends_at}/></p>
        <p>{data.pilot.enrolled} of {data.pilot.limit} live orders enrolled · {data.pilot.completed} reviews completed · {data.pilot.waiting} awaiting review · {data.pilot.incomplete} incomplete</p>
        {data.pilot.synthetic_verified && <p>All seven agents passed the separate sample-order check.</p>}
        {data.pilot.completed === 0 && <p>No live results are available to evaluate yet.</p>}
      </section>}
      {!preview && <section className="panel operations-section"><h2>Test a plan</h2><p>Compare seating and kitchen policies using simulated service.</p>
        <Link href="/admin/operations/simulation" className="btn btn-secondary">View simulations</Link></section>}
      <details className="panel operations-section"><summary>Feature rollout and recovery</summary>
        <p>Upcoming capabilities stay off until their implementation and checks are complete.</p>
        <ul className="operations-features">{overview.features.map(feature => <li key={feature.key}><span>{featureLabels[feature.key] || feature.key}</span>
          <span className={`badge ${feature.enabled ? 'badge-green' : ''}`}>{feature.key === 'model_use' ? (data.modelEnabled ? 'Provider enabled separately' : 'Off until final setup') : feature.enabled ? 'On' : feature.ready ? 'Paused' : 'Planned'}</span></li>)}</ul>
        <p>Reprocessing rebuilds background summaries from up to 100 saved changes at a time. It never repeats a sale or stock movement.</p>
        <button className="btn btn-secondary" disabled={busy} onClick={() => void command('replay')}>Reprocess saved updates</button>
      </details>
    </>}
  </div>
}
