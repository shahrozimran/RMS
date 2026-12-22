import { createClient } from '@supabase/supabase-js'
import { supabaseUrl } from '../lib/supabase/connection.mjs'
import { hasOpenRouterKey } from '../lib/agents/openrouter.ts'

// Read-only deployment check. Never prints credentials, URLs, customer data or raw errors.
async function main() {
  if (!process.env.NEXT_PUBLIC_SUPABASE_URL || !process.env.SUPABASE_SERVICE_ROLE_KEY) {
    console.log(JSON.stringify({ database: 'configuration_required', providerEnabled: hasOpenRouterKey() }))
    process.exitCode = 1; return
  }
  const db = createClient(supabaseUrl(process.env.NEXT_PUBLIC_SUPABASE_URL), process.env.SUPABASE_SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  })
  const features = await db.from('operations_features').select('key,enabled,ready').abortSignal(AbortSignal.timeout(10000))
  if (features.error) {
    const missing = ['42P01', 'PGRST205', 'PGRST204'].includes(features.error.code)
    console.log(JSON.stringify({ database: missing ? 'migration_019_required' : 'unavailable', providerEnabled: hasOpenRouterKey() }))
    process.exitCode = missing ? 2 : 1; return
  }
  const [workers, ...queues] = await Promise.all([
    db.from('operations_workers').select('state,last_seen_at').order('last_seen_at', { ascending: false }).limit(5).abortSignal(AbortSignal.timeout(10000)),
    ...['pending', 'processing', 'dead'].map(status => db.from('operations_jobs').select('id', { head: true, count: 'exact' }).eq('status', status).abortSignal(AbortSignal.timeout(10000))),
  ])
  if ([workers, ...queues].some(result => result.error)) throw new Error('STATUS_UNAVAILABLE')
  console.log(JSON.stringify({ database: 'foundation_installed', providerEnabled: hasOpenRouterKey(),
    features: features.data, workers: workers.data,
    queue: Object.fromEntries(['pending', 'processing', 'dead'].map((status, index) => [status, queues[index].count])),
  }, null, 2))
}
main().catch(() => { console.error('System status could not be checked. Verify connectivity and server configuration.'); process.exitCode = 1 })
