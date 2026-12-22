BEGIN;

CREATE TABLE public.floor_parties (
  id uuid PRIMARY KEY,
  party_number bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
  size integer NOT NULL CHECK(size BETWEEN 1 AND 50),
  preferred_section text CHECK(length(preferred_section)<=80),
  status text NOT NULL DEFAULT 'waiting' CHECK(status IN ('waiting','seated','departed','cancelled','no_show')),
  arrived_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  first_seated_at timestamptz,
  closed_at timestamptz
);
CREATE INDEX floor_waitlist ON public.floor_parties(arrived_at,id) WHERE status='waiting';

CREATE TABLE public.floor_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  party_id uuid NOT NULL REFERENCES public.floor_parties(id),
  table_id integer REFERENCES public.tables(id) ON DELETE SET NULL,
  table_number text NOT NULL,
  owner_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
  seated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  departed_at timestamptz,
  end_reason text CHECK(end_reason IN ('departed','moved')),
  cleaning_task_id uuid UNIQUE REFERENCES public.operations_tasks(id),
  released_at timestamptz,
  CHECK ((departed_at IS NULL)=(end_reason IS NULL)),
  CHECK (released_at IS NULL OR departed_at IS NOT NULL)
);
CREATE UNIQUE INDEX floor_one_open_party ON public.floor_sessions(party_id) WHERE departed_at IS NULL;
CREATE UNIQUE INDEX floor_one_unreleased_table ON public.floor_sessions(table_id) WHERE released_at IS NULL;
CREATE INDEX floor_turnover_history ON public.floor_sessions(table_id,released_at DESC) WHERE released_at IS NOT NULL AND end_reason='departed';

CREATE TABLE public.floor_holds (
  table_id integer PRIMARY KEY REFERENCES public.tables(id),
  party_id uuid NOT NULL UNIQUE REFERENCES public.floor_parties(id),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE public.floor_section_owners (
  section text PRIMARY KEY CHECK(length(trim(section)) BETWEEN 1 AND 80),
  owner_id uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE
);

CREATE TABLE public.floor_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  party_id uuid NOT NULL REFERENCES public.floor_parties(id),
  session_id uuid REFERENCES public.floor_sessions(id),
  table_id integer REFERENCES public.tables(id) ON DELETE SET NULL,
  order_id uuid,
  actor_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
  kind text NOT NULL CHECK(kind IN ('arrived','held','hold_released','seated','order_linked','service','billed','paid','departed','moved','cleaning_started','released','cancelled','no_show')),
  occurred_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX floor_events_recent ON public.floor_events(id DESC);
CREATE UNIQUE INDEX floor_order_milestone_once ON public.floor_events(session_id,order_id,kind) WHERE order_id IS NOT NULL;

ALTER TABLE public.team_alerts DROP CONSTRAINT team_alerts_kind_check;
ALTER TABLE public.team_alerts ADD CONSTRAINT team_alerts_kind_check
  CHECK (kind IN ('staff_message','issue','check_failed','low_stock','kitchen_ready','kitchen_delay','task_assignment','task_coverage','floor_update'));

ALTER TABLE public.floor_parties ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.floor_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.floor_holds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.floor_section_owners ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.floor_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.floor_parties,public.floor_sessions,public.floor_holds,public.floor_section_owners,public.floor_events FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON SEQUENCE public.floor_parties_party_number_seq,public.floor_events_id_seq FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.floor_require_staff(p_actor uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  PERFORM public.kitchen_actor_role(p_actor);
  RETURN public.assert_actor(p_actor,'orders','write');
END $$;

-- Read-only checks of the locked table in the caller prevent a POS checkout,
-- a settings edit and the floor workflow from disagreeing about occupancy.
CREATE FUNCTION public.floor_guard_table() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE session_row public.floor_sessions; seats integer;
BEGIN
  SELECT * INTO session_row FROM public.floor_sessions WHERE table_id=OLD.id AND released_at IS NULL;
  IF TG_OP='DELETE' THEN
    IF session_row.id IS NOT NULL OR EXISTS(SELECT 1 FROM public.floor_holds WHERE table_id=OLD.id) THEN
      RAISE EXCEPTION 'Finish the table session or release its hold before removing the table' USING ERRCODE='40001';
    END IF;
    RETURN OLD;
  END IF;
  IF session_row.id IS NOT NULL THEN
    IF session_row.departed_at IS NULL THEN
      SELECT size INTO seats FROM public.floor_parties WHERE id=session_row.party_id;
      IF NEW.status<>'occupied' OR NEW.capacity IS NULL OR NEW.capacity<seats THEN
        RAISE EXCEPTION 'This table has a seated party. Use Floor service to manage it.' USING ERRCODE='40001';
      END IF;
    ELSIF NEW.status<>'cleaning' THEN
      RAISE EXCEPTION 'Complete the table cleaning before reopening it' USING ERRCODE='40001';
    END IF;
  ELSIF NEW.status<>'reserved' AND EXISTS(SELECT 1 FROM public.floor_holds WHERE table_id=OLD.id) THEN
    RAISE EXCEPTION 'Release this party hold in Floor service first' USING ERRCODE='40001';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER floor_guard_managed_table BEFORE UPDATE OR DELETE ON public.tables FOR EACH ROW EXECUTE FUNCTION public.floor_guard_table();

CREATE OR REPLACE FUNCTION public.refresh_table_occupancy(p_table integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF p_table IS NULL THEN RETURN; END IF;
  PERFORM 1 FROM public.tables WHERE id=p_table FOR UPDATE;
  UPDATE public.tables SET status=CASE
    WHEN EXISTS(SELECT 1 FROM public.floor_sessions WHERE table_id=p_table AND released_at IS NULL AND departed_at IS NULL) THEN 'occupied'
    WHEN EXISTS(SELECT 1 FROM public.floor_sessions WHERE table_id=p_table AND released_at IS NULL AND departed_at IS NOT NULL) THEN 'cleaning'
    WHEN EXISTS(SELECT 1 FROM public.floor_holds WHERE table_id=p_table) THEN 'reserved'
    WHEN EXISTS(SELECT 1 FROM public.orders WHERE table_id=p_table AND status IN ('draft','active','billed')) THEN 'occupied'
    ELSE 'free' END WHERE id=p_table;
END $$;

CREATE FUNCTION public.floor_capture_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE session_row public.floor_sessions; event_kind text;
BEGIN
  IF NEW.table_id IS NULL THEN RETURN NULL; END IF;
  IF TG_OP='UPDATE' AND NEW.status=OLD.status AND NEW.table_id IS NOT DISTINCT FROM OLD.table_id THEN RETURN NULL; END IF;
  SELECT * INTO session_row FROM public.floor_sessions WHERE table_id=NEW.table_id AND departed_at IS NULL;
  IF NOT FOUND THEN RETURN NULL; END IF;
  event_kind := CASE NEW.status WHEN 'active' THEN 'order_linked' WHEN 'billed' THEN 'billed' WHEN 'paid' THEN 'paid' END;
  IF event_kind IS NOT NULL THEN
    INSERT INTO public.floor_events(party_id,session_id,table_id,order_id,kind)
      VALUES(session_row.party_id,session_row.id,NEW.table_id,NEW.id,event_kind) ON CONFLICT DO NOTHING;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER floor_order_milestones AFTER INSERT OR UPDATE OF status,table_id ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.floor_capture_order();

ALTER TABLE public.qr_pending_orders ADD COLUMN floor_session_id uuid REFERENCES public.floor_sessions(id);
CREATE FUNCTION public.floor_bind_qr_visit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  SELECT id INTO NEW.floor_session_id FROM public.floor_sessions WHERE table_id=NEW.table_id AND departed_at IS NULL;
  RETURN NEW;
END $$;
CREATE TRIGGER floor_bind_guest_request BEFORE INSERT ON public.qr_pending_orders FOR EACH ROW EXECUTE FUNCTION public.floor_bind_qr_visit();

CREATE FUNCTION public.floor_guard_qr_visit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE current_session uuid;
BEGIN
  -- The QR confirmation RPC holds the table lock. A mismatched visit aborts
  -- the order and stock deduction in the same transaction.
  IF NEW.status='confirmed' AND OLD.status='pending' THEN
    SELECT id INTO current_session FROM public.floor_sessions WHERE table_id=OLD.table_id AND departed_at IS NULL;
    IF current_session IS DISTINCT FROM OLD.floor_session_id THEN
      RAISE EXCEPTION 'This guest request belongs to a previous table visit. Reject it and ask for a new request.' USING ERRCODE='40001';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER floor_check_guest_request BEFORE UPDATE OF status ON public.qr_pending_orders FOR EACH ROW EXECUTE FUNCTION public.floor_guard_qr_visit();

CREATE FUNCTION public.floor_end_seating(p_session uuid,p_actor uuid,p_reason text) RETURNS void
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
DECLARE session_row public.floor_sessions; task uuid;
BEGIN
  SELECT * INTO STRICT session_row FROM public.floor_sessions WHERE id=p_session;
  IF EXISTS(SELECT 1 FROM public.orders WHERE table_id=session_row.table_id AND status IN ('draft','active','billed')) THEN
    RAISE EXCEPTION 'Close the open orders before moving or releasing this table' USING ERRCODE='40001';
  END IF;
  INSERT INTO public.operations_tasks(restaurant_id,kind,title,estimated_minutes)
    SELECT id,'cleaning',left('Clean table '||session_row.table_number,100),5 FROM public.operations_restaurants WHERE singleton RETURNING id INTO task;
  UPDATE public.floor_sessions SET departed_at=clock_timestamp(),end_reason=p_reason,cleaning_task_id=task WHERE id=p_session;
  UPDATE public.tables SET status='cleaning' WHERE id=session_row.table_id;
  INSERT INTO public.floor_events(party_id,session_id,table_id,actor_id,kind)
    VALUES(session_row.party_id,session_row.id,session_row.table_id,p_actor,p_reason);
  INSERT INTO public.team_alerts(recipient_id,kind,title,message,system_ref)
    SELECT id,'floor_update','Table needs cleaning','Clean table '||left(session_row.table_number,80)||' before the next party.','floor-clean:'||session_row.id
    FROM public.users WHERE id=session_row.owner_id AND status='active' ON CONFLICT(recipient_id,system_ref) DO NOTHING;
END $$;

CREATE FUNCTION public.floor_cleaning_task_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE session_row public.floor_sessions;
BEGIN
  IF NEW.status NOT IN ('started','completed') OR NEW.status=OLD.status THEN RETURN NULL; END IF;
  SELECT * INTO session_row FROM public.floor_sessions WHERE cleaning_task_id=NEW.id AND released_at IS NULL;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF NEW.status='completed' THEN
    PERFORM 1 FROM public.tables WHERE id=session_row.table_id FOR UPDATE;
    UPDATE public.floor_sessions SET released_at=NEW.completed_at WHERE id=session_row.id AND released_at IS NULL;
    PERFORM public.refresh_table_occupancy(session_row.table_id);
  END IF;
  INSERT INTO public.floor_events(party_id,session_id,table_id,actor_id,kind,occurred_at)
  VALUES(session_row.party_id,session_row.id,session_row.table_id,NEW.assigned_to,
    CASE NEW.status WHEN 'started' THEN 'cleaning_started' ELSE 'released' END,
    COALESCE(NEW.completed_at,NEW.started_at,clock_timestamp()));
  RETURN NULL;
END $$;
CREATE TRIGGER floor_cleaning_task_transition AFTER UPDATE OF status ON public.operations_tasks
  FOR EACH ROW EXECUTE FUNCTION public.floor_cleaning_task_changed();

CREATE FUNCTION public.floor_add_party(p_actor uuid,p_id uuid,p_size integer,p_section text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE saved uuid; section_name text:=NULLIF(trim(p_section),'');
BEGIN
  PERFORM public.floor_require_staff(p_actor);
  IF p_id IS NULL OR p_size IS NULL OR p_size NOT BETWEEN 1 AND 50 OR length(section_name)>80 THEN
    RAISE EXCEPTION 'Enter a party size from 1 to 50' USING ERRCODE='22023';
  END IF;
  IF section_name IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.tables WHERE section=section_name) THEN
    RAISE EXCEPTION 'Choose an existing section' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.floor_parties(id,size,preferred_section) VALUES(p_id,p_size,section_name)
    ON CONFLICT(id) DO NOTHING RETURNING id INTO saved;
  IF saved IS NOT NULL THEN INSERT INTO public.floor_events(party_id,actor_id,kind) VALUES(saved,p_actor,'arrived');
  ELSIF NOT EXISTS(SELECT 1 FROM public.floor_parties WHERE id=p_id AND size=p_size AND preferred_section IS NOT DISTINCT FROM section_name) THEN
    RAISE EXCEPTION 'This waitlist request already exists with different details' USING ERRCODE='40001';
  END IF;
END $$;

CREATE FUNCTION public.floor_party_action(p_actor uuid,p_party uuid,p_action text,p_table integer DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE party public.floor_parties; current_session public.floor_sessions; target public.tables;
  held_at integer; new_session uuid; owner_ref uuid; seat_time timestamptz;
BEGIN
  PERFORM public.floor_require_staff(p_actor);
  IF p_action IS NULL OR p_action NOT IN ('hold','unhold','seat','move','service','depart','cancel','no_show') THEN
    RAISE EXCEPTION 'Choose a valid floor action' USING ERRCODE='22023';
  END IF;
  SELECT * INTO party FROM public.floor_parties WHERE id=p_party FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Party not found' USING ERRCODE='P0002'; END IF;
  SELECT * INTO current_session FROM public.floor_sessions WHERE party_id=p_party AND departed_at IS NULL;
  SELECT table_id INTO held_at FROM public.floor_holds WHERE party_id=p_party;
  PERFORM 1 FROM public.tables WHERE id IN (current_session.table_id,held_at,p_table) ORDER BY id FOR UPDATE;

  IF p_action IN ('hold','seat','move') THEN
    SELECT * INTO target FROM public.tables WHERE id=p_table;
    IF NOT FOUND THEN RAISE EXCEPTION 'Choose a table' USING ERRCODE='P0002'; END IF;
    IF p_action IN ('seat','move') AND current_session.table_id=p_table THEN RETURN; END IF;
    IF p_action='hold' AND held_at=p_table THEN RETURN; END IF;
    IF (p_action='move' AND (party.status<>'seated' OR current_session.id IS NULL))
      OR (p_action<>'move' AND party.status<>'waiting') OR (held_at IS NOT NULL AND held_at<>p_table) THEN
      RAISE EXCEPTION 'This party changed. Refresh the floor and try again.' USING ERRCODE='40001';
    END IF;
    IF target.capacity IS NULL OR target.capacity<party.size THEN RAISE EXCEPTION 'There are not enough seats at this table' USING ERRCODE='22023'; END IF;
    IF (target.status<>'free' AND NOT (target.status='reserved' AND held_at IS NOT DISTINCT FROM p_table))
      OR EXISTS(SELECT 1 FROM public.floor_sessions WHERE table_id=p_table AND released_at IS NULL)
      OR EXISTS(SELECT 1 FROM public.orders WHERE table_id=p_table AND status IN ('draft','active','billed')) THEN
      RAISE EXCEPTION 'This table is no longer available' USING ERRCODE='40001';
    END IF;
    IF p_action='hold' THEN
      INSERT INTO public.floor_holds(table_id,party_id) VALUES(p_table,p_party);
      UPDATE public.tables SET status='reserved' WHERE id=p_table;
      INSERT INTO public.floor_events(party_id,table_id,actor_id,kind) VALUES(p_party,p_table,p_actor,'held');
      RETURN;
    END IF;
    IF p_action='move' THEN PERFORM public.floor_end_seating(current_session.id,p_actor,'moved'); END IF;
    DELETE FROM public.floor_holds WHERE party_id=p_party;
    SELECT s.owner_id INTO owner_ref FROM public.floor_section_owners s JOIN public.users u ON u.id=s.owner_id AND u.status='active'
      WHERE s.section=target.section AND EXISTS(SELECT 1 FROM public.shifts WHERE staff_id=u.id AND clock_out IS NULL
        AND clock_in<=clock_timestamp() AND break_started_at IS NULL);
    INSERT INTO public.floor_sessions(party_id,table_id,table_number,owner_id) VALUES(p_party,p_table,target.table_number,COALESCE(owner_ref,p_actor))
      RETURNING id,seated_at INTO new_session,seat_time;
    UPDATE public.floor_parties SET status='seated',first_seated_at=COALESCE(first_seated_at,seat_time) WHERE id=p_party;
    UPDATE public.tables SET status='occupied' WHERE id=p_table;
    INSERT INTO public.floor_events(party_id,session_id,table_id,actor_id,kind) VALUES(p_party,new_session,p_table,p_actor,'seated');
    RETURN;
  END IF;

  IF p_action IN ('depart','service') THEN
    IF p_action='depart' AND party.status='departed' THEN RETURN; END IF;
    IF party.status<>'seated' OR current_session.id IS NULL THEN RAISE EXCEPTION 'This party is no longer seated' USING ERRCODE='40001'; END IF;
    IF p_action='service' THEN
      INSERT INTO public.floor_events(party_id,session_id,table_id,actor_id,kind)
        SELECT p_party,current_session.id,current_session.table_id,p_actor,'service'
        WHERE NOT EXISTS(SELECT 1 FROM public.floor_events WHERE session_id=current_session.id AND kind='service');
    ELSE
      PERFORM public.floor_end_seating(current_session.id,p_actor,'departed');
      UPDATE public.floor_parties SET status='departed',closed_at=clock_timestamp() WHERE id=p_party;
    END IF;
    RETURN;
  END IF;

  IF (p_action='cancel' AND party.status='cancelled') OR (p_action='no_show' AND party.status='no_show') THEN RETURN; END IF;
  IF party.status<>'waiting' THEN RAISE EXCEPTION 'Only waiting parties can be removed or unheld' USING ERRCODE='40001'; END IF;
  IF held_at IS NOT NULL THEN
    DELETE FROM public.floor_holds WHERE party_id=p_party;
    PERFORM public.refresh_table_occupancy(held_at);
    INSERT INTO public.floor_events(party_id,table_id,actor_id,kind) VALUES(p_party,held_at,p_actor,'hold_released');
  END IF;
  IF p_action IN ('cancel','no_show') THEN
    UPDATE public.floor_parties SET status=CASE WHEN p_action='cancel' THEN 'cancelled' ELSE 'no_show' END,closed_at=clock_timestamp() WHERE id=p_party;
    INSERT INTO public.floor_events(party_id,actor_id,kind) VALUES(p_party,p_actor,CASE WHEN p_action='cancel' THEN 'cancelled' ELSE 'no_show' END);
  END IF;
END $$;

CREATE FUNCTION public.floor_clean_action(p_actor uuid,p_session uuid,p_action text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE session_row public.floor_sessions; task public.operations_tasks; replacement uuid; is_admin boolean;
BEGIN
  is_admin:=public.floor_require_staff(p_actor);
  IF p_action IS NULL OR p_action NOT IN ('start','finish') THEN RAISE EXCEPTION 'Choose a cleaning action' USING ERRCODE='22023'; END IF;
  -- Follow the task flow's lock order so completion can also come from My tasks.
  PERFORM pg_advisory_xact_lock(hashtextextended('rms:staff-task-assignment',0));
  SELECT * INTO session_row FROM public.floor_sessions WHERE id=p_session;
  IF NOT FOUND OR session_row.departed_at IS NULL THEN RAISE EXCEPTION 'Cleaning session not found' USING ERRCODE='P0002'; END IF;
  IF session_row.released_at IS NOT NULL AND p_action='finish' THEN RETURN; END IF;
  IF session_row.released_at IS NOT NULL THEN RAISE EXCEPTION 'This table is already available' USING ERRCODE='40001'; END IF;
  SELECT * INTO STRICT task FROM public.operations_tasks WHERE id=session_row.cleaning_task_id FOR UPDATE;
  IF p_action='finish' THEN
    IF task.status='completed' THEN RETURN; END IF;
    IF task.status<>'started' OR (task.assigned_to IS DISTINCT FROM p_actor AND NOT is_admin) THEN
      RAISE EXCEPTION 'Start cleaning first. The assigned person or an administrator can confirm completion.' USING ERRCODE='40001';
    END IF;
    PERFORM public.staff_advance_task(p_actor,task.id,task.version,'complete');
    RETURN;
  END IF;
  IF task.assigned_to=p_actor AND task.status='started' THEN RETURN; END IF;
  IF task.status='cancelled' THEN
    INSERT INTO public.operations_tasks(restaurant_id,kind,title,estimated_minutes)
      VALUES(task.restaurant_id,'cleaning',task.title,task.estimated_minutes) RETURNING id INTO replacement;
    UPDATE public.floor_sessions SET cleaning_task_id=replacement WHERE id=p_session;
    SELECT * INTO STRICT task FROM public.operations_tasks WHERE id=replacement;
  END IF;
  IF task.status='queued' THEN
    PERFORM 1 FROM public.users WHERE id=p_actor AND status='active' FOR NO KEY UPDATE;
    IF (SELECT count(*) FROM public.operations_tasks WHERE assigned_to=p_actor AND status IN ('assigned','accepted','started'))
      >= COALESCE((SELECT task_limit FROM public.staff_work_limits WHERE staff_id=p_actor),4) THEN
      RAISE EXCEPTION 'Finish another task before claiming cleaning' USING ERRCODE='40001';
    END IF;
    UPDATE public.operations_tasks SET status='assigned',assigned_to=p_actor WHERE id=task.id RETURNING * INTO task;
  END IF;
  IF task.assigned_to IS DISTINCT FROM p_actor OR task.status NOT IN ('assigned','accepted') THEN
    RAISE EXCEPTION 'Cleaning is assigned to another team member' USING ERRCODE='40001';
  END IF;
  IF task.status='assigned' THEN
    PERFORM public.staff_advance_task(p_actor,task.id,task.version,'accept');
    task.version := task.version+1;
  END IF;
  PERFORM public.staff_advance_task(p_actor,task.id,task.version,'start');
END $$;

CREATE FUNCTION public.floor_set_section_owner(p_actor uuid,p_section text,p_owner uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.floor_require_staff(p_actor) THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.tables WHERE section=p_section) THEN RAISE EXCEPTION 'Choose an existing section' USING ERRCODE='22023'; END IF;
  IF p_owner IS NULL THEN DELETE FROM public.floor_section_owners WHERE section=p_section;
  ELSE
    IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=p_owner AND status='active' AND auth_user_id IS NULL) THEN RAISE EXCEPTION 'Choose an active staff member' USING ERRCODE='22023'; END IF;
    INSERT INTO public.floor_section_owners(section,owner_id) VALUES(p_section,p_owner) ON CONFLICT(section) DO UPDATE SET owner_id=EXCLUDED.owner_id;
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,details)
  VALUES(p_actor,'FLOOR_SECTION_OWNER_CHANGED','floor',jsonb_build_object('section',p_section,'owner_id',p_owner));
END $$;

CREATE FUNCTION public.floor_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE admin boolean:=public.floor_require_staff(p_actor); observed timestamptz:=clock_timestamp();
BEGIN
  RETURN jsonb_build_object('admin',admin,'actor_id',p_actor,'observed_at',observed,
    'sections',COALESCE((SELECT jsonb_agg(jsonb_build_object('name',x.section,'owner_id',o.owner_id) ORDER BY x.section)
      FROM (SELECT DISTINCT section FROM public.tables WHERE section IS NOT NULL AND length(trim(section))>0) x
      LEFT JOIN public.floor_section_owners o ON o.section=x.section),'[]'),
    'team',CASE WHEN admin THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('id',id,'name',name) ORDER BY name,id) FROM (
      SELECT id,name FROM public.users WHERE status='active' AND auth_user_id IS NULL ORDER BY name,id LIMIT 1000
    ) x),'[]') ELSE '[]'::jsonb END,
    'tables',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM (
      SELECT t.id,t.table_number,t.section,t.capacity,t.status,h.party_id AS held_for,s.id AS session_id,s.party_id,
        p.party_number,p.size,s.seated_at,s.departed_at,task.status AS cleaning_status,task.assigned_to AS cleaner_id,
        u.name AS owner_name, cleaner.name AS cleaner_name,
        EXISTS(SELECT 1 FROM public.floor_events WHERE session_id=s.id AND kind='service') AS service_logged,
        EXISTS(SELECT 1 FROM public.floor_events WHERE session_id=s.id AND kind='paid') AS payment_logged,
        EXISTS(SELECT 1 FROM public.orders WHERE table_id=t.id AND status='billed') AS awaiting_payment,
        EXISTS(SELECT 1 FROM public.orders WHERE table_id=t.id AND status IN ('draft','active','billed')) AS has_open_order,
        EXISTS(SELECT 1 FROM public.floor_section_owners o JOIN public.users active_owner ON active_owner.id=o.owner_id AND active_owner.status='active'
          JOIN public.shifts sh ON sh.staff_id=o.owner_id AND sh.clock_out IS NULL AND sh.break_started_at IS NULL AND sh.clock_in<=observed
          WHERE o.section=t.section) AS section_covered,
        hist.samples AS turnover_samples,
        CASE WHEN hist.samples>=5 AND s.departed_at IS NULL AND p.first_seated_at=s.seated_at
          AND s.seated_at+hist.upper_bound>observed THEN greatest(observed,s.seated_at+hist.lower_bound) END AS release_from,
        CASE WHEN hist.samples>=5 AND s.departed_at IS NULL AND p.first_seated_at=s.seated_at
          AND s.seated_at+hist.upper_bound>observed THEN s.seated_at+hist.upper_bound END AS release_by
      FROM public.tables t LEFT JOIN public.floor_holds h ON h.table_id=t.id
      LEFT JOIN public.floor_sessions s ON s.table_id=t.id AND s.released_at IS NULL
      LEFT JOIN public.floor_parties p ON p.id=s.party_id LEFT JOIN public.operations_tasks task ON task.id=s.cleaning_task_id
      LEFT JOIN public.users u ON u.id=s.owner_id LEFT JOIN public.users cleaner ON cleaner.id=task.assigned_to
      LEFT JOIN LATERAL (SELECT count(*) AS samples,percentile_cont(.5) WITHIN GROUP(ORDER BY duration) AS lower_bound,
        percentile_cont(.9) WITHIN GROUP(ORDER BY duration) AS upper_bound FROM (
          SELECT previous.released_at-previous.seated_at AS duration FROM public.floor_sessions previous
          JOIN public.floor_parties prior_party ON prior_party.id=previous.party_id AND prior_party.first_seated_at=previous.seated_at
          WHERE previous.table_id=t.id AND previous.released_at IS NOT NULL AND previous.end_reason='departed'
          ORDER BY previous.released_at DESC LIMIT 30
        ) recent) hist ON s.departed_at IS NULL AND s.id IS NOT NULL
    ) x),'[]'),
    'waitlist',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.arrived_at,x.id) FROM (
      SELECT p.id,p.party_number,p.size,p.preferred_section,p.arrived_at,h.table_id AS held_table
      FROM public.floor_parties p LEFT JOIN public.floor_holds h ON h.party_id=p.id WHERE p.status='waiting' ORDER BY p.arrived_at,p.id LIMIT 100
    ) x),'[]'),
    'history',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id DESC) FROM (
      SELECT e.id,e.kind,e.occurred_at,p.party_number,COALESCE(s.table_number,t.table_number) AS table_number
      FROM public.floor_events e JOIN public.floor_parties p ON p.id=e.party_id LEFT JOIN public.floor_sessions s ON s.id=e.session_id
      LEFT JOIN public.tables t ON t.id=e.table_id ORDER BY e.id DESC LIMIT 35
    ) x),'[]'));
END $$;

REVOKE ALL ON FUNCTION public.floor_require_staff(uuid),public.floor_guard_table(),public.floor_capture_order(),public.floor_end_seating(uuid,uuid,text),
  public.floor_bind_qr_visit(),public.floor_guard_qr_visit(),
  public.floor_cleaning_task_changed(),public.floor_add_party(uuid,uuid,integer,text),public.floor_party_action(uuid,uuid,text,integer),
  public.floor_clean_action(uuid,uuid,text),public.floor_set_section_owner(uuid,text,uuid),public.floor_workspace(uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.floor_add_party(uuid,uuid,integer,text),public.floor_party_action(uuid,uuid,text,integer),
  public.floor_clean_action(uuid,uuid,text),public.floor_set_section_owner(uuid,text,uuid),public.floor_workspace(uuid) TO service_role;
UPDATE public.operations_features SET ready=true,enabled=true,updated_at=clock_timestamp() WHERE key='floor';
COMMIT;
