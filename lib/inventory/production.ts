import type { Ingredient, RecipeProduct } from '../api/inventory-types'

const unitGroups = [['g', 'kg'], ['mL', 'L']]

export function compatibleUnits(stockUnit: string): string[] {
  return unitGroups.find(group => group.includes(stockUnit)) ?? [stockUnit]
}

export function inStockUnits(input: string, unit: string, stockUnit: string): number | null {
  if (!/^\d{1,10}(?:\.\d{1,6})?$/.test(input) || !compatibleUnits(stockUnit).includes(unit)) return null
  const [whole, fraction = ''] = input.split('.')
  const group = compatibleUnits(stockUnit)
  const shift = 3 + 3 * (group.indexOf(unit) - group.indexOf(stockUnit)) - fraction.length
  let thousandths = BigInt(whole + fraction)
  if (shift < 0) {
    const divisor = BigInt(10) ** BigInt(-shift)
    if (thousandths % divisor !== BigInt(0)) return null
    thousandths /= divisor
  } else {
    thousandths *= BigInt(10) ** BigInt(shift)
  }
  if (thousandths <= BigInt(0) || thousandths > BigInt(9999999999)) return null
  return Number(thousandths) / 1000
}

export function checkProduction(ingredients: Ingredient[], selection: { product: RecipeProduct; count: number }[]) {
  const requirements = new Map<string, number>()
  const unknown: string[] = []
  for (const { product, count } of selection) {
    if (!count || !Number.isSafeInteger(count) || count < 1 || count > 100) continue
    const recipe = Object.entries(product.recipe)
    if (!recipe.length || recipe.some(([id]) => !ingredients.some(stock => stock.id === id))) {
      unknown.push(product.name)
      continue
    }
    for (const [id, quantity] of recipe) requirements.set(id, (requirements.get(id) ?? 0) + Math.round(quantity * 1000) * count)
  }
  const lines = ingredients.filter(ingredient => requirements.has(ingredient.id)).map(ingredient => {
    const needed = requirements.get(ingredient.id) ?? 0
    const onHand = Math.round(ingredient.quantity_available * 1000)
    return { ...ingredient, needed: needed / 1000, missing: Math.max(0, needed - onHand) / 1000 }
  })
  return { lines, unknown, fits: !unknown.length && lines.length > 0 && lines.every(line => line.missing === 0) }
}
