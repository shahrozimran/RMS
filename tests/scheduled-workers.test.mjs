import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createOperationsDatabase } from './helpers/operations-database.mjs'

test('scheduled workers claim their ticket once, limit idle requests and report synthetic pilot results', async () => {
  const db = await createOperationsDatabase()
  try {
    const one = async (sql, params = []) => Object.values((await db.query(sql, params)).rows[0])[0]
    const due = () => one('select public.rms_dispatch_due()')
    const claim = (worker, ticket) => one('select public.rms_claim_dispatch($1,$2)', [worker, ticket])
    const finish = (worker, ticket) => one("select public.rms_finish_dispatch($1,$2,true,'{}')", [worker, ticket])
    const [ops] = await due()
    assert.equal(ops.worker, 'operations')
    assert.equal(await claim('review', ops.ticket), false)
    assert.equal(await claim(ops.worker, ops.ticket), true)
    assert.equal(await claim(ops.worker, ops.ticket), false)
    assert.equal(await finish(ops.worker, ops.ticket), true)
    assert.deepEqual(await due(), [])
    await db.query("insert into public.rms_review_pilots(kind) values('synthetic')")
    const [review] = await due()
    assert.equal(review.worker, 'review')
    assert.equal(await claim(review.worker, review.ticket), true)
    const pilot = await one('select public.rms_claim_pilot()')
    assert.equal(pilot.kind, 'synthetic')
    assert.equal(pilot.context, null)
    const roles = ['order', 'inventory', 'kitchen', 'staff', 'tables', 'sales', 'supervisor']
    const result = JSON.stringify({ status: 'completed', agents: roles.map(role => ({ role })), sources: [], embeddingsVerified: true })
    assert.equal(await one('select public.rms_finish_pilot($1,$2,$3)', [pilot.id, pilot.attempt + 1, result]), 'superseded')
    assert.equal(await one('select public.rms_finish_pilot($1,$2,$3)', [pilot.id, pilot.attempt, result]), 'completed')
    const health = await one('select public.rms_worker_health()')
    assert.deepEqual(health.pilots[0].roles, roles.toSorted())
    assert.equal(health.pilots[0].embeddings_verified, true)
    assert.ok(health.workers.every(worker => !('ticket' in worker)))
  } finally { await db.close() }
})

test('the shadow pilot waits for synthetic verification and enrols only one fresh order per hour', async () => {
  const db = await createOperationsDatabase()
  try {
    const sql = await readFile('supabase/hosted/shadow_pilot.sql', 'utf8')
    await db.exec(sql.replace(/^SELECT cron\.schedule\(.+\);\r?$/m, ''))
    const one = async sql => Object.values((await db.query(sql)).rows[0])[0]
    assert.equal(await one('select public.rms_enrol_shadow_pilot_order()'), false)
    await db.exec("insert into public.rms_review_pilots(kind,state,finished_at) values('synthetic','completed',now())")
    await db.exec(sql.replace(/^SELECT cron\.schedule\(.+\);\r?$/m, ''))
    await db.exec("insert into public.orders(order_type,status) values('takeaway','active'),('takeaway','active')")
    await db.exec("insert into public.order_items(order_id,unit_price,quantity,subtotal) select id,1,1,1 from public.orders where status='active'")
    assert.equal(await one('select public.rms_enrol_shadow_pilot_order()'), true)
    assert.equal(await one('select public.rms_enrol_shadow_pilot_order()'), false)
    assert.equal(await one("select count(*)::int from public.rms_review_pilots where kind='shadow'"), 1)
  } finally { await db.close() }
})
