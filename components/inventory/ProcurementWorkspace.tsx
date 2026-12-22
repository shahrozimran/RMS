'use client'

import { type FormEvent, useCallback, useEffect, useRef, useState } from 'react'
import { apiGet } from '@/lib/api/client'

type Supplier = { id: string; name: string; active: boolean }
type Ingredient = { id: string; name: string; unit: string; quantity: number }
type Offer = { id: string; supplier_id: string; ingredient_id: string; supplier_code: string; units_per_pack: number; stock_unit: string;
  pack_price_cents: number; currency: string; min_packs: number; pack_multiple: number; lead_days: number | null; available: boolean;
  revision: number; effective_from: string; effective_until: string | null }
type Line = { id: string; offer_id: string; ingredient_id: string; ordered_packs: number; received_packs: number; pack_price_cents: number }
type Purchase = { id: string; supplier_id: string; status: 'draft' | 'approved' | 'partial' | 'received' | 'cancelled';
  expected_on: string | null; currency: string; lines: Line[] }
type Suggestion = { ingredient_id: string; name: string; unit: string; quantity: number; inbound: number; inbound_unconfirmed?: number;
  offer_id: string | null; packs: number | null; lead_days: number | null }
type Receipt = { id: string; line_id: string; packs: number; stock_quantity: number; batch: string | null; expires_on: string | null; recorded_at: string; note: string | null }
type ReorderPolicy = { ingredient_id: string; preferred_offer: string | null; safety_quantity: number; target_quantity: number; daily_demand: number }
type Data = { suppliers: Supplier[]; ingredients: Ingredient[]; offers: Offer[]; purchases: Purchase[]; suggestions: Suggestion[]; receipts: Receipt[]; policies: ReorderPolicy[] }
type Command = Record<string, unknown> & { action: string }

const amount = (cents: number, currency: string) => new Intl.NumberFormat(undefined, { style: 'currency', currency }).format(cents / 100)
const field = (form: FormData, name: string) => String(form.get(name) ?? '')
const statuses = { draft: 'Draft', approved: 'Approved', partial: 'Part received', received: 'Received', cancelled: 'Cancelled' }

export function ProcurementWorkspace() {
  const [data, setData] = useState<Data | null>(null)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const [view, setView] = useState<'purchases' | 'catalog' | 'suggestions'>('purchases')
  const [offer, setOffer] = useState<Offer | null>(null)
  const [chosenSupplier, setChosenSupplier] = useState('')
  const [policyIngredient, setPolicyIngredient] = useState('')
  const saving = useRef(false)
  const retry = useRef<{ fingerprint: string; id: string } | null>(null)
  const load = useCallback(async (signal?: AbortSignal) => {
    try {
      const response = await apiGet<{ installed: boolean; data: Data | null }>('/api/procurement')
      if (signal?.aborted) return
      if (!response.installed || !response.data) throw new Error('Purchases are waiting for database setup.')
      setData(response.data)
      setError('')
    } catch (cause) {
      if (!signal?.aborted) setError(cause instanceof Error ? cause.message : 'Could not load purchases.')
    }
  }, [])
  useEffect(() => {
    const controller = new AbortController()
    void Promise.resolve().then(() => load(controller.signal))
    return () => controller.abort()
  }, [load])

  async function save(command: Command, reset?: () => void) {
    if (saving.current) return
    saving.current = true
    setBusy(true)
    setError('')
    const fingerprint = JSON.stringify(command)
    if (retry.current?.fingerprint !== fingerprint) retry.current = { fingerprint, id: crypto.randomUUID() }
    const input = ['supplier', 'offer', 'draft', 'receive'].includes(command.action) && !command.id ? { ...command, id: retry.current.id } : command
    try {
      const response = await fetch('/api/procurement', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(input) })
      const body = await response.json() as { error?: string }
      if (!response.ok) throw new Error(body.error ?? 'Purchase change failed.')
      retry.current = null
      reset?.()
      await load()
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Purchase change failed.') }
    finally { saving.current = false; setBusy(false) }
  }

  function submit(event: FormEvent<HTMLFormElement>, build: (form: FormData) => Command, after?: () => void) {
    event.preventDefault()
    const element = event.currentTarget
    void save(build(new FormData(element)), () => { element.reset(); after?.() })
  }

  const supplier = (id: string) => data?.suppliers.find(item => item.id === id)?.name ?? 'Supplier'
  const ingredient = (id: string) => data?.ingredients.find(item => item.id === id)?.name ?? 'Ingredient'
  const policy = data?.policies.find(item => item.ingredient_id === policyIngredient)
  return <main className="procurement-workspace">
    <div className="workspace-title"><div><h1>Purchases</h1><p>Manage suppliers, approve purchases and record stock as it arrives.</p></div>
      <button className="btn btn-secondary" type="button" disabled={busy} onClick={() => void load()}>Refresh</button></div>
    {error && <p className="surface-card" role="alert">{error}</p>}
    {!data && !error && <p role="status">Loading purchases…</p>}
    {data && <>
      <nav aria-label="Purchases sections" className="procurement-tabs no-print">
        {([['purchases', 'Purchases'], ['catalog', 'Suppliers and prices'], ['suggestions', 'Reorder suggestions']] as const).map(([key, label]) =>
          <button key={key} className={`btn ${view === key ? 'btn-primary' : 'btn-secondary'}`} type="button" aria-pressed={view === key} onClick={() => setView(key)}>{label}</button>)}
      </nav>
      {view === 'purchases' && <>
        <details className="surface-card procurement-card no-print"><summary>New purchase draft</summary>
          <form className="guest-bill-form" onSubmit={event => submit(event, form => ({ action: 'draft', supplier_id: chosenSupplier,
            lines: data.offers.filter(item => item.supplier_id === chosenSupplier).flatMap(item => {
              const count = Number(form.get(item.id)); return count > 0 ? [{ offer_id: item.id, packs: count }] : []
            }) }))}>
            <label>Supplier<select className="input" required value={chosenSupplier} onChange={event => setChosenSupplier(event.target.value)}>
              <option value="">Choose a supplier</option>{data.suppliers.filter(item => item.active).map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
            </select></label>
            {data.offers.filter(item => item.supplier_id === chosenSupplier && item.available).map(item => <label key={item.id}>
              {ingredient(item.ingredient_id)} ({item.supplier_code}) · {amount(item.pack_price_cents, item.currency)} per pack
              <input className="input" type="number" name={item.id} min={0} max={100000} defaultValue={0} />
              <small>Minimum {item.min_packs}. Order in multiples of {item.pack_multiple}.</small>
            </label>)}
            <button className="btn btn-primary" disabled={busy || !chosenSupplier}>Save draft</button>
          </form>
        </details>
        {data.purchases.length === 0 && <p>No purchases yet.</p>}
        {data.purchases.map(purchase => <article className="surface-card procurement-card" key={purchase.id}>
          <h2>{supplier(purchase.supplier_id)} · {statuses[purchase.status]}</h2>
          <p>{amount(purchase.lines.reduce((sum, line) => sum + line.ordered_packs * line.pack_price_cents, 0), purchase.currency)} · {purchase.expected_on ? `Expected ${purchase.expected_on}` : 'Delivery date not set'}</p>
          <p>Purchase {purchase.id.slice(0, 8)}</p>
          {purchase.lines.map(line => <section key={line.id} className="guest-bill-share">
            <h3>{ingredient(line.ingredient_id)}</h3><p>{line.received_packs} of {line.ordered_packs} packs received · {amount(line.pack_price_cents, purchase.currency)} per pack</p>
            {data.receipts.filter(receipt => receipt.line_id === line.id).map(receipt => <p key={receipt.id}>{receipt.packs} packs · {new Date(receipt.recorded_at).toLocaleDateString()}
              {receipt.batch ? ` · Batch ${receipt.batch}` : ''}{receipt.expires_on ? ` · Expires ${receipt.expires_on}` : ''}{receipt.note ? ` · ${receipt.note}` : ''}</p>)}
            {['approved', 'partial'].includes(purchase.status) && line.received_packs < line.ordered_packs && <details className="no-print"><summary>Record delivery</summary>
              <form className="guest-bill-form" onSubmit={event => submit(event, form => ({ action: 'receive', purchase_id: purchase.id, line_id: line.id,
                packs: Number(form.get('packs')), batch: field(form, 'batch'), expires_on: field(form, 'expires_on') || null, note: field(form, 'note') }))}>
                <label>Packs received<input name="packs" className="input" type="number" min={1} max={line.ordered_packs - line.received_packs} required /></label>
                <label>Batch (optional)<input name="batch" className="input" maxLength={60} /></label>
                <label>Expiry date (optional)<input name="expires_on" className="input" type="date" /></label>
                <label>Delivery note (optional)<input name="note" className="input" maxLength={200} /></label>
                <button className="btn btn-primary" disabled={busy}>Add to stock</button>
              </form>
            </details>}
          </section>)}
          <div className="procurement-tabs no-print">
            {purchase.status === 'draft' && <button type="button" className="btn btn-primary" disabled={busy}
              onClick={() => void save({ action: 'approve', purchase_id: purchase.id })}>Approve purchase</button>}
            <button type="button" className="btn btn-secondary" onClick={() => window.print()}>Print purchases</button>
          </div>
          {['draft', 'approved', 'partial'].includes(purchase.status) && <details className="no-print"><summary>Cancel remaining purchase</summary>
            <form className="guest-bill-form" onSubmit={event => submit(event, form => ({ action: 'cancel', purchase_id: purchase.id, note: field(form, 'note') }))}>
              <label>Reason<input className="input" name="note" required maxLength={200} /></label><button className="btn btn-secondary" disabled={busy}>Cancel purchase</button>
            </form>
          </details>}
        </article>)}
      </>}
      {view === 'catalog' && <>
        <section className="surface-card procurement-card"><h2>Suppliers</h2>
          <form className="guest-bill-form" onSubmit={event => submit(event, form => ({ action: 'supplier', name: field(form, 'name') }))}>
            <label>Supplier name<input className="input" name="name" maxLength={100} required /></label><button className="btn btn-primary" disabled={busy}>Add supplier</button>
          </form>
          {data.suppliers.map(item => <p key={item.id}>{item.name} · {item.active ? 'Active' : 'Inactive'} <button type="button" className="btn btn-secondary" disabled={busy}
            onClick={() => void save({ action: 'supplier', id: item.id, name: item.name, active: !item.active })}>{item.active ? 'Deactivate' : 'Activate'}</button></p>)}
        </section>
        <section className="surface-card procurement-card"><h2>Supplier packs</h2>
          <form key={offer?.id ?? 'new'} className="guest-bill-form" onSubmit={event => submit(event, form => ({ action: 'offer', id: offer?.id,
            revision: offer?.revision, supplier_id: offer?.supplier_id ?? field(form, 'supplier'), ingredient_id: offer?.ingredient_id ?? field(form, 'ingredient'),
            supplier_code: field(form, 'code'), units_per_pack: Number(form.get('units')), pack_price_cents: Math.round(Number(form.get('price')) * 100),
            currency: field(form, 'currency').toUpperCase(), min_packs: Number(form.get('min')), pack_multiple: Number(form.get('multiple')),
            lead_days: field(form, 'lead') ? Number(form.get('lead')) : null, available: form.has('available'),
            effective_from: field(form, 'from') || null, effective_until: field(form, 'until') || null }), () => setOffer(null))}>
            <label>Supplier<select className="input" name="supplier" defaultValue={offer?.supplier_id ?? ''} required disabled={Boolean(offer)}>
              <option value="">Choose</option>{data.suppliers.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
            </select></label>
            <label>Ingredient<select className="input" name="ingredient" defaultValue={offer?.ingredient_id ?? ''} required disabled={Boolean(offer)}>
              <option value="">Choose</option>{data.ingredients.map(item => <option key={item.id} value={item.id}>{item.name} ({item.unit})</option>)}
            </select></label>
            <label>Supplier item code<input className="input" name="code" defaultValue={offer?.supplier_code} maxLength={60} required /></label>
            <label>Pack size in stock units<input className="input" name="units" type="number" min={0.001} step={0.001} defaultValue={offer?.units_per_pack} required /></label>
            <label>Price per pack<input className="input" name="price" type="number" min={0.01} step={0.01} defaultValue={offer ? offer.pack_price_cents / 100 : undefined} required /></label>
            <label>Currency code<input className="input" name="currency" pattern="[A-Za-z]{3}" maxLength={3} defaultValue={offer?.currency ?? 'USD'} required /></label>
            <label>Minimum packs<input className="input" name="min" type="number" min={1} max={100000} defaultValue={offer?.min_packs ?? 1} required /></label>
            <label>Order multiples<input className="input" name="multiple" type="number" min={1} max={100000} defaultValue={offer?.pack_multiple ?? 1} required /></label>
            <label>Lead time in days (optional)<input className="input" name="lead" type="number" min={0} max={365} defaultValue={offer?.lead_days ?? ''} /></label>
            <label>Effective from (optional)<input className="input" name="from" type="date" defaultValue={offer?.effective_from ?? ''} /></label>
            <label>Effective until (optional)<input className="input" name="until" type="date" defaultValue={offer?.effective_until ?? ''} /></label>
            <label><input type="checkbox" name="available" defaultChecked={offer?.available ?? true} /> Available</label>
            <button className="btn btn-primary" disabled={busy}>{offer ? 'Update pack' : 'Add supplier pack'}</button>
            {offer && <button type="button" className="btn btn-secondary" onClick={() => setOffer(null)}>Cancel editing</button>}
          </form>
          {data.offers.map(item => <p key={item.id}>{supplier(item.supplier_id)} · {ingredient(item.ingredient_id)} · {item.units_per_pack} {item.stock_unit} per pack · {amount(item.pack_price_cents, item.currency)}
            {' '}<button type="button" className="btn btn-secondary" onClick={() => setOffer(item)}>Edit {item.supplier_code}</button></p>)}
        </section>
      </>}
      {view === 'suggestions' && <>
        <section className="surface-card procurement-card"><h2>Reorder suggestions</h2>
          {data.suggestions.length === 0 && <p>Stock and expected deliveries cover the current reorder levels.</p>}
          {data.suggestions.map(item => {
            const option = data.offers.find(entry => entry.id === item.offer_id)
            return <article className="guest-bill-share" key={item.ingredient_id}><h3>{item.name}</h3>
              <p>{item.quantity} {item.unit} in stock · {item.inbound} {item.unit} expected within lead time</p>
              {!!item.inbound_unconfirmed && <p>Check outstanding deliveries for {item.inbound_unconfirmed} {item.unit} that are late, undated, or due after the reorder window.</p>}
              {option ? <p>{item.lead_days === null ? `Set a lead time for ${supplier(option.supplier_id)} to estimate packs.`
                : `${item.packs} packs from ${supplier(option.supplier_id)} · ${item.lead_days} days lead time`}</p> : <p>No active supplier pack is configured.</p>}
              {option && item.packs && item.packs <= 100000 && <button className="btn btn-secondary" type="button" disabled={busy} onClick={() => void save({
                action: 'draft', supplier_id: option.supplier_id, lines: [{ offer_id: option.id, packs: item.packs }],
              }, () => setView('purchases'))}>Create draft</button>}
            </article>
          })}
        </section>
        <details className="surface-card procurement-card"><summary>Set reorder levels</summary>
          <form key={policyIngredient} className="guest-bill-form" onSubmit={event => submit(event, form => ({ action: 'policy', ingredient_id: policyIngredient,
            preferred_offer: field(form, 'offer') || null, safety_quantity: Number(form.get('safety')), target_quantity: Number(form.get('target')),
            daily_demand: Number(form.get('daily')) }), () => setPolicyIngredient(''))}>
            <label>Ingredient<select className="input" required value={policyIngredient} onChange={event => setPolicyIngredient(event.target.value)}>
              <option value="">Choose</option>{data.ingredients.map(item => <option key={item.id} value={item.id}>{item.name} ({item.unit})</option>)}
            </select></label>
            <label>Preferred pack<select className="input" name="offer" defaultValue={policy?.preferred_offer ?? ''}>
              <option value="">Any suitable pack</option>{data.offers.filter(item => item.ingredient_id === policyIngredient).map(item =>
                <option key={item.id} value={item.id}>{supplier(item.supplier_id)} · {item.supplier_code}</option>)}
            </select></label>
            <label>Safety stock<input className="input" name="safety" type="number" step={0.001} min={0} defaultValue={policy?.safety_quantity ?? 0} required /></label>
            <label>Target stock<input className="input" name="target" type="number" step={0.001} min={0} defaultValue={policy?.target_quantity ?? 0} required /></label>
            <label>Typical use per day<input className="input" name="daily" type="number" step={0.001} min={0} defaultValue={policy?.daily_demand ?? 0} required /></label>
            <button className="btn btn-primary" disabled={busy || !policyIngredient}>Save reorder levels</button>
          </form>
        </details>
      </>}
    </>}
  </main>
}
