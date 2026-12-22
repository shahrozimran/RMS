import { randomUUID } from 'node:crypto'
import { pathToFileURL } from 'node:url'
import { createClient } from '@supabase/supabase-js'
import { projectionLeaseSchema } from '../lib/operations/contracts.ts'
import { supabaseUrl } from '../lib/supabase/connection.mjs'
import { refreshRestaurantGraph } from '../lib/operations/graph.mjs'

// Consumes only event_projection jobs. SQL owns the deterministic projection;
// this process cannot run arbitrary job instructions or model-selected tools.
export async function processOperationsJob(db, worker) {
  const { data, error } = await db.rpc('ops_claim_job', { p_worker: worker })
  if (error) throw new Error('OPERATIONS_CLAIM_FAILED')
  if (!data) return false
  const job = projectionLeaseSchema.parse(data)
  const lease = { p_job: job.id, p_lease: job.lease_token, p_worker: worker }
  try {
    const completion = await db.rpc('ops_complete_job', lease)
    if (completion.error) throw new Error('OPERATIONS_COMPLETION_FAILED')
    if (typeof completion.data !== 'boolean') throw new Error('OPERATIONS_INVALID_COMPLETION')
    return true // false completion means superseded; never overwrite another lease.
  } catch {
    const failure = await db.rpc('ops_fail_job', lease)
    if (failure.error) throw new Error('OPERATIONS_FAILURE_RECORD_FAILED')
    throw new Error('OPERATIONS_JOB_FAILED')
  }
}

async function main() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL, key = process.env.SUPABASE_SERVICE_ROLE_KEY
  if (!url || !key) throw new Error('OPERATIONS_ENVIRONMENT_REQUIRED')
  const db = createClient(supabaseUrl(url), key, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { fetch: (input, init) => fetch(input, { ...init,
      signal: init?.signal ? AbortSignal.any([init.signal, AbortSignal.timeout(10000)]) : AbortSignal.timeout(10000) }) },
  })
  const worker = randomUUID(), once = process.argv.includes('--once')
  let stopping = false
  const stop = () => { stopping = true }
  process.on('SIGINT', stop); process.on('SIGTERM', stop)
  let forecastAt = 0
  let planningAvailable = true
  let coverageAvailable = true
  let graphAvailable = true
  let outcomesAvailable = true
  try {
    do {
      let worked = false
      try { worked = await processOperationsJob(db, worker) }
      catch {
        console.error('Operational processing is unavailable. Check migration 019, connectivity and worker health.')
        if (once) process.exitCode = 1
      }
      if (Date.now() >= forecastAt && !stopping) {
        forecastAt = Date.now() + 30000
        const check = async (rpc, label) => {
          try {
            const { error } = await db.rpc(rpc)
            if (error && ['PGRST202', '42883'].includes(error.code)) return false
            if (error) throw error
          } catch {
            console.error(`${label} could not refresh. Order and projection processing will continue.`)
            if (once) process.exitCode = 1
          }
          return true
        }
        if (planningAvailable) planningAvailable = await check('kitchen_refresh_forecasts','Kitchen forecasts')
        if (coverageAvailable && !stopping) coverageAvailable = await check('staff_refresh_task_alerts','Task coverage alerts')
        if (outcomesAvailable && !stopping) outcomesAvailable = await check('refresh_action_outcomes','Task outcomes')
        if (graphAvailable && !stopping) {
          try { graphAvailable = await refreshRestaurantGraph(db) }
          catch {
            console.error('Restaurant data validation could not refresh.')
            if (once) process.exitCode = 1
          }
        }
      }
      if (!once && !stopping) {
        // Short, interruptible waits; idle polls also refresh the heartbeat.
        const delay = worked ? 50 : 3000
        for (let remaining = delay; remaining > 0 && !stopping; remaining -= 250) {
          await new Promise(resolve => setTimeout(resolve, Math.min(250, remaining)))
        }
      }
    } while (!once && !stopping)
  } finally {
    await db.rpc('ops_heartbeat', { p_worker: worker, p_state: 'stopped' })
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(() => { console.error('Unable to start the operations worker. Verify server-only configuration.'); process.exitCode = 1 })
}
