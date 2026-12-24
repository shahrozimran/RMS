export type FloorParty = { id: string; party_number: number; size: number; preferred_section: string | null; arrived_at: string; held_table: number | null }
export type FloorTable = {
  id: number; table_number: string; section: string | null; capacity: number | null;
  status: 'free' | 'occupied' | 'reserved' | 'cleaning'; held_for?: string | null; session_id?: string | null; party_id?: string | null;
  party_number?: number | null; size?: number | null; seated_at?: string | null; departed_at?: string | null;
  cleaning_status?: 'queued' | 'assigned' | 'accepted' | 'started' | 'completed' | 'cancelled' | null;
  cleaner_id?: string | null; owner_name?: string | null; cleaner_name?: string | null; service_logged?: boolean;
  has_open_order?: boolean; payment_logged?: boolean; awaiting_payment?: boolean;
  section_covered?: boolean; turnover_samples?: number | null; release_from?: string | null; release_by?: string | null;
}
export type FloorHistory = { id: number; kind: string; occurred_at: string; party_number: number; table_number: string | null }
export type FloorData = { admin: boolean; actor_id: string; observed_at: string; tables: FloorTable[]; waitlist: FloorParty[];
  cleaningShift?: 'off_shift' | 'on_break' | 'on_shift';
  history: FloorHistory[]; sections: { name: string; owner_id: string | null }[]; team: { id: string; name: string }[] }

export type FloorCommand =
  | { type: 'arrive'; id: string; size: number; section: string | null }
  | { type: 'party'; id: string; action: 'hold' | 'unhold' | 'seat' | 'move' | 'service' | 'depart' | 'cancel' | 'no_show'; table?: number }
  | { type: 'clean'; id: string; action: 'start' | 'finish' }
  | { type: 'section'; section: string; owner: string | null }

export function seatingOptions(tables: FloorTable[], party: Pick<FloorParty, 'id' | 'size' | 'preferred_section'>) {
  return tables.filter(table => (table.capacity ?? 0) >= party.size && !table.has_open_order &&
    (table.status === 'free' || (table.status === 'reserved' && table.held_for === party.id)))
    .sort((a,b) => Number(b.held_for === party.id) - Number(a.held_for === party.id)
      || Number(b.section === party.preferred_section && Boolean(party.preferred_section)) - Number(a.section === party.preferred_section && Boolean(party.preferred_section))
      || Number(Boolean(b.section_covered)) - Number(Boolean(a.section_covered))
      || (a.capacity ?? 0) - (b.capacity ?? 0) || a.id - b.id)
}
