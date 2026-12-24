import { NextRequest, NextResponse } from 'next/server'
import { z } from 'zod'
import { getSession } from '@/lib/auth/session'
import { PermissionError } from '@/lib/auth/rbac'
import { readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'
import { createAdminClient } from '@/lib/supabase/server'

const stationTime = z.string().regex(/^(?:[01]\d|2[0-3]):[0-5]\d$/).nullable()
const commands = z.discriminatedUnion('type', [
  z.object({ type: z.literal('ticket'), id: z.uuid(), version: z.number().int().min(1).max(2147483646),
    action: z.enum(['start', 'ready', 'serve']) }).strict(),
  z.object({ type: z.literal('portions'), id: z.uuid(), version: z.number().int().min(1).max(2147483646),
    quantity: z.number().int().min(1).max(2147483647) }).strict(),
  z.object({ type: z.literal('station'), id: z.uuid().nullable(), name: z.string().trim().min(1).max(60).refine(value => !value.includes('\0')),
    capacity: z.number().int().min(1).max(20), accepting: z.boolean() }).strict(),
  z.object({ type: z.literal('route'), product: z.uuid(), station: z.uuid().nullable() }).strict(),
  z.object({ type: z.literal('duration'), station: z.uuid(), minutes: z.number().int().min(1).max(240).nullable() }).strict(),
  z.object({ type: z.literal('plan'), id: z.uuid(), version: z.number().int().min(1).max(2147483646),
    priority: z.boolean(), dependency: z.uuid().nullable() }).strict(),
  z.object({ type: z.literal('step'), id: z.uuid(), version: z.number().int().min(1).max(2147483646), position: z.number().int().min(1).max(12) }).strict(),
  z.object({ type: z.literal('recipe_steps'), product: z.uuid(),
    steps: z.array(z.string().trim().min(1).max(80).refine(value => !value.includes('\0'))).max(12),
    previous: z.array(z.string().min(1).max(80)).max(12) }).strict(),
  z.object({ type:z.literal('hours'),station:z.uuid(),zone:z.string().regex(/^[A-Za-z0-9_+./-]{1,80}$/).nullable(),
    opens:stationTime,closes:stationTime }).strict(),
  z.object({ type: z.literal('coverage'), station: z.uuid(), required: z.boolean() }).strict(),
])

async function kitchenSession() {
  const user = await getSession()
  if (!user) throw new PermissionError('Sign in to open the kitchen board.', 401)
  return user
}

const missingMigration = (code?: string) => code === 'PGRST202' || code === '42883'

export async function GET(request: NextRequest) {
  try {
    const user = await kitchenSession()
    const station = request.nextUrl.searchParams.get('station')
    if (station !== null && !z.uuid().safeParse(station).success) throw new ApiError('Choose a valid station.')
    const db = await createAdminClient()
    const parameters = { p_actor: user.id, p_station: station }
    let { data, error } = await db.rpc('kitchen_progress_workspace', parameters)
    if (missingMigration(error?.code)) ({ data, error } = await db.rpc('kitchen_coverage_workspace', parameters))
    if (missingMigration(error?.code)) ({ data, error } = await db.rpc('kitchen_hours_workspace', parameters))
    if (missingMigration(error?.code)) ({ data, error } = await db.rpc('kitchen_preparation_workspace', parameters))
    if (missingMigration(error?.code)) ({ data, error } = await db.rpc('kitchen_planning_workspace', parameters))
    if (missingMigration(error?.code)) ({ data, error } = await db.rpc('kitchen_workspace', parameters))
    if (missingMigration(error?.code)) return NextResponse.json({ installed: false, data: null })
    if (error) throw error
    return NextResponse.json({ installed: true, data })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request) {
  try {
    const user = await kitchenSession()
    const parsed = commands.safeParse(await readJson(request, 4096))
    if (!parsed.success) throw new ApiError('Check the kitchen action and try again.')
    const input = parsed.data
    const prepAction = input.type === 'plan' || input.type === 'step' || input.type === 'portions'
    if (prepAction && !['Admin', 'Manager'].includes(user.role)) throw new PermissionError('Kitchen preparation access required.')
    if (input.type !== 'ticket' && !prepAction && (user.role !== 'Admin' || user.authType !== 'admin')) throw new PermissionError('Administrator required.')
    await rateLimit(`kitchen-action:${user.id}`, 120, 60)
    const db = await createAdminClient()
    const actor = { p_actor: user.id }
    let result
    switch (input.type) {
      case 'ticket': result = await db.rpc('kitchen_advance_ticket', { ...actor, p_ticket: input.id, p_version: input.version, p_action: input.action }); break
      case 'portions': result = await db.rpc('kitchen_set_prepared_quantity', { ...actor, p_ticket: input.id, p_version: input.version, p_quantity: input.quantity }); break
      case 'station': result = await db.rpc('kitchen_save_station', { ...actor, p_id: input.id, p_name: input.name, p_capacity: input.capacity, p_accepting: input.accepting }); break
      case 'route': result = await db.rpc('kitchen_route_product', { ...actor, p_product: input.product, p_station: input.station }); break
      case 'duration': result = await db.rpc('kitchen_set_expected_minutes', { ...actor, p_station: input.station, p_minutes: input.minutes }); break
      case 'plan': result = await db.rpc('kitchen_plan_ticket', { ...actor, p_ticket: input.id, p_version: input.version, p_priority: input.priority, p_dependency: input.dependency }); break
      case 'step': result = await db.rpc('kitchen_finish_step', { ...actor, p_ticket: input.id, p_version: input.version, p_position: input.position }); break
      case 'recipe_steps': result = await db.rpc('kitchen_set_product_steps', { ...actor, p_product: input.product, p_steps: input.steps, p_previous: input.previous }); break
      case 'hours': result = await db.rpc('kitchen_set_station_hours', { ...actor,p_station:input.station,p_zone:input.zone,p_opens:input.opens,p_closes:input.closes }); break
      case 'coverage': result = await db.rpc('kitchen_configure_coverage', { ...actor, p_station: input.station, p_required: input.required }); break
    }
    const { error } = result
    if (missingMigration(error?.code)) throw new ApiError('Kitchen board setup is pending.', 503)
    if (error) throw error
    return NextResponse.json({ success: true })
  } catch (error) { return apiError(error) }
}
