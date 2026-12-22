BEGIN;

ALTER TABLE public.shifts ADD COLUMN break_started_at timestamptz;
ALTER TABLE public.team_alerts DROP CONSTRAINT team_alerts_kind_check;
ALTER TABLE public.team_alerts ADD CONSTRAINT team_alerts_kind_check
  CHECK (kind IN ('staff_message','issue','check_failed','low_stock','kitchen_ready','kitchen_delay','task_assignment','task_coverage'));

CREATE FUNCTION public.staff_set_task_break(p_actor uuid,p_on_break boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE shift_ref uuid;
BEGIN
  PERFORM public.kitchen_actor_role(p_actor);
  IF p_on_break IS NULL THEN RAISE EXCEPTION 'Choose a break action' USING ERRCODE='22023'; END IF;
  SELECT id INTO shift_ref FROM public.shifts WHERE staff_id=p_actor AND clock_out IS NULL AND clock_in<=clock_timestamp() FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Clock in before recording a break' USING ERRCODE='22023'; END IF;
  UPDATE public.shifts SET break_started_at=CASE WHEN p_on_break THEN clock_timestamp() END
    WHERE id=shift_ref AND (break_started_at IS NOT NULL)<>p_on_break;
  IF FOUND THEN
    INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id)
      VALUES(p_actor,CASE WHEN p_on_break THEN 'SHIFT_BREAK_STARTED' ELSE 'SHIFT_BREAK_ENDED' END,'shift',shift_ref::text);
  END IF;
END $$;

CREATE FUNCTION public.staff_guard_task_break() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NEW.status IN ('assigned','accepted','started') AND NEW.status<>OLD.status AND NEW.assigned_to IS NOT NULL THEN
    PERFORM 1 FROM public.shifts WHERE staff_id=NEW.assigned_to AND clock_out IS NULL AND clock_in<=clock_timestamp() FOR SHARE;
    IF NOT FOUND OR EXISTS (SELECT 1 FROM public.shifts WHERE staff_id=NEW.assigned_to AND clock_out IS NULL AND break_started_at IS NOT NULL) THEN
      RAISE EXCEPTION 'The team member is off shift or on break' USING ERRCODE='40001';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER operations_task_validate_break BEFORE UPDATE OF status ON public.operations_tasks
  FOR EACH ROW EXECUTE FUNCTION public.staff_guard_task_break();

CREATE FUNCTION public.staff_available_task_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb; current_shift public.shifts;
BEGIN
  data := public.staff_task_workspace(p_actor);
  SELECT * INTO current_shift FROM public.shifts WHERE staff_id=p_actor AND clock_out IS NULL AND clock_in<=clock_timestamp();
  RETURN data || jsonb_build_object('breaks',true,'on_shift',current_shift.id IS NOT NULL,'on_break',current_shift.break_started_at IS NOT NULL,
    'team',COALESCE((SELECT jsonb_agg(item.value || jsonb_build_object('on_break',EXISTS (
      SELECT 1 FROM public.shifts WHERE staff_id=(item.value->>'id')::uuid AND clock_out IS NULL AND break_started_at IS NOT NULL
    )) ORDER BY item.ordinality) FROM jsonb_array_elements(data->'team') WITH ORDINALITY AS item),'[]'));
END $$;

-- Review only open assignments. A new assignment version gets a new coverage
-- check, while repeated worker runs cannot send duplicates for the same reason.
CREATE FUNCTION public.staff_refresh_task_alerts() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE sent integer;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtextextended('rms:staff:coverage',0)) THEN RETURN 0; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.operations_features WHERE key='staff_tasks' AND enabled) THEN RETURN 0; END IF;
  WITH check_tasks AS (
    SELECT t.id,t.title,t.version,CASE
      WHEN u.id IS NULL OR u.status<>'active' OR NOT EXISTS (
        SELECT 1 FROM public.shifts WHERE staff_id=t.assigned_to AND clock_out IS NULL AND clock_in<=clock_timestamp()
      )
        THEN 'coverage'
      WHEN t.status IN ('assigned','accepted') AND t.assigned_at<clock_timestamp()-interval '15 minutes' THEN 'waiting'
      WHEN t.status='started' AND t.started_at<clock_timestamp()-make_interval(mins=>t.estimated_minutes) THEN 'overdue'
      END reason
    FROM public.operations_tasks t LEFT JOIN public.users u ON u.id=t.assigned_to
    WHERE t.status IN ('assigned','accepted','started')
  )
  INSERT INTO public.team_alerts(recipient_id,kind,title,message,system_ref)
  SELECT a.id,'task_coverage',CASE t.reason WHEN 'coverage' THEN 'Task needs coverage' WHEN 'waiting' THEN 'Task still waiting' ELSE 'Task running late' END,
    left(t.title,100),'task-coverage:'||t.id||':'||t.version||':'||t.reason
  FROM check_tasks t CROSS JOIN public.users a JOIN public.roles r ON r.id=a.role_id
  WHERE t.reason IS NOT NULL AND a.status='active' AND a.auth_user_id IS NOT NULL AND r.name='Admin'
  ON CONFLICT(recipient_id,system_ref) DO NOTHING;
  GET DIAGNOSTICS sent=ROW_COUNT;
  RETURN sent;
END $$;

CREATE OR REPLACE FUNCTION public.staff_assign_task(p_actor uuid,p_task uuid,p_version integer,p_staff uuid DEFAULT NULL,p_reason text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE task public.operations_tasks; recipient uuid;
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  -- Serialize allocation and recheck the workload after taking the staff lock.
  PERFORM pg_advisory_xact_lock(hashtextextended('rms:staff-task-assignment',0));
  SELECT * INTO task FROM public.operations_tasks WHERE id=p_task FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found' USING ERRCODE='P0002'; END IF;
  IF task.version IS DISTINCT FROM p_version OR task.status NOT IN ('queued','assigned','accepted') THEN
    RAISE EXCEPTION 'This task changed or has already started' USING ERRCODE='40001';
  END IF;
  IF task.status<>'queued' AND (p_staff IS NULL OR p_staff=task.assigned_to OR COALESCE(length(trim(p_reason)),0) NOT BETWEEN 3 AND 200) THEN
    RAISE EXCEPTION 'Select a different team member and give a reassignment reason' USING ERRCODE='22023';
  END IF;
  IF length(p_reason)>200 THEN RAISE EXCEPTION 'Reassignment reason is too long' USING ERRCODE='22023'; END IF;
  SELECT u.id INTO recipient FROM public.users u LEFT JOIN public.staff_work_limits l ON l.staff_id=u.id
  CROSS JOIN LATERAL (SELECT count(*) AS tasks,COALESCE(sum(estimated_minutes),0) AS effort FROM public.operations_tasks
    WHERE assigned_to=u.id AND status IN ('assigned','accepted','started')) load
  WHERE u.status='active' AND u.auth_user_id IS NULL AND (p_staff IS NULL OR u.id=p_staff)
    AND EXISTS (SELECT 1 FROM public.roles r WHERE r.id=u.role_id AND r.name<>'Admin')
    AND EXISTS (SELECT 1 FROM public.shifts WHERE staff_id=u.id AND clock_out IS NULL AND break_started_at IS NULL AND clock_in<=clock_timestamp())
    AND (task.station_id IS NULL OR EXISTS (SELECT 1 FROM public.staff_station_qualifications WHERE staff_id=u.id AND station_id=task.station_id))
    AND load.tasks<COALESCE(l.task_limit,4)
  ORDER BY load.effort,load.tasks,u.id LIMIT 1 FOR NO KEY UPDATE OF u;
  IF recipient IS NULL THEN RAISE EXCEPTION 'No available team member meets the shift, qualification and workload rules' USING ERRCODE='22023'; END IF;
  PERFORM 1 FROM public.shifts WHERE staff_id=recipient AND clock_out IS NULL AND clock_in<=clock_timestamp() FOR SHARE;
  IF NOT FOUND OR (SELECT count(*) FROM public.operations_tasks WHERE assigned_to=recipient AND status IN ('assigned','accepted','started'))
      >= COALESCE((SELECT task_limit FROM public.staff_work_limits WHERE staff_id=recipient),4)
    OR (task.station_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.staff_station_qualifications WHERE staff_id=recipient AND station_id=task.station_id
  )) THEN RAISE EXCEPTION 'Team availability changed. Try again.' USING ERRCODE='40001'; END IF;
  IF task.status<>'queued' THEN UPDATE public.operations_tasks SET status='queued' WHERE id=p_task; END IF;
  UPDATE public.operations_tasks SET status='assigned',assigned_to=recipient WHERE id=p_task RETURNING * INTO task;
  INSERT INTO public.team_alerts(recipient_id,kind,title,message,system_ref)
    VALUES(recipient,'task_assignment','New task',task.title,'staff-task:'||task.id||':'||task.version) ON CONFLICT(recipient_id,system_ref) DO NOTHING;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'STAFF_TASK_ASSIGNED','operations_task',p_task::text,jsonb_build_object('assignee',recipient,'reason',NULLIF(trim(p_reason),'')));
  RETURN recipient;
END $$;

REVOKE ALL ON FUNCTION public.staff_set_task_break(uuid,boolean),public.staff_guard_task_break(),
  public.staff_available_task_workspace(uuid),public.staff_refresh_task_alerts() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.staff_set_task_break(uuid,boolean),public.staff_available_task_workspace(uuid),
  public.staff_refresh_task_alerts() TO service_role;
COMMIT;
