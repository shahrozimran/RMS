'use client'

import { useEffect, useState } from 'react'
import { apiGet } from '@/lib/api/client'
import LocalDateTime from '@/components/ui/LocalDateTime'

type Costs = {
  currency: string
  recipes: { id: string; name: string; ingredients: number; missing: number; stale: number; cost: number | null }[]
  purchases: { id: string; name: string; stock_unit: string; stock_quantity: number; cost_per_stock_unit: number; currency: string; recorded_at: string }[]
}

const decimal = new Intl.NumberFormat('en', { maximumFractionDigits: 9 })

export function InventoryCosts() {
  const [state, setState] = useState<{ data?: Costs; error?: string }>({})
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
        <p>Base recipe estimate using the latest purchase in {currency} within 30 days for each ingredient.</p></div></div>
      {recipes.length ? <div className="inventory-table"><table className="data-table">
        <thead><tr><th>Dish</th><th>Ingredient cost</th><th>Purchase records</th></tr></thead>
        <tbody>{recipes.map(row => <tr key={row.id}><td>{row.name}</td>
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
