'use client'

import Link from 'next/link'
import { useEffect, useState } from 'react'
import { useParams } from 'next/navigation'
import { apiGet, readSettings } from '@/lib/api/client'
import type { GuestBill, GuestBillResponse } from '@/lib/api/guest-bills'
import { formatCurrency, type CurrencyConfig } from '@/lib/utils/currency'
import { PAYMENT_METHODS } from '@/lib/utils/payment-methods'

export default function GuestReceiptPage() {
  const { id, bill: billId } = useParams<{ id: string; bill: string }>()
  const [receipt, setReceipt] = useState<{ bill: GuestBill; currency: CurrencyConfig; restaurant: string } | null>(null)
  const [error, setError] = useState('')
  useEffect(() => {
    let active = true
    void Promise.all([apiGet<GuestBillResponse>(`/api/orders/${id}/guest-bills`), readSettings()]).then(([response, settings]) => {
      const bill = response.data?.plan?.bills.find(candidate => candidate.id === billId && candidate.paid_at)
      if (!bill) throw new Error('Guest receipt could not be found.')
      const currency = settings.find(item => item.key === 'currency')?.value as CurrencyConfig | undefined
      const restaurant = settings.find(item => item.key === 'restaurant_name')?.value
      if (active) setReceipt({ bill, currency: currency ?? { code: 'USD', symbol: '$', locale: 'en-US' }, restaurant: String(restaurant || 'Restaurant') })
    }).catch(cause => { if (active) setError(cause instanceof Error ? cause.message : 'Could not load the receipt.') })
    return () => { active = false }
  }, [id, billId])

  const bill = receipt?.bill
  const format = (cents: number) => receipt ? formatCurrency(cents / 100, receipt.currency) : ''
  return <main className="surface-card guest-receipt">
    <div className="no-print"><Link href={`/staff/orders/${id}/bill`}>Back to guest bills</Link>
      {bill && <button type="button" className="btn btn-primary" onClick={() => window.print()}>Print receipt</button>}</div>
    <h1>Guest receipt</h1>
    {error && <p role="alert">{error}</p>}
    {!error && !receipt && <p role="status">Loading receipt…</p>}
    {receipt && bill && <>
      <h2>{receipt.restaurant} · Guest {bill.position}</h2>
      <p>{new Date(bill.paid_at!).toLocaleString()} · {bill.id}</p>
      <p>{bill.payments.some(payment => payment.status === 'refunded') ? 'Refunded' : 'Paid'}</p>
      {bill.items.length > 0 && <ul>{bill.items.map(item => <li key={item.id}>{item.quantity} × {item.name}{item.variant_label ? ` · ${item.variant_label}` : ''}</li>)}</ul>}
      <dl><dt>Subtotal</dt><dd>{format(bill.subtotal_cents)}</dd><dt>Tax</dt><dd>{format(bill.tax_cents)}</dd>
        <dt>Service charge</dt><dd>{format(bill.service_cents)}</dd><dt>Discount</dt><dd>{format(-bill.discount_cents)}</dd>
        <dt>Total</dt><dd>{format(bill.due_cents)}</dd></dl>
      {bill.payments.map((payment, index) => <p key={index}>
        {PAYMENT_METHODS.find(method => method.id === payment.method)?.label ?? payment.method} · {format(payment.amount * 100)}
      </p>)}
    </>}
  </main>
}
