import { test, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { PGlite } from '@electric-sql/pglite'
import { vector } from '@electric-sql/pglite-pgvector'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'
import { processOperationsJob } from '../scripts/operations-worker.mjs'
import { workerHealth, operationsCommandSchema, pilotProgressSchema } from '../lib/operations/contracts.ts'
import { hasOpenRouterKey, createOpenRouter } from '../lib/agents/openrouter.ts'

let db, fixture
const query = async (sql, args = []) => (await db.query(sql, args)).rows
const scalar = async (sql, args = []) => Object.values((await query(sql, args))[0])[0]
const worker = randomUUID()
const claim = (id = worker) => scalar('select public.ops_claim_job($1)', [id])
const finish = job => scalar('select public.ops_complete_job($1,$2,$3)', [job.id, job.lease_token, worker])
const emit = async (entity, version, key = randomUUID()) => scalar(
  "select public.ops_emit_event('table',$1,'table.update',$2::jsonb,$3)",
  [entity, JSON.stringify({ status: version, deleted: false }), key])
async function drain() { let j; while ((j = await claim())) assert.equal(await finish(j), true) }

before(async () => { db = await createOperationsDatabase(); fixture = await seedOperationsScenario(db) })
after(async () => { await db?.close() })

test('all foundation tables and privileged RPCs deny anonymous/authenticated browser access', async () => {
  for (const role of ['anon', 'authenticated']) {
    await db.exec(`set role ${role}`)
    try {
      for (const table of ['operations_events', 'operations_jobs', 'operations_features', 'operations_tasks', 'operations_evidence']) {
        await assert.rejects(query(`select * from public.${table}`), /permission denied/)
      }
      await assert.rejects(query('select public.ops_overview($1)', [fixture.admin]), /permission denied/)
      await assert.rejects(query('select public.ops_claim_job($1)', [worker]), /permission denied/)
      await assert.rejects(query('select public.rms_pilot_progress($1)', [fixture.admin]), /permission denied/)
    } finally { await db.exec('reset role') }
  }
  await db.exec('set role service_role')
  try {
    await assert.rejects(query("insert into public.operations_features(key) values('injected')"), /permission denied/)
    await assert.rejects(query("select public.ops_emit_event('table','1','table.update','{}','forged')"), /permission denied/)
  } finally { await db.exec('reset role') }
})

test('pilot progress reports private counts for the scheduled window and verifies seven distinct roles', async () => {
  const report = actor => scalar('select public.rms_pilot_progress($1)', [actor])
  assert.equal(await report(fixture.admin), null)
  await query("insert into public.rms_shadow_pilot_window(started_at,ends_at,max_orders) values(now()-interval '1 hour',now()+interval '1 hour',5)")
  const roles = ['inventory', 'kitchen', 'order', 'sales', 'staff', 'supervisor', 'tables']
  await query("insert into public.rms_review_pilots(kind,state,finished_at,result) values('synthetic','completed',now(),$1)", [
    JSON.stringify({ embeddingsVerified: true, agents: roles.map(() => ({ role: 'inventory' })) }),
  ])
  assert.equal((await report(fixture.admin)).synthetic_verified, false)
  await query("update public.rms_review_pilots set result=$1 where kind='synthetic'", [
    JSON.stringify({ embeddingsVerified: true, agents: roles.map(role => ({ role })) }),
  ])
  await query("insert into public.rms_review_pilots(kind,state,created_at) values('shadow','expired',now()-interval '2 hours'),('shadow','queued',now()),('shadow','stale',now())")
  const { started_at, ends_at, ...progress } = pilotProgressSchema.parse(await report(fixture.admin))
  assert.ok(Date.parse(ends_at) > Date.parse(started_at))
  assert.deepEqual(progress, { status: 'open', limit: 5, enrolled: 2, waiting: 1, completed: 0, incomplete: 1, synthetic_verified: true })
  await assert.rejects(report(fixture.waiter), { code: '42501' })
  await query("update public.rms_shadow_pilot_window set ends_at=now()-interval '1 minute'")
  assert.equal((await report(fixture.admin)).status, 'ended')
})

test('capture is enabled but unimplemented modules and new model/action features cannot be enabled', async () => {
  const features = await query('select key,enabled,ready from public.operations_features')
  assert.equal(features.find(row => row.key === 'event_capture').enabled, true)
  assert.deepEqual(features.filter(row => row.enabled && row.ready).map(row => row.key).sort(), ['approved_task_actions', 'event_capture', 'floor', 'kitchen', 'procurement', 'semantic_ingestion', 'staff_tasks'])
  assert.ok(features.filter(row => !row.ready).every(row => !row.enabled))
  await assert.rejects(query("update public.operations_features set enabled=true where key='automatic_execution'"), /check constraint/)
  await assert.rejects(query('select public.ops_configure_capture($1,true)', [fixture.waiter]), /Permission|Administrator/)
})

test('order confirmation captures safe facts and queue work in the same business transaction', async () => {
  const order = await scalar('select public.save_order($1,$2::jsonb)', [fixture.waiter, JSON.stringify({
    order_type: 'takeaway', customer_name: 'PRIVATE CUSTOMER', customer_phone: '03001234567', notes: 'PRIVATE NOTE',
    items: [{ product_id: fixture.burger, quantity: 1, unit_price: 8, tax_rate: 0 }],
  })])
  const events = await query('select * from public.operations_events where correlation_id=$1', [order.id])
  assert.ok(events.some(row => row.entity_type === 'order' && row.payload.status === 'active'))
  assert.ok(events.some(row => row.entity_type === 'order_item'))
  assert.ok(events.some(row => row.entity_type === 'kitchen_ticket' && row.payload.status === 'queued'))
  assert.ok(events.every(row => row.restaurant_id && row.recorded_at && row.occurred_at))
  assert.doesNotMatch(JSON.stringify(events), /PRIVATE CUSTOMER|03001234567|PRIVATE NOTE/)
  for (const event of events) assert.equal(Number(await scalar('select count(*) from public.operations_jobs where event_id=$1', [event.id])), 1)
  assert.equal(Number(await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])), 1920)
})

test('floor activity is replayable without copying the guest section label', async () => {
  const party = randomUUID()
  await db.query("insert into public.tables(table_number,capacity,section) values('Event fixture',4,'PRIVATE SECTION LABEL')")
  await db.query('select public.floor_add_party($1,$2,2,$3)', [fixture.waiter, party, 'PRIVATE SECTION LABEL'])
  const [event] = await query("select * from public.operations_events where entity_type='floor_party' and entity_id=$1", [party])
  assert.equal(event.payload.size, 2)
  assert.equal(event.payload.status, 'waiting')
  assert.doesNotMatch(JSON.stringify(event.payload), /PRIVATE SECTION LABEL/)
  await drain()
  assert.equal(await scalar("select snapshot->>'status' from public.operations_projections where entity_type='floor_party' and entity_id=$1", [party]), 'waiting')
})

test('a failed transaction leaves neither an event nor an outbox job or new entity version', async () => {
  const id = `rollback-${randomUUID()}`
  await db.exec('begin')
  await emit(id, 'occupied')
  await db.exec('rollback')
  assert.equal(Number(await scalar('select count(*) from public.operations_events where entity_id=$1', [id])), 0)
  assert.equal(Number(await scalar('select count(*) from public.operations_entity_versions where entity_id=$1', [id])), 0)
})

test('guest submission and stock movements preserve timing/reference facts without capability tokens or notes', async () => {
  const table = (await query('select id,qr_token from public.tables order by id limit 1'))[0]
  const request = await scalar("insert into public.qr_pending_orders(table_id,table_token,customer_name,items) values($1,$2,'PRIVATE GUEST','[]') returning id", [table.id, table.qr_token])
  await query("update public.qr_pending_orders set status='rejected' where id=$1", [request])
  const rows = await query("select * from public.operations_events where entity_type='qr_request' and entity_id=$1 order by entity_version", [request])
  assert.deepEqual(rows.map(row => row.payload.status), ['pending', 'rejected'])
  assert.ok(rows[0].occurred_at <= rows[1].occurred_at)
  assert.doesNotMatch(JSON.stringify(rows), /PRIVATE GUEST|table_token/)
  assert.ok(rows.every(row => !JSON.stringify(row.payload).includes(table.qr_token)))
  const movement = await scalar("select count(*) from public.operations_events where entity_type='stock_movement' and actor_id=$1", [fixture.waiter])
  assert.ok(Number(movement) >= 1)
})

test('duplicate event keys have one effect and contradictory retries are rejected', async () => {
  const key = randomUUID(), entity = `dedup-${key}`
  const first = await emit(entity, 'free', key)
  assert.equal(await emit(entity, 'free', key), first)
  assert.equal(Number(await scalar('select count(*) from public.operations_jobs where event_id=$1', [first])), 1)
  assert.equal(Number(await scalar('select version from public.operations_entity_versions where entity_id=$1', [entity])), 1)
  await assert.rejects(emit(entity, 'occupied', key), /already used/)
})

test('operational events cannot be rewritten, deleted or truncated', async () => {
  await assert.rejects(query("update public.operations_events set payload='{}'"), /append-only/)
  await assert.rejects(query('delete from public.operations_events'), /append-only/)
  await assert.rejects(db.exec('truncate public.operations_events cascade'), /append-only/)
})

test('expired leases can be taken over and old workers cannot complete the replacement lease', async () => {
  await drain(); await emit(`lease-${randomUUID()}`, 'free')
  const original = await claim()
  await query("update public.operations_jobs set locked_until=now()-interval '1 second' where id=$1", [original.id])
  const replacementWorker = randomUUID(), replacement = await claim(replacementWorker)
  assert.equal(replacement.id, original.id)
  assert.notEqual(replacement.lease_token, original.lease_token)
  assert.equal(await finish(original), false)
  assert.equal(await scalar('select public.ops_complete_job($1,$2,$3)', [replacement.id, replacement.lease_token, replacementWorker]), true)
  assert.equal(await scalar('select public.ops_complete_job($1,$2,$3)', [replacement.id, replacement.lease_token, replacementWorker]), false)
})

test('out-of-order work and replay cannot regress a newer entity projection', async () => {
  await drain()
  const entity = `reorder-${randomUUID()}`
  const oldEvent = await emit(entity, 'occupied'), newEvent = await emit(entity, 'cleaning')
  const older = await claim(), newer = await claim()
  assert.equal(await finish(newer), true)
  assert.equal(await finish(older), true)
  const [projection] = await query('select * from public.operations_projections where entity_id=$1', [entity])
  assert.equal(projection.last_event_id, newEvent)
  assert.equal(projection.snapshot.status, 'cleaning')
  const after = Number(await scalar('select sequence from public.operations_events where id=$1', [oldEvent])) - 1
  assert.equal(await scalar('select public.ops_replay_events($1,$2,2)', [fixture.admin, after]), 2)
  await drain()
  assert.equal(await scalar('select snapshot->>\'status\' from public.operations_projections where entity_id=$1', [entity]), 'cleaning')
})

test('retries stop at five, dead work can be reviewed/replayed, and payloads contain no executable instructions', async () => {
  await drain(); await emit(`retry-${randomUUID()}`, 'free')
  let job
  for (let attempt = 1; attempt <= 5; attempt++) {
    job = await claim()
    assert.deepEqual(Object.keys(job).sort(), ['id', 'job_type', 'lease_token'])
    assert.equal(await scalar('select public.ops_fail_job($1,$2,$3)', [job.id, job.lease_token, worker]), true)
    await query('update public.operations_jobs set available_at=now() where id=$1', [job.id])
  }
  assert.equal(await scalar('select status from public.operations_jobs where id=$1', [job.id]), 'dead')
  assert.equal(await claim(), null)
  await assert.rejects(query('select public.ops_replay_events($1,0,1001)', [fixture.admin]), /Invalid replay/)
  await assert.rejects(query('select public.ops_replay_events($1,0,1)', [fixture.waiter]), /Permission|Administrator/)
})

test('pausing capture preserves business writes and resuming records only subsequent observed changes', async () => {
  await scalar('select public.ops_configure_capture($1,false)', [fixture.admin])
  const before = Number(await scalar("select count(*) from public.operations_events where entity_type='ingredient' and entity_id=$1", [fixture.ingredient]))
  await query('update public.ingredients set quantity_available=quantity_available+1 where id=$1', [fixture.ingredient])
  assert.equal(Number(await scalar("select count(*) from public.operations_events where entity_type='ingredient' and entity_id=$1", [fixture.ingredient])), before)
  await scalar('select public.ops_configure_capture($1,true)', [fixture.admin])
  await query('update public.ingredients set quantity_available=quantity_available+1 where id=$1', [fixture.ingredient])
  assert.equal(Number(await scalar("select count(*) from public.operations_events where entity_type='ingredient' and entity_id=$1", [fixture.ingredient])), before + 1)
})

test('task transitions enforce sequence, ownership and timestamps for later response/preparation metrics', async () => {
  const task = await scalar("insert into public.operations_tasks(restaurant_id,kind) select id,'manual' from public.operations_restaurants returning id")
  await assert.rejects(query("update public.operations_tasks set status='completed' where id=$1", [task]), /Invalid task transition/)
  await query("update public.operations_tasks set status='assigned',assigned_to=$1 where id=$2", [fixture.waiter, task])
  await query("update public.operations_tasks set status='accepted' where id=$1", [task])
  await assert.rejects(query("update public.operations_tasks set status='started',assigned_to=$1 where id=$2", [fixture.admin, task]), /owner cannot change/)
  await query("update public.operations_tasks set status='started' where id=$1", [task])
  await query("update public.operations_tasks set status='completed' where id=$1", [task])
  const [row] = await query('select * from public.operations_tasks where id=$1', [task])
  assert.equal(row.version, 5)
  assert.ok(row.assigned_at && row.accepted_at && row.started_at && row.completed_at)
  await assert.rejects(query("update public.operations_tasks set status='queued' where id=$1", [task]), /Invalid task transition/)
})

test('admin overview is bounded, does not expose raw payloads and reports source/worker observation times', async () => {
  const overview = await scalar('select public.ops_overview($1)', [fixture.admin])
  assert.equal(overview.schema_version, 19)
  assert.ok(overview.observed_at)
  assert.ok(overview.events.length <= 50 && overview.workers.length <= 5)
  assert.ok(overview.events.every(row => !Object.hasOwn(row, 'payload')))
  assert.ok(overview.queue.dead >= 1)
  await assert.rejects(query('select public.ops_overview($1)', [fixture.waiter]), /Permission|Administrator/)
})

test('real worker consumer processes a durable event without changing authoritative stock or orders', async () => {
  await drain()
  const event = await emit(`consumer-${randomUUID()}`, 'free')
  const stock = await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])
  const adapter = { rpc: async (name, args) => {
    const keys = Object.keys(args)
    try { return { data: await scalar(`select public.${name}(${keys.map((_, i) => `$${i + 1}`).join(',')})`, Object.values(args)), error: null } }
    catch { return { data: null, error: { code: 'FIXTURE_FAILURE' } } }
  } }
  assert.equal(await processOperationsJob(adapter, worker), true)
  assert.equal(await scalar('select status from public.operations_jobs where event_id=$1', [event]), 'completed')
  assert.equal(await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient]), stock)
  assert.equal(await processOperationsJob(adapter, worker), false)
})

test('worker completion failure returns the claimed job to the bounded retry path', async () => {
  await drain(); const event = await emit(`consumer-failure-${randomUUID()}`, 'free')
  const adapter = { rpc: async (name, args) => {
    if (name === 'ops_complete_job') return { data: null, error: { code: 'SIMULATED_NETWORK_ERROR' } }
    return { data: await scalar(`select public.${name}(${Object.keys(args).map((_, i) => `$${i + 1}`).join(',')})`, Object.values(args)), error: null }
  } }
  await assert.rejects(processOperationsJob(adapter, worker), /OPERATIONS_JOB_FAILED/)
  assert.equal(await scalar('select status from public.operations_jobs where event_id=$1', [event]), 'pending')
})

test('health checks distinguish absent/stale/stopped workers and tolerate bounded observation-time skew', () => {
  const now = '2026-12-19T12:00:00Z'
  const workers = [{ state: 'idle', last_seen_at: '2026-12-19T11:59:58Z', completed_jobs: 3 }]
  assert.equal(workerHealth([], now), 'missing')
  assert.equal(workerHealth(workers, now), 'running')
  assert.equal(workerHealth([{ ...workers[0], state: 'stopped' }], now), 'stopped')
  assert.equal(workerHealth([{ ...workers[0], last_seen_at: '2026-12-19T11:57:00Z' }], now), 'stopped')
  assert.equal(workerHealth([{ ...workers[0], last_seen_at: '2026-12-19T12:00:01Z' }], now), 'running')
  assert.equal(workerHealth([{ ...workers[0], last_seen_at: '2026-12-20T12:00:00Z' }], now), 'stopped')
  assert.equal(operationsCommandSchema.safeParse({ action: 'replay', limit: 1001 }).success, false)
  assert.equal(operationsCommandSchema.safeParse({ action: 'capture', enabled: true, restaurant_id: randomUUID() }).success, false)
})

test('a configured provider key cannot activate real model calls before explicit final-phase opt-in', async () => {
  const before = { key: process.env.OPENROUTER_API_KEY, enabled: process.env.RMS_OPENROUTER_ENABLED }
  try {
    process.env.OPENROUTER_API_KEY = 'fixture-only-key'
    delete process.env.RMS_OPENROUTER_ENABLED
    assert.equal(hasOpenRouterKey(), false)
    const model = createOpenRouter(undefined, async () => { throw new Error('NETWORK_MUST_NOT_BE_USED') })
    await assert.rejects(model.embed(['sample']), /OPENROUTER_KEY_MISSING/)
    process.env.RMS_OPENROUTER_ENABLED = 'true'
    assert.equal(hasOpenRouterKey(), true)
    process.env.OPENROUTER_API_KEY = ''
    assert.equal(hasOpenRouterKey(), false)
  } finally {
    if (before.key === undefined) delete process.env.OPENROUTER_API_KEY; else process.env.OPENROUTER_API_KEY = before.key
    if (before.enabled === undefined) delete process.env.RMS_OPENROUTER_ENABLED; else process.env.RMS_OPENROUTER_ENABLED = before.enabled
  }
})

test('a disposable database archive restores stock, durable events, projections and restricted access', async () => {
  const archive = await db.dumpDataDir()
  const restored = new PGlite({ extensions: { vector }, loadDataDir: archive })
  try {
    for (const sql of [
      'select count(*)::int n from public.operations_events',
      'select count(*)::int n from public.operations_jobs',
      'select count(*)::int n from public.operations_projections',
      'select quantity_available from public.ingredients order by id',
    ]) assert.deepEqual((await restored.query(sql)).rows, (await db.query(sql)).rows)
    await restored.exec('set role authenticated')
    await assert.rejects(restored.query('select * from public.operations_events'), /permission denied/)
    await restored.exec('reset role')
  } finally { await restored.close() }
})
