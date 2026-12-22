BEGIN;

ALTER TABLE public.operations_tasks ADD COLUMN title text NOT NULL DEFAULT 'Restaurant task' CHECK (length(trim(title)) BETWEEN 1 AND 100),
  ADD COLUMN priority smallint NOT NULL DEFAULT 0 CHECK (priority IN (0,1)),
  ADD COLUMN estimated_minutes integer NOT NULL DEFAULT 10 CHECK (estimated_minutes BETWEEN 1 AND 240),
  ADD COLUMN station_id uuid REFERENCES public.kitchen_stations(id);
CREATE INDEX ops_tasks_active_owner ON public.operations_tasks(assigned_to) WHERE status IN ('assigned','accepted','started');
CREATE INDEX ops_tasks_workspace ON public.operations_tasks(status,priority DESC,created_at,id);

CREATE TABLE public.staff_station_qualifications (
  staff_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  station_id uuid NOT NULL REFERENCES public.kitchen_stations(id) ON DELETE CASCADE,
  PRIMARY KEY(staff_id,station_id)
);
CREATE TABLE public.staff_work_limits (
  staff_id uuid PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
  task_limit integer NOT NULL CHECK (task_limit BETWEEN 1 AND 20)
);
ALTER TABLE public.staff_station_qualifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.staff_work_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.staff_station_qualifications,public.staff_work_limits FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.team_alerts DROP CONSTRAINT team_alerts_kind_check;
ALTER TABLE public.team_alerts ADD CONSTRAINT team_alerts_kind_check
  CHECK (kind IN ('staff_message','issue','check_failed','low_stock','kitchen_ready','kitchen_delay','task_assignment'));

CREATE FUNCTION public.staff_task_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE admin boolean := public.kitchen_actor_role(p_actor)='Admin';
BEGIN
  RETURN jsonb_build_object('admin',admin,'tasks',COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY priority DESC,created_at,id) FROM (
    SELECT o.id,o.title,o.kind,o.status,o.version,o.assigned_to,o.estimated_minutes,o.priority,o.created_at,o.assigned_at,
      o.accepted_at,o.started_at,o.completed_at,o.station_id,u.name AS assignee,s.name AS station
    FROM public.operations_tasks o LEFT JOIN public.users u ON u.id=o.assigned_to LEFT JOIN public.kitchen_stations s ON s.id=o.station_id
    WHERE (admin OR o.assigned_to=p_actor) AND o.status IN ('queued','assigned','accepted','started')
    ORDER BY o.priority DESC,o.created_at,o.id LIMIT 150
  ) t),'[]'),'team',CASE WHEN admin THEN COALESCE((SELECT jsonb_agg(to_jsonb(u) ORDER BY name,id) FROM (
    SELECT x.id,x.name,r.name AS role,COALESCE(l.task_limit,4) AS task_limit,
      EXISTS (SELECT 1 FROM public.shifts WHERE staff_id=x.id AND clock_out IS NULL AND clock_in<=clock_timestamp()) AS on_shift,
      (SELECT count(*) FROM public.operations_tasks WHERE assigned_to=x.id AND status IN ('assigned','accepted','started')) AS active_tasks,
      COALESCE((SELECT jsonb_agg(station_id ORDER BY station_id) FROM public.staff_station_qualifications WHERE staff_id=x.id),'[]') AS qualifications
    FROM public.users x JOIN public.roles r ON r.id=x.role_id LEFT JOIN public.staff_work_limits l ON l.staff_id=x.id
    WHERE x.status='active' AND x.auth_user_id IS NULL AND r.name<>'Admin' ORDER BY x.name,x.id LIMIT 1000
  ) u),'[]') ELSE '[]' END,'stations',CASE WHEN admin THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('id',id,'name',name) ORDER BY name)
    FROM public.kitchen_stations),'[]') ELSE '[]' END);
END $$;

CREATE FUNCTION public.staff_create_task(p_actor uuid,p_title text,p_kind text,p_minutes integer,p_priority integer,p_station uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE task uuid;
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF COALESCE(length(trim(p_title)),0) NOT BETWEEN 1 AND 100 OR p_kind IS NULL OR p_kind NOT IN ('kitchen','service','cleaning','manual')
    OR p_minutes IS NULL OR p_minutes NOT BETWEEN 1 AND 240 OR p_priority IS NULL OR p_priority NOT IN (0,1)
    OR (p_kind='kitchen')<>(p_station IS NOT NULL) THEN
    RAISE EXCEPTION 'Enter a valid task and choose a station for kitchen work' USING ERRCODE='22023';
  END IF;
  IF p_station IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.kitchen_stations WHERE id=p_station) THEN
    RAISE EXCEPTION 'Kitchen station not found' USING ERRCODE='P0002';
  END IF;
  INSERT INTO public.operations_tasks(restaurant_id,kind,title,estimated_minutes,priority,station_id)
    SELECT id,p_kind,trim(p_title),p_minutes,p_priority,p_station FROM public.operations_restaurants WHERE singleton RETURNING id INTO task;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id) VALUES(p_actor,'STAFF_TASK_CREATED','operations_task',task::text);
  RETURN task;
END $$;

CREATE FUNCTION public.staff_configure_task_eligibility(p_actor uuid,p_staff uuid,p_limit integer,p_station uuid,p_qualified boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 20 OR (p_station IS NOT NULL AND p_qualified IS NULL) THEN
    RAISE EXCEPTION 'Enter a task limit from 1 to 20' USING ERRCODE='22023';
  END IF;
  PERFORM 1 FROM public.users WHERE id=p_staff AND status='active' AND auth_user_id IS NULL FOR NO KEY UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Choose an active team member' USING ERRCODE='P0002'; END IF;
  IF p_station IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.kitchen_stations WHERE id=p_station) THEN
    RAISE EXCEPTION 'Kitchen station not found' USING ERRCODE='P0002';
  END IF;
  INSERT INTO public.staff_work_limits(staff_id,task_limit) VALUES(p_staff,p_limit)
    ON CONFLICT(staff_id) DO UPDATE SET task_limit=EXCLUDED.task_limit;
  IF p_station IS NOT NULL AND p_qualified THEN
    INSERT INTO public.staff_station_qualifications(staff_id,station_id) VALUES(p_staff,p_station) ON CONFLICT DO NOTHING;
  ELSIF p_station IS NOT NULL THEN
    DELETE FROM public.staff_station_qualifications WHERE staff_id=p_staff AND station_id=p_station;
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'STAFF_TASK_ELIGIBILITY_CHANGED','user',p_staff::text,jsonb_build_object('limit',p_limit,'station',p_station,'qualified',p_qualified));
END $$;

CREATE FUNCTION public.staff_assign_task(p_actor uuid,p_task uuid,p_version integer,p_staff uuid DEFAULT NULL,p_reason text DEFAULT NULL) RETURNS uuid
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
    AND EXISTS (SELECT 1 FROM public.shifts WHERE staff_id=u.id AND clock_out IS NULL AND clock_in<=clock_timestamp())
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

CREATE FUNCTION public.staff_advance_task(p_actor uuid,p_task uuid,p_version integer,p_action text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE actor_role text := public.kitchen_actor_role(p_actor); task public.operations_tasks; next_status text;
BEGIN
  SELECT * INTO task FROM public.operations_tasks WHERE id=p_task FOR UPDATE;
  IF NOT FOUND OR (actor_role<>'Admin' AND task.assigned_to IS DISTINCT FROM p_actor) THEN
    RAISE EXCEPTION 'Task not found' USING ERRCODE='P0002';
  END IF;
  next_status := CASE p_action WHEN 'accept' THEN 'accepted' WHEN 'start' THEN 'started' WHEN 'complete' THEN 'completed' WHEN 'cancel' THEN 'cancelled' END;
  IF next_status IS NULL OR p_version IS NULL OR (p_action='cancel' AND actor_role<>'Admin') THEN
    RAISE EXCEPTION 'This task action is unavailable' USING ERRCODE='42501';
  END IF;
  IF task.status=next_status AND task.version=p_version+1 THEN RETURN; END IF;
  IF task.version<>p_version THEN RAISE EXCEPTION 'This task changed. Refresh and try again.' USING ERRCODE='40001'; END IF;
  IF p_action IN ('accept','start') THEN
    PERFORM 1 FROM public.shifts WHERE staff_id=task.assigned_to AND clock_out IS NULL AND clock_in<=clock_timestamp() FOR SHARE;
    IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.users WHERE id=task.assigned_to AND status='active')
      OR (task.station_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.staff_station_qualifications WHERE staff_id=task.assigned_to AND station_id=task.station_id
      )) THEN RAISE EXCEPTION 'The assigned team member is no longer eligible for this task' USING ERRCODE='40001'; END IF;
  END IF;
  UPDATE public.operations_tasks SET status=next_status WHERE id=p_task;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id) VALUES(p_actor,'STAFF_TASK_'||upper(next_status),'operations_task',p_task::text);
END $$;

REVOKE ALL ON FUNCTION public.staff_task_workspace(uuid),public.staff_create_task(uuid,text,text,integer,integer,uuid),
  public.staff_configure_task_eligibility(uuid,uuid,integer,uuid,boolean),public.staff_assign_task(uuid,uuid,integer,uuid,text),
  public.staff_advance_task(uuid,uuid,integer,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.staff_task_workspace(uuid),public.staff_create_task(uuid,text,text,integer,integer,uuid),
  public.staff_configure_task_eligibility(uuid,uuid,integer,uuid,boolean),public.staff_assign_task(uuid,uuid,integer,uuid,text),
  public.staff_advance_task(uuid,uuid,integer,text) TO service_role;
UPDATE public.operations_features SET ready=true,enabled=true,updated_at=clock_timestamp() WHERE key='staff_tasks';
COMMIT;
