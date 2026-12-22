import Link from 'next/link'
import { requireAgentAdmin } from '@/lib/agents/server'
import { SimulationResults } from '@/components/operations/SimulationResults'
import examples from '@/simulation/examples.json'

export default async function SimulationPage() {
  await requireAgentAdmin()
  return <main className="operations-workspace">
    <div className="page-heading"><div><h1>Test a plan</h1><p>Compare two service policies against the same simulated parties and disruptions.</p></div>
      <Link href="/admin/operations" className="btn btn-secondary">System status</Link></div>
    <SimulationResults examples={examples} />
  </main>
}
