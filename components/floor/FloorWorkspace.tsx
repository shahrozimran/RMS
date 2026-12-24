'use client'

import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react'
import { Armchair, Clock3, RefreshCw, Users } from 'lucide-react'
import LocalDateTime from '@/components/ui/LocalDateTime'
import { seatingOptions, type FloorCommand, type FloorData, type FloorParty, type FloorTable } from '@/lib/floor/types'
import { pollVisible } from '@/lib/utils/poll'
import './floor.css'

const sampleTime = '2026-12-19T14:15:00Z'
const sample: FloorData = {
  admin:true,actor_id:'sample-host',observed_at:sampleTime,cleaningShift:'on_shift',sections:[{name:'Main room',owner_id:'sample-host'},{name:'Patio',owner_id:null}],
  team:[{id:'sample-host',name:'Maya Chen'}],history:[],
  waitlist:[{id:'sample-party',party_number:4,size:3,preferred_section:'Main room',arrived_at:sampleTime,held_table:null}],
  tables:[{id:1,table_number:'01',section:'Main room',capacity:4,status:'free',section_covered:true},
    {id:2,table_number:'02',section:'Patio',capacity:2,status:'free'},
    {id:3,table_number:'03',section:'Main room',capacity:4,status:'occupied',session_id:'sample-seated',party_id:'sample-seated-party',
      party_number:3,size:2,owner_name:'Maya Chen',seated_at:sampleTime,turnover_samples:0,service_logged:true},
    {id:4,table_number:'04',section:'Main room',capacity:6,status:'cleaning',session_id:'sample-cleaning',departed_at:sampleTime,cleaning_status:'queued'}],
}
const statusLabels = { free:'Available', occupied:'In service', reserved:'Held', cleaning:'Cleaning needed' }
const eventLabels: Record<string,string> = { arrived:'Joined waitlist',held:'Table held',hold_released:'Hold released',seated:'Seated',
  order_linked:'Order placed',service:'Service started',billed:'Bill opened',paid:'Payment recorded',departed:'Departed',moved:'Moved tables',
  cleaning_started:'Cleaning started',released:'Table available',cancelled:'Cancelled',no_show:'No show' }
const messages: Record<string,string> = { arrive:'Party added to the waitlist.',hold:'Table held for this party.',unhold:'Hold released.',seat:'Party seated.',
  move:'Party moved. The previous table needs cleaning.',service:'Service recorded.',depart:'Departure recorded. A cleaning task was created.',
  cancel:'Party cancelled.',no_show:'Party marked as a no show.',start:'Cleaning started.',finish:'Cleaning complete.',section:'Section assignment saved.' }
type Send = (command:FloorCommand) => Promise<boolean>

function canClaimCleaning(table: FloorTable, actor: string) {
  return table.cleaning_status==='queued' || table.cleaning_status==='cancelled' ||
    (table.cleaner_id===actor && (table.cleaning_status==='assigned' || table.cleaning_status==='accepted'))
}

export default function FloorWorkspace({preview=false}:{preview?:boolean}) {
  const [data,setData]=useState<FloorData|null>(preview ? sample : null)
  const [installed,setInstalled]=useState(true)
  const [busy,setBusy]=useState(false)
  const [error,setError]=useState('')
  const [loadError,setLoadError]=useState('')
  const [notice,setNotice]=useState('')
  const [filter,setFilter]=useState('')
  const requestVersion=useRef(0)
  const sending=useRef(false)
  const refresh=useCallback(async(signal?:AbortSignal)=>{
    const version=++requestVersion.current
    try {
      const response=await fetch('/api/floor',{cache:'no-store',signal})
      const result=await response.json()
      if (!response.ok) throw new Error(result.error || 'Floor service could not be loaded.')
      if (signal?.aborted || version!==requestVersion.current) return
      setData(result.data);setInstalled(result.installed);setLoadError('')
    } catch(error) {
      if (!signal?.aborted && version===requestVersion.current) setLoadError(error instanceof Error ? error.message : 'Floor service could not be loaded.')
    }
  },[])
  useEffect(()=>{
    if (preview) return
    const controller=new AbortController()
    const stop=pollVisible(()=>refresh(controller.signal),5000)
    return ()=>{controller.abort();stop()}
  },[preview,refresh])

  async function send(command:FloorCommand) {
    if(sending.current) return false
    sending.current=true;setBusy(true);setError('');setNotice('')
    try {
      if (preview) setData(current=>current && runPreview(current,command))
      else {
        const response=await fetch('/api/floor',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(command)})
        if (!response.ok) throw new Error((await response.json()).error || 'Your changes could not be saved.')
      }
      setNotice(messages['action' in command ? command.action : command.type]);return true
    } catch(error) { setError(error instanceof Error ? error.message : 'Your changes could not be saved.');return false }
    finally { if(!preview) await refresh();sending.current=false;setBusy(false) }
  }

  async function becomeAvailable(onBreak: boolean) {
    if(sending.current) return
    sending.current=true
    setBusy(true);setError('');setNotice('')
    try {
      const response = onBreak
        ? await fetch('/api/team-tasks',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({type:'break',onBreak:false})})
        : await fetch('/api/shifts',{method:'POST'})
      if (!response.ok) throw new Error((await response.json()).error || 'Your shift could not be updated.')
      setNotice(onBreak ? 'Break ended. You can now start cleaning.' : 'Shift started. You can now start cleaning.')
    } catch(error) { setError(error instanceof Error ? error.message : 'Your shift could not be updated.') }
    finally { await refresh();sending.current=false;setBusy(false) }
  }

  const locked=busy || Boolean(loadError)
  const needsShift = data && data.cleaningShift && data.cleaningShift!=='on_shift' &&
    data.tables.some(table=>table.departed_at && canClaimCleaning(table,data.actor_id))
  const onBreak = data?.cleaningShift==='on_break'
  return <div className="floor-workspace">
    <div className="workspace-title"><div><h1>Floor service</h1><p>Seat waiting parties and see which tables are ready for the next guests.</p></div>
      {!preview && <button className="btn btn-secondary" onClick={()=>void refresh()}><RefreshCw size={15}/> Refresh</button>}</div>
    {notice && <p className="notice" role="status">{notice}</p>}
    {(error || loadError) && <p className="alert" role="alert">{error || loadError}{loadError && data ? ' Refresh to resume changes.' : ''}</p>}
    {!installed && <p className="notice">Floor service is waiting for database setup.</p>}
    {!data && installed && !loadError && <p role="status">Opening floor service…</p>}
    {data && <>
      {needsShift && <div className="floor-actions">
        <p>{onBreak ? 'End your break to start cleaning.' : 'Clock in to start cleaning.'}</p>
        <button type="button" className="btn btn-secondary btn-sm" disabled={locked} onClick={()=>void becomeAvailable(onBreak)}>
          {onBreak ? 'End break' : 'Start your shift'}
        </button>
      </div>}
      <div className="floor-summary">
        <span><Users size={17}/> <strong>{data.waitlist.length}{data.waitlist.length===100 ? '+' : ''}</strong> waiting</span>
        <span><Armchair size={17}/> <strong>{data.tables.filter(table=>table.status==='free').length}</strong> available</span>
        <span><Clock3 size={17}/> <strong>{data.tables.filter(table=>table.status==='cleaning').length}</strong> to clean</span>
      </div>
      <div className="floor-layout">
        <section className="panel floor-waitlist"><div className="panel-heading"><div><h2>Waitlist</h2><p>Oldest arrivals first</p></div></div>
          <ArrivalForm sections={data.sections} busy={locked} send={send}/>
          <div className="floor-card-list">{data.waitlist.length ? data.waitlist.map((party,index)=><WaitlistCard key={party.id} party={party} position={index+1}
            tables={data.tables} busy={locked} send={send}/>) : <p className="muted">No parties waiting.</p>}</div>
        </section>
        <section className="panel"><div className="panel-heading"><div><h2>Tables</h2><p>Track service, departure, and cleaning.</p></div>
          {data.sections.length>0 && <select className="input floor-filter" aria-label="Filter by section" value={filter} onChange={event=>setFilter(event.target.value)}>
            <option value="">All sections</option>{data.sections.map(section=><option key={section.name}>{section.name}</option>)}</select>}</div>
          <div className="floor-grid">{data.tables.filter(table=>!filter || table.section===filter).map(table=><TableCard key={table.id} table={table}
            data={data} busy={locked} send={send}/>)}</div>
          {!data.tables.length && <p className="floor-empty">Add tables in Tables &amp; floor to start seating guests.</p>}
        </section>
      </div>
      <details className="panel floor-details"><summary>Recent floor activity</summary>
        {data.history.length ? <ol className="floor-history">{data.history.map(event=><li key={event.id}><span>{eventLabels[event.kind] ?? event.kind} · Party {event.party_number}{event.table_number ? ` · Table ${event.table_number}` : ''}</span>
          <span><LocalDateTime value={event.occurred_at}/></span></li>)}</ol> : <p>No floor events yet.</p>}
      </details>
      {data.admin && data.sections.length>0 && <details className="panel floor-details"><summary>Assign section owners</summary>
        {data.sections.map(section=><form className="floor-actions" key={`${section.name}:${section.owner_id}`} onSubmit={event=>{
          event.preventDefault();const owner=String(new FormData(event.currentTarget).get('owner'))
          void send({type:'section',section:section.name,owner:owner || null})
        }}><label className="input-group"><span className="input-label">{section.name}</span><select className="input" name="owner" defaultValue={section.owner_id ?? ''}>
          <option value="">No owner</option>{data.team.map(member=><option key={member.id} value={member.id}>{member.name}</option>)}</select></label>
          <button className="btn btn-secondary" disabled={locked}>Save owner</button></form>)}
      </details>}
    </>}
  </div>
}

function ArrivalForm({sections,busy,send}:{sections:FloorData['sections'];busy:boolean;send:Send}) {
  const request=useRef<Extract<FloorCommand,{type:'arrive'}>|null>(null)
  async function arrive(event:FormEvent<HTMLFormElement>) {
    event.preventDefault();const form=event.currentTarget;const fields=new FormData(form)
    const size=Number(fields.get('size'));const section=String(fields.get('section') ?? '') || null
    if (!request.current || request.current.size!==size || request.current.section!==section) request.current={type:'arrive',id:crypto.randomUUID(),size,section}
    if(await send(request.current)){request.current=null;form.reset()}
  }
  return <form className="floor-arrival" onSubmit={arrive}>
    <label className="input-group"><span className="input-label">Party size</span><input className="input" name="size" type="number" min={1} max={50} defaultValue={2} required/></label>
    {!!sections.length && <label className="input-group"><span className="input-label">Preferred section</span><select className="input" name="section"><option value="">Any section</option>
      {sections.map(section=><option key={section.name}>{section.name}</option>)}</select></label>}
    <button className="btn btn-primary" disabled={busy}>Add party</button>
  </form>
}

function WaitlistCard({party,position,tables,busy,send}:{party:FloorParty;position:number;tables:FloorTable[];busy:boolean;send:Send}) {
  const [selection,setSelection]=useState(0)
  const options=seatingOptions(tables,party)
  const available=options.filter(table=>!party.held_table || table.id===party.held_table)
  const chosen=available.find(table=>table.id===selection) ?? available[0]
  const hold=tables.find(table=>table.id===party.held_table)
  return <article className="floor-card"><div className="floor-card-top"><h3>Party {party.party_number}</h3><span>#{position} in line</span></div>
    <p>{party.size} guests{party.preferred_section ? ` · ${party.preferred_section}` : ''} · Arrived <LocalDateTime value={party.arrived_at}/></p>
    {hold && <p>Holding table {hold.table_number}</p>}
    {available.length>0 ? <label className="input-group"><span className="input-label">Table for party {party.party_number}</span>
      <select className="input" value={chosen?.id ?? ''} onChange={event=>setSelection(Number(event.target.value))}>
        {available.map((table,index)=><option key={table.id} value={table.id}>{table.table_number} · {table.capacity} seats{index===0 ? ' · Suggested' : ''}</option>)}</select></label>
      : <p className="muted">No available table fits this party.</p>}
    <div className="floor-actions">
      <button className="btn btn-primary btn-sm" disabled={busy || !chosen} onClick={()=>void send({type:'party',id:party.id,action:'seat',table:chosen?.id})}>Seat party</button>
      {hold ? <button className="btn btn-secondary btn-sm" disabled={busy} onClick={()=>void send({type:'party',id:party.id,action:'unhold'})}>Release hold</button>
        : <button className="btn btn-secondary btn-sm" disabled={busy || !chosen} onClick={()=>void send({type:'party',id:party.id,action:'hold',table:chosen?.id})}>Hold table</button>}
    </div>
    <details><summary>Remove party</summary><div className="floor-actions">
      <button className="btn btn-secondary btn-sm" disabled={busy} onClick={()=>void send({type:'party',id:party.id,action:'cancel'})}>Cancel party</button>
      <button className="btn btn-secondary btn-sm" disabled={busy} onClick={()=>void send({type:'party',id:party.id,action:'no_show'})}>Mark no show</button>
    </div></details>
  </article>
}

function TableCard({table,data,busy,send}:{table:FloorTable;data:FloorData;busy:boolean;send:Send}) {
  const [moveTo,setMoveTo]=useState('')
  const moves=seatingOptions(data.tables,{id:table.party_id ?? '',size:table.size ?? 1,preferred_section:table.section})
  const managed=Boolean(table.session_id)
  const seated=managed && !table.departed_at
  const cleaning=managed && Boolean(table.departed_at)
  const ownsCleaning=table.cleaner_id===data.actor_id
  const canStart=canClaimCleaning(table,data.actor_id)
  const canFinish=table.cleaning_status==='started' && (ownsCleaning || data.admin)
  return <article className="floor-card"><div className="floor-card-top"><h3>Table {table.table_number}</h3>
    <span className={`badge ${table.status==='free' ? 'badge-green' : table.status==='cleaning' ? 'badge-orange' : ''}`}>
      {table.cleaning_status==='started' ? 'Cleaning' : statusLabels[table.status]}</span></div>
    <p>{table.capacity ?? 'Unknown'} seats{table.section ? ` · ${table.section}` : ''}</p>
    {seated && table.party_id && <>
      <p><strong>Party {table.party_number}</strong> · {table.size} guests{table.owner_name ? ` · ${table.owner_name}` : ''}</p>
      {table.seated_at && <p>Seated <LocalDateTime value={table.seated_at}/> · {table.awaiting_payment ? 'Awaiting payment' : table.payment_logged && !table.has_open_order
        ? 'Paid, guests still seated' : table.service_logged ? 'Service started' : 'Awaiting service'}</p>}
      {table.release_from && table.release_by ? <p className="muted">Estimated available <LocalDateTime value={table.release_from}/>–<LocalDateTime value={table.release_by}/> · {table.turnover_samples} past visits</p>
        : <p className="muted">No reliable release estimate yet.</p>}
      <div className="floor-actions">
        {!table.service_logged && <button className="btn btn-secondary btn-sm" disabled={busy} onClick={()=>void send({type:'party',id:table.party_id!,action:'service'})}>Start service</button>}
        <button className="btn btn-secondary btn-sm" disabled={busy || table.has_open_order} onClick={()=>void send({type:'party',id:table.party_id!,action:'depart'})}>Mark departed</button>
      </div>
      {table.has_open_order && <p className="muted">Close the open order before marking this party departed.</p>}
      {moves.length>0 && <details><summary>Move party</summary>
        {table.has_open_order && <p>Open checks and payments already recorded move with the party.</p>}
        <div className="floor-actions">
        <select className="input" aria-label={`New table for party ${table.party_number}`} value={moveTo} onChange={event=>setMoveTo(event.target.value)}>
          <option value="">Choose table</option>{moves.map(item=><option key={item.id} value={item.id}>{item.table_number} · {item.capacity} seats</option>)}</select>
        <button className="btn btn-secondary btn-sm" disabled={busy || !moves.some(item=>item.id===Number(moveTo))}
          onClick={()=>void send({type:'party',id:table.party_id!,action:'move',table:Number(moveTo)})}>Confirm move</button>
      </div></details>}
    </>}
    {cleaning && <>
      <p>{table.cleaner_name ? `Cleaner: ${table.cleaner_name}` : 'Cleaning task is open.'}</p>
      {canStart && <button className="btn btn-primary btn-sm" disabled={busy || data.cleaningShift==='off_shift' || data.cleaningShift==='on_break'}
        onClick={()=>void send({type:'clean',id:table.session_id!,action:'start'})}>Start cleaning</button>}
      {canFinish && <button className="btn btn-primary btn-sm" disabled={busy} onClick={()=>void send({type:'clean',id:table.session_id!,action:'finish'})}>Finish cleaning</button>}
    </>}
    {!managed && table.status==='occupied' && <p className="muted">Occupancy is managed by the existing table or POS workflow.</p>}
  </article>
}

function runPreview(data:FloorData,command:FloorCommand):FloorData {
  if (command.type==='arrive') return {...data,waitlist:[...data.waitlist,{id:command.id,size:command.size,preferred_section:command.section,
    arrived_at:new Date().toISOString(),party_number:Math.max(4,...data.waitlist.map(item=>item.party_number),...data.tables.map(table=>table.party_number ?? 0))+1,held_table:null}]}
  if (command.type==='section') return {...data,sections:data.sections.map(section=>section.name===command.section ? {...section,owner_id:command.owner} : section)}
  if (command.type==='clean') return {...data,tables:data.tables.map(table=>table.session_id!==command.id ? table : command.action==='start'
    ? {...table,cleaning_status:'started',cleaner_id:data.actor_id,cleaner_name:'Maya Chen'}
    : {...table,status:'free',session_id:null,party_id:null,party_number:null,departed_at:null,cleaning_status:null,cleaner_id:null,cleaner_name:null})}
  const party=data.waitlist.find(item=>item.id===command.id)
  const occupied=data.tables.find(table=>table.party_id===command.id && !table.departed_at)
  const now=new Date().toISOString()
  return {...data,waitlist:data.waitlist.flatMap(item=>{
    if (item.id!==command.id) return [item]
    if (command.action==='hold') return [{...item,held_table:command.table ?? null}]
    if (command.action==='unhold') return [{...item,held_table:null}]
    return []
  }),tables:data.tables.map(table=>{
    if (command.action==='hold' && table.id===command.table) return {...table,status:'reserved',held_for:command.id}
    if (table.held_for===command.id && ['unhold','cancel','no_show'].includes(command.action)) return {...table,status:'free',held_for:null}
    if (table.id===command.table && (command.action==='seat' || command.action==='move')) return {...table,status:'occupied',held_for:null,
      session_id:crypto.randomUUID(),party_id:command.id,party_number:party?.party_number ?? occupied?.party_number,
      size:party?.size ?? occupied?.size,seated_at:now,service_logged:false}
    if (table.id===occupied?.id && (command.action==='depart' || command.action==='move')) return {...table,status:'cleaning',departed_at:now,cleaning_status:'queued'}
    if (table.id===occupied?.id && command.action==='service') return {...table,service_logged:true}
    return table
  })}
}
