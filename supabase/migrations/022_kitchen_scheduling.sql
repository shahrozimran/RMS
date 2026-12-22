BEGIN;

ALTER TABLE public.kitchen_stations ADD COLUMN fallback_prep_minutes integer CHECK (fallback_prep_minutes BETWEEN 1 AND 240);
ALTER TABLE public.kitchen_tickets ADD COLUMN priority boolean NOT NULL DEFAULT false,
  ADD COLUMN depends_on uuid REFERENCES public.kitchen_tickets(id) ON DELETE SET NULL;

CREATE TABLE public.kitchen_forecasts (
  ticket_id uuid NOT NULL REFERENCES public.kitchen_tickets(id) ON DELETE CASCADE,
  revision integer NOT NULL CHECK (revision > 0),
  ticket_version integer NOT NULL,
  forecast_at timestamptz NOT NULL,
  checked_at timestamptz NOT NULL,
  ready_from timestamptz,
  ready_by timestamptz,
  basis text NOT NULL CHECK (basis IN ('measured','configured','station_paused','dependency','no_timings','prep_overrun')),
  sample_count integer NOT NULL CHECK (sample_count BETWEEN 0 AND 30),
  PRIMARY KEY(ticket_id,revision),
  CHECK ((ready_from IS NULL AND ready_by IS NULL) OR (ready_from IS NOT NULL AND ready_by IS NOT NULL AND ready_from<=ready_by))
);
ALTER TABLE public.kitchen_forecasts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.kitchen_forecasts FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.team_alerts DROP CONSTRAINT team_alerts_kind_check;
ALTER TABLE public.team_alerts ADD CONSTRAINT team_alerts_kind_check
  CHECK (kind IN ('staff_message','issue','check_failed','low_stock','kitchen_ready','kitchen_delay'));

CREATE FUNCTION public.kitchen_set_expected_minutes(p_actor uuid,p_station uuid,p_minutes integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF p_minutes IS NOT NULL AND p_minutes NOT BETWEEN 1 AND 240 THEN RAISE EXCEPTION 'Enter a prep time from 1 to 240 minutes' USING ERRCODE='22023'; END IF;
  UPDATE public.kitchen_stations SET fallback_prep_minutes=p_minutes WHERE id=p_station;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen station not found' USING ERRCODE='P0002'; END IF;
END $$;

CREATE FUNCTION public.kitchen_plan_ticket(p_actor uuid,p_ticket uuid,p_version integer,p_priority boolean,p_dependency uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE ticket public.kitchen_tickets; order_ref uuid;
BEGIN
  IF public.kitchen_actor_role(p_actor) NOT IN ('Admin','Manager') THEN RAISE EXCEPTION 'Kitchen planning access required' USING ERRCODE='42501'; END IF;
  IF p_priority IS NULL OR p_version IS NULL THEN RAISE EXCEPTION 'Invalid kitchen plan' USING ERRCODE='22023'; END IF;
  SELECT order_id INTO order_ref FROM public.kitchen_tickets WHERE id=p_ticket;
  PERFORM 1 FROM public.orders WHERE id=order_ref FOR NO KEY UPDATE;
  SELECT * INTO ticket FROM public.kitchen_tickets WHERE id=p_ticket FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen ticket not found' USING ERRCODE='P0002'; END IF;
  IF ticket.version<>p_version OR ticket.status<>'queued' THEN RAISE EXCEPTION 'This ticket changed. Refresh and try again.' USING ERRCODE='40001'; END IF;
  IF p_dependency IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.kitchen_tickets WHERE id=p_dependency AND order_id=order_ref AND status<>'cancelled') THEN
      RAISE EXCEPTION 'Choose a prerequisite dish from this order' USING ERRCODE='22023';
    END IF;
    IF EXISTS (
      WITH RECURSIVE chain AS (
        SELECT id,depends_on FROM public.kitchen_tickets WHERE id=p_dependency
        UNION SELECT t.id,t.depends_on FROM public.kitchen_tickets t JOIN chain c ON t.id=c.depends_on
      ) SELECT 1 FROM chain WHERE id=p_ticket
    ) THEN RAISE EXCEPTION 'These dishes cannot depend on each other' USING ERRCODE='22023'; END IF;
  END IF;
  IF ticket.priority=p_priority AND ticket.depends_on IS NOT DISTINCT FROM p_dependency THEN RETURN; END IF;
  UPDATE public.kitchen_tickets SET priority=p_priority,depends_on=p_dependency,version=version+1 WHERE id=p_ticket;
  INSERT INTO public.kitchen_ticket_events(ticket_id,version,status,actor_id) VALUES(p_ticket,ticket.version+1,'queued',p_actor);
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'KITCHEN_PLAN_UPDATED','kitchen_ticket',p_ticket::text,jsonb_build_object('priority',p_priority,'depends_on',p_dependency));
END $$;

CREATE FUNCTION public.kitchen_require_prerequisite() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
BEGIN
  IF OLD.status='queued' AND NEW.status='preparing' AND OLD.depends_on IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.kitchen_tickets WHERE id=OLD.depends_on AND status IN ('ready','served')
  ) THEN RAISE EXCEPTION 'This dish is waiting for its prerequisite' USING ERRCODE='40001'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER kitchen_prerequisite_before_start BEFORE UPDATE OF status ON public.kitchen_tickets
  FOR EACH ROW EXECUTE FUNCTION public.kitchen_require_prerequisite();

CREATE FUNCTION public.kitchen_save_forecast(p_ticket public.kitchen_tickets,p_now timestamptz,p_from timestamptz,
  p_by timestamptz,p_basis text,p_samples integer) RETURNS void
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
DECLARE previous public.kitchen_forecasts;
BEGIN
  SELECT * INTO previous FROM public.kitchen_forecasts WHERE ticket_id=p_ticket.id ORDER BY revision DESC LIMIT 1;
  IF previous.ticket_version=p_ticket.version AND previous.basis=p_basis AND previous.sample_count=p_samples AND (
    (previous.ready_by IS NULL AND p_by IS NULL) OR
    (abs(extract(epoch FROM previous.ready_by-p_by)) < 60 AND abs(extract(epoch FROM previous.ready_from-p_from)) < 60)
  ) THEN
    UPDATE public.kitchen_forecasts SET checked_at=p_now WHERE ticket_id=p_ticket.id AND revision=previous.revision;
    RETURN;
  END IF;
  INSERT INTO public.kitchen_forecasts(ticket_id,revision,ticket_version,forecast_at,checked_at,ready_from,ready_by,basis,sample_count)
  VALUES(p_ticket.id,COALESCE(previous.revision,0)+1,p_ticket.version,p_now,p_now,p_from,p_by,p_basis,p_samples);
END $$;

-- The worker estimates independently of checkout. Durations are observed
-- station timings (median and P90) or a labelled operator estimate.
CREATE FUNCTION public.kitchen_refresh_forecasts() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE station public.kitchen_stations; ticket public.kitchen_tickets; observed timestamptz:=clock_timestamp();
  nominal integer; upper_bound integer; samples integer; active_count integer;
  early_slots timestamptz[]; late_slots timestamptz[]; pos integer; slot_count integer;
  early_time timestamptz; late_time timestamptz; basis text; wait_basis text; processed integer:=0;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtextextended('rms:kitchen:forecast',0)) THEN RETURN 0; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.operations_features WHERE key='kitchen' AND enabled) THEN RETURN 0; END IF;
  FOR station IN SELECT * FROM public.kitchen_stations ORDER BY id LOOP
    SELECT count(*)::integer,ceil(percentile_cont(0.5) WITHIN GROUP (ORDER BY duration))::integer,
      ceil(percentile_cont(0.9) WITHIN GROUP (ORDER BY duration))::integer
    INTO samples,nominal,upper_bound FROM (
      SELECT greatest(30,extract(epoch FROM ready_at-started_at)) AS duration FROM public.kitchen_tickets
      WHERE station_id=station.id AND ready_at IS NOT NULL AND started_at IS NOT NULL AND ready_at>=started_at
      ORDER BY ready_at DESC LIMIT 30
    ) recent;
    basis := 'measured';
    IF samples<5 THEN
      nominal := station.fallback_prep_minutes*60;
      upper_bound := station.fallback_prep_minutes*90;
      basis := 'configured';
    END IF;
    SELECT count(*)::integer INTO active_count FROM public.kitchen_tickets WHERE station_id=station.id AND status='preparing';
    slot_count := greatest(station.capacity-active_count,0);
    early_slots := array_fill(observed,ARRAY[slot_count]);
    late_slots := array_fill(observed,ARRAY[slot_count]);

    FOR ticket IN SELECT * FROM public.kitchen_tickets WHERE station_id=station.id AND status IN ('queued','preparing')
      ORDER BY (status='preparing') DESC, (priority OR queued_at<=observed-interval '20 minutes') DESC,queued_at,id LIMIT 200
    LOOP
      early_time := NULL; late_time := NULL; wait_basis := basis;
      IF ticket.status='queued' AND NOT station.accepting_work THEN wait_basis := 'station_paused';
      ELSIF ticket.status='queued' AND ticket.depends_on IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.kitchen_tickets WHERE id=ticket.depends_on AND status IN ('ready','served')
      ) THEN wait_basis := 'dependency';
      ELSIF nominal IS NULL THEN wait_basis := 'no_timings';
      ELSIF ticket.status='preparing' THEN
        early_time := greatest(observed,ticket.started_at+make_interval(secs=>nominal));
        late_time := ticket.started_at+make_interval(secs=>upper_bound);
        IF late_time<=observed THEN
          early_time := NULL; late_time := NULL; wait_basis := 'prep_overrun';
        ELSE
          early_slots := array_append(early_slots,early_time);
          late_slots := array_append(late_slots,late_time);
        END IF;
      ELSIF COALESCE(array_length(late_slots,1),0)=0 THEN wait_basis := 'prep_overrun';
      ELSE
        SELECT n INTO pos FROM generate_subscripts(late_slots,1) AS indexes(n) ORDER BY late_slots[n],early_slots[n],n LIMIT 1;
        early_time := early_slots[pos]+make_interval(secs=>nominal);
        late_time := late_slots[pos]+make_interval(secs=>upper_bound);
        early_slots[pos] := early_time; late_slots[pos] := late_time;
      END IF;
      PERFORM public.kitchen_save_forecast(ticket,observed,early_time,late_time,wait_basis,samples);
      IF wait_basis='prep_overrun' AND ticket.status='preparing' THEN
        INSERT INTO public.team_alerts(recipient_id,kind,title,message,system_ref)
        SELECT u.id,'kitchen_delay','Preparation running late','Check '||left(ticket.dish,100)||' for order #'||upper(right(ticket.order_id::text,6))||'.','kitchen-delay:'||ticket.id
        FROM public.orders o JOIN public.users u ON u.id=o.staff_id AND u.status='active'
        JOIN public.kitchen_tickets live ON live.id=ticket.id AND live.version=ticket.version AND live.status='preparing'
        WHERE o.id=ticket.order_id
        ON CONFLICT(recipient_id,system_ref) DO NOTHING;
      END IF;
      processed := processed+1;
    END LOOP;
  END LOOP;
  RETURN processed;
END $$;

CREATE FUNCTION public.kitchen_planning_workspace(p_actor uuid,p_station uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb;
BEGIN
  data := public.kitchen_workspace(p_actor,p_station);
  RETURN data || jsonb_build_object('planning',true,'tickets',COALESCE((
    SELECT jsonb_agg(entry.value || jsonb_build_object('priority',t.priority,'depends_on',t.depends_on,
      'dependency_pending',t.depends_on IS NOT NULL AND d.status NOT IN ('ready','served'),
      'dependency_dish',d.dish,'forecast',forecast.info) ORDER BY entry.position)
    FROM jsonb_array_elements(data->'tickets') WITH ORDINALITY AS entry(value,position)
    JOIN public.kitchen_tickets t ON t.id=(entry.value->>'id')::uuid
    LEFT JOIN public.kitchen_tickets d ON d.id=t.depends_on
    LEFT JOIN public.kitchen_stations s ON s.id=t.station_id
    LEFT JOIN LATERAL (
      SELECT CASE WHEN f.ticket_version=t.version AND f.checked_at>clock_timestamp()-interval '2 minutes'
        AND (t.status<>'queued' OR (s.accepting_work AND (t.depends_on IS NULL OR d.status IN ('ready','served'))))
        AND (f.ready_by IS NULL OR f.ready_by>clock_timestamp())
        THEN to_jsonb(f)-'ticket_id'-'ticket_version'-'checked_at' END AS info
      FROM public.kitchen_forecasts f WHERE f.ticket_id=t.id ORDER BY revision DESC LIMIT 1
    ) forecast ON t.status IN ('queued','preparing')
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.kitchen_set_expected_minutes(uuid,uuid,integer),public.kitchen_plan_ticket(uuid,uuid,integer,boolean,uuid),
  public.kitchen_require_prerequisite(),public.kitchen_save_forecast(public.kitchen_tickets,timestamptz,timestamptz,timestamptz,text,integer),
  public.kitchen_refresh_forecasts(),public.kitchen_planning_workspace(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.kitchen_set_expected_minutes(uuid,uuid,integer),public.kitchen_plan_ticket(uuid,uuid,integer,boolean,uuid),
  public.kitchen_refresh_forecasts(),public.kitchen_planning_workspace(uuid,uuid) TO service_role;
COMMIT;
