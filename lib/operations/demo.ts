import type { OperationsState } from './contracts'

// Development preview only. Never used as a fallback for production health data.
export const operationsDemo: OperationsState = {
  setupRequired: false, modelEnabled: false,
  overview: { schema_version: 19, observed_at: '2026-12-19T12:00:00Z',
    features: [{ key: 'event_capture', enabled: true, ready: true }, { key: 'kitchen', enabled: false, ready: false },
      { key: 'graph_reads', enabled: false, ready: false }, { key: 'model_use', enabled: false, ready: false },
      { key: 'automatic_execution', enabled: false, ready: false }],
    queue: { pending: 2, processing: 0, dead: 0, oldest_pending_at: '2026-12-19T11:59:58Z' },
    workers: [{ state: 'idle', last_seen_at: '2026-12-19T11:59:59Z', completed_jobs: 12 }],
    events: [{ sequence: 14, entity_type: 'ingredient', event_type: 'ingredient.update', entity_version: 4, occurred_at: '2026-12-19T11:59:58Z' },
      { sequence: 13, entity_type: 'order', event_type: 'order.insert', entity_version: 1, occurred_at: '2026-12-19T11:59:57Z' }],
  },
}
