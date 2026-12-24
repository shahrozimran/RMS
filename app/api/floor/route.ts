import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requirePermission } from '@/lib/auth/rbac'
import { getSession } from '@/lib/auth/session'
import { readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'
import { createAdminClient } from '@/lib/supabase/server'

const section = z.string().trim().min(1).max(80).refine(value=>!value.includes('\0'))
const commands = z.discriminatedUnion('type',[
  z.object({type:z.literal('arrive'),id:z.uuid(),size:z.number().int().min(1).max(50),section:section.nullable()}).strict(),
  z.object({type:z.literal('party'),id:z.uuid(),action:z.enum(['hold','unhold','seat','move','service','depart','cancel','no_show']),
    table:z.number().int().min(1).max(2147483647).optional()}).strict(),
  z.object({type:z.literal('clean'),id:z.uuid(),action:z.enum(['start','finish'])}).strict(),
  z.object({type:z.literal('section'),section,owner:z.uuid().nullable()}).strict(),
])
const missing = (code?:string) => code==='PGRST202' || code==='42883'
const privateHeaders = {'Cache-Control':'private, no-store'}

export async function GET() {
  try {
    const session = await getSession()
    requirePermission(session,'orders','write')
    const db = await createAdminClient()
    const [{ data,error }, shift] = await Promise.all([
      db.rpc('floor_workspace',{p_actor:session!.id}),
      db.from('shifts').select('break_started_at').eq('staff_id',session!.id)
        .is('clock_out',null).lte('clock_in',new Date().toISOString()).maybeSingle(),
    ])
    if (missing(error?.code)) return NextResponse.json({ installed:false,data:null },{headers:privateHeaders})
    if (error) throw error
    if (shift.error) throw shift.error
    const cleaningShift = !shift.data ? 'off_shift' : shift.data.break_started_at ? 'on_break' : 'on_shift'
    return NextResponse.json({installed:true,data:{...data,cleaningShift}},{headers:privateHeaders})
  } catch (error) { return apiError(error) }
}

export async function POST(request:Request) {
  try {
    const session = await getSession()
    requirePermission(session,'orders','write')
    const parsed = commands.safeParse(await readJson(request,4096))
    if (!parsed.success) throw new ApiError('Check the floor action and try again.')
    const input = parsed.data
    if (input.type==='section') requirePermission(session,'settings','write')
    if (input.type==='party' && ['hold','seat','move'].includes(input.action) && input.table===undefined) throw new ApiError('Choose a table first.')
    await rateLimit(`floor:${session!.id}`,100,60)
    const db = await createAdminClient()
    const actor = {p_actor:session!.id}
    let response
    switch (input.type) {
      case 'arrive': response=await db.rpc('floor_add_party',{...actor,p_id:input.id,p_size:input.size,p_section:input.section}); break
      case 'party': response=await db.rpc('floor_party_action',{...actor,p_party:input.id,p_action:input.action,p_table:input.table ?? null}); break
      case 'clean': response=await db.rpc('floor_clean_action',{...actor,p_session:input.id,p_action:input.action}); break
      case 'section': response=await db.rpc('floor_set_section_owner',{...actor,p_section:input.section,p_owner:input.owner}); break
    }
    if (missing(response.error?.code)) throw new ApiError('Floor service is waiting for database setup.',503)
    if (input.type==='clean' && input.action==='start' && response.error?.code==='40001' &&
      ['The team member is off shift or on break','The assigned team member is no longer eligible for this task'].includes(response.error.message)) {
      throw new ApiError('Cleaning could not start. Check your shift or end your break, then try again.',409)
    }
    if (response.error) throw response.error
    return NextResponse.json({success:true},{headers:privateHeaders})
  } catch (error) { return apiError(error) }
}
