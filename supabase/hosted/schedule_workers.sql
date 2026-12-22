-- Hosted RMS only. Apply 037 before installing the persistent schedule.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

CREATE OR REPLACE FUNCTION public.rms_trigger_hosted_workers() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE dispatch jsonb; queued integer:=0;
BEGIN
  FOR dispatch IN SELECT value FROM jsonb_array_elements(public.rms_dispatch_due()) LOOP
    PERFORM net.http_post(url:='https://rms-navy.vercel.app/api/internal/worker',body:=dispatch,
      headers:='{"Content-Type":"application/json"}'::jsonb,timeout_milliseconds:=65000);
    queued:=queued+1;
  END LOOP;
  RETURN queued;
END $$;
REVOKE ALL ON FUNCTION public.rms_trigger_hosted_workers() FROM PUBLIC,anon,authenticated,service_role;

SELECT cron.schedule('rms-production-workers','30 seconds','SELECT public.rms_trigger_hosted_workers()');
COMMIT;
