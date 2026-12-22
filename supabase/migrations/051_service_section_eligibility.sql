BEGIN;

ALTER TABLE public.operations_tasks ADD COLUMN service_section text
  CHECK(service_section IS NULL OR (kind='service' AND length(trim(service_section)) BETWEEN 1 AND 80));

CREATE FUNCTION public.staff_matches_service_section(p_section text,p_staff uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
  SELECT p_section IS NULL OR EXISTS (
    SELECT FROM public.floor_section_owners WHERE section=p_section AND owner_id=p_staff
  );
$$;

CREATE FUNCTION public.staff_create_section_task(p_actor uuid,p_title text,p_minutes integer,p_priority integer,p_section text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE created uuid;
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF length(trim(p_section)) NOT BETWEEN 1 AND 80 OR p_section IS NULL
    OR NOT EXISTS(SELECT FROM public.tables WHERE section=p_section) THEN
    RAISE EXCEPTION 'Choose an existing floor section' USING ERRCODE='22023'; END IF;
  IF COALESCE(length(trim(p_title)),0) NOT BETWEEN 1 AND 100 OR p_minutes IS NULL OR p_minutes NOT BETWEEN 1 AND 240
    OR p_priority IS NULL OR p_priority NOT IN (0,1) THEN RAISE EXCEPTION 'Enter valid task details' USING ERRCODE='22023'; END IF;
  INSERT INTO public.operations_tasks(restaurant_id,kind,title,estimated_minutes,priority,service_section)
    SELECT id,'service',trim(p_title),p_minutes,p_priority,p_section FROM public.operations_restaurants WHERE singleton
    RETURNING id INTO created;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'STAFF_TASK_CREATED','operations_task',created::text,jsonb_build_object('section',p_section));
  RETURN created;
END $$;

CREATE FUNCTION public.staff_guard_section_eligibility() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NEW.service_section IS DISTINCT FROM OLD.service_section THEN
    RAISE EXCEPTION 'Task section cannot change' USING ERRCODE='22023'; END IF;
  IF NEW.service_section IS NOT NULL AND NEW.status IN ('assigned','accepted','started')
    AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.assigned_to IS DISTINCT FROM OLD.assigned_to) THEN
    PERFORM FROM public.floor_section_owners WHERE section=NEW.service_section AND owner_id=NEW.assigned_to FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Choose the assigned floor section owner for this task' USING ERRCODE='40001'; END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER a_staff_guard_section_eligibility BEFORE UPDATE ON public.operations_tasks
  FOR EACH ROW EXECUTE FUNCTION public.staff_guard_section_eligibility();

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
    AND public.staff_matches_service_section(task.service_section,u.id)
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

CREATE FUNCTION public.staff_section_task_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb:=public.staff_handover_workspace(p_actor);
BEGIN
  RETURN data||jsonb_build_object('sections',CASE WHEN (data->>'admin')::boolean THEN COALESCE((
    SELECT jsonb_agg(jsonb_build_object('name',s.name,'owner_id',o.owner_id) ORDER BY s.name)
    FROM (SELECT DISTINCT section AS name FROM public.tables WHERE section IS NOT NULL AND length(trim(section)) BETWEEN 1 AND 80) s
    LEFT JOIN public.floor_section_owners o ON o.section=s.name
  ),'[]') ELSE '[]' END,'tasks',COALESCE((
    SELECT jsonb_agg(e.value||jsonb_build_object('service_section',t.service_section,'section_owner',o.owner_id) ORDER BY e.ordinality)
    FROM jsonb_array_elements(data->'tasks') WITH ORDINALITY e JOIN public.operations_tasks t ON t.id=(e.value->>'id')::uuid
    LEFT JOIN public.floor_section_owners o ON o.section=t.service_section AND (data->>'admin')::boolean
  ),'[]'));
END $$;

REVOKE ALL ON FUNCTION public.staff_matches_service_section(text,uuid),public.staff_create_section_task(uuid,text,integer,integer,text),
 public.staff_section_task_workspace(uuid),public.staff_guard_section_eligibility() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.staff_create_section_task(uuid,text,integer,integer,text),public.staff_section_task_workspace(uuid) TO service_role;

COMMIT;
