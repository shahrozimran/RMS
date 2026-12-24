import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { DataFactory, Parser, Store, Writer } from 'n3'
import SHACLValidator from 'rdf-validate-shacl'

const RMS = 'https://rms.example/ontology#'
const RDF = 'http://www.w3.org/1999/02/22-rdf-syntax-ns#'
const RDFS = 'http://www.w3.org/2000/01/rdf-schema#'
const XSD = 'http://www.w3.org/2001/XMLSchema#'
const groups = ['ingredients', 'products', 'recipes', 'orders', 'order_lines', 'suppliers', 'offers', 'staff', 'stations', 'qualifications', 'policies', 'order_products']
const { namedNode, literal, quad } = DataFactory

export async function validateRestaurantGraph(source) {
  const reviewedDocuments = source.reviewed_documents ?? []
  const reviewedRecipeFacts = source.reviewed_recipe_facts ?? []
  if ([...groups.map(group => source[group]), reviewedDocuments, reviewedRecipeFacts].some(rows => !Array.isArray(rows) || rows.length > 4000)) {
    return { triples: null, issues: [{ message: 'The snapshot exceeds the 4,000-record limit for a source. Review the graph workload.' }] }
  }
  const root = `urn:rms:${source.restaurant}:`
  const store = new Store()
  const entity = (kind, id) => namedNode(`${root}${kind}:${encodeURIComponent(id)}`)
  const term = property => namedNode(RMS + property)
  const restaurant = entity('restaurant', source.restaurant)
  const link = (from, property, to) => store.add(quad(from, term(property), to))
  const classify = (node, kind, label) => {
    store.add(quad(node, namedNode(RDF + 'type'), term(kind)))
    if (label) store.add(quad(node, namedNode(RDFS + 'label'), literal(label)))
    link(node, 'inRestaurant', restaurant)
    link(node, 'sourceRevision', literal(String(source.revision), namedNode(XSD + 'integer')))
  }
  const numeric = value => literal(String(value), namedNode(XSD + 'decimal'))
  const ingredients = new Map(source.ingredients.map(row => [row.id, row]))
  classify(restaurant, 'Restaurant')
  for (const row of source.ingredients) {
    const node = entity('ingredient', row.id)
    classify(node, 'Ingredient', row.name)
    link(node, 'canonicalUnit', literal(row.unit))
  }
  for (const row of [...source.products, ...source.order_products]) classify(entity('product', row.id), 'MenuItem', row.name)
  for (const row of source.recipes) {
    const recipe = entity('recipe', row.product_id)
    const line = entity('recipe-line', row.id)
    classify(recipe, 'Recipe')
    classify(line, 'RecipeLine')
    link(entity('product', row.product_id), 'hasRecipe', recipe)
    link(recipe, 'recipeLine', line)
    link(line, 'requiresIngredient', entity('ingredient', row.ingredient_id))
    link(line, 'quantity', numeric(row.quantity_used))
    const unit = ingredients.get(row.ingredient_id)?.unit
    if (unit) link(line, 'canonicalUnit', literal(unit))
  }
  for (const row of source.orders) classify(entity('order', row.id), 'Order')
  for (const row of source.order_lines) {
    const line = entity('order-line', row.id)
    classify(line, 'OrderLine')
    link(entity('order', row.order_id), 'contains', line)
    if (row.product_id) link(line, 'orderedItem', entity('product', row.product_id))
    link(line, 'quantity', numeric(row.quantity))
  }
  for (const row of source.suppliers) classify(entity('supplier', row.id), 'Supplier', row.name)
  for (const row of source.offers) {
    const node = entity('offer', row.id)
    const supplier = entity('supplier', row.supplier_id)
    const ingredient = entity('ingredient', row.ingredient_id)
    classify(node, 'SupplierOffer')
    link(supplier, 'hasOffer', node)
    link(supplier, 'supplies', ingredient)
    link(node, 'offeredIngredient', ingredient)
  }
  for (const row of source.staff) classify(entity('staff', row.id), 'Employee', row.name)
  for (const row of source.stations) classify(entity('station', row.id), 'KitchenStation', row.name)
  for (const row of source.qualifications) link(entity('staff', row.staff_id), 'qualifiedFor', entity('station', row.station_id))
  for (const row of source.policies) classify(entity('policy', row.id), 'Policy', row.title)
  for (const row of reviewedDocuments) {
    const document = entity('reviewed-document', row.id)
    classify(document, 'ReviewedDocument', row.title)
    link(document, 'documentVersion', literal(String(row.version), namedNode(XSD + 'integer')))
  }
  for (const row of reviewedRecipeFacts) {
    const fact = entity('reviewed-recipe-fact', row.id)
    classify(fact, 'ReviewedRecipeFact')
    link(fact, 'accordingToDocument', entity('reviewed-document', row.document_id))
    link(fact, 'describesMenuItem', entity('product', row.product_id))
    link(fact, 'requiresIngredient', entity('ingredient', row.ingredient_id))
    link(fact, 'quantity', numeric(row.normalized_quantity))
    link(fact, 'canonicalUnit', literal(row.normalized_unit))
    link(fact, 'documentAnchor', literal(row.anchor))
  }

  const shapes = await readFile(resolve('ontology', 'shapes.ttl'), 'utf8')
  const validator = new SHACLValidator(new Store(new Parser().parse(shapes)), { maxErrors: 30 })
  const report = await validator.validate(store)
  if (!report.conforms) return { triples: null, issues: report.results.slice(0, 30).map(result => ({
    record: result.focusNode?.value?.slice(0, 170) ?? null, field: result.path?.value?.split('#').at(-1) ?? null,
    message: result.message?.map(text => text.value).join(' ').slice(0, 250) || 'A required relationship or value is invalid.',
  })) }
  const writer = new Writer({ format: 'N-Triples' })
  writer.addQuads([...store])
  const triples = await new Promise((resolve, reject) => writer.end((error, result) => error ? reject(error) : resolve(result)))
  return { triples, issues: [] }
}

export async function refreshRestaurantGraph(db) {
  const candidate = await db.rpc('restaurant_graph_source')
  if (['PGRST202', '42883'].includes(candidate.error?.code)) return false
  if (candidate.error) throw new Error('GRAPH_SOURCE_UNAVAILABLE')
  if (!candidate.data) return true
  const report = await validateRestaurantGraph(candidate.data)
  const publish = await db.rpc('restaurant_graph_publish', { p_source: candidate.data, p_triples: report.triples, p_issues: report.issues })
  if (publish.error) throw new Error('GRAPH_PUBLICATION_FAILED')
  return true
}
