import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requireAgentAdmin } from '@/lib/agents/server'
import { readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'
import { createAdminClient } from '@/lib/supabase/server'

const input = z.union([
  z.object({ action: z.literal('propose'), id: z.uuid(), run_id: z.uuid(), task_id: z.uuid(), staff_id: z.uuid().nullable(), reason: z.string().trim().max(300).optional() }).strict(),
  z.object({ action: z.enum(['approve', 'reject', 'request_changes', 'execute']), id: z.uuid(), reason: z.string().trim().max(300).optional() }).strict(),
  z.object({ action: z.enum(['pause', 'resume']) }).strict(),
])
const headers = { 'Cache-Control': 'private, no-store' }

export async function GET() {
  try {
    const actor = await requireAgentAdmin()
    const db = await createAdminClient()
    const { data, error } = await db.rpc('agent_action_workspace', { p_actor: actor.id })
    if (error?.code === 'PGRST202') throw new ApiError('Action approvals are waiting for database setup.', 503)
    if (error) throw error
    return NextResponse.json({ data }, { headers })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const parsed = input.safeParse(await readJson(request, 2048))
    if (!parsed.success) throw new ApiError('Check the action and any decision note.')
    await rateLimit(`agent-approval:${actor.id}`, 40, 60)
    const db = await createAdminClient()
    const { data, error } = await db.rpc('agent_action_command', { p_actor: actor.id, p_input: parsed.data })
    if (error?.code === 'PGRST202') throw new ApiError('Action approvals are waiting for database setup.', 503)
    if (error) throw error
    return NextResponse.json({ data }, { headers })
  } catch (error) { return apiError(error) }
}
