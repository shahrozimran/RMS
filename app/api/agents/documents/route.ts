import { createHash } from 'node:crypto'
import { resolve } from 'node:path'
import { Worker } from 'node:worker_threads'
import { NextResponse } from 'next/server'
import { z } from 'zod'
import { requireAgentAdmin } from '@/lib/agents/server'
import { redactContacts } from '@/lib/agents/rag'
import { readBody, readJson } from '@/lib/api/body'
import { ApiError, apiError } from '@/lib/api/errors'
import { rateLimit } from '@/lib/api/rate-limit'
import { createAdminClient } from '@/lib/supabase/server'

export const runtime = 'nodejs'
export const maxDuration = 30
const headers = { 'Cache-Control': 'private, no-store' }
const formats = ['pdf', 'docx', 'csv', 'txt', 'md'] as const
const upload = z.object({ id: z.uuid(), title: z.string().trim().min(1).max(120), format: z.enum(formats),
  scope: z.enum(['all', 'order', 'inventory', 'kitchen', 'staff', 'tables', 'sales', 'supervisor']), replaces: z.uuid().nullable() }).strict()
const command = z.discriminatedUnion('action', [
  z.object({ action: z.literal('publish'), document: z.uuid() }).strict(),
  z.object({ action: z.literal('archive'), document: z.uuid() }).strict(),
  z.object({ action: z.literal('reject_candidate'), document: z.uuid(), candidate: z.uuid() }).strict(),
  z.object({ action: z.literal('approve_candidate'), document: z.uuid(), candidate: z.uuid(), ingredient_id: z.uuid(), product_id: z.uuid() }).strict(),
])
type Extraction = { chunks: { anchor: string; text: string }[]; candidates: Record<string, unknown>[]; unreadable_pages: number[] }

function extract(format: string, bytes: Uint8Array): Promise<Extraction> {
  return new Promise((resolveResult, reject) => {
    const worker = new Worker(resolve('lib', 'operations', 'document-extractor.mjs'), {
      workerData: { rmsDocument: true, format, bytes }, resourceLimits: { maxOldGenerationSizeMb: 128, stackSizeMb: 4 },
    })
    const timer = setTimeout(() => finish(new ApiError('The document took too long to read. Try a smaller file.')), 10000)
    function finish(error?: Error, result?: Extraction) {
      clearTimeout(timer)
      void worker.terminate()
      if (error || !result) reject(error ?? new ApiError('The document could not be read.'))
      else resolveResult(result)
    }
    worker.once('message', (message: { result?: Extraction; error?: string }) => {
      const explanations: Record<string, string> = {
        DOCUMENT_ACTIVE_CONTENT: 'The document contains embedded programs or unsupported active content.',
        DOCUMENT_SIGNATURE: 'The file contents do not match a supported document format.',
        DOCUMENT_PAGE_LIMIT: 'Use a PDF with at most 30 pages.',
        DOCUMENT_ARCHIVE_LIMIT: 'The Word document is too large to extract.',
        DOCUMENT_CSV_LIMIT: 'Use a CSV with at most 100 data rows and 30 columns.',
      }
      finish(message.error ? new ApiError(explanations[message.error] ?? 'The document could not be read within its limits.') : undefined, message.result)
    })
    worker.once('error', () => finish(new ApiError('The document could not be read.')))
    worker.once('exit', code => { if (code !== 0) finish(new ApiError('The document exceeded extraction limits.')) })
  })
}

export async function GET(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const params = new URL(request.url).searchParams
    const id = params.get('id')
    if (id !== null && !z.uuid().safeParse(id).success) throw new ApiError('Invalid document ID')
    const db = await createAdminClient()
    if (params.get('download') === '1' && id) {
      await rateLimit(`document-download:${actor.id}`, 20, 3600)
      const { data, error } = await db.rpc('review_document_original', { p_actor: actor.id, p_id: id })
      if (error) throw error
      const format = z.enum(formats).parse(data.format)
      return new NextResponse(Uint8Array.from(Buffer.from(data.bytes, 'base64')), { headers: {
        ...headers, 'Content-Type': 'application/octet-stream', 'Content-Disposition': `attachment; filename="restaurant-document.${format}"`,
      } })
    }
    const { data, error } = await db.rpc('review_document_workspace', { p_actor: actor.id, p_id: id })
    if (error?.code === 'PGRST202') return NextResponse.json({ installed: false, data: null }, { headers })
    if (error) throw error
    return NextResponse.json({ installed: true, data }, { headers })
  } catch (error) { return documentError(error) }
}

export async function POST(request: Request) {
  try {
    const actor = await requireAgentAdmin()
    const db = await createAdminClient()
    if (request.headers.get('content-type') === 'application/octet-stream') {
      const params = new URL(request.url).searchParams
      const input = upload.safeParse({ id: params.get('id'), title: params.get('title'), scope: params.get('scope'),
        format: params.get('format'), replaces: params.get('replaces') || null })
      if (!input.success) throw new ApiError('Check the document title, format and team.')
      await rateLimit(`document-extract:${actor.id}`, 12, 3600)
      const bytes = new Uint8Array(await readBody(request, 2 * 1024 * 1024))
      const result = await extract(input.data.format, bytes)
      if (result.chunks.length === 0 && result.unreadable_pages.length === 0) throw new ApiError('The document does not contain readable text.')
      const { data, error } = await db.rpc('review_document_add', {
        p_actor: actor.id, p_id: input.data.id, p_title: redactContacts(input.data.title), p_scope: input.data.scope, p_format: input.data.format,
        p_digest: createHash('sha256').update(bytes).digest('hex'), p_original: '\\x' + Buffer.from(bytes).toString('hex'), p_replaces: input.data.replaces,
        p_chunks: result.chunks.map(chunk => ({ ...chunk, text: redactContacts(chunk.text).slice(0, 1000) })),
        p_candidates: result.candidates, p_unreadable: result.unreadable_pages,
      })
      if (error) throw error
      return NextResponse.json({ id: data }, { status: 201, headers })
    }
    const input = command.safeParse(await readJson(request, 4096))
    if (!input.success) throw new ApiError('Check the document review action.')
    await rateLimit(`document-review:${actor.id}`, 100, 60)
    const { data, error } = await db.rpc('review_document_action', { p_actor: actor.id, p_input: input.data })
    if (error) throw error
    return NextResponse.json({ id: data }, { headers })
  } catch (error) { return documentError(error) }
}

function documentError(error: unknown) {
  const code = (error as { code?: string } | null)?.code
  if (code === 'PGRST202') return apiError(new ApiError('Document review is waiting for database setup.', 503))
  if (code === '23505') return apiError(new ApiError('This source or replacement already exists.', 409))
  if (code === '23514' || code === '22P02' || code === '22003') return apiError(new ApiError('The document exceeds a library limit.'))
  if (error instanceof ApiError || error instanceof SyntaxError || (error instanceof Error && error.name === 'PermissionError') || ['22023', '40001', '42501', 'P0002'].includes(code ?? '')) {
    return apiError(error)
  }
  return apiError(new ApiError('Unable to complete this document request.', 500))
}
