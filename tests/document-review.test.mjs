import { after, before, test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { jsPDF } from 'jspdf'
import { zipSync, strToU8 } from 'fflate'
import { extractDocument } from '../lib/operations/document-extractor.mjs'
import { createOperationsDatabase, seedOperationsScenario } from './helpers/operations-database.mjs'

let db, fixture
const scalar = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0]
const command = input => scalar('select public.review_document_action($1,$2)', [fixture.admin, JSON.stringify(input)])
const document = id => scalar('select public.review_document_workspace($1,$2)', [fixture.admin, id])

before(async () => { db = await createOperationsDatabase(); fixture = await seedOperationsScenario(db) })
after(async () => { await db?.close() })

test('extracts anchored PDF, Word table, and CSV text locally', async () => {
  const pdf = new jsPDF()
  pdf.text('Kitchen prep notes', 15, 30)
  pdf.addPage()
  const pdfResult = await extractDocument('pdf', new Uint8Array(pdf.output('arraybuffer')))
  assert.equal(pdfResult.chunks[0].anchor, 'Page 1')
  assert.match(pdfResult.chunks[0].text, /Kitchen prep notes/)
  assert.deepEqual(pdfResult.unreadable_pages, [2])
  const xml = `<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:tbl><w:tr><w:tc><w:p><w:r><w:t>Prep table</w:t></w:r></w:p></w:tc></w:tr></w:tbl></w:body></w:document>`
  const word = zipSync({ 'word/document.xml': strToU8(xml) })
  assert.deepEqual((await extractDocument('docx', word)).chunks, [{ anchor: 'Table 1, row 1, paragraph 1', text: 'Prep table' }])
  const csv = await extractDocument('csv', Buffer.from('product,ingredient,quantity,unit\nPizza,Chicken,2,kg'))
  assert.equal(csv.candidates[0].anchor, 'CSV row 2')
  assert.equal(csv.candidates[0].quantity, 2)
  await assert.rejects(extractDocument('pdf', Buffer.from('not a PDF')), /SIGNATURE/)
})

test('approval requires explicit mapping and compatible units and preserves the stock ledger', async () => {
  const id = randomUUID()
  const bytes = Buffer.from('product,ingredient,quantity,unit\nPizza,Poultry,2,kg\nPizza,Chicken,1,L')
  const result = await extractDocument('csv', bytes)
  await scalar('select public.review_document_add($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)', [fixture.admin, id, 'Imported recipe', 'inventory', 'csv',
    createHash('sha256').update(bytes).digest('hex'), bytes, JSON.stringify(result.chunks), JSON.stringify(result.candidates), []])
  await assert.rejects(command({ action: 'publish', document: id }), /Review every candidate/)
  const candidates = (await document(id)).candidates
  await command({ action: 'approve_candidate', document: id, candidate: candidates[0].id, ingredient_id: fixture.ingredient, product_id: fixture.pizza })
  await assert.rejects(command({ action: 'approve_candidate', document: id, candidate: candidates[1].id, ingredient_id: fixture.ingredient, product_id: fixture.pizza }), /cannot be safely converted/)
  await command({ action: 'reject_candidate', document: id, candidate: candidates[1].id })
  await command({ action: 'publish', document: id })
  assert.equal((await document(id)).documents[0].state, 'approved')
  const lookup = () => scalar('select public.review_document_search($1,$2,$3)', [fixture.admin, 'poultry preparation', 'inventory'])
  const references = await lookup()
  assert.equal(references[0].anchor, 'CSV row 2')
  assert.equal(references[0].version, 1)
  const question = randomUUID()
  await db.query("insert into public.agent_questions(id,asked_by,question,status,answer,sources) values($1,$2,'How much poultry?','answered','An excerpt was found.',$3)",
    [question, fixture.admin, JSON.stringify(references)])
  assert.equal((await document(id)).candidates[0].normalized_quantity, 2000)
  assert.equal(Number(await scalar('select quantity_available from public.ingredients where id=$1', [fixture.ingredient])), 2000)
  await assert.rejects(scalar('select public.review_document_original($1,$2)', [fixture.waiter, id]), /denied|required|Forbidden/i)
  await command({ action: 'archive', document: id })
  assert.equal((await document(id)).documents[0].state, 'archived')
  assert.deepEqual(await lookup(), [])
  const [historical] = await scalar('select public.question_history_safe($1)', [fixture.admin])
  assert.equal(historical.status, 'no_evidence')
  assert.deepEqual(historical.sources, [])
})

test('answer feedback is private, replaceable and idempotent', async () => {
  const id = randomUUID()
  await db.query("insert into public.agent_questions(id,asked_by,question) values($1,$2,'How much stock is on hand?')",[id,fixture.admin])
  const rate = (actor, helpful) => scalar('select public.record_question_feedback($1,$2,$3)',[actor,id,helpful])
  await assert.rejects(rate(fixture.admin,true),/after the question finishes/)
  await db.query("update public.agent_questions set status='no_evidence', finished_at=clock_timestamp() where id=$1",[id])
  await assert.rejects(rate(fixture.waiter,true),/denied|required/i)
  const otherAuth = await scalar('insert into auth.users values(gen_random_uuid()) returning id')
  const other = await scalar("insert into public.users(name,username,auth_user_id,role_id) values('Other admin','feedback_admin',$1,1) returning id",[otherAuth])
  await assert.rejects(rate(other,true),/Question not found/)
  const first = await rate(fixture.admin,true)
  assert.equal(first.feedback,true)
  assert.deepEqual(await rate(fixture.admin,true),first)
  assert.equal((await rate(fixture.admin,false)).feedback,false)
  const history = await scalar('select public.question_history_safe($1)',[fixture.admin])
  assert.equal(history.find(entry=>entry.id===id).feedback,false)
})

test('operational questions add current aggregates without exposing party identifiers', async () => {
  const partyId = randomUUID()
  await db.query('insert into public.floor_parties(id,size) values($1,4)',[partyId])
  const lookup = (actor, question) => scalar('select public.operational_question_facts($1,$2)',[actor,question])
  const sources = await lookup(fixture.admin, 'How many guests are on the seating waitlist?')
  const waitlist = sources.find(source => source.id === 'F-waitlist')
  assert.match(waitlist.excerpt,/1 parties.*4 guests/)
  assert.equal(Number.isFinite(Date.parse(waitlist.observedAt)),true)
  assert.equal(JSON.stringify(waitlist).includes(partyId),false)
  const kitchen = await lookup(fixture.admin, 'How many kitchen tickets are queued?')
  assert.ok(kitchen.some(source => source.id === 'F-open-orders'))
  assert.ok(kitchen.some(source => source.id === 'F-kitchen-queue'))
  assert.ok(!kitchen.some(source => source.id === 'F-waitlist'))
  await assert.rejects(lookup(fixture.waiter,'Which parties are waiting?'), { code: '42501' })
})
