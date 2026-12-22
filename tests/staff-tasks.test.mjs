import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

let db, fixture, station, colleague, offShift
const scalar = async (sql, values = []) => Object.values((await db.query(sql, values)).rows[0])[0]
const setup = (staff, limit, qualified) => scalar('select public.staff_configure_task_eligibility($1,$2,$3,$4,$5)', [fixture.admin,staff,limit,station,qualified])
const create = (title, minutes = 10) => scalar("select public.staff_create_task($1,$2,'kitchen',$3,0,$4)", [fixture.admin,title,minutes,station])
const assign = (id, version, user = null, reason = null) => scalar('select public.staff_assign_task($1,$2,$3,$4,$5)', [fixture.admin,id,version,user,reason])
const advance = (user, id, version, action) => scalar('select public.staff_advance_task($1,$2,$3,$4)', [user,id,version,action])
const get = async id => (await db.query('select * from public.operations_tasks where id=$1',[id])).rows[0]
const workspace = user => scalar('select public.staff_task_workspace($1)',[user])

before(async () => {
  db = await createOperationsDatabase(); fixture = await seedOperationsScenario(db)
  station = await scalar('select id from public.kitchen_stations where is_default')
  colleague = await scalar("insert into public.users(name,username,role_id,password_hash) values('Colleague','task_colleague',3,'fixture-hash') returning id")
  offShift = await scalar("insert into public.users(name,username,role_id,password_hash) values('Off shift','off_shift',3,'fixture-hash') returning id")
  await db.query('insert into public.shifts(staff_id) values($1)',[colleague])
})
after(async () => { await db?.close() })

test('allocation checks qualifications, shift and workload and protects assignment visibility', async () => {
  const id = await create('Set up the station',45)
  await setup(offShift,4,true)
  await assert.rejects(assign(id,1),/No available team member/)
  await setup(fixture.waiter,1,true)
  assert.equal(await assign(id,1),fixture.waiter)
  assert.ok((await workspace(fixture.waiter)).tasks.some(task=>task.id===id))
  assert.ok(!(await workspace(colleague)).tasks.some(task=>task.id===id))
  await assert.rejects(advance(colleague,id,2,'accept'),/Task not found/)
  await assert.rejects(assign(id,1),/task changed/)
  assert.equal(await scalar("select count(*)::int from public.team_alerts where kind='task_assignment' and recipient_id=$1",[fixture.waiter]),1)
  const second = await create('Check ingredients',5)
  await assert.rejects(assign(second,1),/No available team member/)
  await setup(colleague,3,true)
  assert.equal(await assign(second,1),colleague)
  await setup(fixture.waiter,3,true)
  const third = await create('Check supplies')
  assert.equal(await assign(third,1),colleague)
})

test('reassignment needs a reason, and task lifecycle preserves timings and ownership', async () => {
  const task = await create('Prepare station list')
  await assign(task,1,fixture.waiter)
  await assert.rejects(assign(task,2,colleague),/reassignment reason/)
  await assign(task,2,colleague,'Shift coverage changed')
  const current = await get(task)
  assert.equal(current.assigned_to,colleague)
  await assert.rejects(advance(fixture.waiter,task,current.version,'accept'),/Task not found/)
  await advance(colleague,task,current.version,'accept')
  await advance(colleague,task,current.version+1,'start')
  await assert.rejects(assign(task,current.version+2,fixture.waiter,'Change owner'),/already started/)
  await advance(colleague,task,current.version+2,'complete')
  await advance(colleague,task,current.version+2,'complete')
  const done = await get(task)
  assert.equal(done.status,'completed')
  assert.ok(done.completed_at && done.started_at && done.accepted_at)
})

test('a shift ending blocks new task starts, and browser roles cannot call task RPCs', async () => {
  const task = await create('Check the tools')
  await assign(task,1,fixture.waiter)
  await advance(fixture.waiter,task,2,'accept')
  await db.query('update public.shifts set clock_out=clock_timestamp() where staff_id=$1',[fixture.waiter])
  await assert.rejects(advance(fixture.waiter,task,3,'start'),/no longer eligible/)
  await scalar('select public.staff_refresh_task_alerts()')
  await scalar('select public.staff_refresh_task_alerts()')
  assert.equal(await scalar("select count(*)::int from public.team_alerts where recipient_id=$1 and system_ref=$2",[fixture.admin,`task-coverage:${task}:3:coverage`]),1)
  await db.exec('set role authenticated')
  try {
    await assert.rejects(workspace(fixture.admin),/permission denied/)
    await assert.rejects(db.query('select * from public.staff_station_qualifications'),/permission denied/)
  } finally { await db.exec('reset role') }
})

test('breaks exclude staff from allocation, and ending a break restores eligibility', async () => {
  await db.query('insert into public.shifts(staff_id) values($1)',[fixture.waiter])
  const setBreak = (actor, onBreak) => scalar('select public.staff_set_task_break($1,$2)',[actor,onBreak])
  await setBreak(fixture.waiter,true)
  await setBreak(fixture.waiter,true)
  const read = () => scalar('select public.staff_available_task_workspace($1)',[fixture.waiter])
  assert.equal((await read()).on_break,true)
  const task = await create('Check the counter')
  await assert.rejects(assign(task,1,fixture.waiter),/No available team member/)
  await setBreak(fixture.waiter,false)
  assert.equal((await read()).on_break,false)
  assert.equal(await assign(task,1,fixture.waiter),fixture.waiter)
  await setBreak(fixture.waiter,true)
  await assert.rejects(advance(fixture.waiter,task,2,'accept'),/on break/)
  await assert.rejects(setBreak(offShift,true),/Clock in/)
})

test('break time is accumulated once across shift changes and workload is restricted to admins', async () => {
  const actor = fixture.waiter
  const read = actorId => scalar('select public.staff_workload_workspace($1)', [actorId])
  const work = async () => (await read(fixture.admin)).team.find(member => member.id === actor)
  await db.query("update public.shifts set break_started_at=clock_timestamp()-interval '2 minutes' where staff_id=$1 and clock_out is null", [actor])
  assert.ok((await work()).break_seconds >= 120)
  assert.ok((await work()).open_minutes > 0)
  await scalar('select public.staff_set_task_break($1,false)', [actor])
  const finishedBreak = (await work()).break_seconds
  await scalar('select public.staff_set_task_break($1,false)', [actor])
  assert.equal((await work()).break_seconds, finishedBreak)
  await db.query("update public.shifts set break_started_at=clock_timestamp()-interval '1 minute' where staff_id=$1 and clock_out is null", [actor])
  const closed = (await db.query('update public.shifts set clock_out=clock_timestamp() where staff_id=$1 and clock_out is null returning recorded_break_seconds,break_started_at', [actor])).rows[0]
  assert.ok(Number(closed.recorded_break_seconds) >= finishedBreak + 60)
  assert.equal(closed.break_started_at, null)
  assert.equal((await work()).break_seconds, null)
  assert.deepEqual((await read(actor)).team, [])
})
