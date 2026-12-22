import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'
import { checkProduction, inStockUnits } from '../lib/inventory/production.ts'

let db, fixture
before(async () => { db = await createOperationsDatabase(); fixture = await seedOperationsScenario(db) })
after(async () => { await db?.close() })

test('recipe amounts convert exactly between compatible units and reject rounded or mismatched quantities', () => {
  assert.equal(inStockUnits('0.12', 'kg', 'g'), 120)
  assert.equal(inStockUnits('1000', 'g', 'kg'), 1)
  assert.equal(inStockUnits('0.123456', 'L', 'mL'), 123.456)
  assert.equal(inStockUnits('0.1', 'g', 'kg'), null)
  assert.equal(inStockUnits('12', 'mL', 'g'), null)
  assert.equal(inStockUnits('4', 'unit', 'unit'), 4)
})

test('mixed production adds shared ingredients before comparing stock', () => {
  const chicken = { id: 'chicken', quantity_available: 480 }
  const pizza = { name: 'Pizza', recipe: { chicken: 120 } }
  const burger = { name: 'Burger', recipe: { chicken: 80 } }
  const shortage = checkProduction([chicken], [{ product: pizza, count: 3 }, { product: burger, count: 2 }])
  assert.equal(shortage.fits, false)
  assert.equal(shortage.lines[0].needed, 520)
  assert.equal(shortage.lines[0].missing, 40)
  assert.equal(checkProduction([chicken], [{ product: pizza, count: 2 }, { product: burger, count: 3 }]).fits, true)
  const unknown = checkProduction([chicken], [{ product: { name: 'Soup', recipe: {} }, count: 1 }, { product: pizza, count: 2 }])
  assert.equal(unknown.fits, false)
  assert.deepEqual(unknown.unknown, ['Soup'])
})

test('waste writes one signed stock movement and a cost snapshot, including on retry', async () => {
  await db.query('update public.ingredients set cost_per_unit=0.25 where id=$1', [fixture.ingredient])
  const id = randomUUID()
  const args = [fixture.admin, fixture.ingredient, 75, 'spoiled', 'Staging fixture', id]
  const sql = 'select public.record_ingredient_waste($1,$2,$3,$4,$5,$6) as id'
  assert.equal((await db.query(sql, args)).rows[0].id, id)
  assert.equal((await db.query(sql, args)).rows[0].id, id)
  const actual = (await db.query('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])).rows[0]
  assert.equal(Number(actual.quantity_available), 1925)
  const movement = (await db.query('select quantity,type from public.stock_transactions where id=$1', [id])).rows[0]
  assert.equal(Number(movement.quantity), -75)
  assert.equal(movement.type, 'adjustment')
  const result = (await db.query('select public.inventory_workspace_with_waste($1) as data', [fixture.admin])).rows[0].data
  assert.equal(result.waste[0].reason, 'spoiled')
  assert.equal(result.waste[0].unit_cost, 0.25)
  await assert.rejects(db.query(sql, [...args.slice(0, 2), 90, ...args.slice(3)]), /already used/)
  await assert.rejects(db.query(sql, [fixture.admin, fixture.ingredient, 3000, 'spoiled', '', randomUUID()]), /exceed/)
  await assert.rejects(db.query(sql, [fixture.waiter, fixture.ingredient, 1, 'spoiled', '', randomUUID()]), /Permission|Administrator/)
  await db.exec('set role authenticated')
  try { await assert.rejects(db.query('select * from public.ingredient_waste'), /permission denied/) }
  finally { await db.exec('reset role') }
})
