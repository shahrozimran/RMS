'use client'

import { useState } from 'react'
import { apiGet } from '@/lib/api/client'
import LocalDateTime from '@/components/ui/LocalDateTime'

type Status = { revision: number; state: 'pending' | 'published' | 'rejected'; checked_at: string | null;
  issues: { record?: string; field?: string; message: string }[]; last_published: number | null }

export function RestaurantDataCheck() {
  const [status, setStatus] = useState<Status | null>(null)
  const [message, setMessage] = useState('')
  const [loading, setLoading] = useState(false)
  async function check() {
    setLoading(true)
    setMessage('')
    try {
      const response = await apiGet<{ installed: boolean; data: Status | null }>('/api/restaurant-data')
      setStatus(response.data)
      if (!response.installed) setMessage('Restaurant data checks are waiting for database setup.')
    } catch (cause) { setMessage(cause instanceof Error ? cause.message : 'The data check could not load.') }
    finally { setLoading(false) }
  }
  return <section className="panel operations-section">
    <div className="operations-row"><div><h2>Restaurant data checks</h2><p>See whether recipes, supplier links and team qualifications are ready to use.</p></div>
      <button type="button" className="btn btn-secondary" disabled={loading} onClick={() => void check()}>{loading ? 'Checking…' : 'Check records'}</button></div>
    {message && <p role="status">{message}</p>}
    {status && <div aria-live="polite">
      <p>{status.state === 'published' ? 'The latest records passed validation.' : status.state === 'rejected' ? 'Some records need correction.' : 'New changes are waiting to be checked.'}
        {status.checked_at && <> Last checked <LocalDateTime value={status.checked_at} mode="date" /> · <LocalDateTime value={status.checked_at} />.</>}</p>
      {status.issues.length > 0 && <ul>{status.issues.map((issue, index) => <li key={index}>{issue.message}
        {issue.record && <details><summary>Record details</summary><p>{issue.record}</p>{issue.field && <p>{issue.field}</p>}</details>}</li>)}</ul>}
    </div>}
  </section>
}
