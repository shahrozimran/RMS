'use client'

import { useState } from 'react'
import { z } from 'zod'

type Range = { mean: number; min: number; max: number } | null
type Scenario = { summary: Record<string, Record<string, Range | undefined>>; trials: unknown[]; inputs: Record<string, number>; model_version: string }
const labels: Record<string, string> = {
  'peak-burgers': 'Peak burger demand', 'absent-cook': 'Absent cook', 'late-delivery': 'Late delivery',
  'station-outage': 'Station outage', 'cleaning-backlog': 'Cleaning backlog', 'demand-surge': 'Demand surge',
}
const metrics = { served: 'Parties served', stockouts: 'Parties affected by stock shortage', left_waiting: 'Parties that left while waiting',
  seating_wait_minutes: 'Seating wait (minutes)', service_wait_minutes: 'Time to serve after seating (minutes)', cook_workload_gap: 'Cook workload gap (minutes)' }
const rangeSchema = z.object({ mean: z.number().nonnegative(), min: z.number().nonnegative(), max: z.number().nonnegative() }).nullable()
const summarySchema = z.record(z.enum([
  'served', 'stockouts', 'left_waiting', 'seating_wait_minutes', 'service_wait_minutes', 'cook_workload_gap',
]), rangeSchema)
const resultSchema = z.object({
  source: z.literal('synthetic'),
  scenario: z.enum(['peak-burgers', 'absent-cook', 'late-delivery', 'station-outage', 'cleaning-backlog', 'demand-surge']),
  model_version: z.literal('mesa.restaurant.v1'),
  inputs: z.object({
    minutes: z.number().int().min(1).max(720),
    arrival_chance: z.number().min(0).max(1),
    cooks: z.number().int().min(1).max(20),
    starting_buns: z.number().int().min(0).max(10000),
    incoming_buns: z.number().int().min(0).max(10000),
    delivery_time: z.number().int().min(0).max(720),
    outage_start: z.number().int().min(0).max(720),
    outage_end: z.number().int().min(0).max(720),
    cleaning_minutes: z.number().int().min(1).max(120),
  }).refine(inputs => inputs.outage_start <= inputs.outage_end),
  trials: z.array(z.unknown()).min(1).max(30),
  summary: z.object({ baseline: summarySchema, 'capacity-aware': summarySchema }),
})

export function SimulationResults({ examples }: { examples: Record<string, Scenario> }) {
  const [scenario, setScenario] = useState('peak-burgers')
  const [imported, setImported] = useState<z.infer<typeof resultSchema> | null>(null)
  const [error, setError] = useState('')
  const data: Scenario = scenario === 'imported' && imported ? imported : examples[scenario]

  async function importRun(file?: File) {
    if (!file) return
    setError('')
    try {
      if (file.size > 200_000) throw new Error('Simulation file is too large')
      setImported(resultSchema.parse(JSON.parse(await file.text())))
      setScenario('imported')
    } catch {
      setError('Choose a valid Mesa simulation JSON file under 200 KB.')
    }
  }
  function download() {
    const url = URL.createObjectURL(new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' }))
    const link = document.createElement('a')
    link.href = url
    link.download = `rms-simulation-${scenario}.json`
    link.click()
    setTimeout(() => URL.revokeObjectURL(url), 0)
  }
  const show = (range?: Range) => range ? `${range.mean} (${range.min}–${range.max})` : 'No observations'
  const { minutes, arrival_chance, cooks, starting_buns, incoming_buns, delivery_time, outage_start, outage_end, cleaning_minutes } = data.inputs
  return <section className="panel operations-section">
    <p>This synthetic comparison uses {data.trials.length} paired runs. Values show the average and observed range across runs.</p>
    <label>Scenario <select className="input" value={scenario} onChange={event => setScenario(event.target.value)}>
      {Object.keys(examples).map(key => <option key={key} value={key}>{labels[key] ?? key}</option>)}
      {imported && <option value="imported">Imported run — {labels[imported.scenario]}</option>}
    </select></label>
    <label>Open a saved simulation <input className="input" type="file" accept=".json,application/json"
      onChange={event => { void importRun(event.currentTarget.files?.[0]); event.currentTarget.value = '' }}/></label>
    {error && <p role="alert">{error}</p>}
    <details>
      <summary>Run assumptions</summary>
      <dl>
        <dt>Service length and demand</dt><dd>{minutes} minutes · {(arrival_chance * 100).toFixed(0)}% chance of an arrival each minute</dd>
        <dt>Kitchen</dt><dd>{cooks} cooks · First station closes between minute {outage_start} and minute {outage_end}</dd>
        <dt>Stock</dt><dd>{starting_buns} buns at opening · {incoming_buns} due at minute {delivery_time}</dd>
        <dt>Cleaning</dt><dd>{cleaning_minutes} minutes per table</dd>
      </dl>
    </details>
    <div className="operations-table"><table><thead><tr><th>Measure</th><th>Baseline</th><th>Capacity-aware</th></tr></thead>
      <tbody>{Object.entries(metrics).map(([key, label]) => <tr key={key}><th scope="row">{label}</th>
        <td>{show(data.summary.baseline[key])}</td><td>{show(data.summary['capacity-aware'][key])}</td></tr>)}</tbody></table></div>
    <p>The capacity-aware policy seats parties at the smallest suitable table and prioritizes short kitchen tickets while protecting older tickets from waiting indefinitely.</p>
    <button type="button" className="btn btn-secondary" onClick={download}>Download runs and assumptions</button>
  </section>
}
