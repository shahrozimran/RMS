BEGIN;

CREATE TABLE public.agent_handoffs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id uuid NOT NULL REFERENCES public.agent_runs(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES public.operations_restaurants(id),
  parent_id uuid REFERENCES public.agent_handoffs(id) ON DELETE CASCADE,
  step integer NOT NULL CHECK(step BETWEEN 1 AND 24),
  sender text NOT NULL CHECK(sender IN ('order','kitchen','inventory','staff','tables','sales','supervisor')),
  recipient text NOT NULL CHECK(recipient IN ('order','kitchen','inventory','staff','tables','sales','supervisor','administrator')),
  kind text NOT NULL CHECK(kind IN ('request_facts','facts_available','propose','reject_infeasible','revise','escalate','approve_request','complete')),
  objective text NOT NULL CHECK(length(objective) BETWEEN 1 AND 480),
  evidence jsonb NOT NULL CHECK(jsonb_typeof(evidence)='array' AND octet_length(evidence::text)<=12000),
  constraints jsonb NOT NULL CHECK(jsonb_typeof(constraints)='array' AND octet_length(constraints::text)<=4000),
  observed_at timestamptz NOT NULL,
  deadline timestamptz NOT NULL CHECK(deadline>=observed_at),
  context_version text NOT NULL,
  generation integer NOT NULL,
  UNIQUE(run_id,step)
);
ALTER TABLE public.agent_handoffs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.agent_handoffs FROM PUBLIC,anon,authenticated,service_role;

-- Persist a bounded, deterministic handoff record with the run. Sources were locked
-- and freshness-checked by the existing agent job completion transaction.
CREATE FUNCTION public.record_agent_handoffs() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE role_name text; msg jsonb; request_id uuid; idx int:=0; r uuid;
  capture_time timestamptz; order_id uuid:=NEW.order_id; facts jsonb; goal text; coverage_missing boolean; shortage boolean;
BEGIN
  SELECT id INTO r FROM public.operations_restaurants;
  capture_time:=NEW.created_at;
  shortage:=EXISTS(SELECT 1 FROM jsonb_array_elements(COALESCE(NEW.context->'ingredients','[]')) i
    WHERE (i->>'on_hand')::numeric<(i->>'open_demand')::numeric);
  coverage_missing:=NOT EXISTS(SELECT 1 FROM public.shifts WHERE clock_out IS NULL AND break_started_at IS NULL);
  FOREACH role_name IN ARRAY ARRAY['order','kitchen','inventory','staff','tables','sales'] LOOP
    SELECT value INTO msg FROM jsonb_array_elements(NEW.messages) WHERE value->>'sender'=role_name LIMIT 1;
    goal:=CASE role_name WHEN 'order' THEN 'Verify the current order and its menu availability.'
      WHEN 'inventory' THEN 'Check stock pressure and shared ingredients.' WHEN 'kitchen' THEN 'Check kitchen workload and delays.'
      WHEN 'staff' THEN 'Check current shift coverage.' WHEN 'tables' THEN 'Check floor availability.' ELSE 'Check recent paid sales.' END;
    idx:=idx+1;
    INSERT INTO public.agent_handoffs(run_id,restaurant_id,step,sender,recipient,kind,objective,evidence,constraints,observed_at,deadline,context_version,generation)
    VALUES(NEW.id,r,idx,'supervisor',role_name,'request_facts',goal,'[]','[]',capture_time,capture_time+interval '15 minutes',NEW.context_hash,NEW.generation)
    RETURNING id INTO request_id;
    facts:=CASE role_name
      WHEN 'kitchen' THEN jsonb_build_array(jsonb_build_object('source','kitchen_tickets','order_id',order_id,'queued',
        (SELECT count(*) FROM public.kitchen_tickets t WHERE t.order_id=NEW.order_id AND t.status IN ('queued','preparing'))))
      WHEN 'staff' THEN jsonb_build_array(jsonb_build_object('source','shifts','working',
        (SELECT count(*) FROM public.shifts WHERE clock_out IS NULL AND break_started_at IS NULL)))
      WHEN 'tables' THEN jsonb_build_array(jsonb_build_object('source','tables','free',
        (SELECT count(*) FROM public.tables WHERE status='free')))
      WHEN 'sales' THEN jsonb_build_array(jsonb_build_object('source','orders','paid_orders_30_days',
        (SELECT count(*) FROM public.orders WHERE status='paid' AND created_at>=capture_time-interval '30 days')))
      ELSE COALESCE(msg->'evidence','[]') END;
    idx:=idx+1;
    INSERT INTO public.agent_handoffs(run_id,restaurant_id,parent_id,step,sender,recipient,kind,objective,evidence,constraints,observed_at,deadline,context_version,generation)
    VALUES(NEW.id,r,request_id,idx,role_name,'supervisor',CASE WHEN role_name='staff' AND coverage_missing THEN 'reject_infeasible' ELSE 'facts_available' END,
      CASE WHEN role_name='staff' AND coverage_missing THEN 'No active shift coverage was found.' ELSE goal END,facts,COALESCE(msg->'constraints','[]'),
      capture_time,capture_time+interval '15 minutes',NEW.context_hash,NEW.generation);
  END LOOP;
  INSERT INTO public.agent_handoffs(run_id,restaurant_id,step,sender,recipient,kind,objective,evidence,constraints,observed_at,deadline,context_version,generation)
  VALUES(NEW.id,r,idx+1,'supervisor','administrator',CASE WHEN shortage OR coverage_missing THEN 'escalate' ELSE 'complete' END,
    CASE WHEN shortage THEN 'Verify the stock count and kitchen workload before changing service.'
      WHEN coverage_missing THEN 'Check shift coverage before allocating work.' ELSE 'Review the recorded facts if further action is needed.' END,
    '[]','["Advisory only. A manager authorizes restaurant changes."]',capture_time,capture_time+interval '15 minutes',NEW.context_hash,NEW.generation);
  RETURN NULL;
END $$;
CREATE TRIGGER agent_run_handoffs AFTER INSERT ON public.agent_runs FOR EACH ROW EXECUTE FUNCTION public.record_agent_handoffs();

CREATE FUNCTION public.agent_handoff_history(p_actor uuid,p_run uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  RETURN COALESCE((SELECT jsonb_agg(to_jsonb(h)-'restaurant_id' ORDER BY step) FROM public.agent_handoffs h WHERE run_id=p_run),'[]');
END $$;
REVOKE ALL ON FUNCTION public.record_agent_handoffs(),public.agent_handoff_history(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.agent_handoff_history(uuid,uuid) TO service_role;

COMMIT;
