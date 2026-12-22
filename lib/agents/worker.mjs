import { evaluateOrder } from './engine.ts'
import { jobSchema } from './contracts.ts'
import { createOpenRouter, hasOpenRouterKey } from './openrouter.ts'
import { operationsFactsSchema } from './rag-contracts.ts'
import { retrieveRoleKnowledge, runAiReview } from './rag.ts'
import { syntheticPilotContext } from './pilot.ts'

async function resolveReview(db, job, model) {
  const signal = AbortSignal.timeout(43000)
  const { data, error } = await db.rpc('prepare_agent_ai_review', {
    p_job: job.id, p_lease: job.lease_token, p_generation: job.generation, p_has_key: hasOpenRouterKey(),
  }).abortSignal(signal)
  if (error && ['42883', 'PGRST202'].includes(error.code)) return null
  if (error) throw new Error('AI_PREPARATION_FAILED')
  if (data?.status === 'disabled') return null
  if (['key_missing', 'budget_reached'].includes(data?.status)) {
    return { revision: null, review: { status: 'fallback', reason: data.status } }
  }
  try {
    if (data?.status !== 'ready' || !Number.isInteger(data.revision)) throw new Error('INVALID_AI_CONTEXT')
    const facts = operationsFactsSchema.parse(data.facts)
    const hits = await retrieveRoleKnowledge(job, model, async queries => {
      const result = await db.rpc('search_agent_knowledge', { p_queries: queries }).abortSignal(signal)
      if (result.error) throw new Error('KNOWLEDGE_SEARCH_FAILED')
      return result.data
    }, signal)
    return { revision: data.revision, review: await runAiReview(job, facts, hits, model, signal) }
  } catch {
    return { revision: null, review: { status: 'fallback', reason: 'provider_unavailable' } }
  }
}

export async function processAgentJob(db, model = createOpenRouter()) {
  const { data, error } = await db.rpc('claim_agent_job')
  if (error) throw new Error('AGENT_CLAIM_FAILED')
  if (!data) return null
  const parsed = jobSchema.safeParse(data)
  const validLease = typeof data.id === 'string' && typeof data.lease_token === 'string' && Number.isInteger(data.generation)
  if (!parsed.success) {
    if (validLease) await db.rpc('fail_agent_job', { p_job: data.id, p_lease: data.lease_token, p_generation: data.generation, p_error: 'INVALID_CONTEXT' })
    throw new Error('INVALID_AGENT_CONTEXT')
  }
  const job = parsed.data
  const lease = { p_job: job.id, p_lease: job.lease_token, p_generation: job.generation, p_hash: job.context_hash }
  try {
    const output = evaluateOrder(job)
    const ai = await resolveReview(db, job, model)
    const { data: completed, error: finishError } = ai
      ? await db.rpc('complete_agent_ai_job', { ...lease, p_rules: output, p_revision: ai.revision, p_review: ai.review })
      : await db.rpc('complete_agent_job', { ...lease, p_output: output })
    if (finishError) throw new Error('AGENT_COMPLETION_FAILED')
    return { status: completed ? 'completed' : 'superseded', findings: output.findings.length, ai: ai?.review.status ?? 'off' }
  } catch (error) {
    await db.rpc('fail_agent_job', { p_job: job.id, p_lease: job.lease_token, p_generation: job.generation, p_error: 'ENGINE_FAILURE' })
    throw error
  }
}

export async function processReviewPilot(db, model = createOpenRouter()) {
  const claimed = await db.rpc('rms_claim_pilot')
  if (claimed.error) throw new Error('PILOT_CLAIM_FAILED')
  if (!claimed.data) return null
  const pilot = claimed.data
  let report
  try {
    if (!hasOpenRouterKey()) throw new Error('PROVIDER_NOT_CONFIGURED')
    const { job, facts } = pilot.kind === 'synthetic' ? syntheticPilotContext(pilot.captured_at) : {
      job: jobSchema.parse({ id: pilot.id, lease_token: pilot.id, generation: pilot.attempt, captured_at: pilot.captured_at,
        context_hash: pilot.context_hash, context: pilot.context }),
      facts: operationsFactsSchema.parse(pilot.facts),
    }
    const signal = AbortSignal.timeout(43000)
    // Synthetic policy text is the only input used for the pilot embedding check.
    // Live-order shadow runs only send the redacted operational facts used by the review adapter.
    if (pilot.kind === 'synthetic') await model.embed(['Sample stock shortage procedure: confirm the physical count.'], signal)
    const review = await runAiReview(job, facts, [], model, signal)
    report = { ...review, embeddingsVerified: pilot.kind === 'synthetic', executionMode: 'advisory' }
  } catch (error) {
    const reason = error instanceof Error && /^(PROVIDER_NOT_CONFIGURED|OPENROUTER_HTTP_\d{3}|MISSING_AGENT_RESULT|UNGROUNDED_AGENT_RESULT)$/.test(error.message)
      ? error.message : 'REVIEW_NOT_VERIFIED'
    report = { status: 'fallback', reason }
  }
  const completed = await db.rpc('rms_finish_pilot', { p_id: pilot.id, p_attempt: pilot.attempt, p_result: report })
  if (completed.error) throw new Error('PILOT_COMPLETION_FAILED')
  return { pilot: pilot.kind, status: completed.data, agents: report.agents?.length ?? 0, sources: report.sources?.length ?? 0,
    ...(report.status === 'fallback' ? { reason: report.reason } : {}) }
}
