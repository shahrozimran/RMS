-- Phase 01: append-only observations and a separate, replayable projection queue.
-- No model calls and no order/payment/stock mutations are performed by this queue.
BEGIN;

CREATE TABLE public.operations_restaurants (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 singleton boolean NOT NULL DEFAULT true UNIQUE CHECK(singleton),
 name text NOT NULL DEFAULT 'Main restaurant', created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.operations_restaurants DEFAULT VALUES;

CREATE TABLE public.operations_features (
 key text PRIMARY KEY,
 enabled boolean NOT NULL DEFAULT false,
 ready boolean NOT NULL DEFAULT false,
 updated_at timestamptz NOT NULL DEFAULT now(), updated_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
 CHECK(NOT enabled OR ready)
);
INSERT INTO public.operations_features(key,enabled,ready) VALUES
 ('event_capture',true,true),('kitchen',false,false),('staff_tasks',false,false),('floor',false,false),
 ('procurement',false,false),('semantic_ingestion',false,false),('graph_reads',false,false),
 ('seven_agent_actions',false,false),('automatic_execution',false,false),('model_use',false,false);

CREATE TABLE public.operations_entity_versions (
 restaurant_id uuid NOT NULL REFERENCES public.operations_restaurants(id),
 entity_type text NOT NULL CHECK(entity_type IN ('order','order_item','payment','ingredient','stock_movement','qr_request','table','shift','task')),
 entity_id text NOT NULL CHECK(length(entity_id) BETWEEN 1 AND 100),
 version bigint NOT NULL DEFAULT 0 CHECK(version>=0),
 PRIMARY KEY(restaurant_id,entity_type,entity_id)
);

CREATE TABLE public.operations_events (
 sequence bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 id uuid NOT NULL DEFAULT gen_random_uuid() UNIQUE,
 restaurant_id uuid NOT NULL REFERENCES public.operations_restaurants(id),
 entity_type text NOT NULL,
 entity_id text NOT NULL,
 entity_version bigint NOT NULL CHECK(entity_version>0),
 event_type text NOT NULL CHECK(length(event_type) BETWEEN 1 AND 80),
 occurred_at timestamptz NOT NULL, recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 actor_id uuid, correlation_id uuid, causation_id uuid,
 deduplication_key text NOT NULL CHECK(length(deduplication_key) BETWEEN 1 AND 200),
 payload jsonb NOT NULL CHECK(jsonb_typeof(payload)='object' AND octet_length(payload::text)<=8192),
 UNIQUE(restaurant_id,deduplication_key), UNIQUE(restaurant_id,entity_type,entity_id,entity_version),
 FOREIGN KEY(restaurant_id,entity_type,entity_id) REFERENCES public.operations_entity_versions(restaurant_id,entity_type,entity_id)
);
CREATE INDEX operations_events_recent ON public.operations_events(restaurant_id,sequence DESC);
CREATE INDEX operations_events_entity ON public.operations_events(restaurant_id,entity_type,entity_id,entity_version DESC);

CREATE TABLE public.operations_jobs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 event_id uuid NOT NULL REFERENCES public.operations_events(id),
 job_type text NOT NULL DEFAULT 'event_projection' CHECK(job_type='event_projection'),
 status text NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','processing','completed','dead')),
 attempts integer NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 5),
 available_at timestamptz NOT NULL DEFAULT now(),
 lease_token uuid, worker_id uuid, locked_until timestamptz,
 last_error text CHECK(last_error IN ('WORKER_FAILURE','LEASE_EXPIRED')),
 created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(event_id,job_type),
 CHECK((status='processing' AND lease_token IS NOT NULL AND worker_id IS NOT NULL AND locked_until IS NOT NULL)
       OR (status<>'processing' AND lease_token IS NULL AND worker_id IS NULL AND locked_until IS NULL))
);
CREATE INDEX operations_jobs_claim ON public.operations_jobs(available_at,created_at) WHERE status IN ('pending','processing');
CREATE INDEX operations_jobs_attention ON public.operations_jobs(status,updated_at) WHERE status<>'completed';

CREATE TABLE public.operations_projections (
 restaurant_id uuid NOT NULL REFERENCES public.operations_restaurants(id),
 entity_type text NOT NULL, entity_id text NOT NULL,
 entity_version bigint NOT NULL, last_event_id uuid NOT NULL REFERENCES public.operations_events(id),
 last_sequence bigint NOT NULL, snapshot jsonb NOT NULL, observed_at timestamptz NOT NULL,
 PRIMARY KEY(restaurant_id,entity_type,entity_id)
);
CREATE TABLE public.operations_workers (
 id uuid PRIMARY KEY, last_seen_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 state text NOT NULL CHECK(state IN ('idle','working','stopped')),
 completed_jobs bigint NOT NULL DEFAULT 0 CHECK(completed_jobs>=0)
);
CREATE INDEX operations_workers_recent ON public.operations_workers(last_seen_at DESC);

CREATE TABLE public.operations_tasks (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 restaurant_id uuid NOT NULL REFERENCES public.operations_restaurants(id),
 kind text NOT NULL CHECK(kind IN ('kitchen','service','cleaning','manual')),
 status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','assigned','accepted','started','completed','cancelled')),
 version integer NOT NULL DEFAULT 1 CHECK(version>0),
 created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
 assigned_at timestamptz, accepted_at timestamptz, started_at timestamptz, completed_at timestamptz,
 assigned_to uuid REFERENCES public.users(id),
 CHECK(status NOT IN ('assigned','accepted','started','completed') OR assigned_to IS NOT NULL)
);

-- Evidence is versioned and private. Domain-specific producers arrive in later phases.
CREATE TABLE public.operations_evidence (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), restaurant_id uuid NOT NULL REFERENCES public.operations_restaurants(id),
 source_kind text NOT NULL CHECK(source_kind IN ('sql','document','graph','api')),
 source_ref text NOT NULL CHECK(length(source_ref) BETWEEN 1 AND 500),
 source_version text NOT NULL CHECK(length(source_version) BETWEEN 1 AND 100),
 observed_at timestamptz NOT NULL, expires_at timestamptz,
 quality text NOT NULL CHECK(quality IN ('verified','provisional','unknown')),
 access_scope text NOT NULL DEFAULT 'admin' CHECK(access_scope IN ('admin','assigned')),
 CHECK(expires_at IS NULL OR expires_at>=observed_at)
);

CREATE FUNCTION public.ops_reject_history_mutation() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
BEGIN RAISE EXCEPTION 'Operational history is append-only' USING ERRCODE='42501'; END $$;
CREATE TRIGGER operations_events_immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON public.operations_events
 FOR EACH STATEMENT EXECUTE FUNCTION public.ops_reject_history_mutation();

CREATE FUNCTION public.ops_emit_event(p_entity_type text,p_entity_id text,p_event_type text,p_payload jsonb,
 p_key text,p_actor uuid DEFAULT NULL,p_occurred_at timestamptz DEFAULT NULL,p_correlation uuid DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE r uuid; v bigint; e public.operations_events;
BEGIN
 SELECT id INTO r FROM public.operations_restaurants WHERE singleton;
 INSERT INTO public.operations_entity_versions(restaurant_id,entity_type,entity_id) VALUES(r,p_entity_type,p_entity_id) ON CONFLICT DO NOTHING;
 SELECT version INTO v FROM public.operations_entity_versions WHERE restaurant_id=r AND entity_type=p_entity_type AND entity_id=p_entity_id FOR UPDATE;
 SELECT * INTO e FROM public.operations_events WHERE restaurant_id=r AND deduplication_key=p_key;
 IF FOUND THEN
   IF e.entity_type IS DISTINCT FROM p_entity_type OR e.entity_id IS DISTINCT FROM p_entity_id
      OR e.event_type IS DISTINCT FROM p_event_type OR e.payload IS DISTINCT FROM p_payload THEN
     RAISE EXCEPTION 'Event key already used for different facts' USING ERRCODE='23505';
   END IF;
   RETURN e.id;
 END IF;
 UPDATE public.operations_entity_versions SET version=v+1 WHERE restaurant_id=r AND entity_type=p_entity_type AND entity_id=p_entity_id;
 INSERT INTO public.operations_events(restaurant_id,entity_type,entity_id,entity_version,event_type,occurred_at,actor_id,correlation_id,deduplication_key,payload)
 VALUES(r,p_entity_type,p_entity_id,v+1,p_event_type,COALESCE(p_occurred_at,clock_timestamp()),p_actor,p_correlation,p_key,p_payload) RETURNING * INTO e;
 INSERT INTO public.operations_jobs(event_id) VALUES(e.id);
 RETURN e.id;
END $$;

-- Whitelist operational fields. Never copy customer details, free-text notes,
-- passwords, employee identities, card references or whole business records.
CREATE FUNCTION public.ops_capture_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE a jsonb; b jsonb; p jsonb; previous jsonb; k text; fields text[]; eid text; correlation uuid; actor uuid;
BEGIN
 IF NOT COALESCE((SELECT enabled FROM public.operations_features WHERE key='event_capture'),false) THEN RETURN NULL; END IF;
 a:=CASE WHEN TG_OP='DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
 b:=CASE WHEN TG_OP='UPDATE' THEN to_jsonb(OLD) ELSE '{}'::jsonb END;
 CASE TG_TABLE_NAME
 WHEN 'orders' THEN k:='order'; fields:=ARRAY['status','order_type','source','table_id','inventory_confirmed_at']; correlation:=(a->>'id')::uuid;
 WHEN 'order_items' THEN k:='order_item'; fields:=ARRAY['order_id','product_id','quantity','variant_label']; correlation:=(a->>'order_id')::uuid;
 WHEN 'payments' THEN k:='payment'; fields:=ARRAY['order_id','method','amount','status']; correlation:=(a->>'order_id')::uuid;
 WHEN 'ingredients' THEN k:='ingredient'; fields:=ARRAY['unit','quantity_available','reorder_threshold'];
 WHEN 'stock_transactions' THEN k:='stock_movement'; fields:=ARRAY['ingredient_id','type','quantity','reference_id']; correlation:=(a->>'reference_id')::uuid; actor:=(a->>'performed_by')::uuid;
 WHEN 'qr_pending_orders' THEN k:='qr_request'; fields:=ARRAY['table_id','status','confirmed_order_id']; correlation:=(a->>'id')::uuid;
 WHEN 'tables' THEN k:='table'; fields:=ARRAY['status','capacity'];
 WHEN 'shifts' THEN k:='shift'; fields:=ARRAY['clock_in','clock_out'];
 WHEN 'operations_tasks' THEN k:='task'; fields:=ARRAY['kind','status','version','assigned_at','accepted_at','started_at','completed_at'];
 ELSE RAISE EXCEPTION 'Unsupported operational source' USING ERRCODE='22023';
 END CASE;
 SELECT COALESCE(jsonb_object_agg(key,value),'{}') INTO p FROM jsonb_each(a) WHERE key=ANY(fields);
 SELECT COALESCE(jsonb_object_agg(key,value),'{}') INTO previous FROM jsonb_each(b) WHERE key=ANY(fields);
 IF TG_OP='UPDATE' AND p=previous THEN RETURN NULL; END IF;
 eid:=a->>'id';
 p:=p||jsonb_build_object('deleted',TG_OP='DELETE');
 PERFORM public.ops_emit_event(k,eid,k||'.'||lower(TG_OP),p,gen_random_uuid()::text,actor,NULL,correlation);
 RETURN NULL;
END $$;
CREATE TRIGGER operations_order_capture AFTER INSERT OR UPDATE OR DELETE ON public.orders FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_item_capture AFTER INSERT OR UPDATE OR DELETE ON public.order_items FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_payment_capture AFTER INSERT OR UPDATE OR DELETE ON public.payments FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_ingredient_capture AFTER INSERT OR UPDATE OR DELETE ON public.ingredients FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_stock_capture AFTER INSERT OR UPDATE OR DELETE ON public.stock_transactions FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_qr_capture AFTER INSERT OR UPDATE OR DELETE ON public.qr_pending_orders FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_table_capture AFTER INSERT OR UPDATE OR DELETE ON public.tables FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_shift_capture AFTER INSERT OR UPDATE OR DELETE ON public.shifts FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();
CREATE TRIGGER operations_task_capture AFTER INSERT OR UPDATE OR DELETE ON public.operations_tasks FOR EACH ROW EXECUTE FUNCTION public.ops_capture_change();

CREATE FUNCTION public.ops_validate_task_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
BEGIN
 IF TG_OP='INSERT' THEN
   IF NEW.status<>'queued' OR NEW.version<>1 OR NEW.assigned_to IS NOT NULL THEN RAISE EXCEPTION 'Tasks must begin in the queue' USING ERRCODE='22023'; END IF;
   NEW.created_at:=clock_timestamp(); NEW.updated_at:=NEW.created_at;
   NEW.assigned_at:=NULL; NEW.accepted_at:=NULL; NEW.started_at:=NULL; NEW.completed_at:=NULL;
   RETURN NEW;
 END IF;
 IF NEW.id<>OLD.id OR NEW.restaurant_id<>OLD.restaurant_id OR NEW.kind<>OLD.kind THEN RAISE EXCEPTION 'Task identity cannot change' USING ERRCODE='22023'; END IF;
 IF NEW.status=OLD.status THEN
   IF NEW.assigned_to IS DISTINCT FROM OLD.assigned_to THEN RAISE EXCEPTION 'Use an assignment transition' USING ERRCODE='22023'; END IF;
   RETURN OLD;
 END IF;
 IF NOT ((OLD.status='queued' AND NEW.status IN ('assigned','cancelled'))
   OR (OLD.status='assigned' AND NEW.status IN ('accepted','queued','cancelled'))
   OR (OLD.status='accepted' AND NEW.status IN ('started','queued','cancelled'))
   OR (OLD.status='started' AND NEW.status IN ('completed','cancelled'))) THEN
   RAISE EXCEPTION 'Invalid task transition' USING ERRCODE='22023';
 END IF;
 IF NEW.status='assigned' AND NOT EXISTS(SELECT 1 FROM public.users WHERE id=NEW.assigned_to AND status='active') THEN
   RAISE EXCEPTION 'An active team member is required' USING ERRCODE='22023';
 END IF;
 IF OLD.status IN ('assigned','accepted','started') AND NEW.status NOT IN ('queued','cancelled') AND NEW.assigned_to IS DISTINCT FROM OLD.assigned_to THEN
   RAISE EXCEPTION 'Task owner cannot change during work' USING ERRCODE='22023';
 END IF;
 NEW.created_at:=OLD.created_at; NEW.assigned_at:=OLD.assigned_at; NEW.accepted_at:=OLD.accepted_at;
 NEW.started_at:=OLD.started_at; NEW.completed_at:=OLD.completed_at;
 NEW.version:=OLD.version+1; NEW.updated_at:=clock_timestamp();
 IF NEW.status='queued' THEN NEW.assigned_to:=NULL; NEW.assigned_at:=NULL; NEW.accepted_at:=NULL;
 ELSIF NEW.status='assigned' THEN NEW.assigned_at:=clock_timestamp();
 ELSIF NEW.status='accepted' THEN NEW.accepted_at:=clock_timestamp();
 ELSIF NEW.status='started' THEN NEW.started_at:=clock_timestamp();
 ELSIF NEW.status='completed' THEN NEW.completed_at:=clock_timestamp(); END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER operations_task_transitions BEFORE INSERT OR UPDATE ON public.operations_tasks FOR EACH ROW EXECUTE FUNCTION public.ops_validate_task_transition();

CREATE FUNCTION public.ops_heartbeat(p_worker uuid,p_state text DEFAULT 'idle') RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 IF p_worker IS NULL OR p_state NOT IN ('idle','working','stopped') OR p_state IS NULL THEN RAISE EXCEPTION 'Invalid worker heartbeat' USING ERRCODE='22023'; END IF;
 INSERT INTO public.operations_workers(id,state) VALUES(p_worker,p_state)
 ON CONFLICT(id) DO UPDATE SET state=EXCLUDED.state,last_seen_at=clock_timestamp();
END $$;

CREATE FUNCTION public.ops_claim_job(p_worker uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE j public.operations_jobs;
BEGIN
 PERFORM public.ops_heartbeat(p_worker,'idle');
 UPDATE public.operations_jobs SET status='dead',lease_token=NULL,worker_id=NULL,locked_until=NULL,last_error='LEASE_EXPIRED',updated_at=clock_timestamp()
 WHERE status='processing' AND locked_until<=clock_timestamp() AND attempts>=5;
 SELECT * INTO j FROM public.operations_jobs WHERE attempts<5 AND
   ((status='pending' AND available_at<=clock_timestamp()) OR (status='processing' AND locked_until<=clock_timestamp()))
 ORDER BY available_at,created_at FOR UPDATE SKIP LOCKED LIMIT 1;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.operations_jobs SET status='processing',attempts=attempts+1,lease_token=gen_random_uuid(),worker_id=p_worker,
 locked_until=clock_timestamp()+interval '60 seconds',updated_at=clock_timestamp() WHERE id=j.id RETURNING * INTO j;
 PERFORM public.ops_heartbeat(p_worker,'working');
 RETURN jsonb_build_object('id',j.id,'lease_token',j.lease_token,'job_type',j.job_type);
END $$;

CREATE FUNCTION public.ops_complete_job(p_job uuid,p_lease uuid,p_worker uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE j public.operations_jobs; e public.operations_events;
BEGIN
 SELECT * INTO j FROM public.operations_jobs WHERE id=p_job FOR UPDATE;
 IF NOT FOUND OR j.status<>'processing' OR j.lease_token IS DISTINCT FROM p_lease OR j.worker_id IS DISTINCT FROM p_worker OR j.locked_until<=clock_timestamp() THEN RETURN false; END IF;
 SELECT * INTO STRICT e FROM public.operations_events WHERE id=j.event_id;
 INSERT INTO public.operations_projections(restaurant_id,entity_type,entity_id,entity_version,last_event_id,last_sequence,snapshot,observed_at)
 VALUES(e.restaurant_id,e.entity_type,e.entity_id,e.entity_version,e.id,e.sequence,e.payload,e.occurred_at)
 ON CONFLICT(restaurant_id,entity_type,entity_id) DO UPDATE SET entity_version=EXCLUDED.entity_version,last_event_id=EXCLUDED.last_event_id,
 last_sequence=EXCLUDED.last_sequence,snapshot=EXCLUDED.snapshot,observed_at=EXCLUDED.observed_at
 WHERE operations_projections.entity_version<EXCLUDED.entity_version;
 UPDATE public.operations_jobs SET status='completed',lease_token=NULL,worker_id=NULL,locked_until=NULL,last_error=NULL,updated_at=clock_timestamp() WHERE id=j.id;
 UPDATE public.operations_workers SET last_seen_at=clock_timestamp(),state='idle',completed_jobs=completed_jobs+1 WHERE id=p_worker;
 RETURN true;
END $$;

CREATE FUNCTION public.ops_fail_job(p_job uuid,p_lease uuid,p_worker uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 UPDATE public.operations_jobs SET status=CASE WHEN attempts>=5 THEN 'dead' ELSE 'pending' END,
 available_at=clock_timestamp()+make_interval(secs=>LEAST(300,power(2,attempts)::integer)),last_error='WORKER_FAILURE',
 lease_token=NULL,worker_id=NULL,locked_until=NULL,updated_at=clock_timestamp()
 WHERE id=p_job AND status='processing' AND lease_token=p_lease AND worker_id=p_worker AND locked_until>clock_timestamp();
 RETURN FOUND;
END $$;

CREATE FUNCTION public.ops_configure_capture(p_actor uuid,p_enabled boolean) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
 IF p_enabled IS NULL THEN RAISE EXCEPTION 'Capture flag required' USING ERRCODE='22023'; END IF;
 UPDATE public.operations_features SET enabled=p_enabled,updated_at=clock_timestamp(),updated_by=p_actor WHERE key='event_capture';
 INSERT INTO public.activity_logs(user_id,action,entity_type,details) VALUES(p_actor,'OPERATIONS_CAPTURE_CONFIGURED','operations',jsonb_build_object('enabled',p_enabled));
 RETURN p_enabled;
END $$;

CREATE FUNCTION public.ops_replay_events(p_actor uuid,p_after bigint DEFAULT 0,p_limit integer DEFAULT 100) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE n integer;
BEGIN
 IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
 IF p_after IS NULL OR p_after<0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 1000 THEN RAISE EXCEPTION 'Invalid replay range' USING ERRCODE='22023'; END IF;
 WITH candidates AS (
   SELECT j.id FROM public.operations_jobs j JOIN public.operations_events e ON e.id=j.event_id
   WHERE e.sequence>p_after AND j.status IN ('dead','completed') ORDER BY e.sequence LIMIT p_limit FOR UPDATE OF j SKIP LOCKED
 ) UPDATE public.operations_jobs j SET status='pending',attempts=0,available_at=clock_timestamp(),last_error=NULL,
 lease_token=NULL,worker_id=NULL,locked_until=NULL,updated_at=clock_timestamp() FROM candidates c WHERE j.id=c.id;
 GET DIAGNOSTICS n=ROW_COUNT;
 INSERT INTO public.activity_logs(user_id,action,entity_type,details) VALUES(p_actor,'OPERATIONS_EVENTS_REPLAYED','operations',jsonb_build_object('after',p_after,'limit',p_limit,'count',n));
 RETURN n;
END $$;

CREATE FUNCTION public.ops_overview(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 IF NOT public.assert_actor(p_actor,'reports','read') THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
 RETURN jsonb_build_object('schema_version',19,'observed_at',clock_timestamp(),
 'features',(SELECT jsonb_agg(jsonb_build_object('key',key,'enabled',enabled,'ready',ready) ORDER BY key) FROM public.operations_features),
 'queue',jsonb_build_object('pending',(SELECT count(*) FROM public.operations_jobs WHERE status='pending'),
  'processing',(SELECT count(*) FROM public.operations_jobs WHERE status='processing'),
  'dead',(SELECT count(*) FROM public.operations_jobs WHERE status='dead'),
  'oldest_pending_at',(SELECT min(created_at) FROM public.operations_jobs WHERE status='pending')),
 'workers',COALESCE((SELECT jsonb_agg(x) FROM (SELECT state,last_seen_at,completed_jobs FROM public.operations_workers ORDER BY last_seen_at DESC LIMIT 5)x),'[]'),
 'events',COALESCE((SELECT jsonb_agg(x ORDER BY x.sequence DESC) FROM (SELECT sequence,entity_type,event_type,entity_version,occurred_at FROM public.operations_events ORDER BY sequence DESC LIMIT 50)x),'[]'));
END $$;

DO $$ DECLARE t text; f regprocedure; BEGIN
 FOR t IN SELECT unnest(ARRAY['operations_restaurants','operations_features','operations_entity_versions','operations_events','operations_jobs','operations_projections','operations_workers','operations_tasks','operations_evidence']) LOOP
   EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
   EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated,service_role',t);
   EXECUTE format('GRANT SELECT ON public.%I TO service_role',t);
 END LOOP;
 FOR f IN SELECT p.oid::regprocedure FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname LIKE 'ops\_%' ESCAPE '\' LOOP
   EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC,anon,authenticated,service_role',f);
 END LOOP;
END $$;
REVOKE ALL ON SEQUENCE public.operations_events_sequence_seq FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ops_overview(uuid),public.ops_configure_capture(uuid,boolean),public.ops_replay_events(uuid,bigint,integer),
 public.ops_heartbeat(uuid,text),public.ops_claim_job(uuid),public.ops_complete_job(uuid,uuid,uuid),public.ops_fail_job(uuid,uuid,uuid) TO service_role;

COMMIT;
