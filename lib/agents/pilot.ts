import { jobSchema } from './contracts.ts'
import type { OperationsFacts } from './rag-contracts.ts'

export function syntheticPilotContext(observed: string) {
  const id = (value: number) => `00000000-0000-4000-8000-${String(value).padStart(12, '0')}`
  const job = jobSchema.parse({ id: id(1), generation: 1, lease_token: id(2), captured_at: observed, context_hash: 'a'.repeat(32), context: {
    order: { id: id(3), status: 'active', created_at: observed, updated_at: observed, source: 'pos' },
    products: [{ id: id(4), name: 'Sample burger', quantity: 2, available: true, has_variants: false, has_modifiers: false, has_recipe: true }],
    ingredients: [{ id: id(5), name: 'Sample buns', unit: 'pcs', on_hand: 1, threshold: 1, required: 2, open_demand: 2 }],
  } })
  const facts: OperationsFacts = { open_orders: 6, kitchen_orders: 5, oldest_active_at: observed, staff_on_shift: 1,
    assigned_open_orders: 3, order_has_table: true, table_status: 'occupied', table_capacity: 4,
    floor: { free: 2, occupied: 4, reserved: 1, cleaning: 1 }, sales_days: 30, paid_orders: 22,
    top_items: [{ name: 'Sample burger', quantity: 12 }] }
  return { job, facts }
}
