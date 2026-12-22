import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

let db, fixture
const scalar = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0]
const view = (order, actor = fixture.waiter) => scalar('select public.guest_bill_view($1,$2)', [actor, order])
const create = (order, id, version, mode, count, items = [], code = null) => scalar(
  'select public.create_guest_bill_plan($1,$2,$3,$4,$5,$6,$7,$8)', [fixture.waiter, order, id, version, mode, count, JSON.stringify(items), code])
const settle = (order, bill, key, payments) => scalar('select public.settle_guest_bill($1,$2,$3,$4,$5)',
  [fixture.waiter, order, bill, key, JSON.stringify(payments)])

async function setup() {
  const order = await scalar('select public.save_order($1,$2)', [fixture.waiter, JSON.stringify({
    order_type: 'takeaway', items: [{ product_id: fixture.burger, quantity: 3 }],
  })])
  return { order: order.id, version: (await view(order.id)).version,
    item: await scalar('select id from public.order_items where order_id=$1', [order.id]) }
}

before(async () => {
  db = await createOperationsDatabase()
  fixture = await seedOperationsScenario(db)
  await db.exec("update public.system_settings set value='{" + '"type":"flat","value":0.05' + "}' where key='service_charge'")
  await db.exec("insert into public.discounts(code,type,value,max_uses) values('BILLTEST','flat',.08,1)")
})
after(async () => { await db?.close() })

test('equal shares reconcile all components to the cent', async () => {
  const { order, version } = await setup()
  const id = randomUUID()
  const original = await create(order, id, version, 'equal', 7, [], 'BILLTEST')
  const bills = original.plan.bills
  const sum = field => bills.reduce((total, bill) => total + bill[field], 0)
  assert.equal(sum('subtotal_cents'), 2400)
  assert.equal(sum('service_cents'), 5)
  assert.equal(sum('discount_cents'), 8)
  const amounts = bills.map(bill => bill.due_cents)
  assert.ok(Math.max(...amounts) - Math.min(...amounts) <= 1)
  assert.deepEqual(await create(order, id, version, 'equal', 7, [], 'BILLTEST'), original)
  assert.equal(await scalar("select times_used from public.discounts where code='BILLTEST'"), 1)
  await scalar('select public.cancel_guest_bill_plan($1,$2,$3)', [fixture.waiter, order, id])
  assert.equal(await scalar("select times_used from public.discounts where code='BILLTEST'"), 0)
  assert.equal((await view(order)).plan, null)
})

test('partial settlement refuses over-allocation, stale revisions and duplicate payments', async () => {
  const { order, item, version } = await setup()
  const id = randomUUID()
  const items = [{ item_id: item, guest: 1, quantity: 1 }, { item_id: item, guest: 2, quantity: 2 }]
  await assert.rejects(create(order, id, version - 1, 'items', 2, items), /order changed/)
  await assert.rejects(create(order, id, version, 'items', 2, [...items, items[0]]), /item quantity once/)
  const { plan: { bills: [first, second] } } = await create(order, id, version, 'items', 2, items)
  assert.equal(first.items[0].quantity, 1)
  assert.equal(second.items[0].quantity, 2)
  await assert.rejects(db.query('update public.order_items set quantity=10 where id=$1', [item]), /Cancel the unpaid split/)
  await assert.rejects(scalar("select public.settle_order($1,$2,'[{\"method\":\"cash\",\"amount\":24.05,\"cash_tendered\":30}]')",
    [fixture.waiter, order]), /split checkout/)
  const key = randomUUID()
  const payment = [{ method: 'cash', amount: first.due_cents / 100, cash_tendered: 20 }]
  const stock = await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])
  assert.equal((await settle(order, first.id, key, payment)).order_status, 'billed')
  await settle(order, first.id, key, payment)
  await assert.rejects(settle(order, first.id, randomUUID(), payment), /already settled/)
  await assert.rejects(scalar('select public.cancel_guest_bill_plan($1,$2,$3)', [fixture.waiter, order, id]), /already settled/)
  assert.equal((await settle(order, second.id, randomUUID(), [{ method: 'cash', amount: second.due_cents / 100, cash_tendered: 30 }])).order_status, 'paid')
  assert.equal(await scalar('select count(*)::int from public.payments where order_id=$1', [order]), 2)
  assert.equal(await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient]), stock)
})
