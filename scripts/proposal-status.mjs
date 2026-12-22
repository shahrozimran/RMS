import { readFile } from 'node:fs/promises'

const plan = await readFile(new URL('../docs/PROPOSAL_IMPLEMENTATION_PLAN.md', import.meta.url), 'utf8')
const progress = JSON.parse(await readFile(new URL('../docs/proposal-progress.json', import.meta.url), 'utf8'))
const expected = [...plan.matchAll(/^\| ([PKAGLTE]\d{2}) \|/gm)].map(match => match[1])
const actual = progress.requirements.map(requirement => requirement.id)
const phases = [...plan.matchAll(/^### Phase (\d{2}) -/gm)].map(match => match[1])
if (progress.phases.length !== phases.length || phases.some((id, index) => progress.phases[index].id !== id)) {
  throw new Error('Proposal phase tracking is incomplete or out of order.')
}
if (new Set(actual).size !== actual.length || expected.some(id => !actual.includes(id)) || actual.some(id => !expected.includes(id))) {
  throw new Error('Proposal tracking is incomplete or contains duplicate requirement IDs.')
}
console.log(`Tracking ${actual.length} proposal requirements across ${progress.phases.length} phases.`)
for (const phase of progress.phases) console.log(`Phase ${phase.id}: ${phase.status} — ${phase.title}`)
console.log('Production status: ' + progress.productionStatus)
