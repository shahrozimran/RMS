import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { readFile, readdir } from 'node:fs/promises'
import pg from 'pg'

// Refuse any remote database, even when a Supabase connection is in the environment.
const database = new URL(process.env.RMS_TEST_DATABASE_URL)
assert.ok(['127.0.0.1', 'localhost'].includes(database.hostname))
assert.match(database.pathname, /^\/rms_test_[a-z0-9_]+$/)
const pool = new pg.Pool({ connectionString: database.href, max: 16, statement_timeout: 12000, application_name: 'rms-native-verification' })
const scalar = async (client, sql, args = []) => Object.values((await client.query(sql, args)).rows[0])[0]

async function compete(sql, first, second, conflict) {
  const a = await pool.connect(), b = await pool.connect()
  try {
    await a.query('BEGIN')
    const won = await scalar(a, sql, first)
    const otherPid = await scalar(b, 'SELECT pg_backend_pid()')
    const pending = scalar(b, sql, second).then(value => ({ value }), error => ({ error }))
    let blocked = false
    for (let i = 0; i < 50 && !blocked; i++) {
      blocked = await scalar(pool, "SELECT wait_event_type='Lock' FROM pg_stat_activity WHERE pid=$1", [otherPid])
      if (!blocked) await new Promise(resolve => setTimeout(resolve, 40))
    }
    assert.ok(blocked, 'the competing transaction waited for the held database lock')
    await a.query('COMMIT')
    const loser = await pending
    assert.match(loser.error?.message ?? '', conflict)
    return won
  } finally {
    await a.query('ROLLBACK')
    a.release()
    b.release()
  }
}

try {
  const fresh = await scalar(pool, "SELECT to_regclass('public.orders') IS NULL")
  assert.ok(fresh, 'native PostgreSQL suite requires a fresh disposable database')
  await pool.query(await readFile('tests/helpers/supabase-fixture.sql', 'utf8'))
  for (const file of (await readdir('supabase/migrations')).filter(name => name.endsWith('.sql')).sort()) {
    await pool.query(await readFile(`supabase/migrations/${file}`, 'utf8'))
    if (/^(001|010)_/.test(file)) await pool.query('GRANT ALL ON ALL TABLES IN SCHEMA public TO anon,authenticated,service_role; GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO anon,authenticated,service_role')
  }

  const actor = await scalar(pool, "INSERT INTO public.users(name,username,role_id,password_hash) VALUES('Verification waiter','verify_waiter',3,'fixture') RETURNING id")
  const ingredient = await scalar(pool, "INSERT INTO public.ingredients(name,unit,quantity_available) VALUES('Verification buns','pcs',1) RETURNING id")
  const burgers = []
  for (const name of ['Verification burger', 'Verification sandwich']) {
    const product = await scalar(pool, 'INSERT INTO public.products(name,base_price) VALUES($1,10) RETURNING id', [name])
    await pool.query('INSERT INTO public.product_ingredients(product_id,ingredient_id,quantity_used) VALUES($1,$2,1)', [product, ingredient])
    burgers.push(JSON.stringify({ order_type: 'takeaway', items: [{ product_id: product, quantity: 1 }] }))
  }
  const order = await compete('SELECT public.save_order($1,$2)', [actor, burgers[0]], [actor, burgers[1]], /Insufficient ingredient stock/)
  assert.equal(Number(await scalar(pool, 'SELECT quantity_available FROM public.ingredients WHERE id=$1', [ingredient])), 0)
  assert.equal(await scalar(pool, "SELECT count(*)::int FROM public.orders WHERE staff_id=$1 AND status='active'", [actor]), 1)

  const bill = await scalar(pool, 'SELECT public.guest_bill_view($1,$2)', [actor, order.id])
  const plan = await compete("SELECT public.create_guest_bill_plan($1,$2,$3,$4,'equal',2,'[]')",
    [actor, order.id, randomUUID(), bill.version], [actor, order.id, randomUUID(), bill.version], /already has guest bills/)
  const first = plan.plan.bills[0]
  const checkout = key => [actor, order.id, first.id, key, JSON.stringify([{ method: 'cash', amount: first.due_cents / 100, cash_tendered: first.due_cents / 100 }])]
  await compete('SELECT public.settle_guest_bill($1,$2,$3,$4,$5)', checkout(randomUUID()), checkout(randomUUID()), /already settled/)
  assert.equal(await scalar(pool, 'SELECT count(*)::int FROM public.payments WHERE order_id=$1', [order.id]), 1)

  const table = await scalar(pool, "INSERT INTO public.tables(table_number,capacity,section) VALUES('Native verification',4,'Fixture dining') RETURNING id")
  const waiting = [randomUUID(), randomUUID()]
  for (const id of waiting) await pool.query("SELECT public.floor_add_party($1,$2,2,'Fixture dining')", [actor, id])
  await compete("SELECT public.floor_party_action($1,$2,'seat',$3)", [actor, waiting[0], table], [actor, waiting[1], table], /no longer available/)
  assert.equal(await scalar(pool, 'SELECT count(*)::int FROM public.floor_sessions WHERE table_id=$1 AND departed_at IS NULL', [table]), 1)
  const target = await scalar(pool, "INSERT INTO public.tables(table_number,capacity) VALUES('Native move',4) RETURNING id")
  const dish = await scalar(pool, "INSERT INTO public.products(name,base_price) VALUES('Verification transfer',5) RETURNING id")
  const transfer = await scalar(pool, 'SELECT public.save_order($1,$2)', [actor,
    { order_type: 'dine_in', table_id: table, items: [{ product_id: dish, quantity: 1 }] }])
  const transferBill = await scalar(pool, 'SELECT public.guest_bill_view($1,$2)', [actor, transfer.id])
  const split = await scalar(pool, "SELECT public.create_guest_bill_plan($1,$2,$3,$4,'equal',2,'[]')",
    [actor, transfer.id, randomUUID(), transferBill.version])
  const [paidShare, pendingShare] = split.plan.bills
  const settleTransferShare = share => scalar(pool, 'SELECT public.settle_guest_bill($1,$2,$3,$4,$5)', [
    actor, transfer.id, share.id, randomUUID(),
    JSON.stringify([{ method: 'cash', amount: share.due_cents / 100, cash_tendered: share.due_cents / 100 }]),
  ])
  await settleTransferShare(paidShare)
  const checkoutLock = await pool.connect()
  try {
    await checkoutLock.query('BEGIN')
    await checkoutLock.query('SELECT id FROM public.orders WHERE id=$1 FOR UPDATE', [transfer.id])
    await assert.rejects(scalar(pool, "SELECT public.floor_party_action($1,$2,'move',$3)", [actor, waiting[0], target]),
      error => error.code === '55P03')
    assert.equal(await scalar(checkoutLock, 'SELECT table_id FROM public.orders WHERE id=$1', [transfer.id]), table)
  } finally {
    await checkoutLock.query('ROLLBACK')
    checkoutLock.release()
  }
  await scalar(pool, "SELECT public.floor_party_action($1,$2,'move',$3)", [actor, waiting[0], target])
  assert.equal(await scalar(pool, 'SELECT table_id FROM public.orders WHERE id=$1', [transfer.id]), target)
  assert.equal((await settleTransferShare(pendingShare)).order_status,'paid')
  assert.equal(await scalar(pool, 'SELECT count(*)::int FROM public.payments WHERE order_id=$1', [transfer.id]), 2)

  // Two staff screens may confirm the same QR request. Check the transaction
  // boundary and stock ledger, including the second request after the lock clears.
  const qrTable = await scalar(pool, "INSERT INTO public.tables(table_number,capacity) VALUES('Native QR',4) RETURNING id")
  const qrToken = await scalar(pool, 'SELECT qr_token FROM public.tables WHERE id=$1', [qrTable])
  const qrDish = await scalar(pool, "INSERT INTO public.products(name,base_price) VALUES('QR stock fixture',5) RETURNING id")
  const qrStock = await scalar(pool, "INSERT INTO public.ingredients(name,unit,quantity_available) VALUES('QR verification buns','pcs',3) RETURNING id")
  await pool.query('INSERT INTO public.product_ingredients(product_id,ingredient_id,quantity_used) VALUES($1,$2,1)', [qrDish,qrStock])
  const qrParty = randomUUID()
  await pool.query('SELECT public.floor_add_party($1,$2,2,null)', [actor,qrParty])
  await pool.query("SELECT public.floor_party_action($1,$2,'seat',$3)", [actor,qrParty,qrTable])
  const qr = await scalar(pool, "SELECT public.submit_qr_order($1,'Verification guest',$2)", [qrToken,JSON.stringify([{product_id:qrDish,quantity:1}])])
  const confirmed = await compete('SELECT public.process_qr_order($1,$2,true)', [actor,qr.id], [actor,qr.id], /already processed/)
  assert.equal(confirmed.table_id,qrTable)
  assert.equal(await scalar(pool, 'SELECT confirmed_order_id FROM public.qr_pending_orders WHERE id=$1', [qr.id]),confirmed.id)
  assert.equal(Number(await scalar(pool, 'SELECT quantity_available FROM public.ingredients WHERE id=$1', [qrStock])),2)
  assert.equal(await scalar(pool, "SELECT count(*)::int FROM public.stock_transactions WHERE reference_id=$1 AND type='deduction'", [confirmed.id]),1)

  const stationCount = 8
  const busyStock = await scalar(pool, "INSERT INTO public.ingredients(name,unit,quantity_available) VALUES('Checkout test stock','pcs',$1) RETURNING id", [stationCount])
  const busyDish = await scalar(pool, "INSERT INTO public.products(name,base_price,tax_rate) VALUES('Checkout test dish',7.50,0) RETURNING id")
  await pool.query('INSERT INTO public.product_ingredients(product_id,ingredient_id,quantity_used) VALUES($1,$2,1)', [busyDish, busyStock])
  const stationOrders = await Promise.all(Array.from({ length: stationCount }, async (_, index) => {
    const waiter = await scalar(pool, 'INSERT INTO public.users(name,username,role_id) VALUES($1,$2,3) RETURNING id',
      [`Checkout station ${index + 1}`, `verify_station_${index + 1}`])
    const active = await scalar(pool, 'SELECT public.save_order($1,$2)', [waiter, {
      order_type: 'takeaway', items: [{ product_id: busyDish, quantity: 1 }],
    }])
    return { waiter, ...active }
  }))
  const started = performance.now()
  const checkouts = await Promise.all(stationOrders.map(async ({ waiter, id, total }) => {
    const payment = [{ method: 'cash', amount: total, cash_tendered: total }]
    const settle = () => scalar(pool, 'SELECT public.settle_order($1,$2,$3)', [waiter, id, JSON.stringify(payment)])
    const attempts = await Promise.allSettled([settle(), settle()])
    assert.equal(attempts.filter(attempt => attempt.status === 'fulfilled').length, 1)
    const rejected = attempts.find(attempt => attempt.status === 'rejected')
    assert.match(rejected.reason.message, /already closed|already settled/i)
    const receipt = await scalar(pool, `SELECT jsonb_build_object('status',o.status,'paid',sum(p.amount),'payments',count(p.id))
      FROM public.orders o JOIN public.payments p ON p.order_id=o.id AND p.status='completed' WHERE o.id=$1 GROUP BY o.id`, [id])
    assert.deepEqual(receipt, { status: 'paid', paid: total, payments: 1 })
    return receipt
  }))
  assert.equal(checkouts.length, stationCount)
  assert.equal(Number(await scalar(pool, 'SELECT quantity_available FROM public.ingredients WHERE id=$1', [busyStock])), 0)
  assert.equal(await scalar(pool, "SELECT count(*)::int FROM public.stock_transactions WHERE ingredient_id=$1 AND type='deduction'", [busyStock]), stationCount)
  console.log(`${stationCount} checkout stations completed ${stationCount * 2} concurrent payment attempts in ${Math.round(performance.now() - started)} ms with exactly one payment per check.`)
  console.log('Native PostgreSQL verified shared stock, checkout races, concurrent seating, split-check transfers and duplicate QR confirmation.')
} finally { await pool.end() }
