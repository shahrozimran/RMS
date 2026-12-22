import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

let db, fixture, supplier, offer, catalog
const scalar = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0]
const change = (input, actor = fixture.admin) => scalar('select public.procurement_change($1,$2)', [actor, JSON.stringify(input)])
const workspace = () => scalar('select public.procurement_workspace($1)', [fixture.admin])
const draft = (packs, id = randomUUID()) => change({ action: 'draft', id, supplier_id: supplier, lines: [{ offer_id: offer, packs }] })

before(async () => {
  db = await createOperationsDatabase()
  fixture = await seedOperationsScenario(db)
  supplier = await change({ action: 'supplier', name: 'Fixture supplier' })
  catalog = { action: 'offer', supplier_id: supplier, ingredient_id: fixture.ingredient, supplier_code: 'CH-5',
    units_per_pack: 500, pack_price_cents: 300, currency: 'USD', min_packs: 3, pack_multiple: 2, lead_days: 3 }
  offer = await change(catalog)
})
after(async () => { await db?.close() })

test('reorder suggestions account for lead days, minimum packs and outstanding deliveries', async () => {
  await change({ action: 'policy', ingredient_id: fixture.ingredient, preferred_offer: offer,
    safety_quantity: 1600, target_quantity: 2100, daily_demand: 200 })
  const suggestion = (await workspace()).suggestions.find(row => row.offer_id === offer)
  assert.equal(suggestion.packs, 4)
  assert.equal(suggestion.lead_days, 3)
  await assert.rejects(draft(3), /pack size/)
  const purchase = await draft(4)
  await draft(4, purchase)
  await change({ action: 'approve', purchase_id: purchase })
  assert.equal((await workspace()).suggestions.some(row => row.offer_id === offer), false)
  for (const date of ['current_date+4', 'current_date-1', 'NULL']) {
    await db.query(`update public.purchase_orders set expected_on=${date} where id=$1`, [purchase])
    const late = (await workspace()).suggestions.find(row => row.offer_id === offer)
    assert.equal(late.inbound, 0)
    assert.equal(late.inbound_unconfirmed, 2000)
    assert.equal(late.packs, 4)
  }
  await change({ action: 'cancel', purchase_id: purchase, note: 'Supplier cancelled this delivery' })
  assert.equal((await workspace()).suggestions.find(row => row.offer_id === offer).inbound, 0)
})

test('an offer revision invalidates the old draft and receipts add stock once', async () => {
  const obsolete = await draft(4)
  await change({ ...catalog, id: offer, revision: 1, pack_price_cents: 500 })
  await assert.rejects(change({ action: 'approve', purchase_id: obsolete }), /terms changed/)
  const purchase = await draft(4)
  const line = (await workspace()).purchases.find(row => row.id === purchase).lines[0]
  const delivery = { action: 'receive', id: randomUUID(), purchase_id: purchase, line_id: line.id, packs: 1, batch: 'TEST-1' }
  await assert.rejects(change(delivery), /Approve this purchase/)
  await change({ action: 'approve', purchase_id: purchase })
  await change(delivery)
  await change(delivery)
  assert.equal((await workspace()).purchases.find(row => row.id === purchase).status, 'partial')
  await assert.rejects(change({ ...delivery, packs: 2 }), /already recorded/)
  await assert.rejects(change({ ...delivery, id: randomUUID(), packs: 4 }), /delivery quantity/)
  await change({ ...delivery, id: randomUUID(), packs: 3 })
  assert.equal((await workspace()).purchases.find(row => row.id === purchase).status, 'received')
  assert.equal(Number(await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])), 4000)
  assert.equal(await scalar('select count(*)::int from public.stock_transactions where reference_id=$1', [purchase]), 2)
  await assert.rejects(change({ action: 'supplier', name: 'Unauthorized' }, fixture.waiter), /denied|required|Forbidden/i)
})

test('recipe estimates require recent purchase prices in the restaurant currency', async () => {
  const costs = (actor = fixture.admin) => scalar('select public.inventory_costs($1)', [actor])
  const pizza = async () => (await costs()).recipes.find(row => row.id === fixture.pizza)
  assert.equal((await costs()).purchases.length, 2)
  assert.equal((await pizza()).cost, 1.2)
  await assert.rejects(costs(fixture.waiter), /Permission|Administrator/)
  const extra = await scalar('select id from public.modifiers where product_id=$1', [fixture.pizza])
  const estimate = (size = null, extras = []) => scalar('select public.inventory_serving_cost($1,$2,$3,$4)', [fixture.admin,fixture.pizza,size,extras])
  const saveYield = (actor, percent, before) => scalar('select public.save_recipe_cost_yield($1,$2,$3,$4)', [actor,fixture.pizza,percent,before])
  assert.equal((await estimate()).cost, 1.2)
  assert.equal((await estimate('Large')).unknownSize, true)
  assert.equal((await estimate('Large',[extra])).cost, null)
  await assert.rejects(saveYield(fixture.waiter,80,null), /Permission|Administrator/)
  await saveYield(fixture.admin,80,null)
  await assert.rejects(saveYield(fixture.admin,60,null), /yield changed/)
  await scalar('select public.save_recipe_options($1,$2,0,$3)', [fixture.admin,fixture.pizza,{
    variants:{Large:{[fixture.ingredient]:200}},modifiers:{[extra]:{[fixture.ingredient]:40}},
  }])
  const configured = await estimate('Large',[extra])
  assert.equal(configured.cost, 3)
  assert.equal(configured.yield, 80)
  await assert.rejects(estimate('Large',[extra,extra]), /different extras/)
  assert.equal(Number(await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])), 4000)
  await db.exec("update public.purchase_receipts set recorded_at=now()-interval '31 days'")
  assert.equal((await pizza()).cost, null)
  assert.equal((await pizza()).stale, 1)
  assert.equal((await estimate('Large',[extra])).cost, null)
  await db.exec("update public.purchase_orders set currency='EUR' where status='received'")
  const foreign = await costs()
  assert.equal(foreign.recipes.find(row => row.id === fixture.pizza).missing, 1)
  assert.equal(foreign.purchases[0].currency, 'EUR')
})

test('purchasing suggestions with unknown supplier lead times do not recommend pack counts', async () => {
  await db.query('update public.ingredients set quantity_available=200 where id=$1', [fixture.ingredient])
  await db.query('update public.supplier_offers set lead_days=null where id=$1', [offer])
  const row = (await workspace()).suggestions.find(item => item.offer_id === offer)
  assert.equal(row.lead_days, null)
  assert.equal(row.packs, null)
})
