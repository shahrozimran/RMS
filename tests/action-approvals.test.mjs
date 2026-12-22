import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

test('approved task actions enforce decision, pause, idempotency and current task version', async () => {
  const db = await createOperationsDatabase()
  try {
    const f = await seedOperationsScenario(db)
    const scalar = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0]
    const order = await scalar("insert into public.orders(order_type,staff_id,status) values('takeaway',$1,'active') returning id", [f.waiter])
    const job = await scalar("insert into public.agent_jobs(order_id,status) values($1,'completed') returning id", [order])
    const run = await scalar("insert into public.agent_runs(job_id,generation,order_id,context_hash,context,policy_version,summary,messages) values($1,1,$2,'version','{}','rules.v1','Sample','[]') returning id", [job, order])
    const newTask = () => scalar("select public.staff_create_task($1,'Run dishes','service',5,0,null)", [f.admin])
    const task = await newTask(), id = randomUUID()
    const cmd = (action, options = {}) => scalar('select public.agent_action_command($1,$2)', [f.admin, JSON.stringify({ action, id, ...options })])
    await cmd('propose', { task_id: task, run_id: run, staff_id: f.waiter })
    await assert.rejects(cmd('execute'), /approve this action/)
    assert.equal((await cmd('approve')).status, 'approved')
    await cmd('pause')
    await assert.rejects(cmd('execute'), /paused/)
    await cmd('resume')
    assert.equal((await cmd('execute')).status, 'completed')
    assert.equal((await cmd('execute')).status, 'completed')
    assert.equal(await scalar('select count(*)::int from public.agent_action_audit where action_id=$1 and transition=\'completed\'', [id]), 1)
    assert.equal(await scalar('select public.refresh_action_outcomes()'), 1)
    const report = await scalar('select public.operations_outcomes_report($1,30)', [f.admin])
    assert.equal(report.outcomes[0].status, 'waiting_for_task')
    assert.equal(await scalar("select count(*)::int from public.operations_events where entity_type='action_outcome' and entity_id=$1", [id]), 1)
    assert.equal(report.daily_demand.length, 30)
    await scalar("select public.record_action_outcome_feedback($1,$2,'Assignment confirmed')", [f.admin, id])
    assert.equal(await scalar('select public.refresh_action_outcomes()'), 0)
    assert.equal(await scalar("select count(*)::int from public.operations_events where entity_type='action_outcome' and entity_id=$1", [id]), 1)
    const taskTwo = await newTask(), second = randomUUID()
    await cmd('propose', { id: second, task_id: taskTwo, run_id: run, staff_id: f.waiter })
    await cmd('approve', { id: second })
    await scalar('select public.staff_assign_task($1,$2,1,$3,null)', [f.admin, taskTwo, f.waiter])
    assert.equal((await cmd('execute', { id: second })).status, 'expired')
  } finally { await db.close() }
})
