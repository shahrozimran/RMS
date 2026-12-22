import { test } from 'node:test'
import assert from 'node:assert/strict'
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
