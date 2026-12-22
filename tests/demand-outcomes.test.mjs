import { test } from 'node:test'
import assert from 'node:assert/strict'
import { evaluateDemand } from '../lib/operations/demand.ts'

test('the time-separated forecast comparison abstains with sparse observed sales', () => {
  assert.equal(evaluateDemand(Array.from({ length: 30 }, () => ({ paid_orders: 0, sold_items: 0 }))).state, 'insufficient')
  const days = Array.from({ length: 30 }, (_, index) => ({ paid_orders: 1, sold_items: 10 + index % 7 }))
  const result = evaluateDemand(days)
  assert.equal(result.state, 'evaluated')
  assert.equal(result.seasonalMae, 0)
  assert.ok(result.recentMae > 0)
})
