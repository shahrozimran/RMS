import { NextResponse } from 'next/server'
import { z } from 'zod'
import { getSession } from '@/lib/auth/session'
import { PermissionError } from '@/lib/auth/rbac'
import { createAdminClient } from '@/lib/supabase/server'
import { readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'

const version = z.number().int().min(1).max(2147483646)
const text = (length: number) => z.string().trim().max(length).refine(value => !value.includes('\0'))
const commands = z.discriminatedUnion('type', [
  z.object({ type: z.literal('create'), title: text(100), kind: z.enum(['kitchen','service','cleaning','manual']),
    minutes: z.number().int().min(1).max(240), priority: z.boolean(), station: z.uuid().nullable(),
    section: text(80).refine(value => value.length > 0).optional() }).strict().refine(value => !value.section || (value.kind === 'service' && value.station === null)),
  z.object({ type: z.literal('setup'), staff: z.uuid(), limit: z.number().int().min(1).max(20),
    station: z.uuid().nullable(), qualified: z.boolean() }).strict(),
  z.object({ type: z.literal('assign'), id: z.uuid(), version, staff: z.uuid().nullable(), reason: text(200) }).strict(),
  z.object({ type: z.literal('advance'), id: z.uuid(), version, action: z.enum(['accept','start','complete','cancel']) }).strict(),
  z.object({ type:z.literal('break'),onBreak:z.boolean() }).strict(),
  z.object({ type: z.literal('handover'), id: z.uuid(), version, staff: z.uuid(), notes: text(200).refine(value => value.length >= 3) }).strict(),
  z.object({ type: z.literal('take_over'), id: z.uuid(), version }).strict(),
  z.object({ type: z.literal('withdraw_handover'), id: z.uuid(), version }).strict(),
])
const missingMigration = (code?: string) => code === 'PGRST202' || code === '42883'

async function signedIn() {
  const session = await getSession()
  if (!session) throw new PermissionError('Sign in to view tasks.', 401)
  return session
}

export async function GET() {
  try {
    const user = await signedIn()
    const db = await createAdminClient()
    const actor = { p_actor: user.id }
    let { data, error } = await db.rpc('staff_section_task_workspace', actor)
    if (missingMigration(error?.code)) ({ data,error }=await db.rpc('staff_handover_workspace',actor))
    if (missingMigration(error?.code)) ({ data,error }=await db.rpc('staff_workload_workspace',actor))
    if (missingMigration(error?.code)) ({ data,error }=await db.rpc('staff_available_task_workspace',actor))
    if (missingMigration(error?.code)) ({ data,error }=await db.rpc('staff_task_workspace',actor))
    if (missingMigration(error?.code)) return NextResponse.json({ installed: false, data: null })
    if (error) throw error
    return NextResponse.json({ installed: true, data })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request) {
  try {
    const user = await signedIn()
    const parsed = commands.safeParse(await readJson(request,4096))
    if (!parsed.success) throw new ApiError('Check the task details and try again.')
    const input = parsed.data
    const selfService = input.type === 'break' || input.type === 'take_over' || (input.type === 'advance' && input.action !== 'cancel')
    if (!selfService && (user.authType !== 'admin' || user.role !== 'Admin')) {
      throw new PermissionError('Administrator required.')
    }
    await rateLimit(`staff-task:${user.id}`,90,60)
    const db = await createAdminClient()
    const actor = { p_actor: user.id }
    let result
    switch (input.type) {
      case 'create': result = input.section
        ? await db.rpc('staff_create_section_task',{ ...actor,p_title:input.title,p_minutes:input.minutes,p_priority:Number(input.priority),p_section:input.section })
        : await db.rpc('staff_create_task',{ ...actor,p_title:input.title,p_kind:input.kind,p_minutes:input.minutes,p_priority:Number(input.priority),p_station:input.station }); break
      case 'setup': result = await db.rpc('staff_configure_task_eligibility',{ ...actor,p_staff:input.staff,p_limit:input.limit,p_station:input.station,p_qualified:input.qualified }); break
      case 'assign': result = await db.rpc('staff_assign_task',{ ...actor,p_task:input.id,p_version:input.version,p_staff:input.staff,p_reason:input.reason }); break
      case 'advance': result = await db.rpc('staff_advance_task',{ ...actor,p_task:input.id,p_version:input.version,p_action:input.action }); break
      case 'break': result = await db.rpc('staff_set_task_break',{ ...actor,p_on_break:input.onBreak }); break
      case 'handover': result = await db.rpc('staff_handover_task', { ...actor, p_task: input.id, p_version: input.version, p_recipient: input.staff, p_notes: input.notes }); break
      case 'take_over': result = await db.rpc('staff_handover_task', { ...actor, p_task: input.id, p_version: input.version, p_recipient: null, p_notes: null }); break
      case 'withdraw_handover': result = await db.rpc('staff_withdraw_handover', { ...actor, p_task: input.id, p_version: input.version }); break
    }
    if (missingMigration(result.error?.code)) throw new ApiError('Team tasks are waiting for database setup.',503)
    if (result.error) throw result.error
    return NextResponse.json({ success:true })
  } catch (error) { return apiError(error) }
}
