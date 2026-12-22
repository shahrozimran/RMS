import type { Metadata } from 'next'
import FloorWorkspace from '@/components/floor/FloorWorkspace'

export const metadata: Metadata = { title:'Floor service' }

export default function StaffFloorPage() {
  return <FloorWorkspace/>
}
