import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requireAgentAdmin } from '@/lib/agents/server'
import { ApiError, apiError } from '@/lib/api/errors'
import { readJson } from '@/lib/api/body'
import { rateLimit } from '@/lib/api/rate-limit'
import { evaluateDemand } from '@/lib/operations/demand'
import { createAdminClient } from '@/lib/supabase/server'

const privateHeaders = { 'Cache-Control': 'private, no-store' }

export async function GET(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const days = Number(new URL(request.url).searchParams.get('days') ?? 30)
    if (![7, 30, 90].includes(days)) throw new ApiError('Choose a 7, 30 or 90 day period.')
    const db = await createAdminClient()
    const args = { p_actor: actor.id, p_days: days }
    let { data, error } = await db.rpc('operations_measured_outcomes', args)
    if (['PGRST202', '42883'].includes(error?.code ?? '')) ({ data, error } = await db.rpc('operations_outcomes_report', args))
    if (error?.code === 'PGRST202') throw new ApiError('Outcome reports are waiting for database setup.', 503)
    if (error) throw error
    const demand = evaluateDemand(data.daily_demand)
    return NextResponse.json({ data, demand }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const input = z.object({ id: z.uuid(), note: z.string().trim().min(1).max(500) }).strict().safeParse(await readJson(request, 2048))
    if (!input.success) throw new ApiError('Enter a short outcome note.')
    await rateLimit(`outcome-feedback:${actor.id}`, 40, 60)
    const db = await createAdminClient()
    const { error } = await db.rpc('record_action_outcome_feedback', { p_actor: actor.id, p_action: input.data.id, p_feedback: input.data.note })
    if (error) throw error
    return NextResponse.json({ saved: true }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}
