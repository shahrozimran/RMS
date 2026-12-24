import { z } from 'zod'

const count = z.number().int().nonnegative()
export const operationsOverviewSchema = z.object({
  schema_version: z.literal(19),
  observed_at: z.string().datetime({ offset: true }),
  features: z.array(z.object({ key: z.string().max(80), enabled: z.boolean(), ready: z.boolean() })).max(30),
  queue: z.object({ pending: count, processing: count, dead: count, oldest_pending_at: z.string().datetime({ offset: true }).nullable() }),
  workers: z.array(z.object({
    state: z.enum(['idle', 'working', 'stopped']),
    last_seen_at: z.string().datetime({ offset: true }), completed_jobs: count,
  })).max(5),
  events: z.array(z.object({
    sequence: z.number().int().positive(), entity_type: z.string().max(40), event_type: z.string().max(80),
    entity_version: z.number().int().positive(), occurred_at: z.string().datetime({ offset: true }),
  })).max(50),
})
export type OperationsOverview = z.infer<typeof operationsOverviewSchema>
export const pilotProgressSchema = z.object({
  started_at: z.string().datetime({ offset: true }),
  ends_at: z.string().datetime({ offset: true }),
  status: z.enum(['scheduled', 'open', 'ended']),
  limit: z.number().int().min(1).max(10),
  enrolled: count,
  waiting: count,
  completed: count,
  incomplete: count,
  synthetic_verified: z.boolean(),
}).nullable()
export type OperationsState = { setupRequired: boolean; overview: OperationsOverview | null; modelEnabled: boolean; pilot?: z.infer<typeof pilotProgressSchema> }

export const operationsCommandSchema = z.discriminatedUnion('action', [
  z.object({ action: z.literal('capture'), enabled: z.boolean() }).strict(),
  z.object({ action: z.literal('replay'), after: z.number().int().safe().nonnegative().default(0), limit: z.number().int().min(1).max(1000).default(100) }).strict(),
])
export const projectionLeaseSchema = z.object({
  id: z.uuid(), lease_token: z.uuid(), job_type: z.literal('event_projection'),
}).strict()

export function workerHealth(workers: OperationsOverview['workers'], observedAt: string): 'running' | 'stopped' | 'missing' {
  if (!workers.length) return 'missing'
  const now = Date.parse(observedAt)
  return workers.some(worker => worker.state !== 'stopped' && now - Date.parse(worker.last_seen_at) >= -30000 && now - Date.parse(worker.last_seen_at) < 90000)
    ? 'running' : 'stopped'
}
