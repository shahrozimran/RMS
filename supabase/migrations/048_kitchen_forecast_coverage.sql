BEGIN;

ALTER TABLE public.kitchen_forecasts DROP CONSTRAINT kitchen_forecasts_basis_check;
ALTER TABLE public.kitchen_forecasts ADD CONSTRAINT kitchen_forecasts_basis_check
  CHECK(basis IN ('measured','configured','station_paused','dependency','no_timings','prep_overrun','staff_coverage'));

CREATE OR REPLACE FUNCTION public.kitchen_refresh_forecasts() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE station public.kitchen_stations; ticket public.kitchen_tickets; observed timestamptz:=clock_timestamp();
  nominal integer; upper_bound integer; samples integer; active_count integer; cook_slots integer;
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
    cook_slots := station.capacity;
    IF station.require_qualified_cook THEN
      SELECT least(station.capacity,count(*)::integer) INTO cook_slots
      FROM public.staff_station_qualifications q JOIN public.users u ON u.id=q.staff_id AND u.status='active' AND u.auth_user_id IS NULL
      JOIN public.roles r ON r.id=u.role_id AND r.name='Manager'
      WHERE q.station_id=station.id AND EXISTS (
        SELECT FROM public.shifts s WHERE s.staff_id=q.staff_id AND s.clock_out IS NULL
          AND s.break_started_at IS NULL AND s.clock_in<=observed);
      -- One manager can currently qualify for several stations. Each station
      -- estimates independently until service has explicit cross-station assignments.
    END IF;
    slot_count := greatest(cook_slots-active_count,0);
    early_slots := array_fill(observed,ARRAY[slot_count]);
    late_slots := array_fill(observed,ARRAY[slot_count]);

    FOR ticket IN SELECT * FROM public.kitchen_tickets WHERE station_id=station.id AND status IN ('queued','preparing')
      ORDER BY (status='preparing') DESC, (priority OR queued_at<=observed-interval '20 minutes') DESC,queued_at,id LIMIT 200
    LOOP
      early_time := NULL; late_time := NULL; wait_basis := basis;
      IF ticket.status='queued' AND NOT station.accepting_work THEN wait_basis := 'station_paused';
      ELSIF ticket.status='queued' AND station.require_qualified_cook AND (cook_slots=0 OR active_count>cook_slots)
        THEN wait_basis := 'staff_coverage';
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

COMMIT;
