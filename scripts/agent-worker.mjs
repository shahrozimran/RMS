import { createClient } from '@supabase/supabase-js'
import { processAgentJob } from '../lib/agents/worker.mjs'
import { supabaseUrl } from '../lib/supabase/connection.mjs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
if (!url || !key) { console.error('Configure the RMS server environment before starting the agent worker.'); process.exit(1) }
const db = createClient(supabaseUrl(url), key, { auth: { persistSession: false, autoRefreshToken: false } })
const once = process.argv.includes('--once')
let stopping = false
process.on('SIGINT', () => { stopping = true })
process.on('SIGTERM', () => { stopping = true })

do {
  let result = null
  try {
    result = await processAgentJob(db)
    if (result) console.log(JSON.stringify(result))
  } catch {
    console.error('Agent worker did not finish this run. Review the durable queue status.')
    if (once) process.exitCode = 1
  }
  for (let remaining = result ? 250 : 5000; !once && !stopping && remaining > 0; remaining -= 250) {
    await new Promise(resolve => setTimeout(resolve, Math.min(250, remaining)))
  }
} while (!once && !stopping)
