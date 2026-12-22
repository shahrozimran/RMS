BEGIN;

ALTER TABLE public.staff_task_handovers
  ADD COLUMN withdrawn_at timestamptz,
  ADD COLUMN withdrawn_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  ADD CONSTRAINT staff_handover_single_decision CHECK (accepted_at IS NULL OR withdrawn_at IS NULL);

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
 IF OLD.status='started' AND NEW.status='started' AND NEW.assigned_to=OLD.assigned_to
   AND NEW.version=OLD.version+1 AND EXISTS(SELECT FROM public.staff_task_handovers
     WHERE task_id=OLD.id AND task_version=OLD.version AND withdrawn_at IS NOT NULL) THEN
   NEW:=OLD;
   NEW.version:=OLD.version+1;
   NEW.updated_at:=clock_timestamp();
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

CREATE FUNCTION public.staff_withdraw_handover(p_actor uuid,p_task uuid,p_version integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE task public.operations_tasks; handover public.staff_task_handovers;
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('rms:staff-task-assignment',0));
  SELECT * INTO task FROM public.operations_tasks WHERE id=p_task FOR UPDATE;
  SELECT * INTO handover FROM public.staff_task_handovers WHERE task_id=p_task AND task_version=p_version;
  IF handover.withdrawn_at IS NOT NULL THEN RETURN; END IF;
  IF handover.task_id IS NULL OR handover.accepted_at IS NOT NULL OR task.status IS DISTINCT FROM 'started'
    OR task.version IS DISTINCT FROM p_version THEN
    RAISE EXCEPTION 'The pending handover changed. Refresh your tasks.' USING ERRCODE='40001'; END IF;
  UPDATE public.staff_task_handovers SET withdrawn_at=clock_timestamp(),withdrawn_by=p_actor
    WHERE task_id=p_task AND task_version=p_version;
  UPDATE public.operations_tasks SET version=version+1 WHERE id=p_task;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'STAFF_TASK_HANDOVER_WITHDRAWN','operations_task',p_task::text,jsonb_build_object('version',p_version));
END $$;

CREATE OR REPLACE FUNCTION public.staff_handover_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb:=public.staff_workload_workspace(p_actor);
BEGIN
  RETURN data||jsonb_build_object('supports_handovers',true,'supports_handover_withdrawal',true,'handovers',COALESCE((
    SELECT jsonb_agg(to_jsonb(h) ORDER BY h.requested_at,h.task_id) FROM (
      SELECT h.task_id,h.task_version,h.notes,h.requested_at,t.title,COALESCE(u.name,'Former team member') AS proposed_owner
      FROM public.staff_task_handovers h JOIN public.operations_tasks t ON t.id=h.task_id AND t.version=h.task_version
      LEFT JOIN public.users u ON u.id=h.to_staff
      WHERE h.accepted_at IS NULL AND h.withdrawn_at IS NULL AND t.status='started'
        AND ((data->>'admin')::boolean OR (h.to_staff=p_actor AND u.status='active'))
      ORDER BY h.requested_at,h.task_id LIMIT 100
    ) h
  ),'[]'));
END $$;

REVOKE ALL ON FUNCTION public.staff_withdraw_handover(uuid,uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.staff_withdraw_handover(uuid,uuid,integer) TO service_role;

COMMIT;
