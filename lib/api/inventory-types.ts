export const ingredientUnits = ['g', 'kg', 'mL', 'L', 'pcs'] as const

export type Ingredient = {
  id: string
  name: string
  unit: string
  quantity_available: number
  reorder_threshold: number
  updated_at: string | null
}

export type RecipeProduct = {
  id: string
  name: string
  available: boolean
  has_options: boolean
  makeable: number | null
  recipe: Record<string, number>
}

export type StockChange = {
  id: string
  name: string
  unit: string
  type: 'top_up' | 'deduction' | 'adjustment'
  quantity: number
  reference_id: string | null
  notes: string | null
  performed_by: string | null
  created_at: string
}

export const wasteReasons = { spoiled: 'Spoiled', prep_loss: 'Preparation loss', damaged: 'Damaged', other: 'Other' } as const
export type WasteReason = keyof typeof wasteReasons
export type WasteEntry = { id: string; name: string; quantity: number; unit: string; reason: WasteReason;
  note: string | null; unit_cost: number | null; recorded_at: string; recorded_by: string | null }

export type InventoryData = { ingredients: Ingredient[]; products: RecipeProduct[]; history: StockChange[]; waste?: WasteEntry[] }
