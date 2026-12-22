BEGIN;

CREATE TABLE public.agent_action_requests (
  id uuid PRIMARY KEY,
  run_id uuid NOT NULL REFERENCES public.agent_runs(id),
  task_id uuid NOT NULL REFERENCES public.operations_tasks(id),
  task_version integer NOT NULL,
  staff_id uuid REFERENCES public.users(id),
  requested_by uuid REFERENCES public.users(id),
  status text NOT NULL DEFAULT 'proposed' CHECK(status IN ('proposed','approved','rejected','changes_requested','expired','completed','failed')),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  expires_at timestamptz NOT NULL,
  decided_by uuid REFERENCES public.users(id),
  decided_at timestamptz,
  completed_at timestamptz,
  message text CHECK(length(message)<=300)
);
CREATE INDEX agent_action_requests_recent ON public.agent_action_requests(created_at DESC);
CREATE TABLE public.agent_action_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  action_id uuid NOT NULL REFERENCES public.agent_action_requests(id),
  actor_id uuid REFERENCES public.users(id),
  transition text NOT NULL,
  details text CHECK(length(details)<=300),
  occurred_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.agent_action_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.agent_action_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.agent_action_requests,public.agent_action_audit FROM PUBLIC,anon,authenticated,service_role;
INSERT INTO public.operations_features(key,enabled,ready) VALUES('approved_task_actions',true,true);

CREATE FUNCTION public.agent_action_command(p_actor uuid,p_input jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE command text:=p_input->>'action'; id_value uuid:=(p_input->>'id')::uuid;
  a public.agent_action_requests; t public.operations_tasks; r public.agent_runs; o public.orders;
  enabled boolean; next_status text; reason text:=nullif(trim(p_input->>'reason'),'');
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF length(reason)>300 THEN RAISE EXCEPTION 'Use a note under 300 characters' USING ERRCODE='22023'; END IF;
  IF command='pause' OR command='resume' THEN
    UPDATE public.operations_features SET enabled=(command='resume'),updated_at=clock_timestamp(),updated_by=p_actor WHERE key='approved_task_actions';
    INSERT INTO public.activity_logs(user_id,action,entity_type) VALUES(p_actor,upper(command)||'_APPROVED_ACTIONS','agent_action');
    RETURN jsonb_build_object('enabled',command='resume');
  END IF;
  SELECT f.enabled INTO enabled FROM public.operations_features f WHERE key='approved_task_actions' FOR SHARE;
  IF id_value IS NULL THEN RAISE EXCEPTION 'Choose an action request' USING ERRCODE='22023'; END IF;
  IF command='propose' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('agent_action:'||id_value,0));
    SELECT * INTO a FROM public.agent_action_requests WHERE id=id_value;
    IF FOUND THEN
      IF (a.requested_by,a.run_id,a.task_id,a.staff_id) IS NOT DISTINCT FROM
         (p_actor,(p_input->>'run_id')::uuid,(p_input->>'task_id')::uuid,(p_input->>'staff_id')::uuid) THEN RETURN to_jsonb(a); END IF;
      RAISE EXCEPTION 'Action request ID is already in use' USING ERRCODE='23505';
    END IF;
    SELECT * INTO r FROM public.agent_runs WHERE id=(p_input->>'run_id')::uuid;
    SELECT * INTO t FROM public.operations_tasks WHERE id=(p_input->>'task_id')::uuid;
    IF r.id IS NULL OR r.created_at<clock_timestamp()-interval '15 minutes' OR t.status IS DISTINCT FROM 'queued'
        OR NOT EXISTS(SELECT 1 FROM public.agent_jobs j WHERE j.id=r.job_id AND j.generation=r.generation AND j.status='completed') THEN
      RAISE EXCEPTION 'Choose a queued task and a current review' USING ERRCODE='40001'; END IF;
    INSERT INTO public.agent_action_requests(id,run_id,task_id,task_version,staff_id,requested_by,expires_at,message)
    VALUES(id_value,r.id,t.id,t.version,(p_input->>'staff_id')::uuid,p_actor,r.created_at+interval '15 minutes',reason) RETURNING * INTO a;
  ELSE
    SELECT * INTO a FROM public.agent_action_requests WHERE id=id_value FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Action not found' USING ERRCODE='P0002'; END IF;
    IF command='execute' AND a.status='completed' THEN RETURN to_jsonb(a); END IF;
    IF command='execute' AND a.status<>'approved' THEN RAISE EXCEPTION 'A manager must approve this action first' USING ERRCODE='40001'; END IF;
    IF command IN ('approve','reject','request_changes') AND a.status<>'proposed' THEN
      RAISE EXCEPTION 'This action already has a decision' USING ERRCODE='40001'; END IF;
    IF command NOT IN ('execute','approve','reject','request_changes') OR command IS NULL THEN RAISE EXCEPTION 'Unsupported action' USING ERRCODE='22023'; END IF;
    IF command IN ('reject','request_changes') THEN
      IF reason IS NULL THEN RAISE EXCEPTION 'Record a reason for this decision' USING ERRCODE='22023'; END IF;
      next_status:=CASE WHEN command='reject' THEN 'rejected' ELSE 'changes_requested' END;
    ELSE
      SELECT * INTO r FROM public.agent_runs WHERE id=a.run_id;
      SELECT * INTO o FROM public.orders WHERE orders.id=r.order_id FOR SHARE;
      SELECT * INTO t FROM public.operations_tasks WHERE operations_tasks.id=a.task_id;
      IF a.expires_at<=clock_timestamp() OR t.version IS DISTINCT FROM a.task_version OR t.status IS DISTINCT FROM 'queued'
        OR o.status NOT IN ('active','billed') OR NOT EXISTS(SELECT 1 FROM public.agent_jobs j WHERE j.id=r.job_id AND j.generation=r.generation AND j.status='completed') THEN
        next_status:='expired'; reason:='The review or task changed. Propose a new action.';
      ELSIF command='approve' THEN next_status:='approved';
      ELSE
        IF enabled IS DISTINCT FROM true THEN RAISE EXCEPTION 'Approved actions are paused' USING ERRCODE='40001'; END IF;
        BEGIN
          PERFORM public.staff_assign_task(p_actor,a.task_id,a.task_version,a.staff_id,'Approved restaurant action');
          next_status:='completed';
        EXCEPTION WHEN SQLSTATE '22023' OR SQLSTATE '40001' OR SQLSTATE 'P0002' THEN
          next_status:='failed'; reason:='Current shift, qualification or workload prevented assignment.';
        END;
      END IF;
    END IF;
    UPDATE public.agent_action_requests SET status=next_status,message=COALESCE(reason,message),
      decided_by=CASE WHEN command<>'execute' THEN p_actor ELSE decided_by END,
      decided_at=CASE WHEN command<>'execute' THEN clock_timestamp() ELSE decided_at END,
      completed_at=CASE WHEN next_status IN ('completed','failed') THEN clock_timestamp() ELSE completed_at END
    WHERE id=a.id RETURNING * INTO a;
  END IF;
  INSERT INTO public.agent_action_audit(action_id,actor_id,transition,details) VALUES(a.id,p_actor,a.status,reason);
  RETURN to_jsonb(a);
END $$;

CREATE FUNCTION public.agent_action_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  RETURN jsonb_build_object('enabled',(SELECT enabled FROM public.operations_features WHERE key='approved_task_actions'),
    'actions',COALESCE((SELECT jsonb_agg(to_jsonb(a)||jsonb_build_object('task_title',t.title) ORDER BY a.created_at DESC)
      FROM (SELECT * FROM public.agent_action_requests ORDER BY created_at DESC LIMIT 50) a JOIN public.operations_tasks t ON t.id=a.task_id),'[]'),
    'tasks',COALESCE((SELECT jsonb_agg(to_jsonb(t)) FROM (SELECT id,title FROM public.operations_tasks WHERE status='queued' ORDER BY created_at LIMIT 50) t),'[]'),
    'runs',COALESCE((SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT a.id,a.summary,a.created_at FROM public.agent_runs a
      JOIN public.agent_jobs j ON a.job_id=j.id AND a.generation=j.generation WHERE j.status='completed'
      AND a.created_at>=now()-interval '15 minutes' ORDER BY a.created_at DESC LIMIT 25) r),'[]'));
END $$;
REVOKE ALL ON FUNCTION public.agent_action_command(uuid,jsonb),public.agent_action_workspace(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.agent_action_command(uuid,jsonb),public.agent_action_workspace(uuid) TO service_role;

COMMIT;
