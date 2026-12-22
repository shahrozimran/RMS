import { NextResponse } from 'next/server'
import { z } from 'zod'
import { ApiError, apiError } from '@/lib/api/errors'
import { readJson } from '@/lib/api/body'
import { rateLimit } from '@/lib/api/rate-limit'
import { getSession } from '@/lib/auth/session'
import { requirePermission } from '@/lib/auth/rbac'
import { createAdminClient } from '@/lib/supabase/server'

const id = z.uuid()
const quantity = z.number().min(0).max(9999999.999).multipleOf(0.001)
const packs = z.number().int().min(1).max(100000)
const command = z.discriminatedUnion('action', [
  z.object({ action: z.literal('supplier'), id: id.optional(), name: z.string().trim().min(1).max(100), active: z.boolean().optional() }).strict(),
  z.object({ action: z.literal('offer'), id: id.optional(), revision: z.number().int().positive().optional(), supplier_id: id,
    ingredient_id: id, supplier_code: z.string().trim().min(1).max(60), units_per_pack: quantity.positive(), pack_price_cents: z.number().int().min(1).max(9999999999),
    currency: z.string().regex(/^[A-Z]{3}$/), min_packs: packs, pack_multiple: packs, lead_days: z.number().int().min(0).max(365).nullable(),
    available: z.boolean(), effective_from: z.iso.date().nullable(), effective_until: z.iso.date().nullable() }).strict(),
  z.object({ action: z.literal('policy'), ingredient_id: id, preferred_offer: id.nullable(), safety_quantity: quantity, target_quantity: quantity, daily_demand: quantity }).strict(),
  z.object({ action: z.literal('draft'), id, supplier_id: id, lines: z.array(z.object({ offer_id: id, packs }).strict()).min(1).max(50) }).strict(),
  z.object({ action: z.literal('approve'), purchase_id: id }).strict(),
  z.object({ action: z.literal('cancel'), purchase_id: id, note: z.string().trim().min(1).max(200) }).strict(),
  z.object({ action: z.literal('receive'), id, purchase_id: id, line_id: id, packs, batch: z.string().trim().max(60),
    expires_on: z.iso.date().nullable(), note: z.string().trim().max(200) }).strict(),
])
const privateHeaders = { 'Cache-Control': 'private, no-store' }

export async function GET() {
  try {
    const session = await getSession()
    requirePermission(session, 'inventory', 'write')
    const db = await createAdminClient()
    const { data, error } = await db.rpc('procurement_workspace', { p_actor: session!.id })
    if (error?.code === 'PGRST202') return NextResponse.json({ installed: false, data: null }, { headers: privateHeaders })
    if (error) throw error
    return NextResponse.json({ installed: true, data }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request) {
  try {
    const session = await getSession()
    requirePermission(session, 'inventory', 'write')
    const parsed = command.safeParse(await readJson(request, 8192))
    if (!parsed.success) throw new ApiError('Check the supplier or purchase details and try again.')
    await rateLimit(`procurement:${session!.id}`, 60, 60)
    const db = await createAdminClient()
    const { data, error } = await db.rpc('procurement_change', { p_actor: session!.id, p_input: parsed.data })
    if (error?.code === 'PGRST202') throw new ApiError('Purchases are waiting for database setup.', 503)
    if (error) throw error
    return NextResponse.json({ id: data }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}
