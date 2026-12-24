BEGIN;

CREATE TABLE IF NOT EXISTS public.rms_shadow_pilot_window (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  started_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  max_orders integer NOT NULL CHECK(max_orders BETWEEN 1 AND 10),
  CHECK(ends_at>started_at AND ends_at<=started_at+interval '14 days')
);
ALTER TABLE public.rms_shadow_pilot_window ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.rms_shadow_pilot_window FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.rms_pilot_progress(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE pilot_window public.rms_shadow_pilot_window; observed timestamptz:=statement_timestamp(); counts jsonb;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN
    RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501';
  END IF;
  SELECT * INTO pilot_window FROM public.rms_shadow_pilot_window WHERE singleton;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT jsonb_build_object(
    'enrolled',count(*),
    'waiting',count(*) FILTER (WHERE state IN ('queued','running')),
    'completed',count(*) FILTER (WHERE state='completed'),
    'incomplete',count(*) FILTER (WHERE state IN ('failed','expired','stale'))
  ) INTO counts
  FROM public.rms_review_pilots
  WHERE kind='shadow' AND created_at>=pilot_window.started_at AND created_at<pilot_window.ends_at;
  RETURN counts||jsonb_build_object('started_at',pilot_window.started_at,'ends_at',pilot_window.ends_at,
    'limit',pilot_window.max_orders,'status',CASE WHEN observed<pilot_window.started_at THEN 'scheduled'
      WHEN observed>=pilot_window.ends_at THEN 'ended' ELSE 'open' END,
    'synthetic_verified',EXISTS(SELECT FROM public.rms_review_pilots WHERE kind='synthetic' AND state='completed'
      AND finished_at>=pilot_window.started_at-interval '1 day'
      AND result->'embeddingsVerified'='true'::jsonb
      AND (SELECT array_agg(DISTINCT agent->>'role' ORDER BY agent->>'role')
        FROM jsonb_array_elements(result->'agents') agent)
        =ARRAY['inventory','kitchen','order','sales','staff','supervisor','tables']));
END $$;

REVOKE ALL ON FUNCTION public.rms_pilot_progress(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.rms_pilot_progress(uuid) TO service_role;

COMMIT;
