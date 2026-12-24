export type KitchenStation = {
  id: string
  name: string
  capacity: number
  accepting_work: boolean
  is_default: boolean
  busy_slots?: number | null
  timing_samples?: number | null
  mean_prep_seconds?: number | null
  fallback_prep_minutes?: number | null
  schedule_zone?: string | null
  opens_at?: string | null
  closes_at?: string | null
  within_hours?: boolean
  require_qualified_cook?: boolean
  qualified_on_shift?: number
  can_start_with_coverage?: boolean
}

export type KitchenTicket = {
  id: string
  station_id: string
  order_id: string
  dish: string
  quantity: number
  prepared_quantity?: number
  variant: string | null
  extras: string[]
  note: string | null
  status: 'queued' | 'preparing' | 'ready' | 'served'
  version: number
  queued_at: string
  started_at: string | null
  ready_at: string | null
  served_at: string | null
  order_type: 'dine_in' | 'takeaway' | 'delivery'
  table_number: string | null
  priority?: boolean
  depends_on?: string | null
  dependency_pending?: boolean
  dependency_dish?: string | null
  steps?: { position: number; label: string; started_at: string | null; completed_at: string | null }[]
  forecast?: {
    revision: number
    forecast_at: string
    ready_from: string | null
    ready_by: string | null
    basis: 'measured' | 'configured' | 'station_paused' | 'dependency' | 'no_timings' | 'prep_overrun' | 'staff_coverage'
    sample_count: number
  } | null
}

export type KitchenWorkspaceData = {
  access: 'admin' | 'kitchen' | 'service'
  planning?: boolean
  preparation_steps?: boolean
  station_hours?: boolean
  coverage?: boolean
  serving_progress?: boolean
  stations: KitchenStation[]
  products: { id: string; name: string; station_id: string | null; steps?: string[] }[]
  tickets: KitchenTicket[]
}

export type TicketAction = 'start' | 'ready' | 'serve'
