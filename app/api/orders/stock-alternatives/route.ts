import { NextResponse } from 'next/server'
import { z } from 'zod'
import { readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'
import { requirePermission } from '@/lib/auth/rbac'
import { getSession } from '@/lib/auth/session'
import { createAdminClient } from '@/lib/supabase/server'

const line = z.object({ product_id: z.uuid(), quantity: z.number().int().min(1).max(100),
  variant_label: z.string().max(120).nullable(), selected_modifiers: z.array(z.object({ id: z.number().int().min(1).max(2147483647) }).strict()).max(20) }).strict()
const body = z.object({ product: z.uuid(), quantity: line.shape.quantity, remaining: z.array(line).max(99), order: z.uuid().optional() }).strict()

export async function POST(request: Request) {
  try {
    const actor = await getSession()
    requirePermission(actor, 'orders', 'write')
    const parsed = body.safeParse(await readJson(request, 65536))
    if (!parsed.success) throw new ApiError('Check the dish and quantities.')
    await rateLimit(`stock-alternatives:${actor!.id}`, 60, 60)
    const db = await createAdminClient()
    const { data, error } = await db.rpc('pos_configured_alternatives', { p_actor: actor!.id, p_product: parsed.data.product,
      p_quantity: parsed.data.quantity, p_remaining: parsed.data.remaining, p_order: parsed.data.order ?? null })
    if (error?.code === 'PGRST202') throw new ApiError('Stock alternatives are waiting for database setup.', 503)
    if (error) throw error
    return NextResponse.json({ data })
  } catch (error) { return apiError(error) }
}
