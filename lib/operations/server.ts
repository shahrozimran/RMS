import { requireAgentAdmin } from '@/lib/agents/server'
import { hasOpenRouterKey } from '@/lib/agents/openrouter'
import { createAdminClient } from '@/lib/supabase/server'
import { operationsOverviewSchema, type OperationsState } from './contracts'

export async function operationsOverview(): Promise<OperationsState> {
  const actor = await requireAgentAdmin()
  const db = await createAdminClient()
  const { data, error } = await db.rpc('ops_overview', { p_actor: actor.id })
  if (error && ['42883', '42P01', 'PGRST202', 'PGRST205'].includes(error.code)) {
    return { setupRequired: true, overview: null, modelEnabled: hasOpenRouterKey() }
  }
  if (error) throw error
  return { setupRequired: false, overview: operationsOverviewSchema.parse(data), modelEnabled: hasOpenRouterKey() }
}
