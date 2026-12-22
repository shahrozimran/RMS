import type { Metadata } from 'next'
import KitchenBoard from '@/components/kitchen/KitchenBoard'

export const metadata: Metadata = { title: 'Kitchen board' }

export default function StaffKitchenPage() {
  return <KitchenBoard/>
}
