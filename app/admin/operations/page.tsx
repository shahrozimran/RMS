import type { Metadata } from 'next'
import OperationsWorkspace from '@/components/operations/OperationsWorkspace'
import { operationsOverview } from '@/lib/operations/server'

export const metadata: Metadata = { title: 'System status' }
export default async function OperationsPage() {
  return <OperationsWorkspace initial={await operationsOverview()}/>
}
