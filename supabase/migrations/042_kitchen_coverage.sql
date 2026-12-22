BEGIN;

ALTER TABLE public.kitchen_stations ADD COLUMN require_qualified_cook boolean NOT NULL DEFAULT false;

CREATE FUNCTION public.kitchen_configure_coverage(p_actor uuid,p_station uuid,p_required boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF p_required IS NULL THEN RAISE EXCEPTION 'Choose a coverage rule' USING ERRCODE='22023'; END IF;
  UPDATE public.kitchen_stations SET require_qualified_cook=p_required WHERE id=p_station;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen station not found' USING ERRCODE='P0002'; END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'KITCHEN_COVERAGE_CONFIGURED','kitchen_station',p_station::text,jsonb_build_object('required',p_required));
END $$;

CREATE FUNCTION public.kitchen_guard_cook_coverage() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE actor_role text;
BEGIN
  IF OLD.status<>'queued' OR NEW.status<>'preparing' OR NOT EXISTS (
    SELECT FROM public.kitchen_stations WHERE id=NEW.station_id AND require_qualified_cook
  ) THEN RETURN NEW; END IF;
  actor_role:=public.kitchen_actor_role(NEW.started_by);
  IF actor_role='Admin' THEN
    INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id)
      VALUES(NEW.started_by,'KITCHEN_COVERAGE_OVERRIDE','kitchen_ticket',NEW.id::text);
    RETURN NEW;
  END IF;
  PERFORM 1 FROM public.staff_station_qualifications q
  JOIN public.shifts s ON s.staff_id=q.staff_id
  WHERE q.station_id=NEW.station_id AND q.staff_id=NEW.started_by AND s.clock_out IS NULL
    AND s.break_started_at IS NULL AND s.clock_in<=clock_timestamp() FOR SHARE OF s,q;
  IF NOT FOUND THEN RAISE EXCEPTION 'A qualified manager on shift must start preparation at this station' USING ERRCODE='40001'; END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER kitchen_cook_coverage_guard BEFORE UPDATE OF status ON public.kitchen_tickets
  FOR EACH ROW EXECUTE FUNCTION public.kitchen_guard_cook_coverage();

CREATE FUNCTION public.kitchen_coverage_workspace(p_actor uuid,p_station uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb:=public.kitchen_hours_workspace(p_actor,p_station);
BEGIN
  IF data->>'access'='service' THEN RETURN data; END IF;
  RETURN data || jsonb_build_object('coverage',true,'stations',COALESCE((
    SELECT jsonb_agg(item.value || jsonb_build_object('qualified_on_shift',covers.total,
      'can_start_with_coverage',data->>'access'='admin' OR NOT (item.value->>'require_qualified_cook')::boolean OR covers.is_actor) ORDER BY item.ordinality)
    FROM jsonb_array_elements(data->'stations') WITH ORDINALITY AS item
    CROSS JOIN LATERAL (
      SELECT count(*) AS total,COALESCE(bool_or(q.staff_id=p_actor),false) AS is_actor
      FROM public.staff_station_qualifications q JOIN public.users u ON u.id=q.staff_id AND u.status='active' AND u.auth_user_id IS NULL
      JOIN public.roles r ON r.id=u.role_id AND r.name='Manager'
      WHERE q.station_id=(item.value->>'id')::uuid AND EXISTS (
        SELECT FROM public.shifts s WHERE s.staff_id=q.staff_id AND s.clock_out IS NULL AND s.break_started_at IS NULL AND s.clock_in<=now())
    ) covers
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.kitchen_configure_coverage(uuid,uuid,boolean),public.kitchen_guard_cook_coverage(),
  public.kitchen_coverage_workspace(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.kitchen_configure_coverage(uuid,uuid,boolean),public.kitchen_coverage_workspace(uuid,uuid) TO service_role;

COMMIT;
