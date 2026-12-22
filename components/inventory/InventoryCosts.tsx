'use client'

import { useEffect, useState, type FormEvent } from 'react'
import { apiGet } from '@/lib/api/client'
import LocalDateTime from '@/components/ui/LocalDateTime'

type Costs = {
  currency: string
  recipes: { id: string; name: string; ingredients: number; missing: number; stale: number; cost: number | null }[]
  purchases: { id: string; name: string; stock_unit: string; stock_quantity: number; cost_per_stock_unit: number; currency: string; recorded_at: string }[]
}

const decimal = new Intl.NumberFormat('en', { maximumFractionDigits: 9 })

type Serving = { currency: string; yield: number | null; variants: string[]; extras: { id: number; name: string }[];
  cost: number | null; missing: number; stale: number; invalid: boolean; unknownSize: boolean; unknownExtras: number; ingredients: number }

function ServingCost({ product }: { product: string }) {
  const [reading, setReading] = useState<Serving | null>(null)
  const [selection, setSelection] = useState({ size: '', extras: [] as number[] })
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const [saving, setSaving] = useState(false)
  const [revision, setRevision] = useState(0)
  const [resultKey, setResultKey] = useState('')
  const estimateKey = JSON.stringify([selection, revision])

  useEffect(() => {
    let active = true
    const params = new URLSearchParams({ view: 'serving-cost', product })
    if (selection.size) params.set('size', selection.size)
    for (const extra of selection.extras) params.append('extra', String(extra))
    apiGet<{ data: Serving }>(`/api/inventory?${params}`)
      .then(({ data }) => { if (active) { setReading(data); setError(''); setResultKey(estimateKey) } })
      .catch((cause: Error) => { if (active) setError(cause.message) })
    return () => { active = false }
  }, [product, selection, estimateKey])

  async function saveYield(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!reading || saving) return
    const percent = Number(new FormData(event.currentTarget).get('percent'))
    setSaving(true)
    setError('')
    setNotice('')
    try {
      const response = await fetch('/api/inventory', { method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'recipe_cost_yield', id: product, percent, previous: reading.yield }) })
      const body = await response.json()
      if (!response.ok) throw new Error(body.error ?? 'Could not save the prep yield.')
      setNotice('Prep yield saved.')
      setRevision(value => value + 1)
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'Could not save the prep yield.') }
    finally { setSaving(false) }
  }

  return <div className="guest-bill-form">
    {error && <p role="alert">{error} <button type="button" className="btn btn-secondary btn-sm" onClick={() => setRevision(value => value + 1)}>Refresh</button></p>}
    {notice && <p role="status">{notice}</p>}
    {!reading && !error && <p role="status">Calculating…</p>}
    {reading && <>
      {reading.variants.length > 0 && <label>Size<select className="input" value={selection.size} onChange={event => {
        const size = event.target.value
        setSelection(value => ({ ...value, size }))
      }}><option value="">Base recipe</option>{reading.variants.map(size => <option key={size}>{size}</option>)}</select></label>}
      {reading.extras.length > 0 && <fieldset><legend>Extras</legend>{reading.extras.map(extra => <label key={extra.id}>
        <input type="checkbox" checked={selection.extras.includes(extra.id)}
          disabled={selection.extras.length >= 20 && !selection.extras.includes(extra.id)} onChange={event => {
          const checked = event.target.checked
          setSelection(value => ({ ...value, extras: checked ? [...value.extras, extra.id] : value.extras.filter(id => id !== extra.id) }))
        }}/>{extra.name}</label>)}</fieldset>}
      {resultKey === estimateKey && !error ? <div aria-live="polite">
        <strong>{reading.cost === null ? 'Cost unknown' : `${reading.currency} ${reading.cost.toFixed(2)} per serving`}</strong>
        {reading.invalid && <p>These extras remove more than the recipe contains.</p>}
        {(reading.unknownSize || reading.unknownExtras > 0) && <p>Add ingredient amounts for the selected size and extras to estimate this serving.</p>}
        {reading.ingredients === 0 && <p>Add ingredient amounts to calculate a cost.</p>}
        {reading.missing > 0 && <p>{reading.missing} ingredients have no matching purchase price.</p>}
        {reading.stale > 0 && <p>{reading.stale} purchase prices are older than 30 days.</p>}
      </div> : !error && <p role="status">Updating estimate…</p>}
      <form className="guest-bill-form" key={reading.yield ?? 'unset'} onSubmit={saveYield}>
        <label>Usable prep yield (%)<input className="input" name="percent" type="number" min={1} max={100} required defaultValue={reading.yield ?? 100}/></label>
        <p>{reading.yield === null ? 'Estimate currently assumes 100% yield. ' : ''}Enter 80 if 20% is lost during prep. This adjusts estimated cost only.</p>
        <button className="btn btn-secondary btn-sm" disabled={saving}>Save yield</button>
      </form>
    </>}
  </div>
}

export function InventoryCosts() {
  const [state, setState] = useState<{ data?: Costs; error?: string }>({})
  const [expanded, setExpanded] = useState<string | null>(null)
  useEffect(() => {
    let active = true
    apiGet<{ data: Costs }>('/api/inventory?view=costs')
      .then(result => { if (active) setState(result) })
      .catch((error: Error) => { if (active) setState({ error: error.message }) })
    return () => { active = false }
  }, [])

  if (state.error) return <p className="notice inventory-error" role="alert">{state.error}</p>
  if (!state.data) return <p role="status">Opening ingredient costs…</p>
  const { currency, recipes, purchases } = state.data
  return <>
    <section className="panel">
      <div className="panel-heading"><div><h2>Cost per serving</h2>
        <p>Base ingredient prices in {currency} from the last 30 days. Open a dish to include prep yield, size and extras.</p></div></div>
      {recipes.length ? <div className="inventory-table"><table className="data-table">
        <thead><tr><th>Dish</th><th>Base cost before prep loss</th><th>Purchase records</th></tr></thead>
        <tbody>{recipes.map(row => <tr key={row.id}><td>
          <button type="button" className="btn btn-secondary btn-sm" aria-expanded={expanded === row.id}
            onClick={() => setExpanded(current => current === row.id ? null : row.id)}>{row.name}</button>
          {expanded === row.id && <ServingCost product={row.id}/>}
        </td>
          <td>{row.cost === null ? 'Unknown' : `${currency} ${row.cost.toFixed(2)}`}</td>
          <td>{row.ingredients === 0 ? 'Add a recipe' : row.missing || row.stale
            ? [row.missing && `${row.missing} missing`, row.stale && `${row.stale} older than 30 days`].filter(Boolean).join(' · ')
            : 'Current'}</td></tr>)}</tbody>
      </table></div> : <p className="inventory-empty">Add dishes to see their recipe costs.</p>}
    </section>
    <section className="panel">
      <div className="panel-heading"><div><h2>Recent purchase costs</h2><p>Prices from the last 100 recorded deliveries.</p></div></div>
      {purchases.length ? <div className="inventory-table"><table className="data-table">
        <thead><tr><th>Ingredient</th><th>Received</th><th>Cost per stock unit</th><th>Date</th></tr></thead>
        <tbody>{purchases.map(row => <tr key={row.id}><td>{row.name}</td><td>{decimal.format(row.stock_quantity)} {row.stock_unit}</td>
          <td>{row.currency} {decimal.format(row.cost_per_stock_unit)} per {row.stock_unit}</td>
          <td><LocalDateTime value={row.recorded_at} mode="date"/></td></tr>)}</tbody>
      </table></div> : <p className="inventory-empty">Delivered purchases will appear here.</p>}
    </section>
  </>
}
