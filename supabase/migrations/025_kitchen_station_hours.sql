BEGIN;

ALTER TABLE public.kitchen_stations ADD COLUMN schedule_zone text,
  ADD COLUMN opens_at time,
  ADD COLUMN closes_at time,
  ADD CHECK ((schedule_zone IS NULL AND opens_at IS NULL AND closes_at IS NULL)
    OR (schedule_zone IS NOT NULL AND opens_at IS NOT NULL AND closes_at IS NOT NULL AND opens_at<>closes_at
      AND opens_at<time '24:00' AND closes_at<time '24:00'));

CREATE FUNCTION public.kitchen_station_is_open(p_station public.kitchen_stations,p_at timestamptz) RETURNS boolean
LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
  SELECT CASE WHEN p_station.schedule_zone IS NULL THEN true
    WHEN p_station.opens_at<p_station.closes_at THEN (p_at AT TIME ZONE p_station.schedule_zone)::time>=p_station.opens_at
      AND (p_at AT TIME ZONE p_station.schedule_zone)::time<p_station.closes_at
    ELSE (p_at AT TIME ZONE p_station.schedule_zone)::time>=p_station.opens_at
      OR (p_at AT TIME ZONE p_station.schedule_zone)::time<p_station.closes_at END
$$;

CREATE FUNCTION public.kitchen_set_station_hours(p_actor uuid,p_station uuid,p_zone text,p_opens time,p_closes time) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF NOT ((p_zone IS NULL AND p_opens IS NULL AND p_closes IS NULL) OR (
    p_zone IS NOT NULL AND p_opens IS NOT NULL AND p_closes IS NOT NULL AND p_opens<>p_closes
    AND p_opens<time '24:00' AND p_closes<time '24:00' AND EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=p_zone)
  )) THEN RAISE EXCEPTION 'Enter valid opening and closing hours and a timezone, or clear all three fields' USING ERRCODE='22023'; END IF;
  UPDATE public.kitchen_stations SET schedule_zone=p_zone,opens_at=p_opens,closes_at=p_closes WHERE id=p_station;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen station not found' USING ERRCODE='P0002'; END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id)
    VALUES(p_actor,'KITCHEN_HOURS_SAVED','kitchen_station',p_station::text);
END $$;

CREATE FUNCTION public.kitchen_guard_station_hours() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
DECLARE station public.kitchen_stations;
BEGIN
  IF OLD.status='queued' AND NEW.status='preparing' THEN
    SELECT * INTO STRICT station FROM public.kitchen_stations WHERE id=NEW.station_id;
    IF NOT public.kitchen_station_is_open(station,clock_timestamp()) THEN
      RAISE EXCEPTION 'This station is outside its preparation hours' USING ERRCODE='40001';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER kitchen_station_hours_guard BEFORE UPDATE OF status ON public.kitchen_tickets
  FOR EACH ROW EXECUTE FUNCTION public.kitchen_guard_station_hours();

CREATE FUNCTION public.kitchen_station_closes_at(p_station public.kitchen_stations,p_at timestamptz) RETURNS timestamptz
LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
  SELECT CASE WHEN p_station.schedule_zone IS NOT NULL THEN (
    (p_at AT TIME ZONE p_station.schedule_zone)::date + p_station.closes_at
    + CASE WHEN p_station.opens_at>p_station.closes_at AND (p_at AT TIME ZONE p_station.schedule_zone)::time>=p_station.opens_at
      THEN interval '1 day' ELSE interval '0 days' END
  ) AT TIME ZONE p_station.schedule_zone END
$$;

-- Strip estimates that cannot finish within current operating hours. An active
-- dish may finish after closing, but queued work needs an open serving window.
CREATE FUNCTION public.kitchen_hours_workspace(p_actor uuid,p_station uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb; observed timestamptz := clock_timestamp();
BEGIN
  data := public.kitchen_preparation_workspace(p_actor,p_station);
  RETURN data || jsonb_build_object('station_hours',true,'stations',COALESCE((
    SELECT jsonb_agg(item.value || jsonb_build_object('within_hours',public.kitchen_station_is_open(s,observed)) ORDER BY item.ordinality)
    FROM jsonb_array_elements(data->'stations') WITH ORDINALITY AS item JOIN public.kitchen_stations s ON s.id=(item.value->>'id')::uuid
  ),'[]'::jsonb),'tickets',COALESCE((
    SELECT jsonb_agg(CASE WHEN item.value->>'status'='queued' AND (
      NOT public.kitchen_station_is_open(s,observed) OR
      (item.value->'forecast'->>'ready_by')::timestamptz>public.kitchen_station_closes_at(s,observed)
    ) THEN item.value || jsonb_build_object('forecast',NULL) ELSE item.value END ORDER BY item.ordinality)
    FROM jsonb_array_elements(data->'tickets') WITH ORDINALITY AS item JOIN public.kitchen_stations s ON s.id=(item.value->>'station_id')::uuid
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.kitchen_station_is_open(public.kitchen_stations,timestamptz),public.kitchen_set_station_hours(uuid,uuid,text,time,time),
  public.kitchen_guard_station_hours(),public.kitchen_station_closes_at(public.kitchen_stations,timestamptz),public.kitchen_hours_workspace(uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.kitchen_set_station_hours(uuid,uuid,text,time,time),public.kitchen_hours_workspace(uuid,uuid) TO service_role;
COMMIT;
