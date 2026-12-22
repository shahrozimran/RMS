BEGIN;

CREATE TABLE public.kitchen_product_steps (
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  position integer NOT NULL CHECK (position BETWEEN 1 AND 12),
  label text NOT NULL CHECK (length(trim(label)) BETWEEN 1 AND 80),
  PRIMARY KEY(product_id,position)
);

CREATE TABLE public.kitchen_ticket_steps (
  ticket_id uuid NOT NULL REFERENCES public.kitchen_tickets(id) ON DELETE CASCADE,
  position integer NOT NULL CHECK (position BETWEEN 1 AND 12),
  label text NOT NULL CHECK (length(trim(label)) BETWEEN 1 AND 80),
  started_at timestamptz,
  completed_at timestamptz,
  completed_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  PRIMARY KEY(ticket_id,position),
  CHECK (completed_at IS NULL OR (started_at IS NOT NULL AND completed_at>=started_at))
);
ALTER TABLE public.kitchen_product_steps ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kitchen_ticket_steps ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.kitchen_product_steps,public.kitchen_ticket_steps FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.kitchen_set_product_steps(p_actor uuid,p_product uuid,p_steps jsonb,p_previous jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE current_steps jsonb;
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF jsonb_typeof(p_steps) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Enter an ordered list of steps' USING ERRCODE='22023'; END IF;
  IF jsonb_array_length(p_steps)>12 OR EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_steps) row WHERE jsonb_typeof(row)<>'string' OR length(trim(row#>>'{}')) NOT BETWEEN 1 AND 80
  ) THEN RAISE EXCEPTION 'Enter up to 12 preparation steps, 1–80 characters each' USING ERRCODE='22023'; END IF;
  PERFORM 1 FROM public.products WHERE id=p_product FOR NO KEY UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Menu item not found' USING ERRCODE='P0002'; END IF;
  SELECT COALESCE(jsonb_agg(label ORDER BY position),'[]') INTO current_steps FROM public.kitchen_product_steps WHERE product_id=p_product;
  IF current_steps=p_steps THEN RETURN; END IF;
  IF current_steps IS DISTINCT FROM p_previous THEN RAISE EXCEPTION 'These steps changed. Refresh and try again.' USING ERRCODE='40001'; END IF;
  DELETE FROM public.kitchen_product_steps WHERE product_id=p_product;
  INSERT INTO public.kitchen_product_steps(product_id,position,label)
    SELECT p_product,position,trim(label) FROM jsonb_array_elements_text(p_steps) WITH ORDINALITY AS steps(label,position);
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'KITCHEN_RECIPE_STEPS_UPDATED','product',p_product::text,jsonb_build_object('steps',p_steps));
END $$;

CREATE FUNCTION public.kitchen_ticket_steps_created() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  INSERT INTO public.kitchen_ticket_steps(ticket_id,position,label)
    SELECT NEW.id,position,label FROM public.kitchen_product_steps WHERE product_id=NEW.product_id;
  RETURN NULL;
END $$;
CREATE TRIGGER kitchen_copy_preparation_steps AFTER INSERT ON public.kitchen_tickets
  FOR EACH ROW EXECUTE FUNCTION public.kitchen_ticket_steps_created();

CREATE FUNCTION public.kitchen_guard_preparation_steps() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NEW.status='ready' AND OLD.status='preparing' AND EXISTS (
    SELECT 1 FROM public.kitchen_ticket_steps WHERE ticket_id=OLD.id AND completed_at IS NULL
  ) THEN RAISE EXCEPTION 'Finish the remaining preparation steps before marking this dish ready' USING ERRCODE='40001'; END IF;
  IF NEW.status='preparing' AND OLD.status='queued' THEN
    UPDATE public.kitchen_ticket_steps SET started_at=NEW.started_at WHERE ticket_id=OLD.id AND position=1;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER kitchen_preparation_step_guard BEFORE UPDATE OF status ON public.kitchen_tickets
  FOR EACH ROW EXECUTE FUNCTION public.kitchen_guard_preparation_steps();

CREATE FUNCTION public.kitchen_finish_step(p_actor uuid,p_ticket uuid,p_version integer,p_position integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE ticket public.kitchen_tickets; current_step public.kitchen_ticket_steps; completed timestamptz:=clock_timestamp();
BEGIN
  IF public.kitchen_actor_role(p_actor) NOT IN ('Admin','Manager') THEN RAISE EXCEPTION 'Kitchen preparation access required' USING ERRCODE='42501'; END IF;
  SELECT * INTO ticket FROM public.kitchen_tickets WHERE id=p_ticket FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen ticket not found' USING ERRCODE='P0002'; END IF;
  SELECT * INTO current_step FROM public.kitchen_ticket_steps WHERE ticket_id=p_ticket AND position=p_position;
  IF FOUND AND current_step.completed_at IS NOT NULL AND current_step.completed_by=p_actor THEN RETURN; END IF;
  IF NOT FOUND OR p_version IS NULL OR p_version<>ticket.version OR ticket.status<>'preparing'
     OR current_step.started_at IS NULL OR current_step.completed_at IS NOT NULL THEN
    RAISE EXCEPTION 'This step is no longer current. Refresh and try again.' USING ERRCODE='40001';
  END IF;
  completed := greatest(clock_timestamp(),current_step.started_at);
  UPDATE public.kitchen_ticket_steps SET completed_at=completed,completed_by=p_actor WHERE ticket_id=p_ticket AND position=p_position;
  UPDATE public.kitchen_ticket_steps SET started_at=completed WHERE ticket_id=p_ticket AND position=p_position+1;
  UPDATE public.kitchen_tickets SET version=version+1 WHERE id=p_ticket;
  INSERT INTO public.kitchen_ticket_events(ticket_id,version,status,occurred_at,actor_id)
    VALUES(p_ticket,ticket.version+1,'preparing',completed,p_actor);
END $$;

CREATE FUNCTION public.kitchen_preparation_workspace(p_actor uuid,p_station uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb;
BEGIN
  data := public.kitchen_planning_workspace(p_actor,p_station);
  RETURN data || jsonb_build_object('preparation_steps',true,'tickets',COALESCE((
    SELECT jsonb_agg(t.value || jsonb_build_object('steps',COALESCE((
      SELECT jsonb_agg(jsonb_build_object('position',s.position,'label',s.label,'started_at',s.started_at,'completed_at',s.completed_at) ORDER BY s.position)
      FROM public.kitchen_ticket_steps s WHERE ticket_id=(t.value->>'id')::uuid
    ),'[]')) ORDER BY t.ordinality) FROM jsonb_array_elements(data->'tickets') WITH ORDINALITY AS t
  ),'[]'::jsonb),'products',COALESCE((
    SELECT jsonb_agg(p.value || jsonb_build_object('steps',COALESCE((
      SELECT jsonb_agg(s.label ORDER BY s.position) FROM public.kitchen_product_steps s WHERE product_id=(p.value->>'id')::uuid
    ),'[]')) ORDER BY p.ordinality) FROM jsonb_array_elements(data->'products') WITH ORDINALITY AS p
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.kitchen_set_product_steps(uuid,uuid,jsonb,jsonb),public.kitchen_ticket_steps_created(),
  public.kitchen_guard_preparation_steps(),public.kitchen_finish_step(uuid,uuid,integer,integer),public.kitchen_preparation_workspace(uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.kitchen_set_product_steps(uuid,uuid,jsonb,jsonb),public.kitchen_finish_step(uuid,uuid,integer,integer),
  public.kitchen_preparation_workspace(uuid,uuid) TO service_role;
COMMIT;
