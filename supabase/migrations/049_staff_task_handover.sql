BEGIN;

CREATE TABLE public.staff_task_handovers (
  task_id uuid NOT NULL REFERENCES public.operations_tasks(id),
  task_version integer NOT NULL,
  from_staff uuid REFERENCES public.users(id) ON DELETE SET NULL,
  to_staff uuid REFERENCES public.users(id) ON DELETE SET NULL,
  requested_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  notes text NOT NULL CHECK(length(notes) BETWEEN 3 AND 200),
  requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  accepted_at timestamptz,
  PRIMARY KEY(task_id,task_version)
);
CREATE INDEX staff_task_handovers_recipient ON public.staff_task_handovers(to_staff) WHERE accepted_at IS NULL;
ALTER TABLE public.staff_task_handovers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.staff_task_handovers FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.ops_validate_task_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
BEGIN
 IF TG_OP='INSERT' THEN
   IF NEW.status<>'queued' OR NEW.version<>1 OR NEW.assigned_to IS NOT NULL THEN RAISE EXCEPTION 'Tasks must begin in the queue' USING ERRCODE='22023'; END IF;
   NEW.created_at:=clock_timestamp(); NEW.updated_at:=NEW.created_at;
   NEW.assigned_at:=NULL; NEW.accepted_at:=NULL; NEW.started_at:=NULL; NEW.completed_at:=NULL;
   RETURN NEW;
 END IF;
 IF NEW.id<>OLD.id OR NEW.restaurant_id<>OLD.restaurant_id OR NEW.kind<>OLD.kind THEN RAISE EXCEPTION 'Task identity cannot change' USING ERRCODE='22023'; END IF;
 IF OLD.status='started' AND NEW.status='started' AND NEW.assigned_to IS DISTINCT FROM OLD.assigned_to
   AND EXISTS(SELECT FROM public.staff_task_handovers WHERE task_id=OLD.id AND task_version=OLD.version
      AND from_staff=OLD.assigned_to AND to_staff=NEW.assigned_to AND accepted_at IS NOT NULL) THEN
   NEW.created_at:=OLD.created_at; NEW.assigned_at:=OLD.assigned_at; NEW.accepted_at:=OLD.accepted_at;
   NEW.started_at:=OLD.started_at; NEW.completed_at:=OLD.completed_at;
   NEW.version:=OLD.version+1; NEW.updated_at:=clock_timestamp();
   RETURN NEW;
 END IF;
 IF NEW.status=OLD.status THEN
   IF NEW.assigned_to IS DISTINCT FROM OLD.assigned_to THEN RAISE EXCEPTION 'Use an assignment transition' USING ERRCODE='22023'; END IF;
   RETURN OLD;
 END IF;
 IF NOT ((OLD.status='queued' AND NEW.status IN ('assigned','cancelled'))
   OR (OLD.status='assigned' AND NEW.status IN ('accepted','queued','cancelled'))
   OR (OLD.status='accepted' AND NEW.status IN ('started','queued','cancelled'))
   OR (OLD.status='started' AND NEW.status IN ('completed','cancelled'))) THEN
   RAISE EXCEPTION 'Invalid task transition' USING ERRCODE='22023';
 END IF;
 IF NEW.status='assigned' AND NOT EXISTS(SELECT 1 FROM public.users WHERE id=NEW.assigned_to AND status='active') THEN
   RAISE EXCEPTION 'An active team member is required' USING ERRCODE='22023';
 END IF;
 IF OLD.status IN ('assigned','accepted','started') AND NEW.status NOT IN ('queued','cancelled') AND NEW.assigned_to IS DISTINCT FROM OLD.assigned_to THEN
   RAISE EXCEPTION 'Task owner cannot change during work' USING ERRCODE='22023';
 END IF;
 NEW.created_at:=OLD.created_at; NEW.assigned_at:=OLD.assigned_at; NEW.accepted_at:=OLD.accepted_at;
 NEW.started_at:=OLD.started_at; NEW.completed_at:=OLD.completed_at;
 NEW.version:=OLD.version+1; NEW.updated_at:=clock_timestamp();
 IF NEW.status='queued' THEN NEW.assigned_to:=NULL; NEW.assigned_at:=NULL; NEW.accepted_at:=NULL;
 ELSIF NEW.status='assigned' THEN NEW.assigned_at:=clock_timestamp();
 ELSIF NEW.status='accepted' THEN NEW.accepted_at:=clock_timestamp();
 ELSIF NEW.status='started' THEN NEW.started_at:=clock_timestamp();
 ELSIF NEW.status='completed' THEN NEW.completed_at:=clock_timestamp(); END IF;
 RETURN NEW;
END $$;

CREATE FUNCTION public.staff_handover_task(p_actor uuid,p_task uuid,p_version integer,p_recipient uuid,p_notes text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE actor_role text:=public.kitchen_actor_role(p_actor); task public.operations_tasks; handover public.staff_task_handovers;
  recipient uuid; taking_over boolean:=p_recipient IS NULL;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('rms:staff-task-assignment',0));
  SELECT * INTO task FROM public.operations_tasks WHERE id=p_task FOR UPDATE;
  SELECT * INTO handover FROM public.staff_task_handovers WHERE task_id=p_task AND task_version=p_version;
  IF taking_over AND handover.to_staff=p_actor AND handover.accepted_at IS NOT NULL THEN RETURN; END IF;
  IF NOT FOUND AND taking_over THEN RAISE EXCEPTION 'Handover unavailable' USING ERRCODE='P0002'; END IF;
  IF (taking_over AND handover.to_staff IS DISTINCT FROM p_actor) OR (NOT taking_over AND actor_role<>'Admin') THEN
    RAISE EXCEPTION 'Handover unavailable for this account' USING ERRCODE='42501'; END IF;
  IF task.status IS DISTINCT FROM 'started' OR task.version IS DISTINCT FROM p_version OR task.kind='cleaning' THEN
    RAISE EXCEPTION 'This task changed or requires its existing work owner' USING ERRCODE='40001'; END IF;
  recipient:=COALESCE(p_recipient,p_actor);
  IF recipient=task.assigned_to OR (NOT taking_over AND COALESCE(length(trim(p_notes)),0) NOT BETWEEN 3 AND 200) THEN
    RAISE EXCEPTION 'Choose a different team member and explain the handover' USING ERRCODE='22023'; END IF;
  PERFORM FROM public.users u JOIN public.roles r ON r.id=u.role_id AND r.name<>'Admin'
    WHERE u.id=recipient AND u.status='active' AND u.auth_user_id IS NULL FOR NO KEY UPDATE OF u NOWAIT;
  IF NOT FOUND THEN RAISE EXCEPTION 'Choose an active staff member' USING ERRCODE='22023'; END IF;
  PERFORM FROM public.shifts WHERE staff_id=recipient AND clock_out IS NULL AND clock_in<=clock_timestamp()
    AND break_started_at IS NULL FOR SHARE;
  IF NOT FOUND OR (SELECT count(*) FROM public.operations_tasks WHERE assigned_to=recipient AND status IN ('assigned','accepted','started'))
    >= COALESCE((SELECT task_limit FROM public.staff_work_limits WHERE staff_id=recipient),4)
    OR (task.station_id IS NOT NULL AND NOT EXISTS(SELECT FROM public.staff_station_qualifications WHERE staff_id=recipient AND station_id=task.station_id)) THEN
    RAISE EXCEPTION 'The new owner needs an active shift, the right qualifications and room for this task' USING ERRCODE='40001'; END IF;
  IF taking_over THEN
    UPDATE public.staff_task_handovers SET accepted_at=clock_timestamp() WHERE task_id=p_task AND task_version=p_version;
    UPDATE public.operations_tasks SET assigned_to=recipient WHERE id=p_task;
    INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
      VALUES(p_actor,'STAFF_TASK_HANDOVER_ACCEPTED','operations_task',p_task::text,jsonb_build_object('from',handover.from_staff,'version',p_version));
  ELSE
    IF handover.to_staff=recipient AND handover.notes=trim(p_notes) THEN RETURN; END IF;
    IF handover.task_id IS NOT NULL THEN RAISE EXCEPTION 'This task already has a pending handover' USING ERRCODE='40001'; END IF;
    INSERT INTO public.staff_task_handovers(task_id,task_version,from_staff,to_staff,requested_by,notes)
      VALUES(task.id,task.version,task.assigned_to,recipient,p_actor,trim(p_notes));
    INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
      VALUES(p_actor,'STAFF_TASK_HANDOVER_PROPOSED','operations_task',p_task::text,jsonb_build_object('to',recipient,'notes',trim(p_notes),'version',p_version));
    INSERT INTO public.team_alerts(recipient_id,kind,title,message,system_ref)
      VALUES(recipient,'task_assignment','Task handover waiting','Open My tasks to review and accept the handover.','staff-handover:'||task.id||':'||task.version)
      ON CONFLICT(recipient_id,system_ref) DO NOTHING;
  END IF;
END $$;

CREATE FUNCTION public.staff_handover_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb:=public.staff_workload_workspace(p_actor);
BEGIN
  RETURN data||jsonb_build_object('supports_handovers',true,'handovers',COALESCE((
    SELECT jsonb_agg(to_jsonb(h) ORDER BY h.requested_at,h.task_id) FROM (
      SELECT h.task_id,h.task_version,h.notes,h.requested_at,t.title,u.name AS proposed_owner
      FROM public.staff_task_handovers h JOIN public.operations_tasks t ON t.id=h.task_id AND t.version=h.task_version
      JOIN public.users u ON u.id=h.to_staff AND u.status='active'
      WHERE h.accepted_at IS NULL AND t.status='started' AND ((data->>'admin')::boolean OR h.to_staff=p_actor)
      ORDER BY h.requested_at,h.task_id LIMIT 100
    ) h
  ),'[]'));
END $$;

REVOKE ALL ON FUNCTION public.staff_handover_task(uuid,uuid,integer,uuid,text),public.staff_handover_workspace(uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.staff_handover_task(uuid,uuid,integer,uuid,text),public.staff_handover_workspace(uuid) TO service_role;

COMMIT;
