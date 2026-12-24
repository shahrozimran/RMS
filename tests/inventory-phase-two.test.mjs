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

test('option recipes are authorized, frozen on confirmation and accounted for in prepared waste', async () => {
  const scalar = async (sql, args) => Object.values((await db.query(sql, args)).rows[0])[0]
  const { admin, waiter, ingredient, pizza, burger } = fixture
  const addon = await scalar('select id from public.modifiers where product_id=$1', [pizza])
  const options = (size, extra) => ({ variants: { Large: { [ingredient]: size } }, modifiers: { [addon]: { [ingredient]: extra } } })
  const publish = (actor, version, config) => scalar('select public.save_recipe_options($1,$2,$3,$4)', [actor, pizza, version, config])
  const count = async () => Number(await scalar('select quantity_available from public.ingredients where id=$1', [ingredient]))
  const save = (quantity, modifiers, id = null, shared = []) => scalar('select public.save_order($1,$2,$3,$4)', [waiter,
    { order_type: 'takeaway', items: [{ product_id: pizza, quantity, variant_label: 'Large', selected_modifiers: modifiers }, ...shared] }, id, 'staff'])
  const startStock = await count()
  await assert.rejects(publish(waiter, 0, options(200, 25)), /Permission|Administrator/)
  assert.equal(await publish(admin, 0, options(200, 25)), 1)
  await assert.rejects(publish(admin, 0, options(300, 25)), /recipe changed/)
  const checked = await scalar('select public.recipe_options_workspace($1,$2)', [admin, pizza])
  assert.deepEqual(checked.options, options(200, 25))
  const selected = [{ id: addon }]
  const order = await save(2, selected, null, [{ product_id: burger, quantity: 1 }])
  assert.equal(await count(), startStock - 530)
  assert.equal(await publish(admin, 1, options(250, -10)), 2)
  await save(3, selected, order.id)
  assert.equal(await count(), startStock - 675)
  const unprepared = await save(1, selected)
  assert.equal(await count(), startStock - 915)
  await scalar('select public.void_order($1,$2,$3)', [unprepared.id, 'Cancelled before prep', admin])
  assert.equal(await count(), startStock - 675)
  const ticket = (await scalar('select public.kitchen_workspace($1)', [admin])).tickets.find(t => t.order_id === order.id)
  await db.query("select public.kitchen_advance_ticket($1,$2,$3,'start')", [admin, ticket.id, ticket.version])
  await db.query('select public.void_order($1,$2,$3)', [order.id, 'Cancelled after prep', admin])
  assert.equal(await count(), startStock - 675)
  assert.equal(Number(await scalar('select quantity from public.prepared_order_waste where order_id=$1 and ingredient_id=$2', [order.id, ingredient])), 675)
  assert.equal(await publish(admin, 2, options(200, -201)), 3)
  await assert.rejects(save(1, selected), /remove more than the recipe contains/)
  assert.equal(await count(), startStock - 675)
  await db.exec('set role authenticated')
  try { await assert.rejects(db.query('select * from public.recipe_option_versions'), /permission denied/) }
  finally { await db.exec('reset role') }
})

test('POS alternatives account for stock shared with the remaining basket and keep manual confirmation', async () => {
  const scalar = async (sql, args) => Object.values((await db.query(sql, args)).rows[0])[0]
  const { waiter, pizza, burger, ingredient } = fixture
  const category = await scalar("insert into public.categories(name) values('Stock alternatives fixture') returning id")
  await db.query('update public.products set category_id=$1 where id in ($2,$3)', [category,pizza,burger])
  const alternate = await scalar("insert into public.products(name,base_price,category_id) values('Tracked alternative',12,$1) returning id", [category])
  const unknown = await scalar("insert into public.products(name,base_price,category_id) values('Missing recipe',9,$1) returning id", [category])
  const query = (product, quantity, remaining) => scalar('select public.pos_stock_alternatives($1,$2,$3,$4)', [waiter,product,quantity,JSON.stringify(remaining)])
  await db.query('insert into public.product_ingredients(product_id,ingredient_id,quantity_used) values($1,$2,80)', [alternate,ingredient])
  await db.query('update public.ingredients set quantity_available=150 where id=$1', [ingredient])
  assert.deepEqual((await query(burger,1,[])).map(row=>row.id),[alternate])
  assert.deepEqual(await query(burger,1,[{product_id:burger,quantity:1}]),[])
  assert.deepEqual(await query(burger,1,[{product_id:unknown,quantity:1}]),[])
  assert.deepEqual(await query(burger,1,[{product_id:pizza,quantity:1,variant_label:'Large'}]),[])
  assert.equal(Number(await scalar('select quantity_available from public.ingredients where id=$1',[ingredient])),150)
  await db.exec('set role authenticated')
  try { await assert.rejects(query(burger,1,[]),/permission denied/) }
  finally { await db.exec('reset role') }
})

test('configured alternatives use frozen edit recipes and credit stock already held by the authorized order', async () => {
  const scalar = async (sql, args) => Object.values((await db.query(sql, args)).rows[0])[0]
  const { admin, waiter, pizza, burger, ingredient } = fixture
  const alternate = await scalar("select id from public.products where name='Tracked alternative'")
  const modifier = await scalar('select id from public.modifiers where product_id=$1', [pizza])
  await db.query('update public.ingredients set quantity_available=100 where id=$1', [ingredient])
  const order = await scalar('select public.save_order($1,$2,$3,$4)', [waiter, {
    order_type: 'takeaway', items: [{ product_id: burger, quantity: 1 }],
  }, null, 'staff'])
  const check = (actor, id, lines) => scalar('select public.pos_configured_alternatives($1,$2,1,$3,$4)', [actor,burger,JSON.stringify(lines),id])
  assert.deepEqual(await check(waiter,null,[]),[])
  assert.deepEqual((await check(waiter,order.id,[])).map(row=>row.id),[alternate])
  const other = await scalar("insert into public.users(name,username,role_id,password_hash) values('Alternative check staff','other_stock_staff',3,'fixture') returning id")
  await assert.rejects(check(other,order.id,[]),/Order not found/)
  await db.query('update public.ingredients set quantity_available=300 where id=$1', [ingredient])
  const options = version => scalar('select public.save_recipe_options($1,$2,$3,$4)', [admin,pizza,version,{
    variants:{Large:{[ingredient]:180}},modifiers:{[modifier]:{[ingredient]:25}},
  }])
  await options(3)
  const choices = await check(waiter,order.id,[{product_id:pizza,quantity:1,variant_label:'Large',selected_modifiers:[{id:modifier}]}])
  assert.deepEqual(choices.map(row=>row.id),[alternate])
  assert.ok((await check(waiter,order.id,[])).some(row=>row.id===pizza && row.variant==='Large'))
  assert.equal(Number(await scalar('select quantity_available from public.ingredients where id=$1',[ingredient])),300)
  const pizzaOrder = await scalar('select public.save_order($1,$2,$3,$4)', [waiter, {
    order_type: 'takeaway', items: [{product_id:pizza,quantity:1,variant_label:'Large',selected_modifiers:[{id:modifier}]}],
  }, null, 'staff'])
  await scalar('select public.save_recipe_options($1,$2,4,$3)', [admin,pizza,{
    variants:{Large:{[ingredient]:280}},modifiers:{[modifier]:{[ingredient]:25}},
  }])
  const frozen = await check(waiter,pizzaOrder.id,[{product_id:pizza,quantity:1,variant_label:'Large',selected_modifiers:[{id:modifier}]}])
  assert.deepEqual(frozen.map(row=>row.id),[alternate], 'retained lines must use the confirmed recipe instead of the newly published size')
})
