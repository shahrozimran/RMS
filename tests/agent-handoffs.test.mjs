import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

test('a recorded review stores bounded, correlated handoffs for all seven roles', async () => {
  const db = await createOperationsDatabase()
  try {
    const f = await seedOperationsScenario(db)
    const scalar = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0]
    const order = await scalar("insert into public.orders(order_type,staff_id,status) values('takeaway',$1,'active') returning id", [f.waiter])
    const job = await scalar('insert into public.agent_jobs(order_id) values($1) returning id', [order])
    await db.query('update public.shifts set clock_out=now() where staff_id=$1', [f.waiter])
    const run = await scalar("insert into public.agent_runs(job_id,generation,order_id,context_hash,context,policy_version,summary,messages) values($1,1,$2,'version','{}','rules.v1','Sample','[]') returning id", [job, order])
    const messages = await scalar('select public.agent_handoff_history($1,$2)', [f.admin, run])
    assert.equal(messages.length, 13)
    assert.equal(new Set(messages.map(message => message.sender)).size, 7)
    assert.ok(messages.filter(message => message.kind === 'facts_available').every(message => message.parent_id))
    assert.ok(messages.some(message => message.sender === 'staff' && message.kind === 'reject_infeasible'))
    assert.equal(messages.at(-1).kind, 'escalate')
    await assert.rejects(scalar('select public.agent_handoff_history($1,$2)', [f.waiter, run]), /denied|required|Forbidden/i)
  } finally { await db.close() }
})
