import { z } from 'zod'
import { NextResponse } from 'next/server'
import { getSession } from '@/lib/auth/session'
import { PermissionError } from '@/lib/auth/rbac'
import { readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { ingredientUnits } from '@/lib/api/inventory-types'
import { createAdminClient } from '@/lib/supabase/server'

const quantity = z.number().min(0).max(9999999.999).refine(value => Number(value.toFixed(3)) === value)
const text = (max: number) => z.string().trim().min(1).max(max).refine(value => !value.includes('\0'))
const recipe = z.record(z.uuid(), quantity.refine(value => value > 0)).refine(value => Object.keys(value).length <= 40)
const deltaAmount = z.number().min(-9999999.999).max(9999999.999).refine(value => value !== 0 && Number(value.toFixed(3)) === value)
const change = z.discriminatedUnion('action', [
  z.object({ action: z.literal('add'), name: text(120), unit: z.enum(ingredientUnits), count: quantity, threshold: quantity }).strict(),
  z.object({ action: z.literal('count'), id: z.uuid(), count: quantity, threshold: quantity,
    expectedAt: z.iso.datetime({ offset: true }).nullable(), note: text(200) }).strict(),
  z.object({ action: z.literal('recipe'), id: z.uuid(), lines: recipe, previous: z.record(z.uuid(), z.number()) }).strict(),
  z.object({ action: z.literal('recipe_options'), id: z.uuid(), version: z.number().int().nonnegative(),
    options: z.object({ variants: z.record(text(120), recipe), modifiers: z.record(z.string().regex(/^\d{1,10}$/), z.record(z.uuid(), deltaAmount)) }).strict() }).strict(),
  z.object({ action: z.literal('recipe_cost_yield'), id: z.uuid(), percent: z.number().int().min(1).max(100),
    previous: z.number().int().min(1).max(100).nullable() }).strict(),
  z.object({ action: z.literal('waste'), id: z.uuid(), quantity: quantity.refine(value => value > 0),
    reason: z.enum(['spoiled', 'prep_loss', 'damaged', 'other']),
    note: z.string().trim().max(200).refine(value => !value.includes('\0')), requestId: z.uuid() }).strict(),
])

async function inventoryAdmin() {
  const actor = await getSession()
  if (!actor) throw new PermissionError('Sign in to open inventory.', 401)
  if (actor.authType !== 'admin' || actor.role !== 'Admin') throw new PermissionError('Only administrators can manage ingredients.')
  return actor
}

function inventoryError(error: unknown) {
  if (['PGRST202', '42883'].includes((error as { code?: string })?.code ?? '')) {
    return apiError(new ApiError('Ingredient inventory needs database migration 017.', 503))
  }
  return apiError(error)
}

export async function GET(request?: Request) {
  try {
    const actor = await inventoryAdmin()
    const db = await createAdminClient()
    const params = request ? new URL(request.url).searchParams : null
    if (params?.get('view') === 'serving-cost') {
      const size = params.get('size')
      const extras = params.getAll('extra')
      const product = z.uuid().safeParse(params.get('product'))
      if (!product.success || (size !== null && !text(120).safeParse(size).success) || extras.length > 20 ||
        extras.some(id => !/^\d{1,10}$/.test(id) || Number(id) > 2147483647)) throw new ApiError('Choose a valid dish, size and extras.')
      const { data, error } = await db.rpc('inventory_serving_cost', { p_actor: actor.id, p_product: product.data,
        p_size: size, p_extras: extras.map(Number) })
      if (error?.code === 'PGRST202') throw new ApiError('Serving estimates are waiting for database setup.', 503)
      if (error) throw error
      return NextResponse.json({ data })
    }
    if (params?.get('view') === 'costs') {
      const result = await db.rpc('inventory_costs', { p_actor: actor.id })
      if (result.error?.code === 'PGRST202') throw new ApiError('Ingredient costs are waiting for database setup.', 503)
      if (result.error) throw result.error
      return NextResponse.json({ data: result.data })
    }
    const product = params?.get('recipeOptions') ?? null
    if (product !== null) {
      if (!z.uuid().safeParse(product).success) throw new ApiError('Choose a valid menu item.')
      const options = await db.rpc('recipe_options_workspace', { p_actor: actor.id, p_product: product })
      if (options.error?.code === 'PGRST202') throw new ApiError('Size and extra recipes are waiting for database setup.', 503)
      if (options.error) throw options.error
      return NextResponse.json({ data: options.data })
    }
    let { data, error } = await db.rpc('inventory_workspace_with_waste', { p_actor: actor.id })
    if (error && ['PGRST202', '42883'].includes(error.code)) {
      ({ data, error } = await db.rpc('inventory_workspace', { p_actor: actor.id }))
    }
    if (error) throw error
    return NextResponse.json({ data })
  } catch (error) { return inventoryError(error) }
}

export async function POST(request: Request) {
  try {
    const actor = await inventoryAdmin()
    const input = change.safeParse(await readJson(request))
    if (!input.success) throw new ApiError('Check the names and amounts. Use up to three decimal places.')
    const value = input.data
    const db = await createAdminClient()
    if (value.action === 'recipe_cost_yield') {
      const { error } = await db.rpc('save_recipe_cost_yield', { p_actor: actor.id, p_product: value.id,
        p_percent: value.percent, p_previous: value.previous })
      if (error?.code === 'PGRST202') throw new ApiError('Serving estimates are waiting for database setup.', 503)
      if (error) throw error
      return NextResponse.json({ success: true })
    }
    if (value.action === 'recipe_options') {
      const { data, error } = await db.rpc('save_recipe_options', { p_actor: actor.id, p_product: value.id, p_version: value.version, p_options: value.options })
      if (error?.code === 'PGRST202') throw new ApiError('Size and extra recipes are waiting for database setup.', 503)
      if (error) throw error
      return NextResponse.json({ version: data })
    }
    if (value.action === 'waste') {
      const { error } = await db.rpc('record_ingredient_waste', { p_actor: actor.id, p_ingredient: value.id,
        p_quantity: value.quantity, p_reason: value.reason, p_note: value.note, p_request: value.requestId })
      if (error && ['PGRST202', '42883'].includes(error.code)) throw new ApiError('Waste logging requires database migration 020.', 503)
      if (error) throw error
      return NextResponse.json({ success: true })
    }
    const { error } = value.action === 'add' ? await db.rpc('add_raw_ingredient', {
      p_actor: actor.id, p_name: value.name, p_unit: value.unit, p_quantity: value.count, p_threshold: value.threshold,
    }) : value.action === 'count' ? await db.rpc('update_ingredient_stock', {
      p_actor: actor.id, p_id: value.id, p_count: value.count, p_threshold: value.threshold, p_expected_at: value.expectedAt, p_note: value.note,
    }) : await db.rpc('save_ingredient_recipe', {
      p_actor: actor.id, p_product: value.id, p_lines: value.lines, p_previous: value.previous,
    })
    if (error) throw error
    return NextResponse.json({ success: true })
  } catch (error) { return inventoryError(error) }
}
