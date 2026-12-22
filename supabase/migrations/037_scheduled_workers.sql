BEGIN;

CREATE TABLE public.rms_worker_dispatch (
  worker text PRIMARY KEY CHECK(worker IN ('operations','review')),
  ticket uuid UNIQUE,
  issued_at timestamptz,
  started_at timestamptz,
  finished_at timestamptz,
  state text NOT NULL DEFAULT 'idle' CHECK(state IN ('idle','dispatched','running','ok','failed')),
  detail jsonb NOT NULL DEFAULT '{}' CHECK(octet_length(detail::text)<=3000)
);
INSERT INTO public.rms_worker_dispatch(worker) VALUES ('operations'),('review');
ALTER TABLE public.rms_worker_dispatch ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.rms_worker_dispatch FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE public.rms_review_pilots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind text NOT NULL CHECK(kind IN ('synthetic','shadow')),
  order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  expires_at timestamptz NOT NULL DEFAULT (clock_timestamp()+interval '15 minutes'),
  started_at timestamptz,
  finished_at timestamptz,
  attempts integer NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 2),
  state text NOT NULL DEFAULT 'queued' CHECK(state IN ('queued','running','completed','failed','expired','stale')),
  snapshot_revision text,
  result jsonb CHECK(octet_length(result::text)<=49152),
  CHECK(kind='shadow' OR order_id IS NULL)
);
CREATE INDEX rms_review_pilots_pending ON public.rms_review_pilots(created_at,id) WHERE state IN ('queued','running');
ALTER TABLE public.rms_review_pilots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.rms_review_pilots FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.rms_dispatch_due() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE entry public.rms_worker_dispatch; tickets jsonb:='[]'; next_id uuid; now_at timestamptz:=clock_timestamp();
BEGIN
  UPDATE public.rms_review_pilots SET state='expired',finished_at=now_at WHERE state IN ('queued','running') AND expires_at<=now_at;
  UPDATE public.rms_review_pilots SET state='failed',finished_at=now_at WHERE state='running' AND attempts>=2 AND started_at<=now_at-interval '90 seconds';
  FOR entry IN SELECT * FROM public.rms_worker_dispatch ORDER BY worker FOR UPDATE SKIP LOCKED LOOP
    IF entry.state IN ('dispatched','running') AND COALESCE(entry.started_at,entry.issued_at)>now_at-interval '85 seconds' THEN CONTINUE; END IF;
    IF entry.worker='operations' AND entry.issued_at>now_at-interval '50 seconds' AND NOT EXISTS(
      SELECT FROM public.operations_jobs WHERE status='pending' AND available_at<=now_at
    ) THEN CONTINUE; END IF;
    IF entry.worker='review' AND NOT (EXISTS(SELECT FROM public.rms_review_pilots WHERE expires_at>now_at
      AND attempts<2 AND (state='queued' OR (state='running' AND started_at<=now_at-interval '90 seconds')))
      OR ((SELECT value FROM public.system_settings WHERE key='agent_review_enabled')='true'::jsonb AND EXISTS(
        SELECT FROM public.agent_jobs WHERE attempts<5 AND ((status='pending' AND available_at<=now_at)
          OR (status='processing' AND locked_until<=now_at))))) THEN CONTINUE; END IF;
    next_id:=gen_random_uuid();
    UPDATE public.rms_worker_dispatch SET state='dispatched',ticket=next_id,issued_at=now_at,started_at=NULL WHERE worker=entry.worker;
    tickets:=tickets||jsonb_build_array(jsonb_build_object('worker',entry.worker,'ticket',next_id));
  END LOOP;
  RETURN tickets;
END $$;

CREATE FUNCTION public.rms_claim_dispatch(p_worker text,p_ticket uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  UPDATE public.rms_worker_dispatch SET state='running',started_at=clock_timestamp()
  WHERE worker=p_worker AND ticket=p_ticket AND state='dispatched' AND issued_at>=clock_timestamp()-interval '75 seconds';
  RETURN FOUND;
END $$;

CREATE FUNCTION public.rms_finish_dispatch(p_worker text,p_ticket uuid,p_ok boolean,p_detail jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  UPDATE public.rms_worker_dispatch SET state=CASE WHEN p_ok THEN 'ok' ELSE 'failed' END,
    ticket=NULL,finished_at=clock_timestamp(),detail=p_detail WHERE worker=p_worker AND ticket=p_ticket AND state='running';
  RETURN FOUND;
END $$;

CREATE FUNCTION public.rms_claim_pilot() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE p public.rms_review_pilots; snapshot jsonb; facts jsonb;
BEGIN
  SELECT * INTO p FROM public.rms_review_pilots WHERE expires_at>clock_timestamp() AND attempts<2
    AND (state='queued' OR (state='running' AND started_at<=clock_timestamp()-interval '90 seconds'))
    ORDER BY created_at,id FOR UPDATE SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF p.kind='shadow' THEN
    snapshot:=public.agent_order_context(p.order_id);
    IF snapshot IS NULL OR snapshot->'order'->>'status' NOT IN ('active','billed') THEN
      UPDATE public.rms_review_pilots SET state='expired',finished_at=clock_timestamp() WHERE id=p.id;
      RETURN NULL;
    END IF;
    SELECT jsonb_build_object('open_orders',(SELECT count(*) FROM public.orders WHERE status IN ('active','billed')),
      'kitchen_orders',(SELECT count(*) FROM public.orders WHERE status='active'),
      'oldest_active_at',(SELECT min(created_at) FROM public.orders WHERE status='active'),
      'staff_on_shift',(SELECT count(*) FROM public.shifts WHERE clock_out IS NULL AND break_started_at IS NULL),
      'assigned_open_orders',(SELECT count(*) FROM public.orders t WHERE t.status IN ('active','billed') AND t.staff_id=o.staff_id),
      'order_has_table',o.table_id IS NOT NULL,'table_status',t.status,'table_capacity',t.capacity,
      'floor',(SELECT jsonb_build_object('free',count(*) FILTER(WHERE status='free'),'occupied',count(*) FILTER(WHERE status='occupied'),
        'reserved',count(*) FILTER(WHERE status='reserved'),'cleaning',count(*) FILTER(WHERE status='cleaning')) FROM public.tables),
      'sales_days',30,'paid_orders',(SELECT count(*) FROM public.orders WHERE status='paid' AND created_at>=now()-interval '30 days'),
      'top_items','[]'::jsonb) INTO facts FROM public.orders o LEFT JOIN public.tables t ON t.id=o.table_id WHERE o.id=p.order_id;
  END IF;
  UPDATE public.rms_review_pilots SET state='running',started_at=clock_timestamp(),attempts=attempts+1,
    snapshot_revision=CASE WHEN snapshot IS NOT NULL THEN md5(snapshot::text) END WHERE id=p.id RETURNING * INTO p;
  RETURN jsonb_build_object('id',p.id,'kind',p.kind,'attempt',p.attempts,'captured_at',p.started_at,
    'context',snapshot,'context_hash',p.snapshot_revision,'facts',facts);
END $$;

CREATE FUNCTION public.rms_finish_pilot(p_id uuid,p_attempt integer,p_result jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE p public.rms_review_pilots; next_state text;
BEGIN
  SELECT * INTO p FROM public.rms_review_pilots WHERE id=p_id AND attempts=p_attempt AND state='running' FOR UPDATE;
  IF NOT FOUND THEN RETURN 'superseded'; END IF;
  next_state:=CASE WHEN p.expires_at<=clock_timestamp() THEN 'expired' WHEN p.kind='shadow' AND
    md5(public.agent_order_context(p.order_id)::text) IS DISTINCT FROM p.snapshot_revision THEN 'stale'
    WHEN p_result->>'status'='completed' AND jsonb_typeof(p_result->'agents')='array' AND jsonb_array_length(p_result->'agents')=7 THEN 'completed'
    ELSE 'failed' END;
  UPDATE public.rms_review_pilots SET state=next_state,finished_at=clock_timestamp(),
    result=CASE WHEN next_state IN ('completed','failed') THEN p_result END WHERE id=p_id;
  RETURN next_state;
END $$;

CREATE FUNCTION public.rms_worker_health() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
  SELECT jsonb_build_object('workers', (SELECT jsonb_agg(to_jsonb(w)-'ticket' ORDER BY worker) FROM public.rms_worker_dispatch w),
    'pilots', COALESCE((SELECT jsonb_agg(jsonb_build_object('id',p.id,'kind',p.kind,'state',p.state,'attempts',p.attempts,
      'finished_at',p.finished_at,'model',p.result->>'model','reason',p.result->>'reason',
      'roles',(SELECT jsonb_agg(a->>'role' ORDER BY a->>'role') FROM jsonb_array_elements(p.result->'agents') a),
      'citations',jsonb_array_length(p.result->'sources'),'embeddings_verified',p.result->'embeddingsVerified') ORDER BY p.created_at DESC)
      FROM (SELECT * FROM public.rms_review_pilots ORDER BY created_at DESC LIMIT 10) p),'[]'));
$$;

REVOKE ALL ON FUNCTION public.rms_dispatch_due(),public.rms_claim_dispatch(text,uuid),public.rms_finish_dispatch(text,uuid,boolean,jsonb),
  public.rms_claim_pilot(),public.rms_finish_pilot(uuid,integer,jsonb),public.rms_worker_health() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.rms_claim_dispatch(text,uuid),public.rms_finish_dispatch(text,uuid,boolean,jsonb),
  public.rms_claim_pilot(),public.rms_finish_pilot(uuid,integer,jsonb),public.rms_worker_health() TO service_role;

COMMIT;
