-- Apply after the synthetic pilot completes. Keep a small, time-limited cohort.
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
CREATE UNIQUE INDEX IF NOT EXISTS rms_one_shadow_review_per_order ON public.rms_review_pilots(order_id) WHERE kind='shadow';

CREATE OR REPLACE FUNCTION public.rms_enrol_shadow_pilot_order() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE w public.rms_shadow_pilot_window; enrolled uuid;
BEGIN
  SELECT * INTO w FROM public.rms_shadow_pilot_window WHERE singleton FOR UPDATE;
  IF NOT FOUND OR clock_timestamp()>=w.ends_at OR clock_timestamp()<w.started_at THEN RETURN false; END IF;
  IF NOT EXISTS(SELECT FROM public.rms_review_pilots WHERE kind='synthetic' AND state='completed' AND finished_at>=w.started_at-interval '1 day')
    OR (SELECT count(*) FROM public.rms_review_pilots WHERE kind='shadow' AND created_at>=w.started_at)>=w.max_orders
    OR EXISTS(SELECT FROM public.rms_review_pilots WHERE kind='shadow' AND created_at>=clock_timestamp()-interval '1 hour') THEN
    RETURN false;
  END IF;
  INSERT INTO public.rms_review_pilots(kind,order_id)
  SELECT 'shadow',o.id FROM public.orders o WHERE o.status IN ('active','billed') AND o.created_at>=w.started_at
    AND EXISTS(SELECT FROM public.order_items i WHERE i.order_id=o.id)
    AND NOT EXISTS(SELECT FROM public.rms_review_pilots p WHERE p.kind='shadow' AND p.order_id=o.id)
  ORDER BY o.created_at LIMIT 1 ON CONFLICT DO NOTHING RETURNING id INTO enrolled;
  RETURN enrolled IS NOT NULL;
END $$;
REVOKE ALL ON FUNCTION public.rms_enrol_shadow_pilot_order() FROM PUBLIC,anon,authenticated,service_role;

INSERT INTO public.rms_shadow_pilot_window(started_at,ends_at,max_orders)
SELECT now(),now()+interval '7 days',5
WHERE EXISTS(SELECT FROM public.rms_review_pilots WHERE kind='synthetic' AND state='completed' AND finished_at>=now()-interval '1 day')
ON CONFLICT DO NOTHING;

SELECT cron.schedule('rms-shadow-pilot-enrolment','* * * * *','SELECT public.rms_enrol_shadow_pilot_order()');
COMMIT;
