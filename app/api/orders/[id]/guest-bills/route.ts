import { NextResponse } from 'next/server'
import { z } from 'zod'
import { ApiError, apiError } from '@/lib/api/errors'
import { readJson } from '@/lib/api/body'
import { rateLimit } from '@/lib/api/rate-limit'
import { requirePermission } from '@/lib/auth/rbac'
import { getSession } from '@/lib/auth/session'
import { createAdminClient } from '@/lib/supabase/server'
import { paymentEntrySchema } from '@/lib/utils/validation'

const command = z.discriminatedUnion('action', [
  z.object({ action: z.literal('create'), key: z.uuid(), version: z.number().int().positive(),
    mode: z.enum(['equal', 'items']), count: z.number().int().min(2).max(12),
    items: z.array(z.object({ item_id: z.uuid(), guest: z.number().int().min(1).max(12), quantity: z.number().int().min(1).max(500) }).strict()).max(1200),
    discount_code: z.string().trim().max(30).optional() }).strict(),
  z.object({ action: z.literal('cancel'), plan: z.uuid() }).strict(),
  z.object({ action: z.literal('pay'), bill: z.uuid(), key: z.uuid(), payments: z.array(paymentEntrySchema).max(10) }).strict(),
])
const privateHeaders = { 'Cache-Control': 'private, no-store' }
type Context = { params: Promise<{ id: string }> }

async function authorized(context: Context) {
  const session = await getSession()
  requirePermission(session, 'orders', 'write')
  const { id } = await context.params
  if (!z.uuid().safeParse(id).success) throw new ApiError('Invalid order ID')
  return { p_actor: session!.id, p_order: id }
}

export async function GET(_: Request, context: Context) {
  try {
    const args = await authorized(context)
    const db = await createAdminClient()
    const { data, error } = await db.rpc('guest_bill_view', args)
    if (error?.code === 'PGRST202') return NextResponse.json({ installed: false, data: null }, { headers: privateHeaders })
    if (error) throw error
    return NextResponse.json({ installed: true, data }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request, context: Context) {
  try {
    const args = await authorized(context)
    const parsed = command.safeParse(await readJson(request, 128 * 1024))
    if (!parsed.success) throw new ApiError('Check the guest bill details and try again.')
    await rateLimit(`guest-bill:${args.p_actor}`, 60, 60)
    const input = parsed.data
    const db = await createAdminClient()
    let response
    switch (input.action) {
      case 'create': response = await db.rpc('create_guest_bill_plan', { ...args, p_id: input.key, p_version: input.version,
        p_mode: input.mode, p_count: input.count, p_items: input.items, p_code: input.discount_code ?? null }); break
      case 'cancel': response = await db.rpc('cancel_guest_bill_plan', { ...args, p_plan: input.plan }); break
      case 'pay': response = await db.rpc('settle_guest_bill', { ...args, p_bill: input.bill, p_key: input.key, p_payments: input.payments }); break
    }
    if (response.error?.code === 'PGRST202') throw new ApiError('Guest billing is waiting for database setup.', 503)
    if (response.error) throw response.error
    return NextResponse.json({ installed: true, data: response.data }, { headers: privateHeaders })
  } catch (error) { return apiError(error) }
}
