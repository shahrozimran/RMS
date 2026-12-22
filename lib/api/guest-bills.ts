export interface GuestBill {
  id: string
  position: number
  items: { id: string; name: string; variant_label: string | null; quantity: number }[]
  subtotal_cents: number
  tax_cents: number
  service_cents: number
  discount_cents: number
  due_cents: number
  paid_at: string | null
  payments: { method: string; amount: number; status: string }[]
}

export interface GuestBillState {
  version: number
  order_status: string
  plan: { id: string; mode: 'items' | 'equal'; bills: GuestBill[] } | null
}

export interface GuestBillResponse {
  installed: boolean
  data: GuestBillState | null
}
