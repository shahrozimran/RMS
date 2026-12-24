import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requireAgentAdmin } from '@/lib/agents/server'
import { answerQuestion, questionInput, questionSource, rankQuestionEvidence, type QuestionEntry } from '@/lib/agents/questions'
import { createOpenRouter, hasOpenRouterKey } from '@/lib/agents/openrouter'
import { knowledgeHitSchema } from '@/lib/agents/rag-contracts'
import { redactContacts } from '@/lib/agents/rag'
import { createAdminClient } from '@/lib/supabase/server'
import { ApiError, apiError } from '@/lib/api/errors'
import { readJson } from '@/lib/api/body'
import { rateLimit } from '@/lib/api/rate-limit'

export const maxDuration = 40
const fields = 'id,question,status,answer,sources,model,created_at,finished_at'
const migrationMissing = (error?: { code?: string } | null) => ['42P01', 'PGRST205', 'PGRST202'].includes(error?.code ?? '')
const feedbackInput = z.object({ id: z.uuid(), helpful: z.boolean() }).strict()

export async function PATCH(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const parsed = feedbackInput.safeParse(await readJson(request, 1024))
    if (!parsed.success) throw new ApiError('Choose whether the answer was helpful.')
    await rateLimit(`question-feedback:${actor.id}`, 60, 60)
    const db = await createAdminClient()
    const { data, error } = await db.rpc('record_question_feedback', { p_actor: actor.id, p_question: parsed.data.id, p_helpful: parsed.data.helpful })
    if (migrationMissing(error)) throw new ApiError('Answer feedback is waiting for database setup.', 503)
    if (error) throw error
    return NextResponse.json({ data })
  } catch (error) { return apiError(error) }
}

export async function GET() {
  try {
    const actor = await requireAgentAdmin()
    const db = await createAdminClient()
    const safeHistory = await db.rpc('question_history_safe', { p_actor: actor.id })
    if (!safeHistory.error) return NextResponse.json({ data: safeHistory.data, installed: true, ai: hasOpenRouterKey() }, { headers: { 'Cache-Control': 'private, no-store' } })
    if (!migrationMissing(safeHistory.error)) throw safeHistory.error
    const { data, error } = await db.from('agent_questions').select(fields).eq('asked_by', actor.id).order('created_at', { ascending: false }).limit(50)
    if (error && migrationMissing(error)) return NextResponse.json({ data: [], installed: false, ai: false })
    if (error) throw error
    return NextResponse.json({ data, installed: true, ai: hasOpenRouterKey() })
  } catch (error) { return apiError(error) }
}

export async function POST(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const input = questionInput.safeParse(await readJson(request))
    if (!input.success || input.data.question.includes('\0')) throw new ApiError('Enter a question between 5 and 800 characters.')
    const question = redactContacts(input.data.question).slice(0, 800)
    const db = await createAdminClient()
    const existing = await db.from('agent_questions').select(fields).eq('id', input.data.id).eq('asked_by', actor.id).maybeSingle()
    if (existing.error) throw existing.error
    if (existing.data) {
      if (existing.data.question !== question) throw new ApiError('This question was already submitted.', 409)
      const history = await db.rpc('question_history_safe', { p_actor: actor.id })
      if (!history.error) {
        const saved = (history.data as QuestionEntry[]).find(entry => entry.id === input.data.id)
        if (saved) return NextResponse.json({ data: saved })
        return NextResponse.json({ data: { ...existing.data, answer: null, sources: [], status: 'no_evidence' } })
      }
      if (!migrationMissing(history.error)) throw history.error
      return NextResponse.json({ data: existing.data })
    }
    await rateLimit(`help-question:${actor.id}`, 12, 3600)
    const { error: insertError } = await db.from('agent_questions').insert({ id: input.data.id, asked_by: actor.id, question })
    if (insertError) throw insertError

    let retrievalTrace: Record<string, unknown> | undefined
    let result: Pick<QuestionEntry, 'status' | 'answer' | 'sources' | 'model'> = {
      status: 'failed', answer: 'I could not look up the answer. Try asking again.', sources: [], model: null,
    }
    try {
      const signal = AbortSignal.timeout(28000)
      const model = hasOpenRouterKey() ? createOpenRouter() : null
      const args = { p_actor: actor.id, p_question: question }
      const [{ data, error }, inventory, local, graph] = await Promise.all([
        db.rpc('operational_question_facts', args).abortSignal(signal).then(response => migrationMissing(response.error)
          ? db.rpc('help_desk_question_facts', args).abortSignal(signal) : response),
        db.rpc('inventory_question_facts', args).abortSignal(signal),
        db.rpc('review_document_search', args).abortSignal(signal),
        db.rpc('restaurant_graph_question_facts', args).abortSignal(signal),
      ])
      if (error) throw new Error('QUESTION_FACTS_FAILED')
      const currentStock = inventory.error ? [] : z.array(questionSource).max(6).parse(inventory.data)
      const localSources = local.error ? [] : z.array(questionSource).max(5).parse(local.data)
      const graphSources = graph.error ? [] : z.array(questionSource).max(1).parse(graph.data)
      const evidence = [...graphSources, ...currentStock, ...localSources, ...z.array(questionSource).max(12).parse(data)]
      let sources = rankQuestionEvidence(question, evidence)
      if (!local.error) retrievalTrace = { version: 3, localReferences: localSources.length, stockFacts: currentStock.length,
        graphFacts: graphSources.length, externalData: 'not_configured' }
      try {
        if (model) {
          const [embedding] = await model.embed([question], signal)
          const retrieved = await db.rpc('search_agent_knowledge', { p_queries: [{ role: 'all', terms: question, embedding }] }).abortSignal(signal)
          if (retrieved.error) throw new Error('QUESTION_RETRIEVAL_FAILED')
          const hits = z.array(knowledgeHitSchema).max(2).parse(retrieved.data)
          sources = rankQuestionEvidence(question, evidence, hits.map(hit => ({ id: `D-${hit.id}`, kind: 'document' as const,
            title: hit.title, excerpt: hit.body, documentId: hit.document_id, chunk: hit.position })))
        }
        result = await answerQuestion(question, sources, sources.some(source => source.library === 'review') ? null : model, signal)
      } catch {
        result = await answerQuestion(question, sources, null, signal)
        if (result.status === 'no_evidence') result = { ...result, status: 'failed', answer: 'The answer service could not finish. Try asking again.' }
      }
    } catch { /* Save the failure with the original question. */ }

    const saved = await db.from('agent_questions').update({ ...result, ...(retrievalTrace ? { retrieval_trace: retrievalTrace } : {}), finished_at: new Date().toISOString() })
      .eq('id', input.data.id).eq('asked_by', actor.id).eq('status', 'pending').select(fields).single()
    if (saved.error) throw saved.error
    const history = await db.rpc('question_history_safe', { p_actor: actor.id })
    if (!migrationMissing(history.error) && history.error) throw history.error
    const current = !history.error ? (history.data as QuestionEntry[]).find(entry => entry.id === input.data.id) : saved.data
    return NextResponse.json({ data: current ?? { ...saved.data, answer: null, sources: [], status: 'no_evidence' } }, { status: 201 })
  } catch (error) {
    if (migrationMissing(error as { code?: string })) return apiError(new ApiError('Question history needs database migration 016.', 503))
    return apiError(error)
  }
}
