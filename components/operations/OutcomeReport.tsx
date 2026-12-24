'use client'

import { useState } from 'react'
import { apiGet } from '@/lib/api/client'

type Metric = { samples: number; average_minutes: number | null }
type Outcome = { action_id: string; title: string; status: string; elapsed_seconds: number | null; feedback: string | null }
type ForecastAccuracy = { samples: number; inside_window: number; after_window: number; average_late_minutes: number | null; timing_history_samples: number }
type Report = { data: { tickets: Metric; seating: Metric; cleaning: Metric; outcomes: Outcome[]; observed_at: string; kitchen_forecast_accuracy?: ForecastAccuracy };
  demand: { state: string; samples: number; seasonalMae: number | null; recentMae: number | null } }
const status: Record<string, string> = { assignment_failed: 'Assignment failed', waiting_for_task: 'Task open', task_completed: 'Task completed', task_cancelled: 'Task cancelled' }

export function OutcomeReport() {
  const [report, setReport] = useState<Report | null>(null)
  const [days, setDays] = useState(30)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const forecast = report?.data.kitchen_forecast_accuracy
  async function refresh(note?: { id: string; note: string }) {
    if (busy) return
    setBusy(true)
    setError('')
    try {
      if (note) {
        const response = await fetch('/api/operations/outcomes', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(note) })
        if (!response.ok) throw new Error((await response.json()).error ?? 'Could not save this note.')
      }
      setReport(await apiGet<Report>(`/api/operations/outcomes?days=${days}`))
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not load outcomes.') }
    finally { setBusy(false) }
  }
  return <section className="panel operations-section">
    <h2>Service outcomes</h2><p>See measured preparation, seating, cleaning, and approved task results.</p>
    <div className="procurement-tabs"><select aria-label="Reporting period" className="input" value={days} onChange={event => { setDays(Number(event.target.value)); setReport(null) }}>
      <option value={7}>Last 7 days</option><option value={30}>Last 30 days</option><option value={90}>Last 90 days</option>
    </select><button type="button" className="btn btn-secondary" disabled={busy} onClick={() => void refresh()}>{busy ? 'Loading…' : 'Load outcomes'}</button></div>
    {error && <p role="alert">{error}</p>}
    {report && <>
      <ul>{([['Preparation', report.data.tickets], ['Waiting for a table', report.data.seating], ['Table cleaning', report.data.cleaning]] as const)
        .map(([label, item]) => <li key={label}>{label} · {item.samples ? `${item.average_minutes} min average across ${item.samples} records` : 'No completed measurements'}</li>)}</ul>
      {forecast && <details><summary>Kitchen ready-time estimates</summary>
        <p>{forecast.samples ? `${forecast.inside_window} of ${forecast.samples} tickets were ready within the estimate made before prep started. ${forecast.timing_history_samples} estimates used recorded preparation history.`
          : 'No completed tickets with a ready-time estimate recorded before prep started.'}</p>
        {forecast.after_window > 0 && <p>{forecast.after_window} finished late by an average of {forecast.average_late_minutes} minutes.</p>}
      </details>}
      <p>{report.demand.state === 'evaluated' ? `Across ${report.demand.samples} comparable days, the average forecast error was ${report.demand.seasonalMae} items for last week’s same day and ${report.demand.recentMae} for the recent average.` : 'There are too few comparable days to evaluate sales forecasts.'}</p>
      <p>Last checked {new Date(report.data.observed_at).toLocaleString()}</p>
      {report.data.outcomes.map(item => <article key={item.action_id} className="guest-bill-share"><h3>{item.title}</h3><p>{status[item.status] ?? item.status}
        {item.elapsed_seconds !== null ? ` · ${Math.round(item.elapsed_seconds / 60)} minutes after assignment` : ''}</p>
        {item.feedback && <p>{item.feedback}</p>}
        <form className="guest-bill-form" onSubmit={event => { event.preventDefault(); const form = new FormData(event.currentTarget);
          void refresh({ id: item.action_id, note: String(form.get('note') ?? '') }) }}>
          <label>Outcome note<input className="input" name="note" required maxLength={500} defaultValue={item.feedback ?? ''} /></label>
          <button className="btn btn-secondary" disabled={busy}>Save note</button>
        </form>
      </article>)}
    </>}
  </section>
}
