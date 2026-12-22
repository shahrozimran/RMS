import type { Metadata } from 'next'
import TeamTasks from '@/components/team/TeamTasks'

export const metadata: Metadata = { title: 'Team tasks' }

export default function TeamTasksPage() {
  return <TeamTasks/>
}
