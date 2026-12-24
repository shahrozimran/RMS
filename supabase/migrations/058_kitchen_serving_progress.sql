BEGIN;

ALTER TABLE public.kitchen_tickets ADD COLUMN prepared_quantity integer NOT NULL DEFAULT 0,
  ADD CONSTRAINT kitchen_prepared_quantity_range CHECK(prepared_quantity BETWEEN 0 AND quantity);
UPDATE public.kitchen_tickets SET prepared_quantity=quantity WHERE ready_at IS NOT NULL;
ALTER TABLE public.kitchen_ticket_events ADD COLUMN prepared_quantity integer;

CREATE FUNCTION public.kitchen_sync_prepared_quantity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NEW.status IN ('ready','served') THEN NEW.prepared_quantity:=NEW.quantity; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER kitchen_apply_prepared_quantity BEFORE UPDATE OF status ON public.kitchen_tickets
FOR EACH ROW EXECUTE FUNCTION public.kitchen_sync_prepared_quantity();

CREATE FUNCTION public.kitchen_set_prepared_quantity(p_actor uuid,p_ticket uuid,p_version integer,p_quantity integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE ticket public.kitchen_tickets; order_row public.orders;
BEGIN
  IF public.kitchen_actor_role(p_actor) NOT IN ('Admin','Manager') THEN
    RAISE EXCEPTION 'Kitchen preparation access required' USING ERRCODE='42501';
  END IF;
  SELECT o.* INTO order_row FROM public.orders o JOIN public.kitchen_tickets t ON t.order_id=o.id
    WHERE t.id=p_ticket FOR NO KEY UPDATE OF o;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen ticket not found' USING ERRCODE='P0002'; END IF;
  -- Match the existing kitchen transition lock order even on the final portion.
  PERFORM 1 FROM public.kitchen_stations s JOIN public.kitchen_tickets t ON t.station_id=s.id
    WHERE t.id=p_ticket FOR NO KEY UPDATE OF s;
  SELECT * INTO STRICT ticket FROM public.kitchen_tickets WHERE id=p_ticket FOR UPDATE;
  IF p_quantity IS NULL OR p_quantity<1 OR p_quantity>ticket.quantity THEN
    RAISE EXCEPTION 'Enter the total portions prepared for this dish' USING ERRCODE='22023';
  END IF;
  IF ticket.version=p_version+1 AND ticket.prepared_quantity=p_quantity AND ticket.status IN ('preparing','ready') THEN RETURN; END IF;
  IF ticket.version IS DISTINCT FROM p_version OR ticket.status<>'preparing' OR order_row.status NOT IN ('active','billed','paid') THEN
    RAISE EXCEPTION 'This ticket changed. Refresh the board and try again.' USING ERRCODE='40001';
  END IF;
  IF p_quantity<ticket.prepared_quantity THEN
    RAISE EXCEPTION 'The total cannot be lower than the portions already recorded' USING ERRCODE='22023';
  END IF;
  IF p_quantity=ticket.prepared_quantity THEN RETURN; END IF;
  IF p_quantity=ticket.quantity THEN
    PERFORM public.kitchen_advance_ticket(p_actor,p_ticket,p_version,'ready');
    UPDATE public.kitchen_ticket_events SET prepared_quantity=p_quantity WHERE ticket_id=p_ticket AND version=p_version+1;
  ELSE
    UPDATE public.kitchen_tickets SET prepared_quantity=p_quantity,version=version+1 WHERE id=p_ticket;
    INSERT INTO public.kitchen_ticket_events(ticket_id,version,status,actor_id,prepared_quantity)
    VALUES(p_ticket,p_version+1,'preparing',p_actor,p_quantity);
  END IF;
END $$;

CREATE FUNCTION public.kitchen_progress_workspace(p_actor uuid,p_station uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb;
BEGIN
  data:=public.kitchen_coverage_workspace(p_actor,p_station);
  RETURN data||jsonb_build_object('serving_progress',true,'tickets',COALESCE((
    SELECT jsonb_agg(entry.value||jsonb_build_object('prepared_quantity',t.prepared_quantity) ORDER BY entry.ordinality)
    FROM jsonb_array_elements(data->'tickets') WITH ORDINALITY entry
    JOIN public.kitchen_tickets t ON t.id=(entry.value->>'id')::uuid
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.kitchen_sync_prepared_quantity(),public.kitchen_set_prepared_quantity(uuid,uuid,integer,integer),
  public.kitchen_progress_workspace(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.kitchen_set_prepared_quantity(uuid,uuid,integer,integer),public.kitchen_progress_workspace(uuid,uuid) TO service_role;

COMMIT;
