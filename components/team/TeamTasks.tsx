'use client'

import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react'
import LocalDateTime from '@/components/ui/LocalDateTime'
import { pollVisible } from '@/lib/utils/poll'
import '../kitchen/kitchen.css'

const kinds = { manual: 'General', kitchen: 'Kitchen', service: 'Service', cleaning: 'Cleaning' }
const statuses = { queued: 'Unassigned', assigned: 'Assigned', accepted: 'Accepted', started: 'In progress' }
const actions = { assigned: 'accept', accepted: 'start', started: 'complete' } as const
type Task = { id: string; title: string; kind: keyof typeof kinds; status: keyof typeof statuses; version: number;
  assigned_to: string | null; estimated_minutes: number; priority: number; assignee: string | null; station: string | null; station_id: string | null;
  service_section?: string | null; section_owner?: string | null; created_at: string }
type Member = { id: string; name: string; role: string; task_limit: number; active_tasks: number; on_shift: boolean; on_break?: boolean;
  qualifications: string[]; open_minutes?: number; shift_seconds?: number | null; break_seconds?: number | null }
type Handover = { task_id: string; task_version: number; title: string; notes: string; proposed_owner: string }
type Workspace = { admin:boolean; breaks?:boolean; on_shift?:boolean; on_break?:boolean; workload?:boolean; supports_handovers?: boolean;
  supports_handover_withdrawal?: boolean; handovers?: Handover[]; tasks:Task[]; team:Member[]; stations:{ id:string;name:string }[];
  sections?: { name: string; owner_id: string | null }[] }

const sampleTeam: Workspace = {
  admin:true,breaks:true,
  stations:[{id:'sample-kitchen',name:'Main kitchen'}],
  team:[{id:'sample-worker',name:'Maya Chen',role:'Waiter',task_limit:4,active_tasks:0,on_shift:true,qualifications:['sample-kitchen']}],
  tasks:[{ id:'sample-task',title:'Check the prep station',kind:'kitchen',status:'queued',version:1,assigned_to:null,
    estimated_minutes:10,priority:1,assignee:null,station:'Main kitchen',station_id:'sample-kitchen',created_at:'2026-12-19T14:10:00Z' }],
}

export default function TeamTasks({ preview = false }: { preview?: boolean }) {
  const [data,setData] = useState<Workspace | null>(preview ? sampleTeam : null)
  const [installed,setInstalled] = useState(true)
  const [busy,setBusy] = useState(false)
  const [loadError,setLoadError] = useState('')
  const [actionError,setActionError] = useState('')
  const [notice,setNotice] = useState('')
  const requestVersion = useRef(0)
  const refresh = useCallback(async (signal?: AbortSignal) => {
    const version = ++requestVersion.current
    try {
      const response = await fetch('/api/team-tasks',{ cache:'no-store',signal })
      const next = await response.json()
      if (!response.ok) throw new Error(next.error || 'Tasks are unavailable.')
      if (signal?.aborted || version !== requestVersion.current) return
      setInstalled(next.installed); setData(next.data); setLoadError('')
    } catch (cause) {
      if (!signal?.aborted && version === requestVersion.current) setLoadError(cause instanceof Error ? cause.message : 'Tasks are unavailable.')
    }
  },[])
  useEffect(() => {
    if (preview) return
    const controller = new AbortController()
    const stop = pollVisible(() => refresh(controller.signal),7000)
    return () => { controller.abort(); stop() }
  },[refresh,preview])

  async function submit(body: object) {
    setBusy(true); setNotice(''); setActionError('')
    try {
      if (preview) {
        setNotice('Sample workspace. Task assignments are saved in the signed-in workspace.')
        return false
      }
      const response = await fetch('/api/team-tasks',{ method:'POST',headers:{ 'Content-Type':'application/json' },body:JSON.stringify(body) })
      const result = await response.json()
      if (!response.ok) throw new Error(result.error || 'The task could not be updated.')
      setNotice('Changes saved.')
      return true
    } catch (cause) { setActionError(cause instanceof Error ? cause.message : 'The task could not be updated.'); return false }
    finally { if (!preview) await refresh(); setBusy(false) }
  }

  return <div className="kitchen-workspace">
    <div className="workspace-title"><div><h1>{data?.admin ? 'Team tasks' : 'My tasks'}</h1>
      <p>{data?.admin ? 'Assign work and see who is available.' : 'Accept work, start it, and record when it is done.'}</p></div>
      {!preview && <button className="btn btn-secondary" onClick={() => void refresh()}>Refresh</button>}</div>
    {loadError && <p className="notice" role="alert">{loadError}</p>}
    {actionError && <p className="notice" role="alert">{actionError}</p>}
    {notice && <p className="notice" role="status">{notice}</p>}
    {!installed && <p className="notice">Team tasks are waiting for database setup.</p>}
    {!data && installed && !loadError && <p role="status">Loading tasks…</p>}
    {data && <>
      {!data.admin && data.breaks && data.on_shift && <div className="kitchen-toolbar">
        <span>{data.on_break ? 'On break' : 'On shift'}</span>
        <button className="btn btn-secondary" disabled={busy} onClick={()=>void submit({type:'break',onBreak:!data.on_break})}>{data.on_break ? 'End break' : 'Start break'}</button>
      </div>}
      {data.admin && <AdminTaskForms data={data} busy={busy} submit={submit}/>}
      {data.admin && data.workload && <details className="panel kitchen-settings"><summary>Team workload and breaks</summary>
        {data.team.length ? <table className="data-table"><thead><tr><th>Team member</th><th>Availability</th><th>Open work</th><th>Current shift</th><th>Recorded breaks</th></tr></thead>
          <tbody>{data.team.map(member => <tr key={member.id}>
            <td>{member.name}</td><td>{member.on_break ? 'On break' : member.on_shift ? 'On shift' : 'Off shift'}</td>
            <td>{member.active_tasks} of {member.task_limit} tasks · {member.open_minutes} min estimated</td>
            <td>{member.shift_seconds == null ? '—' : `${Math.floor(member.shift_seconds / 60)} min`}</td>
            <td>{member.break_seconds == null ? '—' : `${Math.floor(member.break_seconds / 60)} min`}</td>
          </tr>)}</tbody></table> : <p className="muted">No active team members.</p>}
      </details>}
      {!!data.handovers?.length && <section className="panel"><div className="panel-heading"><h2>Pending handovers</h2></div>
        <div className="kitchen-ticket-list">{data.handovers.map(handover => <article key={handover.task_id} className="kitchen-ticket">
          <h3>{handover.title}</h3><p>{handover.notes}</p>
          {data.admin ? <><p>Waiting for {handover.proposed_owner}</p>{data.supports_handover_withdrawal && <button type="button" className="btn btn-secondary"
            disabled={busy} onClick={() => void submit({ type: 'withdraw_handover', id: handover.task_id, version: handover.task_version })}>Withdraw handover</button>}</> : <button type="button" className="btn btn-primary"
            disabled={busy || !data.on_shift || data.on_break} onClick={() => void submit({ type: 'take_over', id: handover.task_id, version: handover.task_version })}>Accept handover</button>}
        </article>)}</div>
      </section>}
      <section className="panel"><div className="panel-heading"><h2>Open tasks</h2></div>
        <div className="kitchen-ticket-list">{data.tasks.length ? data.tasks.map(task => <article key={task.id} className="kitchen-ticket">
          <div className="kitchen-ticket-meta"><span>{[kinds[task.kind],task.station,task.service_section].filter(Boolean).join(' · ')}</span><strong>{statuses[task.status]}</strong></div>
          <h3>{task.title}</h3>
          <p>{task.priority ? 'Priority · ' : ''}{task.estimated_minutes} min{task.assignee && data.admin ? ` · ${task.assignee}` : ''}</p>
          <p className="muted">Added <LocalDateTime value={task.created_at} mode="date"/> · <LocalDateTime value={task.created_at}/></p>
          {data.admin && task.status !== 'started' && <AssignmentForm task={task} team={data.team} busy={busy} submit={submit}/>}
          {data.admin && data.supports_handovers && task.status === 'started' && task.kind !== 'cleaning'
            && !data.handovers?.some(handover => handover.task_id === task.id)
            && <AssignmentForm task={task} team={data.team} busy={busy} submit={submit} handover/>}
          {data.admin ? <button className="btn btn-secondary" disabled={busy} onClick={() => void submit({ type:'advance',id:task.id,version:task.version,action:'cancel' })}>Cancel task</button>
            : task.status !== 'queued' && <button className="btn btn-primary" disabled={busy} onClick={() => void submit({ type:'advance',id:task.id,version:task.version,action:actions[task.status as keyof typeof actions] })}>
              {{ assigned:'Accept task',accepted:'Start task',started:'Mark complete' }[task.status]}</button>}
        </article>) : <p className="muted">No open tasks.</p>}</div>
      </section>
    </>}
  </div>
}

type Submit = (body: object) => Promise<boolean>

function AssignmentForm({ task,team,busy,submit,handover }: { task:Task;team:Member[];busy:boolean;submit:Submit;handover?: boolean }) {
  const reassign = task.status !== 'queued'
  function assign(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const fields = new FormData(event.currentTarget)
    const staff = String(fields.get('staff')) || null
    const reason = String(fields.get('reason') ?? '')
    void submit(handover ? { type:'handover',id:task.id,version:task.version,staff,notes:reason }
      : { type:'assign',id:task.id,version:task.version,staff,reason })
  }
  return <details><summary>{handover ? 'Hand over task' : reassign ? 'Reassign task' : 'Assign task'}</summary><form className="kitchen-plan-form" onSubmit={assign}>
    <label className="input-group"><span className="input-label">Team member</span>
      <select className="input" name="staff" required={reassign}><option value="">{reassign ? 'Choose a team member' : 'Choose by workload and qualifications'}</option>
        {team.filter(member => member.on_shift && !member.on_break && member.active_tasks < member.task_limit && member.id !== task.assigned_to
          && (!task.station_id || member.qualifications.includes(task.station_id)) && (!task.service_section || task.section_owner === member.id))
          .map(member => <option key={member.id} value={member.id}>{member.name} · {member.active_tasks}/{member.task_limit} tasks</option>)}</select></label>
    {reassign && <label className="input-group"><span className="input-label">{handover ? 'Handover notes and next steps' : 'Reason for reassignment'}</span><input className="input" name="reason" required minLength={3} maxLength={200}/></label>}
    <button className="btn btn-primary" disabled={busy}>{handover ? 'Request handover' : reassign ? 'Save reassignment' : 'Assign'}</button>
  </form></details>
}

function AdminTaskForms({ data,busy,submit }: { data:Workspace;busy:boolean;submit:Submit }) {
  const [kind,setKind] = useState<keyof typeof kinds>('manual')
  const [staff,setStaff] = useState('')
  const [station,setStation] = useState('')
  const member = data.team.find(item => item.id===staff)
  return <details className="panel kitchen-settings"><summary>Create tasks or manage eligibility</summary>
    <div className="kitchen-settings-grid">
      <div><h2>New task</h2><form onSubmit={async event => {
        event.preventDefault(); const form=event.currentTarget; const fields=new FormData(form)
        const section = fields.get('section')
        if (await submit({ type:'create',title:String(fields.get('title')),kind,station:kind==='kitchen' ? String(fields.get('station')) : null,
          ...(typeof section === 'string' && section ? { section } : {}),
          minutes:Number(fields.get('minutes')),priority:fields.get('priority')==='on' })) { form.reset(); setKind('manual') }
      }}><label className="input-group"><span className="input-label">Task name</span><input className="input" name="title" required maxLength={100}/></label>
        <label className="input-group"><span className="input-label">Type</span><select className="input" value={kind} onChange={event => setKind(event.target.value as keyof typeof kinds)}>
          {Object.entries(kinds).map(([key,label]) => <option key={key} value={key}>{label}</option>)}</select></label>
        {kind==='kitchen' && <label className="input-group"><span className="input-label">Kitchen station</span><select className="input" name="station" required>
          <option value="">Choose station</option>{data.stations.map(item=><option key={item.id} value={item.id}>{item.name}</option>)}</select></label>}
        {kind==='service' && !!data.sections?.length && <label className="input-group"><span className="input-label">Floor section</span>
          <select className="input" name="section"><option value="">Any floor section</option>
            {data.sections.map(section => <option key={section.name}>{section.name}</option>)}</select>
          <small>Section tasks go to the section owner set in Floor service.</small>
        </label>}
        <label className="input-group"><span className="input-label">Estimated minutes</span><input className="input" name="minutes" type="number" min={1} max={240} defaultValue={10} required/></label>
        <label><input name="priority" type="checkbox"/> Priority</label><button className="btn btn-primary" disabled={busy}>Create task</button>
      </form></div>
      <div><h2>Team eligibility</h2><label className="input-group"><span className="input-label">Team member</span><select className="input" value={staff} onChange={event=>{setStaff(event.target.value);setStation('')}}>
        <option value="">Choose team member</option>{data.team.map(item=><option key={item.id} value={item.id}>{item.name} · {item.on_break ? 'On break' : item.on_shift ? 'On shift' : 'Off shift'}</option>)}</select></label>
        {member && <form key={`${member.id}:${member.task_limit}:${station}:${member.qualifications.includes(station)}`} onSubmit={event=>{
          event.preventDefault(); const fields=new FormData(event.currentTarget)
          void submit({ type:'setup',staff,station:station || null,limit:Number(fields.get('limit')),qualified:fields.get('qualified')==='on' })
        }}><p>{member.active_tasks} open assignments</p>
          <label className="input-group"><span className="input-label">Open task limit</span><input className="input" name="limit" type="number" min={1} max={20} defaultValue={member.task_limit} required/></label>
          <label className="input-group"><span className="input-label">Station qualification</span><select className="input" value={station} onChange={event=>setStation(event.target.value)}>
            <option value="">Leave qualifications unchanged</option>{data.stations.map(item=><option key={item.id} value={item.id}>{item.name}</option>)}</select></label>
          {station && <label><input name="qualified" type="checkbox" defaultChecked={member.qualifications.includes(station)}/> Qualified for this station</label>}
          <button className="btn btn-secondary" disabled={busy}>Save eligibility</button>
        </form>}
      </div>
    </div>
  </details>
}
