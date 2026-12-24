import { test } from 'node:test'
import assert from 'node:assert/strict'
import { evaluateDemand } from '../lib/operations/demand.ts'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

test('the time-separated forecast comparison abstains with sparse observed sales', () => {
  assert.equal(evaluateDemand(Array.from({ length: 30 }, () => ({ paid_orders: 0, sold_items: 0 }))).state, 'insufficient')
  const days = Array.from({ length: 30 }, (_, index) => ({ paid_orders: 1, sold_items: 10 + index % 7 }))
  const result = evaluateDemand(days)
  assert.equal(result.state, 'evaluated')
  assert.equal(result.seasonalMae, 0)
  assert.ok(result.recentMae > 0)
})

test('kitchen forecast outcomes compare the last estimate before prep to actual readiness', async () => {
  const db = await createOperationsDatabase()
  try {
    const { admin } = await seedOperationsScenario(db)
    const { rows: [ticket] } = await db.query(`
      WITH served_order AS (
        INSERT INTO public.orders(staff_id,order_type,status) VALUES($1,'takeaway','paid') RETURNING id
      )
      INSERT INTO public.kitchen_tickets(order_id,station_id,signature,occurrence,dish,quantity,status,started_at,ready_at)
      SELECT served_order.id,s.id,'\\x01',1,'Verification dish',1,'ready',now()-interval '20 minutes',now()-interval '8 minutes'
      FROM served_order CROSS JOIN public.kitchen_stations s WHERE s.is_default RETURNING id`, [admin])
    await db.query(`INSERT INTO public.kitchen_forecasts(ticket_id,revision,ticket_version,forecast_at,checked_at,ready_from,ready_by,basis,sample_count)
      VALUES($1,1,1,now()-interval '25 minutes',now(),now()-interval '15 minutes',now()-interval '10 minutes','measured',5),
        ($1,2,1,now()-interval '15 minutes',now(),now()-interval '10 minutes',now()-interval '7 minutes','measured',5)`, [ticket.id])
    const { rows: [report] } = await db.query('SELECT public.operations_measured_outcomes($1,7) AS report', [admin])
    assert.deepEqual(report.report.kitchen_forecast_accuracy, {
      samples: 1, inside_window: 0, after_window: 1, average_late_minutes: 2, timing_history_samples: 1,
    })
  } finally { await db.close() }
})
