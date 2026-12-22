import { createOpenRouter, hasOpenRouterKey, CHAT_MODEL } from '../lib/agents/openrouter.ts'
import { jobSchema } from '../lib/agents/contracts.ts'
import { retrieveRoleKnowledge, runAiReview } from '../lib/agents/rag.ts'

// Synthetic test data only. This command does not connect to Supabase.
if (!hasOpenRouterKey()) {
  console.error('Provider checks are disabled. In phase 16, configure OPENROUTER_API_KEY and RMS_OPENROUTER_ENABLED=true on the server.')
  process.exit(1)
}

const id = n => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const observed = new Date().toISOString()
const job = jobSchema.parse({ id: id(1), generation: 1, lease_token: id(2), captured_at: observed, context_hash: 'a'.repeat(32), context: {
  order: { id: id(3), status: 'active', created_at: observed, updated_at: observed, source: 'pos' },
  products: [{ id: id(4), name: 'Sample soup', quantity: 2, available: true, has_variants: false, has_modifiers: false, has_recipe: true }],
  ingredients: [{ id: id(5), name: 'Sample broth', unit: 'litres', on_hand: 1, threshold: 1, required: 2, open_demand: 2 }],
} })
const facts = { open_orders: 2, kitchen_orders: 2, oldest_active_at: observed, staff_on_shift: 1, assigned_open_orders: 2,
  order_has_table: false, table_status: null, table_capacity: null, floor: { free: 4, occupied: 0, reserved: 0, cleaning: 0 },
  sales_days: 30, paid_orders: 5, top_items: [{ name: 'Sample soup', quantity: 5 }] }

let stage = 'embeddings'
try {
  const model = createOpenRouter()
  const signal = AbortSignal.timeout(43000)
  const hits = await retrieveRoleKnowledge(job, model, async () => [{ role: 'inventory', id: id(6), document_id: id(7),
    title: 'Sample shortage procedure', position: 1, body: 'Verify the physical count and ask the duty lead to review shortages.', score: 1 }], signal)
  stage = 'seven-agent review'
  const result = await runAiReview(job, facts, hits, model, signal)
  console.log(JSON.stringify({ model: CHAT_MODEL, agents: result.agents.length, citedSources: result.sources.length }))
} catch (error) {
  const knownError = /^(?:OPENROUTER_HTTP_\d{3}|INVALID_EMBEDDING_RESULT|MISSING_AGENT_RESULT|UNGROUNDED_AGENT_RESULT|AI_REVIEW_TOO_LARGE)$/
  const code = knownError.test(error?.message ?? '') ? error.message
    : error?.name === 'TimeoutError' ? 'PROVIDER_TIMEOUT'
    : Array.isArray(error?.issues) ? 'INVALID_RESPONSE_SCHEMA' : 'AI_RESPONSE_OR_CONNECTION_FAILED'
  const paths = Array.isArray(error?.issues) ? [...new Set(error.issues.map(issue => issue.path.map(part => typeof part === 'number' ? '*' : part).join('.')))] : []
  console.error(`Provider check failed during ${stage} (${code}${paths.length ? `: ${paths.join(', ')}` : ''}).`)
  process.exitCode = 1
}
