import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requireAgentAdmin } from '@/lib/agents/server'
import { createAdminClient } from '@/lib/supabase/server'
import { ApiError, apiError } from '@/lib/api/errors'

export async function GET(_request: Request, context: { params: Promise<{ id: string }> }) {
  try {
    const actor = await requireAgentAdmin()
    const id = z.uuid().safeParse((await context.params).id)
    if (!id.success) throw new ApiError('Review not found.', 404)
    const db = await createAdminClient()
    const [{ data, error }, history] = await Promise.all([
      db.from('agent_runs').select('ai_review').eq('id', id.data).maybeSingle(),
      db.rpc('agent_handoff_history', { p_actor: actor.id, p_run: id.data }),
    ])
    if (error && ['42703', 'PGRST204'].includes(error.code)) return NextResponse.json({ data: null })
    if (error) throw error
    if (!data) throw new ApiError('Review not found.', 404)
    if (history.error && history.error.code !== 'PGRST202') throw history.error
    return NextResponse.json({ data: data.ai_review, handoffs: history.data ?? [] }, { headers: { 'Cache-Control': 'private, no-store' } })
  } catch (error) { return apiError(error) }
}
