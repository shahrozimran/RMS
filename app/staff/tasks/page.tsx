import type { Metadata } from 'next'
import TeamTasks from '@/components/team/TeamTasks'

export const metadata: Metadata = { title: 'My tasks' }

export default function MyTasksPage() {
  return <TeamTasks/>
}
