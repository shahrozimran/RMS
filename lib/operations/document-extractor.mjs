import { once } from 'node:events'
import { isMainThread, parentPort, workerData } from 'node:worker_threads'
import Papa from 'papaparse'
import yauzl from 'yauzl'
import { SaxesParser } from 'saxes'

const limit = 1024 * 1024
const decode = bytes => new TextDecoder('utf-8', { fatal: true }).decode(bytes)
const clean = text => text.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/gu, '').replace(/[\t ]+/g, ' ').trim()

function append(chunks, anchor, raw) {
  const text = clean(raw)
  for (let start = 0; start < text.length; start += 1000) {
    if (chunks.length >= 150) throw new Error('DOCUMENT_TEXT_LIMIT')
    chunks.push({ anchor, text: text.slice(start, start + 1000) })
  }
}

async function pdf(bytes) {
  if (Buffer.from(bytes.subarray(0, 5)).toString('ascii') !== '%PDF-') throw new Error('DOCUMENT_SIGNATURE')
  const { getDocument, VerbosityLevel } = await import('pdfjs-dist/legacy/build/pdf.mjs')
  const task = getDocument({ data: new Uint8Array(bytes), useWorkerFetch: false, disableFontFace: true, useSystemFonts: false,
    stopAtErrors: true, disableAutoFetch: true, verbosity: VerbosityLevel.ERRORS })
  const chunks = []
  try {
    const document = await task.promise
    if (document.numPages > 30) throw new Error('DOCUMENT_PAGE_LIMIT')
    const unreadable_pages = []
    for (let number = 1; number <= document.numPages; number++) {
      const page = await document.getPage(number)
      const { items } = await page.getTextContent()
      const start = chunks.length
      append(chunks, `Page ${number}`, items.map(item => 'str' in item ? `${item.str}${item.hasEOL ? '\n' : ' '}` : '').join(''))
      if (chunks.length === start) unreadable_pages.push(number)
      page.cleanup()
    }
    return { chunks, candidates: [], unreadable_pages }
  } finally { await task.destroy() }
}

async function docx(bytes) {
  if (Buffer.from(bytes.subarray(0, 4)).toString('hex') !== '504b0304') throw new Error('DOCUMENT_SIGNATURE')
  const zip = await yauzl.fromBufferPromise(Buffer.from(bytes), { validateEntrySizes: true, strictFileNames: true })
  const chunks = []
  let documentXml = null
  try {
    if (zip.entryCount > 150) throw new Error('DOCUMENT_ARCHIVE_LIMIT')
    for (let number = 0; number < zip.entryCount; number++) {
      const next = once(zip, 'entry')
      zip.readEntry()
      const [entry] = await next
      const name = entry.fileName.toLowerCase()
      if (entry.isEncrypted() || name.includes('vbaproject') || name.startsWith('word/embeddings/') || name.startsWith('word/activex/')) {
        throw new Error('DOCUMENT_ACTIVE_CONTENT')
      }
      if (name !== 'word/document.xml') continue
      if (documentXml !== null || entry.uncompressedSize > limit) throw new Error('DOCUMENT_ARCHIVE_LIMIT')
      const stream = await zip.openReadStreamPromise(entry)
      let size = 0
      const parts = []
      for await (const part of stream) {
        size += part.length
        if (size > limit) throw new Error('DOCUMENT_ARCHIVE_LIMIT')
        parts.push(part)
      }
      documentXml = decode(Buffer.concat(parts))
    }
  } finally { zip.close() }
  if (!documentXml) throw new Error('DOCUMENT_SIGNATURE')
  let paragraph = 0, table = 0, row = 0, tableDepth = 0, current = '', withinText = false
  const parser = new SaxesParser({ xmlns: true })
  const word = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
  parser.on('doctype', () => { throw new Error('DOCUMENT_ACTIVE_CONTENT') })
  parser.on('opentag', tag => {
    if (tag.uri !== word) return
    if (tag.local === 'tbl' && tableDepth++ === 0) { table++; row = 0 }
    if (tag.local === 'tr' && tableDepth === 1) row++
    if (tag.local === 'p') { paragraph++; current = '' }
    if (tag.local === 't') withinText = true
    if (tag.local === 'br' || tag.local === 'tab') current += ' '
  })
  parser.on('text', text => { if (withinText) current += text })
  parser.on('closetag', tag => {
    if (tag.uri !== word) return
    if (tag.local === 't') withinText = false
    if (tag.local === 'p') append(chunks, tableDepth ? `Table ${table}, row ${row}, paragraph ${paragraph}` : `Paragraph ${paragraph}`, current)
    if (tag.local === 'tbl') tableDepth--
  })
  parser.write(documentXml).close()
  return { chunks, candidates: [], unreadable_pages: [] }
}

function csv(text) {
  const parsed = Papa.parse(text, { skipEmptyLines: false, delimiter: ',', preview: 102 })
  if (parsed.errors.length || parsed.data.length > 101 || parsed.data.some(row => row.length > 30 || row.some(cell => cell.length > 500))) {
    throw new Error('DOCUMENT_CSV_LIMIT')
  }
  const [headers, ...rows] = parsed.data
  const fields = headers.map(cell => cell.toLowerCase().trim().replace(/\s+/g, '_'))
  const chunks = [], candidates = []
  for (const [index, cells] of rows.entries()) {
    if (!cells.some(cell => cell.trim())) continue
    const anchor = `CSV row ${index + 2}`
    append(chunks, anchor, cells.map((cell, column) => `${headers[column] || `Column ${column + 1}`}: ${cell}`).join(' · '))
    const values = Object.fromEntries(fields.map((field, column) => [field, cells[column]?.trim() ?? '']))
    const quantity = Number(values.quantity)
    if (values.ingredient && values.unit && Number.isFinite(quantity) && quantity > 0 && quantity <= 9999999.999 && values.product) {
      candidates.push({ anchor, kind: 'recipe', ingredient: values.ingredient.slice(0, 120), product: values.product.slice(0, 120),
        quantity, unit: values.unit.slice(0, 20) })
    }
  }
  return { chunks, candidates, unreadable_pages: [] }
}

export async function extractDocument(format, bytes) {
  if (bytes.length < 1 || bytes.length > 2 * limit) throw new Error('DOCUMENT_SIZE_LIMIT')
  if (format === 'pdf') return pdf(bytes)
  if (format === 'docx') return docx(bytes)
  const text = decode(bytes)
  if (/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/u.test(text)) throw new Error('DOCUMENT_SIGNATURE')
  if (format === 'csv') return csv(text)
  if (!['txt', 'md'].includes(format)) throw new Error('DOCUMENT_SIGNATURE')
  const chunks = []
  for (const [index, paragraph] of text.split(/\r?\n\s*\r?\n/).entries()) append(chunks, `Section ${index + 1}`, paragraph)
  return { chunks, candidates: [], unreadable_pages: [] }
}

if (!isMainThread && workerData?.rmsDocument === true) {
  try { parentPort.postMessage({ result: await extractDocument(workerData.format, workerData.bytes) }) }
  catch (error) { parentPort.postMessage({ error: /^DOCUMENT_[A-Z_]+$/.test(error.message) ? error.message : 'DOCUMENT_EXTRACTION_FAILED' }) }
}
