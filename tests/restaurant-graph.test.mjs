import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'
import { validateRestaurantGraph } from '../lib/operations/graph.mjs'

let db, fixture
const scalar = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0]
const source = () => scalar('select public.restaurant_graph_source()')
const query = (kind, id = null) => scalar('select public.restaurant_graph_query($1,$2,$3)', [fixture.admin, kind, id])
const publish = (candidate, report) => scalar('select public.restaurant_graph_publish($1,$2,$3)',
  [JSON.stringify(candidate), report.triples, JSON.stringify(report.issues)])
before(async () => { db = await createOperationsDatabase(); fixture = await seedOperationsScenario(db) })
after(async () => { await db?.close() })

test('validated graph supports ingredient and shared-menu queries and expires across edits', async () => {
  const first = await source()
  const report = await validateRestaurantGraph(first)
  assert.deepEqual(report.issues, [])
  assert.match(report.triples, /requiresIngredient/)
  assert.equal(await publish(first, report), true)
  assert.equal(await source(), null)
  assert.equal((await query('ingredients', fixture.burger)).rows[0].quantity_used, 80)
  const question = () => scalar("select public.restaurant_graph_question_facts($1,'What ingredients are required for Fixture burger?')", [fixture.admin])
  assert.match((await question())[0].excerpt, /Shared chicken: 80(?:\.000)? g/)
  assert.equal((await query('sharing', fixture.ingredient)).rows.length, 2)
  await db.query('update public.product_ingredients set quantity_used=91 where product_id=$1', [fixture.burger])
  assert.equal((await query('ingredients', fixture.burger)).state, 'pending')
  assert.deepEqual(await question(), [])
  assert.equal(await publish(first, report), false)
  const next = await source()
  assert.ok(next.revision > first.revision)
  assert.equal(await publish(next, await validateRestaurantGraph(next)), true)
  assert.equal((await query('ingredients', fixture.burger)).rows[0].quantity_used, 91)
})

test('SHACL rejects a relationship without its target and quarantines that revision', async () => {
  await db.query('update public.products set is_available=false where id=$1', [fixture.pizza])
  const candidate = await source()
  const malformed = { ...candidate, ingredients: [] }
  const report = await validateRestaurantGraph(malformed)
  assert.equal(report.triples, null)
  assert.ok(report.issues.some(issue => issue.field === 'requiresIngredient'))
  assert.equal(await publish(malformed, report), true)
  assert.equal((await query('status')).state, 'rejected')
  assert.deepEqual((await query('sharing', fixture.ingredient)).rows, [])
  await db.query('update public.ingredients set name=name where id=$1', [fixture.ingredient])
  const corrected = await source()
  assert.equal(await publish(corrected, await validateRestaurantGraph(corrected)), true)
  assert.equal((await query('sharing', fixture.ingredient)).rows.length, 1)
})

test('approved document facts are validated separately from operational recipes and disappear after archival', async () => {
  const document = randomUUID()
  const text = 'Fixture burger uses 500 g of shared chicken.'
  const bytes = Buffer.from(text)
  const command = input => scalar('select public.review_document_action($1,$2)', [fixture.admin, { ...input, document }])
  await scalar('select public.review_document_add($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)', [fixture.admin, document,
    'Fixture recipe guidance', 'inventory', 'txt', createHash('sha256').update(bytes).digest('hex'), bytes,
    JSON.stringify([{ anchor: 'Line 1', text }]),
    JSON.stringify([{ anchor: 'Line 1', product: 'Fixture burger', ingredient: 'Shared chicken', quantity: 500, unit: 'g' }]), []])
  assert.deepEqual((await source()).reviewed_recipe_facts, [])
  const candidate = await scalar('select id from public.review_document_candidates where document_id=$1', [document])
  await command({ action: 'approve_candidate', candidate, product_id: fixture.burger, ingredient_id: fixture.ingredient })
  assert.deepEqual((await source()).reviewed_recipe_facts, [])
  await command({ action: 'publish' })
  const approved = await source()
  assert.equal(approved.reviewed_recipe_facts[0].normalized_quantity, 500)
  assert.equal(approved.recipes.find(row => row.product_id === fixture.burger).quantity_used, 91)
  assert.equal(Object.hasOwn(approved.reviewed_documents[0], 'original'), false)
  const validation = await validateRestaurantGraph(approved)
  assert.deepEqual(validation.issues, [])
  assert.match(validation.triples, /accordingToDocument/)
  const invalid = await validateRestaurantGraph({ ...approved, reviewed_documents: [] })
  assert.ok(invalid.issues.some(issue => issue.field === 'accordingToDocument'))
  await command({ action: 'archive' })
  assert.deepEqual((await source()).reviewed_recipe_facts, [])
})
