import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requireAgentAdmin } from '@/lib/agents/server'
import { ApiError, apiError } from '@/lib/api/errors'
import { createAdminClient } from '@/lib/supabase/server'

const querySchema = z.enum(['status', 'ingredients', 'sharing', 'suppliers', 'qualifications', 'orders', 'policies'])
const privateHeaders = { 'Cache-Control': 'private, no-store' }

export async function GET(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const params = new URL(request.url).searchParams
    const query = querySchema.safeParse(params.get('query') ?? 'status')
    const id = params.get('id')
    if (!query.success || (id !== null && id.length > 120)) throw new ApiError('Choose a supported restaurant data check.')
    const db = await createAdminClient()
    const { data, error } = await db.rpc('restaurant_graph_query', { p_actor: actor.id, p_query: query.data, p_id: id })
    if (error?.code === 'PGRST202') return NextResponse.json({ installed: false, data: null }, { headers: privateHeaders })
    if (error) throw error
    return NextResponse.json({ installed: true, data }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}
