'use client'

import { useRef, useState } from 'react'
import type { Ingredient } from '@/lib/api/inventory-types'

type Options = { variants: Record<string, Record<string, number>>; modifiers: Record<string, Record<string, number>> }
type Details = { version: number; options: Options; variants: string[]; modifiers: { id: number; name: string }[] }

export function RecipeOptions({ product, ingredients }: { product: string; ingredients: Ingredient[] }) {
  const [details, setDetails] = useState<Details | null>(null)
  const [selection, select] = useState('')
  const [message, setMessage] = useState('')
  const busy = useRef(false)
  const [pending, setPending] = useState(false)
  async function request(options?: Options) {
    if (busy.current) return
    busy.current = true
    setPending(true)
    setMessage('')
    try {
      if (options && details) {
        const res = await fetch('/api/inventory', { method: 'POST', headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ action: 'recipe_options', id: product, version: details.version, options }) })
        const body = await res.json()
        if (!res.ok) throw new Error(body.error ?? 'Recipe could not be saved.')
        setDetails({ ...details, options, version: body.version })
        setMessage('Recipe options saved.')
        return
      }
      const res = await fetch(`/api/inventory?recipeOptions=${product}`, { cache: 'no-store' })
      const body = await res.json()
      if (!res.ok) throw new Error(body.error ?? 'Recipe options could not load.')
      setDetails(body.data)
    } catch (error) { setMessage(error instanceof Error ? error.message : 'Recipe options could not load.') }
    finally { busy.current = false; setPending(false) }
  }

  const isModifier = selection.startsWith('m:')
  const group = isModifier ? 'modifiers' : 'variants'
  const key = selection.slice(2)
  const current = details?.options[group][key]
  return <details onToggle={event => { if (event.currentTarget.open && !details) void request() }}>
    <summary>Recipes for sizes and extras</summary>
    {message && <p role="status">{message}</p>}
    {!details && pending && <p>Loading…</p>}
    {details && <>
      <button type="button" className="btn btn-secondary" disabled={pending} onClick={() => void request()}>Refresh recipe options</button>
      <label>Size or extra<select className="input" value={selection} onChange={event => select(event.target.value)}>
        <option value="">Choose</option>
        {details.variants.map(variant => <option key={variant} value={`v:${variant}`}>Size · {variant}</option>)}
        {details.modifiers.map(modifier => <option key={modifier.id} value={`m:${modifier.id}`}>Extra · {modifier.name}</option>)}
      </select></label>
      {selection && <form key={`${selection}:${details.version}`} className="guest-bill-form" onSubmit={event => {
        event.preventDefault()
        const form = new FormData(event.currentTarget)
        const lines = Object.fromEntries(ingredients.flatMap(item => {
          const amount = Number(form.get(item.id))
          return amount ? [[item.id, amount]] : []
        }))
        void request({ ...details.options, [group]: { ...details.options[group], [key]: lines } })
      }}>
        <p>{isModifier ? 'Enter ingredient changes in stock units. Use a negative amount to remove an ingredient.' : 'Enter the full recipe for one serving of this size. A blank recipe deducts zero ingredients.'}</p>
        {ingredients.map(item => <label key={item.id}>{item.name} ({item.unit})<input className="input" name={item.id} type="number"
          min={isModifier ? -9999999.999 : 0} max={9999999.999} step={item.unit === 'pcs' ? 1 : 0.001} defaultValue={current?.[item.id] ?? ''} /></label>)}
        <button className="btn btn-primary" disabled={pending}>Save recipe</button>
        {current && <button type="button" className="btn btn-secondary" disabled={pending} onClick={() => {
          const next = { ...details.options[group] }
          delete next[key]
          void request({ ...details.options, [group]: next })
        }}>Restore default ingredient amounts</button>}
      </form>}
    </>}
  </details>
}
