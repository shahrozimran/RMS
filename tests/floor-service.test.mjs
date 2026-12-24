import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'
import { seatingOptions } from '../lib/floor/types.ts'

let db, fixture, tableA, tableB, tableSmall
const scalar=async(sql,args=[])=>Object.values((await db.query(sql,args)).rows[0])[0]
const partyAction=(party,action,table=null)=>scalar('select public.floor_party_action($1,$2,$3,$4)',[fixture.waiter,party,action,table])
const tableStatus=id=>scalar('select status from public.tables where id=$1',[id])
const floor=()=>scalar('select public.floor_workspace($1)',[fixture.waiter])
const cleaning=(session,action)=>scalar('select public.floor_clean_action($1,$2,$3)',[fixture.waiter,session,action])
async function arrive(size, section=null, id=randomUUID()) {
  await scalar('select public.floor_add_party($1,$2,$3,$4)',[fixture.waiter,id,size,section]);return id
}

before(async()=>{
  db=await createOperationsDatabase();fixture=await seedOperationsScenario(db)
  tableA=await scalar("insert into public.tables(table_number,capacity,section) values('A1',4,'Main room') returning id")
  tableB=await scalar("insert into public.tables(table_number,capacity,section) values('B1',6,'Patio') returning id")
  tableSmall=await scalar("insert into public.tables(table_number,capacity,section) values('S1',2,'Main room') returning id")
})
after(async()=>{await db?.close()})

test('waitlist retries, seats, holds and no-shows use explicit boundaries',async()=>{
  const first=await arrive(4,'Main room')
  const second=await arrive(3)
  await arrive(4,'Main room',first)
  await assert.rejects(arrive(5,'Main room',first),/different details/)
  assert.equal((await floor()).waitlist.filter(item=>item.id===first).length,1)
  await assert.rejects(partyAction(first,'seat',tableSmall),/not enough seats/)
  await partyAction(first,'hold',tableA)
  assert.equal(await tableStatus(tableA),'reserved')
  await assert.rejects(partyAction(second,'seat',tableA),/no longer available/)
  await assert.rejects(scalar("select public.mutate_table($1,$2,'free')",[fixture.admin,tableA]),/Release this party hold/)
  await partyAction(first,'no_show')
  assert.equal(await tableStatus(tableA),'free')
  assert.equal(await scalar('select status from public.floor_parties where id=$1',[first]),'no_show')
  await partyAction(second,'cancel')
})

test('payment leaves a party seated, departure queues cleaning, and only completion reopens the table',async()=>{
  await scalar('select public.floor_set_section_owner($1,$2,$3)',[fixture.admin,'Main room',fixture.waiter])
  const party=await arrive(3,'Main room')
  await partyAction(party,'seat',tableA)
  await partyAction(party,'seat',tableA)
  const session=(await floor()).tables.find(table=>table.id===tableA)
  assert.equal(session.owner_name,'Fixture Waiter')
  assert.equal(session.release_by,null)
  assert.equal(await scalar('select count(*)::int from public.floor_sessions where party_id=$1',[party]),1)
  const competitor=await arrive(2)
  await assert.rejects(partyAction(competitor,'seat',tableA),/no longer available/)
  const order=await scalar('select public.save_order($1,$2::jsonb)',[fixture.waiter,JSON.stringify({order_type:'dine_in',table_id:tableA,
    items:[{product_id:fixture.burger,quantity:1}]})])
  await partyAction(party,'service')
  await assert.rejects(partyAction(party,'depart'),/Close the open orders/)
  await scalar('select public.settle_order($1,$2,$3::jsonb,null,0)',[fixture.waiter,order.id,JSON.stringify([{method:'cash',amount:order.total,cash_tendered:order.total}])])
  assert.equal(await tableStatus(tableA),'occupied')
  const paid=(await floor()).tables.find(table=>table.id===tableA)
  assert.equal(paid.payment_logged,true)
  assert.equal(paid.has_open_order,false)
  await assert.rejects(scalar("select public.mutate_table($1,$2,'free')",[fixture.admin,tableA]),/seated party/)
  await partyAction(party,'depart')
  await partyAction(party,'depart')
  assert.equal(await tableStatus(tableA),'cleaning')
  await assert.rejects(partyAction(competitor,'seat',tableA),/no longer available/)
  await assert.rejects(cleaning(session.session_id,'finish'),/Start cleaning first/)
  const task=await scalar('select cleaning_task_id from public.floor_sessions where id=$1',[session.session_id])
  assert.equal(await scalar('select status from public.operations_tasks where id=$1',[task]),'queued')
  await cleaning(session.session_id,'start')
  const staffTasks=await scalar('select public.staff_available_task_workspace($1)',[fixture.waiter])
  const work=staffTasks.tasks.find(item=>item.id===task)
  assert.equal(work.status,'started')
  await scalar("select public.staff_advance_task($1,$2,$3,'complete')",[fixture.waiter,task,work.version])
  assert.equal(await tableStatus(tableA),'free')
  await cleaning(session.session_id,'finish')
  assert.equal(await scalar("select count(*)::int from public.floor_events where session_id=$1 and kind='released'",[session.session_id]),1)
  await partyAction(competitor,'cancel')
})

test('moving a party sends the previous table to cleaning and guarded reads keep QR tokens private',async()=>{
  const party=await arrive(3)
  await partyAction(party,'seat',tableA)
  await partyAction(party,'move',tableB)
  assert.equal(await tableStatus(tableA),'cleaning')
  assert.equal(await tableStatus(tableB),'occupied')
  assert.equal(await scalar('select count(*)::int from public.floor_sessions where party_id=$1 and departed_at is null',[party]),1)
  const result=await floor()
  assert.doesNotMatch(JSON.stringify(result),/qr_token|password_hash|customer_phone/)
  await db.exec('set role authenticated')
  try { await assert.rejects(floor(),/permission denied/);await assert.rejects(db.query('select * from public.floor_sessions'),/permission denied/) }
  finally { await db.exec('reset role') }
})

test('a cashier can start cleaning after clocking in or ending a break', async () => {
  const cashier = await scalar("insert into public.users(name,username,role_id) values('Cleaning cashier','cleaning_cashier',4) returning id")
  const table = await scalar("insert into public.tables(table_number,capacity) values('Shift cleaning',4) returning id")
  const party = await arrive(2)
  await partyAction(party,'seat',table)
  await partyAction(party,'depart')
  const current = async () => (await scalar('select public.floor_workspace($1)',[cashier])).tables.find(row=>row.id===table)
  const {session_id:session} = await current()
  const action = name => scalar('select public.floor_clean_action($1,$2,$3)',[cashier,session,name])
  await assert.rejects(action('start'),/off shift or on break/)
  assert.equal((await current()).cleaning_status,'queued')
  await db.query('insert into public.shifts(staff_id) values($1)',[cashier])
  await scalar('select public.staff_set_task_break($1,true)',[cashier])
  await assert.rejects(action('start'),/off shift or on break/)
  assert.equal((await current()).cleaning_status,'queued')
  await scalar('select public.staff_set_task_break($1,false)',[cashier])
  await action('start')
  assert.equal((await current()).cleaning_status,'started')
  await action('finish')
  assert.equal((await current()).status,'free')
})

test('suggestions exclude busy and undersized tables and rank holds, preferred sections and coverage',()=>{
  const party={id:'p',size:3,preferred_section:'Main room'}
  const base={status:'free',capacity:4,section:'Patio',section_covered:false}
  const options=seatingOptions([{...base,id:1},{...base,id:2,section:'Main room'},{...base,id:3,section:'Main room',section_covered:true},
    {...base,id:4,status:'reserved',held_for:'p'}, {...base,id:5,status:'cleaning'}, {...base,id:6,capacity:2},{...base,id:7,has_open_order:true}],party)
  assert.deepEqual(options.map(item=>item.id),[4,3,2,1])
})

test('moving a partially paid split preserves the bill, payments and kitchen ticket', async () => {
  const from = await scalar("insert into public.tables(table_number,capacity) values('Move from',4) returning id")
  const to = await scalar("insert into public.tables(table_number,capacity) values('Move to',4) returning id")
  const party = await arrive(3)
  await partyAction(party,'seat',from)
  const order = await scalar('select public.save_order($1,$2)', [fixture.waiter, {order_type:'dine_in',table_id:from,
    items:[{product_id:fixture.burger,quantity:1}]}])
  const kitchen = () => scalar('select id from public.kitchen_tickets where order_id=$1', [order.id])
  const before = await kitchen()
  const stranger = await scalar("insert into public.users(name,username,role_id,password_hash) values('Other waiter','floor_other',3,'fixture') returning id")
  await assert.rejects(scalar("select public.floor_party_action($1,$2,'move',$3)", [stranger,party,to]), /order owner/)
  const bill = await scalar('select public.guest_bill_view($1,$2)', [fixture.waiter,order.id])
  const plan = await scalar("select public.create_guest_bill_plan($1,$2,$3,$4,'equal',2,'[]')", [fixture.waiter,order.id,randomUUID(),bill.version])
  const [first, second] = plan.plan.bills
  const pay = (share, key) => scalar('select public.settle_guest_bill($1,$2,$3,$4,$5)', [
    fixture.waiter,order.id,share.id,key,
    [{method:'cash',amount:share.due_cents/100,cash_tendered:share.due_cents/100}],
  ])
  const paymentKey = randomUUID()
  const partiallyPaid = await pay(first,paymentKey)
  await assert.rejects(db.query('update public.orders set table_id=$2 where id=$1',[order.id,to]), /Move this split check from Floor service/)
  assert.equal(await tableStatus(from),'occupied')
  assert.equal(await tableStatus(to),'free')
  const version = await scalar('select bill_version from public.orders where id=$1', [order.id])
  await partyAction(party,'move',to)
  await partyAction(party,'move',to)
  const moved = (await db.query('select table_id,total,status,bill_version from public.orders where id=$1',[order.id])).rows[0]
  assert.equal(moved.table_id,to)
  assert.equal(moved.status,'billed')
  assert.equal(Number(moved.total),order.total)
  assert.equal(moved.bill_version,version+1)
  assert.equal(await kitchen(),before)
  assert.equal(await tableStatus(from),'cleaning')
  assert.equal(await tableStatus(to),'occupied')
  assert.equal(await scalar("select count(*)::int from public.floor_events where order_id=$1 and table_id=$2 and kind='billed'", [order.id,to]),1)
  assert.deepEqual((await pay(first,paymentKey)).plan,partiallyPaid.plan)
  assert.equal(await scalar('select count(*)::int from public.split_check_table_transfer'),0)
  assert.equal((await pay(second,randomUUID())).order_status,'paid')
  assert.equal(await scalar('select count(*)::int from public.payments where order_id=$1',[order.id]),2)
})

test('a pending QR order cannot carry over from a departed guest to the next party',async()=>{
  const table=await scalar("insert into public.tables(table_number,capacity) values('QR1',2) returning id")
  const token=await scalar('select qr_token from public.tables where id=$1',[table])
  const first=await arrive(2)
  await partyAction(first,'seat',table)
  const qr=await scalar('select public.submit_qr_order($1,$2,$3::jsonb)',[token,'Guest',JSON.stringify([{product_id:fixture.burger,quantity:1}])])
  const tableSession=(await floor()).tables.find(item=>item.id===table).session_id
  await partyAction(first,'depart')
  await cleaning(tableSession,'start');await cleaning(tableSession,'finish')
  const next=await arrive(2)
  await partyAction(next,'seat',table)
  const count=await scalar('select quantity_available from public.ingredients where id=$1',[fixture.ingredient])
  await assert.rejects(scalar('select public.process_qr_order($1,$2,true)',[fixture.waiter,qr.id]),/previous table visit/)
  assert.equal(await scalar('select quantity_available from public.ingredients where id=$1',[fixture.ingredient]),count)
  assert.equal(await scalar('select status from public.qr_pending_orders where id=$1',[qr.id]),'pending')
  const fresh=await scalar('select public.submit_qr_order($1,$2,$3::jsonb)',[token,'New guest',JSON.stringify([{product_id:fixture.burger,quantity:1}])])
  const order=await scalar('select public.process_qr_order($1,$2,true)',[fixture.waiter,fresh.id])
  assert.equal(order.table_id,table)
})

test('release estimates require enough completed visits and exclude visits moved mid-service',async()=>{
  const table=await scalar("insert into public.tables(table_number,capacity) values('EST1',3) returning id")
  await db.exec(`insert into public.floor_parties(id,size,status,first_seated_at,closed_at)
    select gen_random_uuid(),2,'departed',now()-make_interval(days=>n),now()-make_interval(days=>n)+interval '50 minutes' from generate_series(1,5) n`)
  await db.query(`insert into public.floor_sessions(party_id,table_id,table_number,seated_at,departed_at,end_reason,released_at)
    select id,$1,'EST1',first_seated_at,first_seated_at+interval '50 minutes','departed',first_seated_at+interval '55 minutes'
    from public.floor_parties where closed_at is not null and first_seated_at<now()-interval '12 hours'`,[table])
  const party=await arrive(2)
  await partyAction(party,'seat',table)
  const result=(await floor()).tables.find(item=>item.id===table)
  assert.equal(result.turnover_samples,5)
  assert.ok(Date.parse(result.release_by)-Date.parse(result.seated_at)>=55*60000)
})
