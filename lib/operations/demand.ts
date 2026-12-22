type Day = { day: string; sold_items: number; paid_orders: number }

export function evaluateDemand(days: Day[]) {
  const observed = days.filter(day => day.paid_orders > 0).length
  if (days.length < 28 || observed < 14) return { state: 'insufficient' as const, observed, samples: 0, seasonalMae: null, recentMae: null }
  const trials = days.slice(14).flatMap((target, offset) => {
    const index = offset + 14
    const comparable = days[index - 7]
    const recent = days.slice(index - 7, index).filter(day => day.paid_orders > 0)
    if (target.paid_orders === 0 || comparable.paid_orders === 0 || recent.length < 4) return []
    const recentAverage = recent.reduce((sum, day) => sum + day.sold_items, 0) / recent.length
    return [{ seasonal: Math.abs(comparable.sold_items - target.sold_items), recent: Math.abs(recentAverage - target.sold_items) }]
  })
  if (trials.length < 7) return { state: 'insufficient' as const, observed, samples: trials.length, seasonalMae: null, recentMae: null }
  const mae = (key: 'seasonal' | 'recent') => Math.round(trials.reduce((sum, trial) => sum + trial[key], 0) / trials.length * 100) / 100
  return { state: 'evaluated' as const, observed, samples: trials.length, seasonalMae: mae('seasonal'), recentMae: mae('recent') }
}
