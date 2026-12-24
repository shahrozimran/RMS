import { requireAgentAdmin } from '@/lib/agents/server'
import { hasOpenRouterKey } from '@/lib/agents/openrouter'
import { createAdminClient } from '@/lib/supabase/server'
import { operationsOverviewSchema, pilotProgressSchema, type OperationsState } from './contracts'

const migrationMissing = (error: { code: string }) => ['42883', '42P01', 'PGRST202', 'PGRST205'].includes(error.code)

export async function operationsOverview(): Promise<OperationsState> {
  const actor = await requireAgentAdmin()
  const db = await createAdminClient()
  const [{ data, error }, pilot] = await Promise.all([
    db.rpc('ops_overview', { p_actor: actor.id }),
    db.rpc('rms_pilot_progress', { p_actor: actor.id }),
  ])
  if (error && migrationMissing(error)) {
    return { setupRequired: true, overview: null, modelEnabled: hasOpenRouterKey() }
  }
  if (error) throw error
  if (pilot.error && !migrationMissing(pilot.error)) throw pilot.error
  return { setupRequired: false, overview: operationsOverviewSchema.parse(data),
    modelEnabled: hasOpenRouterKey(), pilot: pilot.error ? null : pilotProgressSchema.parse(pilot.data) }
}
