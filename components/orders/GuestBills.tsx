'use client'

import Link from 'next/link'
import { useRef, useState } from 'react'
import type { GuestBill, GuestBillResponse, GuestBillState } from '@/lib/api/guest-bills'
import { PAYMENT_METHODS, type PaymentMethod } from '@/lib/utils/payment-methods'

type BillItem = { id: string; quantity: number; variant_label: string | null; product: { name: string } | null }
type Props = {
  orderId: string; state: GuestBillState; items: BillItem[]; discountCode: string | null
  methods: Record<string, boolean>; format: (amount: number) => string
  onChange: (state: GuestBillState) => void
}

export function GuestBills({ orderId, state, items, discountCode, methods, format, onChange }: Props) {
  const [mode, setMode] = useState<'equal' | 'items'>('equal')
  const [count, setCount] = useState(2)
  const [quantities, setQuantities] = useState<Record<string, number>>({})
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const inflight = useRef(false)
  const retry = useRef<{ command: string; key: string } | null>(null)
  const open = ['active', 'billed'].includes(state.order_status)
  const guests = Array.from({ length: count }, (_, index) => index + 1)

  async function submit(command: Record<string, unknown>) {
    if (inflight.current) return
    inflight.current = true
    setBusy(true)
    setError('')
    const serialized = JSON.stringify(command)
    if (retry.current?.command !== serialized) retry.current = { command: serialized, key: crypto.randomUUID() }
    const body = command.action === 'cancel' ? command : { ...command, key: retry.current.key }
    try {
      const response = await fetch(`/api/orders/${orderId}/guest-bills`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
      })
      const result = await response.json() as GuestBillResponse & { error?: string }
      if (!response.ok || !result.data) throw new Error(result.error ?? 'The guest bills could not be updated.')
      retry.current = null
      onChange(result.data)
    } catch (cause) { setError(cause instanceof Error ? cause.message : 'The guest bills could not be updated.') }
    finally { inflight.current = false; setBusy(false) }
  }

  if (!state.plan && !open) return null
  const bills = state.plan?.bills ?? []
  const remaining = bills.filter(bill => !bill.paid_at).reduce((sum, bill) => sum + bill.due_cents, 0)
  return <section className="surface-card" style={{ padding: 24 }} aria-label="Separate guest bills">
    <h2>Separate guest bills</h2>
    {error && <p role="alert">{error}</p>}
    {state.plan ? <>
      <p>{open ? `${format(remaining / 100)} remaining across guest bills` : 'Guest payment history'}</p>
      {bills.map(bill => <GuestBillPayment key={bill.id} bill={bill} methods={methods} busy={busy} format={format}
        open={open} orderId={orderId} onPay={payments => submit({ action: 'pay', bill: bill.id, payments })} />)}
      {open && bills.every(bill => !bill.paid_at) && <button type="button" className="btn btn-secondary" disabled={busy}
        onClick={() => void submit({ action: 'cancel', plan: state.plan!.id })}>Cancel guest split</button>}
      {state.order_status === 'paid' && <Link className="btn btn-primary" href={`/staff/orders/${orderId}/receipt`}>View full receipt</Link>}
    </> : <details>
      <summary>Split the check between guests</summary>
      <form onSubmit={event => {
        event.preventDefault()
        const allocations = mode === 'items' ? items.flatMap(item => guests.flatMap(guest => {
          const quantity = quantities[`${item.id}-${guest}`] ?? 0
          return quantity > 0 ? [{ item_id: item.id, guest, quantity }] : []
        })) : []
        void submit({ action: 'create', version: state.version, mode, count, items: allocations, discount_code: discountCode ?? undefined })
      }} className="guest-bill-form">
        <label>Split by <select className="input" value={mode} onChange={event => setMode(event.target.value as typeof mode)}>
          <option value="equal">Equal amounts</option><option value="items">Items and quantities</option>
        </select></label>
        <label>Number of guests <select className="input" value={count} onChange={event => setCount(Number(event.target.value))}>
          {Array.from({ length: 11 }, (_, index) => index + 2).map(number => <option key={number}>{number}</option>)}
        </select></label>
        {mode === 'items' && items.map(item => <fieldset key={item.id}>
          <legend>{item.product?.name ?? 'Menu item'}{item.variant_label ? ` · ${item.variant_label}` : ''} · {item.quantity} available</legend>
          <div className="guest-bill-quantities">{guests.map(guest => {
            const key = `${item.id}-${guest}`
            return <label key={key}>Guest {guest}<input className="input" type="number" min={0} max={item.quantity}
              value={quantities[key] ?? 0} onChange={event => setQuantities(current => ({ ...current, [key]: Number(event.target.value) }))} /></label>
          })}</div>
        </fieldset>)}
        {discountCode && <p>Applies discount {discountCode} across the guest bills.</p>}
        <button className="btn btn-primary" disabled={busy}>Create guest bills</button>
      </form>
    </details>}
  </section>
}

function GuestBillPayment({ bill, methods, format, busy, open, orderId, onPay }: {
  bill: GuestBill; methods: Record<string, boolean>; format: (amount: number) => string; busy: boolean; open: boolean; orderId: string
  onPay: (payments: { method: PaymentMethod; amount: number; cash_tendered?: number; transaction_ref?: string }[]) => Promise<void>
}) {
  const enabled = PAYMENT_METHODS.filter(method => methods[method.id])
  const [choice, setChoice] = useState<PaymentMethod | ''>('')
  const [cash, setCash] = useState('')
  const [reference, setReference] = useState('')
  const method = enabled.find(option => option.id === choice)?.id ?? enabled[0]?.id
  const due = bill.due_cents / 100
  return <article className="guest-bill-share">
    <h3>Guest {bill.position} · {format(due)}</h3>
    {bill.items.length > 0 && <ul>{bill.items.map(item => <li key={item.id}>{item.quantity} × {item.name}{item.variant_label ? ` · ${item.variant_label}` : ''}</li>)}</ul>}
    {bill.paid_at ? <>
      <p>{bill.payments.some(payment => payment.status === 'refunded') ? 'Refunded' : 'Paid'}</p>
      <Link href={`/staff/orders/${orderId}/bill/guest/${bill.id}`}>Guest {bill.position} receipt</Link>
    </> : open ? <form className="guest-bill-form" onSubmit={event => {
      event.preventDefault()
      if (due === 0) { void onPay([]); return }
      if (method) void onPay([{ method, amount: due, cash_tendered: method === 'cash' ? Number(cash) : undefined,
        transaction_ref: method === 'cash' ? undefined : reference || undefined }])
    }}>
      {due > 0 && <>
        <label>Payment method<select className="input" value={method ?? ''} onChange={event => setChoice(event.target.value as PaymentMethod)}>
          {enabled.length === 0 && <option value="">No method enabled</option>}
          {enabled.map(option => <option key={option.id} value={option.id}>{option.label}</option>)}
        </select></label>
        {method === 'cash' ? <label>Cash received<input className="input" required type="number" step="0.01" min={due} max={99999999}
          value={cash} onChange={event => setCash(event.target.value)} /></label> : method && <label>Payment reference (optional)
          <input className="input" maxLength={100} value={reference} onChange={event => setReference(event.target.value)} /></label>}
      </>}
      <button className="btn btn-primary" disabled={busy || (due > 0 && !method)}>{due === 0 ? 'Close guest bill' : 'Record guest payment'}</button>
    </form> : <p>{bill.due_cents > 0 ? 'Unpaid' : 'Closed'}</p>}
  </article>
}
