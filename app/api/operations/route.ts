import { NextResponse } from 'next/server'
import { requireAgentAdmin } from '@/lib/agents/server'
import { createAdminClient } from '@/lib/supabase/server'
import { readJson } from '@/lib/api/body'
import { apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'
import { operationsOverview } from '@/lib/operations/server'
import { operationsCommandSchema } from '@/lib/operations/contracts'

const headers = { 'Cache-Control': 'no-store' }
export async function GET() {
  try { return NextResponse.json({ data: await operationsOverview() }, { headers }) }
  catch (error) { return apiError(error) }
}
export async function POST(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const command = operationsCommandSchema.safeParse(await readJson(request))
    if (!command.success) return NextResponse.json({ error: 'Choose a valid system command.' }, { status: 400, headers })
    await rateLimit(`operations-command:${actor.id}`, 10, 60)
    const db = await createAdminClient()
    const { data, error } = command.data.action === 'capture'
      ? await db.rpc('ops_configure_capture', { p_actor: actor.id, p_enabled: command.data.enabled })
      : await db.rpc('ops_replay_events', { p_actor: actor.id, p_after: command.data.after, p_limit: command.data.limit })
    if (error) throw error
    return NextResponse.json({ data }, { headers })
  } catch (error) { return apiError(error) }
}
