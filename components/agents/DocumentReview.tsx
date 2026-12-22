'use client'

import { type FormEvent, useRef, useState } from 'react'
import { apiGet } from '@/lib/api/client'

type Source = { id: string; title: string; scope: string; format: string; version: number; state: 'pending_review' | 'needs_ocr' | 'approved' | 'archived'; unreadable_pages: number[] }
type Candidate = { id: string; anchor: string; ingredient_text: string; product_text: string; quantity: number; unit: string;
  status: 'pending' | 'approved' | 'rejected'; suggested_ingredient: string | null; ingredient_id: string | null; product_id: string | null }
type RecordChoice = { id: string; name: string; unit?: string }
type Library = { documents: Source[]; chunks: { position: number; anchor: string; text: string }[]; candidates: Candidate[]; ingredients: RecordChoice[]; products: RecordChoice[] }
const states = { pending_review: 'Needs review', needs_ocr: 'Needs readable text', approved: 'Published', archived: 'Archived' }
const teams = ['all', 'order', 'inventory', 'kitchen', 'staff', 'tables', 'sales', 'supervisor'] as const

export function DocumentReview() {
  const [library, setLibrary] = useState<Library | null>(null)
  const [detail, setDetail] = useState<Library | null>(null)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const working = useRef(false)
  const keys = useRef(new WeakMap<File, string>())
  const source = detail?.documents[0]

  async function request(id?: string) {
    const result = await apiGet<{ installed: boolean; data: Library | null }>(`/api/agents/documents${id ? `?id=${id}` : ''}`)
    if (!result.installed || !result.data) throw new Error('The document library is waiting for database setup.')
    if (id) setDetail(result.data)
    else setLibrary(result.data)
  }
  async function operate(operation: () => Promise<void>) {
    if (working.current) return
    working.current = true
    setBusy(true)
    setError('')
    try { await operation() }
    catch (cause) { setError(cause instanceof Error ? cause.message : 'The document request could not finish.') }
    finally { working.current = false; setBusy(false) }
  }
  async function upload(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = event.currentTarget
    const body = new FormData(form)
    const file = body.get('file')
    if (!(file instanceof File) || file.size < 1 || file.size > 2 * 1024 * 1024) { setError('Choose a document up to 2 MB.'); return }
    const format = file.name.split('.').at(-1)?.toLowerCase() ?? ''
    const id = keys.current.get(file) ?? crypto.randomUUID()
    keys.current.set(file, id)
    const params = new URLSearchParams({ id, format, title: String(body.get('title') ?? ''), scope: String(body.get('scope') ?? ''),
      replaces: String(body.get('replaces') ?? '') })
    await operate(async () => {
      const response = await fetch(`/api/agents/documents?${params}`, { method: 'POST', body: file, headers: { 'Content-Type': 'application/octet-stream' } })
      const result = await response.json() as { id?: string; error?: string }
      if (!response.ok || !result.id) throw new Error(result.error ?? 'The document could not be uploaded.')
      form.reset()
      await Promise.all([request(), request(result.id)])
    })
  }
  async function change(input: Record<string, string>) {
    if (!source) return
    await operate(async () => {
      const response = await fetch('/api/agents/documents', { method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ document: source.id, ...input }) })
      if (!response.ok) throw new Error((await response.json()).error ?? 'Document review could not be saved.')
      await Promise.all([request(), request(source.id)])
    })
  }

  return <section className="panel procurement-card">
    <h2>Review documents</h2><p>Read PDFs, Word files, CSV files or notes. Publish a document after checking its text and mappings.</p>
    {error && <p role="alert" className="intel-error">{error}</p>}
    {!library ? <button className="btn btn-secondary" type="button" disabled={busy} onClick={() => void operate(() => request())}>Open private library</button> : <>
      <details><summary>Upload a document</summary>
        <form className="guest-bill-form" onSubmit={event => void upload(event)}>
          <label>Title<input className="input" name="title" required maxLength={120} /></label>
          <label>Team<select className="input" name="scope">{teams.map(team => <option key={team} value={team}>{team === 'all' ? 'All teams' : team[0].toUpperCase() + team.slice(1)}</option>)}</select></label>
          <label>Replace a published version (optional)<select className="input" name="replaces"><option value="">New document</option>
            {library.documents.filter(document => document.state === 'approved').map(document => <option key={document.id} value={document.id}>{document.title} · {document.scope}</option>)}</select></label>
          <label>Document, up to 2 MB<input className="input" type="file" name="file" accept=".pdf,.docx,.csv,.txt,.md" required /></label>
          <button className="btn btn-primary" disabled={busy}>Read document</button>
        </form>
      </details>
      {library.documents.length ? <ul>{library.documents.map(document => <li key={document.id}>
        <button type="button" className="btn btn-secondary" disabled={busy} onClick={() => void operate(() => request(document.id))}>{document.title}</button>
        {' '}{states[document.state]} · Version {document.version}</li>)}</ul> : <p>The private library is empty.</p>}
      {detail && source && <article className="guest-bill-share">
        <h3>{source.title}</h3><p>{states[source.state]} · Version {source.version}</p>
        <a href={`/api/agents/documents?id=${source.id}&download=1`}>Download original</a>
        {source.unreadable_pages.length > 0 && <p>Pages {source.unreadable_pages.join(', ')} need text recognition. Upload a searchable copy before publishing.</p>}
        <details><summary>Read extracted text</summary>{detail.chunks.map(chunk => <p key={chunk.position}><strong>{chunk.anchor}</strong> {chunk.text}</p>)}</details>
        {detail.candidates.map(candidate => <section className="guest-bill-share" key={candidate.id}>
          <h4>{candidate.product_text} · {candidate.quantity} {candidate.unit} {candidate.ingredient_text}</h4>
          <p>{candidate.anchor} · {candidate.status}</p>
          {source.state === 'pending_review' && <form className="guest-bill-form" onSubmit={event => {
            event.preventDefault()
            const form = new FormData(event.currentTarget)
            void change({ action: 'approve_candidate', candidate: candidate.id, ingredient_id: String(form.get('ingredient')), product_id: String(form.get('product')) })
          }}>
            <label>Menu item<select className="input" name="product" defaultValue={candidate.product_id ?? ''} required><option value="">Choose</option>
              {detail.products.map(product => <option key={product.id} value={product.id}>{product.name}</option>)}</select></label>
            <label>Ingredient<select className="input" name="ingredient" defaultValue={candidate.ingredient_id ?? candidate.suggested_ingredient ?? ''} required><option value="">Choose</option>
              {detail.ingredients.map(ingredient => <option key={ingredient.id} value={ingredient.id}>{ingredient.name} ({ingredient.unit})</option>)}</select></label>
            <div className="procurement-tabs"><button className="btn btn-primary" disabled={busy}>Approve mapping</button>
              <button className="btn btn-secondary" type="button" disabled={busy} onClick={() => void change({ action: 'reject_candidate', candidate: candidate.id })}>Reject mapping</button></div>
          </form>}
        </section>)}
        <div className="procurement-tabs">
          {source.state === 'pending_review' && <button type="button" className="btn btn-primary" disabled={busy || detail.candidates.some(candidate => candidate.status === 'pending')}
            onClick={() => void change({ action: 'publish' })}>Publish as reference</button>}
          {source.state !== 'archived' && <button type="button" className="btn btn-secondary" disabled={busy} onClick={() => void change({ action: 'archive' })}>Archive document</button>}
        </div>
      </article>}
    </>}
  </section>
}
