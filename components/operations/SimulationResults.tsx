'use client'

import { useState } from 'react'

type Range = { mean: number; min: number; max: number } | null
type Scenario = { summary: Record<string, Record<string, Range>>; trials: unknown[]; inputs: Record<string, number>; model_version: string }
const labels: Record<string, string> = {
  'peak-burgers': 'Peak burger demand', 'absent-cook': 'Absent cook', 'late-delivery': 'Late delivery',
  'station-outage': 'Station outage', 'cleaning-backlog': 'Cleaning backlog', 'demand-surge': 'Demand surge',
}
const metrics = { served: 'Parties served', stockouts: 'Parties affected by stock shortage', left_waiting: 'Parties that left while waiting',
  seating_wait_minutes: 'Seating wait (minutes)', service_wait_minutes: 'Time to serve after seating (minutes)', cook_workload_gap: 'Cook workload gap (minutes)' }

export function SimulationResults({ examples }: { examples: Record<string, Scenario> }) {
  const [scenario, setScenario] = useState('peak-burgers')
  const data = examples[scenario]
  function download() {
    const url = URL.createObjectURL(new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' }))
    const link = document.createElement('a')
    link.href = url
    link.download = `rms-simulation-${scenario}.json`
    link.click()
    setTimeout(() => URL.revokeObjectURL(url), 0)
  }
  const show = (range: Range) => range ? `${range.mean} (${range.min}–${range.max})` : 'No observations'
  return <section className="panel operations-section">
    <p>These are synthetic examples. Each comparison uses {data.trials.length} paired runs. Values show the average and observed range across runs.</p>
    <label>Scenario <select className="input" value={scenario} onChange={event => setScenario(event.target.value)}>
      {Object.keys(examples).map(key => <option key={key} value={key}>{labels[key] ?? key}</option>)}
    </select></label>
    <div className="operations-table"><table><thead><tr><th>Measure</th><th>Baseline</th><th>Capacity-aware</th></tr></thead>
      <tbody>{Object.entries(metrics).map(([key, label]) => <tr key={key}><th scope="row">{label}</th>
        <td>{show(data.summary.baseline[key])}</td><td>{show(data.summary['capacity-aware'][key])}</td></tr>)}</tbody></table></div>
    <p>The capacity-aware policy seats parties at the smallest suitable table and prioritizes short kitchen tickets while protecting older tickets from waiting indefinitely.</p>
    <button type="button" className="btn btn-secondary" onClick={download}>Download runs and assumptions</button>
  </section>
}
