import { NextResponse } from 'next/server'
import { z } from 'zod'
import { readJson } from '@/lib/api/body'
import { createAdminClient } from '@/lib/supabase/server'
import { processAgentJob, processReviewPilot } from '@/lib/agents/worker.mjs'
import { refreshRestaurantGraph } from '@/lib/operations/graph.mjs'
import { processOperationsJob } from '@/scripts/operations-worker.mjs'

export const runtime = 'nodejs'
export const maxDuration = 60
const input = z.object({ worker: z.enum(['operations', 'review']), ticket: z.uuid() }).strict()
const operationsWorker = '50443fd1-c6c5-424d-9e83-dca4e6d5c545'

export async function POST(request: Request) {
  let data: z.infer<typeof input>
  try { data = input.parse(await readJson(request, 1024)) }
  catch { return NextResponse.json({ error: 'Invalid worker request' }, { status: 400 }) }
  const db = await createAdminClient()
  const args = { p_worker: data.worker, p_ticket: data.ticket }
  const claim = await db.rpc('rms_claim_dispatch', args).abortSignal(AbortSignal.timeout(8000))
  if (claim.error) return NextResponse.json({ error: 'Worker dispatch unavailable' }, { status: 503 })
  if (!claim.data) return NextResponse.json({ error: 'Dispatch denied' }, { status: 401 })

  let detail: object
  let ok = true
  try {
    if (data.worker === 'review') {
      const pilot = await processReviewPilot(db)
      detail = pilot ?? (await processAgentJob(db)) ?? { status: 'idle' }
    } else {
      const start = Date.now()
      let projected = 0
      while (projected < 25 && Date.now() - start < 8000 && await processOperationsJob(db, operationsWorker)) projected++
      await db.rpc('ops_heartbeat', { p_worker: operationsWorker, p_state: 'idle' })
      const checks = await Promise.allSettled([
        db.rpc('kitchen_refresh_forecasts'), db.rpc('staff_refresh_task_alerts'), db.rpc('refresh_action_outcomes'), refreshRestaurantGraph(db),
      ])
      const failures = checks.filter(result => result.status === 'rejected' || (typeof result.value === 'object' && result.value?.error)).length
      ok = failures === 0
      detail = { projected, failures }
    }
  } catch {
    ok = false
    detail = { status: 'worker_failed' }
  }
  const finished = await db.rpc('rms_finish_dispatch', { ...args, p_ok: ok, p_detail: detail }).abortSignal(AbortSignal.timeout(8000))
  return NextResponse.json({ ok: ok && finished.data === true }, { status: ok && finished.data === true ? 200 : 503 })
}
