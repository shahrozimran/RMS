'use client'

import { useRef, useState } from 'react'
import { apiGet } from '@/lib/api/client'

type Action = { id: string; task_title: string; run_id: string; status: string; message: string | null }
type Workspace = { enabled: boolean; actions: Action[]; tasks: { id: string; title: string }[]; runs: { id: string; summary: string }[] }
const labels: Record<string, string> = { proposed: 'Waiting for approval', approved: 'Approved', expired: 'Out of date', completed: 'Completed',
  rejected: 'Rejected', failed: 'Could not assign', changes_requested: 'Changes requested' }

export function ActionApprovals() {
  const [data, setData] = useState<Workspace | null>(null)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const working = useRef(false)
  const key = useRef<string | null>(null)

  async function change(body?: Record<string, unknown>) {
    if (working.current) return
    working.current = true
    setBusy(true)
    setError('')
    try {
      if (body) {
        const response = await fetch('/api/agents/actions', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) })
        if (!response.ok) throw new Error((await response.json()).error ?? 'Could not record this decision.')
        key.current = null
      }
      const result = await apiGet<{ data: Workspace }>('/api/agents/actions')
      setData(result.data)
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not open approvals.') }
    finally { working.current = false; setBusy(false) }
  }

  return <section className="panel procurement-card">
    <div className="operations-row"><div><h2>Task approvals</h2><p>Use a recent review to request assignment of a queued task.</p></div>
      <button type="button" className="btn btn-secondary" disabled={busy} onClick={() => void change()}>{data ? 'Refresh approvals' : 'Open approvals'}</button></div>
    {error && <p role="alert">{error}</p>}
    {data && <>
      <button type="button" className="btn btn-secondary" disabled={busy} onClick={() => void change({ action: data.enabled ? 'pause' : 'resume' })}>
        {data.enabled ? 'Pause approved assignments' : 'Resume approved assignments'}</button>
      <details><summary>Request a task assignment</summary>
        <form className="guest-bill-form" onSubmit={event => {
          event.preventDefault()
          const form = new FormData(event.currentTarget)
          key.current ??= crypto.randomUUID()
          void change({ action: 'propose', id: key.current, task_id: form.get('task'), run_id: form.get('run'), staff_id: null, reason: form.get('reason') })
        }} onChange={() => { key.current = null }}>
          <label>Recent review<select className="input" name="run" required defaultValue=""><option value="">Choose</option>
            {data.runs.map(run => <option key={run.id} value={run.id}>{run.summary.slice(0, 120)} · {run.id.slice(-6)}</option>)}</select></label>
          <label>Queued task<select className="input" name="task" required defaultValue=""><option value="">Choose</option>
            {data.tasks.map(task => <option key={task.id} value={task.id}>{task.title}</option>)}</select></label>
          <label>Reason (optional)<input className="input" name="reason" maxLength={300} /></label>
          <button className="btn btn-primary" disabled={busy || !data.tasks.length || !data.runs.length}>Request approval</button>
        </form>
      </details>
      {data.actions.map(action => <article className="guest-bill-share" key={action.id}>
        <h3>{action.task_title} · {labels[action.status] ?? action.status}</h3>
        {action.message && <p>{action.message}</p>}
        {action.status === 'proposed' && <>
          <button type="button" className="btn btn-primary" disabled={busy} onClick={() => void change({ action: 'approve', id: action.id })}>Approve</button>
          <form className="guest-bill-form" onSubmit={event => {
            event.preventDefault()
            const form = new FormData(event.currentTarget, (event.nativeEvent as SubmitEvent).submitter)
            void change({ action: form.get('decision'), id: action.id, reason: form.get('reason') })
          }}>
            <label>Decision note<input className="input" name="reason" maxLength={300} required /></label>
            <div className="procurement-tabs"><button className="btn btn-secondary" disabled={busy} name="decision" value="reject">Reject</button>
              <button className="btn btn-secondary" disabled={busy} name="decision" value="request_changes">Request change</button></div>
          </form>
        </>}
        {action.status === 'approved' && <button type="button" className="btn btn-primary" disabled={busy || !data.enabled}
          onClick={() => void change({ action: 'execute', id: action.id })}>Assign eligible team member</button>}
      </article>)}
    </>}
  </section>
}
