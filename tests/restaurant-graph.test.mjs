import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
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
