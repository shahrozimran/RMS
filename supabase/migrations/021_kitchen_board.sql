BEGIN;

CREATE TABLE public.kitchen_stations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 60),
  capacity integer NOT NULL CHECK (capacity BETWEEN 1 AND 20),
  accepting_work boolean NOT NULL DEFAULT true,
  is_default boolean NOT NULL DEFAULT false
);
CREATE UNIQUE INDEX kitchen_default_station ON public.kitchen_stations(is_default) WHERE is_default;
CREATE UNIQUE INDEX kitchen_station_name ON public.kitchen_stations(lower(name));
INSERT INTO public.kitchen_stations(name,capacity,is_default) VALUES ('Main kitchen',1,true);

CREATE TABLE public.kitchen_product_routes (
  product_id uuid PRIMARY KEY REFERENCES public.products(id) ON DELETE CASCADE,
  station_id uuid NOT NULL REFERENCES public.kitchen_stations(id)
);

CREATE TABLE public.kitchen_tickets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  station_id uuid NOT NULL REFERENCES public.kitchen_stations(id),
  product_id uuid,
  signature bytea NOT NULL,
  occurrence integer NOT NULL CHECK (occurrence > 0),
  dish text NOT NULL,
  quantity integer NOT NULL CHECK (quantity > 0),
  variant text,
  extras jsonb NOT NULL DEFAULT '[]',
  note text,
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','preparing','ready','served','cancelled')),
  version integer NOT NULL DEFAULT 1,
  queued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  started_at timestamptz,
  ready_at timestamptz,
  served_at timestamptz,
  cancelled_at timestamptz,
  started_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  served_by uuid REFERENCES public.users(id) ON DELETE SET NULL
);
CREATE UNIQUE INDEX kitchen_current_ticket ON public.kitchen_tickets(order_id,signature,occurrence) WHERE status<>'cancelled';
CREATE INDEX kitchen_station_queue ON public.kitchen_tickets(station_id,status,queued_at,id) WHERE status IN ('queued','preparing','ready');
CREATE INDEX kitchen_tickets_order ON public.kitchen_tickets(order_id);
CREATE INDEX kitchen_recent_durations ON public.kitchen_tickets(station_id,ready_at DESC) WHERE ready_at IS NOT NULL AND started_at IS NOT NULL;

CREATE TABLE public.kitchen_ticket_events (
  ticket_id uuid NOT NULL REFERENCES public.kitchen_tickets(id) ON DELETE CASCADE,
  version integer NOT NULL,
  status text NOT NULL,
  occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  actor_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
  PRIMARY KEY(ticket_id,version)
);

ALTER TABLE public.kitchen_stations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kitchen_product_routes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kitchen_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kitchen_ticket_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.kitchen_stations,public.kitchen_product_routes,public.kitchen_tickets,public.kitchen_ticket_events
  FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.team_alerts DROP CONSTRAINT team_alerts_kind_check;
ALTER TABLE public.team_alerts ADD CONSTRAINT team_alerts_kind_check
  CHECK (kind IN ('staff_message','issue','check_failed','low_stock','kitchen_ready'));

CREATE FUNCTION public.kitchen_order_lines(p_order uuid)
RETURNS TABLE(product_id uuid,quantity integer,variant_label text,notes text,selected_modifiers jsonb,signature bytea,occurrence integer)
LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
  WITH lines AS (
    SELECT i.id,i.product_id,i.quantity,i.variant_label,i.notes,i.selected_modifiers,
      sha256(convert_to(jsonb_build_array(i.product_id,i.quantity,i.variant_label,i.notes,
        (SELECT jsonb_agg(m ORDER BY m->>'id') FROM jsonb_array_elements(
          CASE WHEN jsonb_typeof(i.selected_modifiers)='array' THEN i.selected_modifiers ELSE '[]' END) m))::text,'UTF8')) AS signature
    FROM public.order_items i WHERE i.order_id=p_order
  )
  SELECT l.product_id,l.quantity,l.variant_label,l.notes,l.selected_modifiers,l.signature,
    row_number() OVER (PARTITION BY l.signature ORDER BY l.id)::integer FROM lines l
$$;

CREATE FUNCTION public.kitchen_sync_order(p_order uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE orders_row public.orders; default_station uuid;
BEGIN
  SELECT * INTO orders_row FROM public.orders WHERE id=p_order FOR NO KEY UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF orders_row.status IN ('void','refunded') THEN
    WITH changed AS (
      UPDATE public.kitchen_tickets SET status='cancelled',version=version+1,cancelled_at=clock_timestamp()
      WHERE order_id=p_order AND status IN ('queued','preparing','ready') RETURNING id,version,status,cancelled_at
    ) INSERT INTO public.kitchen_ticket_events(ticket_id,version,status,occurred_at)
      SELECT id,version,status,cancelled_at FROM changed;
    RETURN;
  END IF;
  IF orders_row.inventory_confirmed_at IS NULL OR orders_row.status NOT IN ('active','billed') THEN RETURN; END IF;
  SELECT id INTO STRICT default_station FROM public.kitchen_stations WHERE is_default;

  -- Match unchanged lines across save_order's delete-and-reinsert edit workflow.
  WITH desired AS MATERIALIZED (SELECT * FROM public.kitchen_order_lines(p_order)), removed AS (
    UPDATE public.kitchen_tickets t SET status='cancelled',version=version+1,cancelled_at=clock_timestamp()
    WHERE t.order_id=p_order AND t.status='queued' AND NOT EXISTS (
      SELECT 1 FROM desired d WHERE d.signature=t.signature AND d.occurrence=t.occurrence
    ) RETURNING t.id,t.version,t.status,t.cancelled_at
  ), added AS (
    INSERT INTO public.kitchen_tickets(order_id,station_id,product_id,signature,occurrence,dish,quantity,variant,extras,note)
    SELECT p_order,COALESCE(r.station_id,default_station),d.product_id,d.signature,d.occurrence,COALESCE(p.name,'Menu item'),
      d.quantity,d.variant_label,COALESCE((SELECT jsonb_agg(m->>'name') FILTER (WHERE m->>'name' IS NOT NULL) FROM jsonb_array_elements(
        CASE WHEN jsonb_typeof(d.selected_modifiers)='array' THEN d.selected_modifiers ELSE '[]' END) m),'[]'),d.notes
    FROM desired d LEFT JOIN public.products p ON p.id=d.product_id LEFT JOIN public.kitchen_product_routes r ON r.product_id=d.product_id
    WHERE NOT EXISTS (SELECT 1 FROM public.kitchen_tickets t WHERE t.order_id=p_order AND t.signature=d.signature
      AND t.occurrence=d.occurrence AND t.status<>'cancelled')
    RETURNING id,version,status,queued_at
  ) INSERT INTO public.kitchen_ticket_events(ticket_id,version,status,occurred_at)
    SELECT id,version,status,cancelled_at FROM removed UNION ALL SELECT id,version,status,queued_at FROM added;
END $$;

CREATE FUNCTION public.kitchen_sync_order_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  -- Protect the original preparation and consumption records when an order is edited.
  IF TG_OP='UPDATE' AND EXISTS (
    SELECT 1 FROM public.kitchen_tickets t WHERE t.order_id=NEW.id AND t.status IN ('preparing','ready','served')
    AND EXISTS (SELECT 1 FROM public.orders o WHERE o.id=NEW.id AND o.status IN ('active','billed') AND o.inventory_confirmed_at IS NOT NULL)
    AND NOT EXISTS (SELECT 1 FROM public.kitchen_order_lines(NEW.id) d WHERE d.signature=t.signature AND d.occurrence=t.occurrence)
  ) THEN
    RAISE EXCEPTION 'Preparation has started. Keep those dishes on this order or use the cancellation workflow.' USING ERRCODE='40001';
  END IF;
  PERFORM public.kitchen_sync_order(NEW.id);
  RETURN NULL;
END $$;

-- save_order writes the parent before replacing its items. Read the final lines
-- at transaction end, and roll kitchen tickets back with a failed confirmation.
CREATE CONSTRAINT TRIGGER kitchen_order_sync AFTER INSERT OR UPDATE ON public.orders
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.kitchen_sync_order_trigger();

CREATE FUNCTION public.kitchen_actor_role(p_actor uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE actor_role text;
BEGIN
  SELECT r.name INTO actor_role FROM public.users u JOIN public.roles r ON r.id=u.role_id
    WHERE u.id=p_actor AND u.status='active' AND ((r.name='Admin')=(u.auth_user_id IS NOT NULL)) FOR SHARE OF u;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen access denied' USING ERRCODE='42501'; END IF;
  RETURN actor_role;
END $$;

CREATE FUNCTION public.kitchen_workspace(p_actor uuid,p_station uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE actor_role text := public.kitchen_actor_role(p_actor); manages_queue boolean;
BEGIN
  manages_queue := actor_role IN ('Admin','Manager');
  RETURN jsonb_build_object('access',CASE WHEN actor_role='Admin' THEN 'admin' WHEN manages_queue THEN 'kitchen' ELSE 'service' END,
    'stations',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.is_default DESC,s.name) FROM (
      SELECT k.*,
        CASE WHEN manages_queue THEN (SELECT count(*) FROM public.kitchen_tickets WHERE station_id=k.id AND status='preparing') END AS busy_slots,
        CASE WHEN manages_queue THEN timings.samples END AS timing_samples,
        CASE WHEN manages_queue THEN timings.mean_seconds END AS mean_prep_seconds
      FROM public.kitchen_stations k LEFT JOIN LATERAL (
        SELECT count(*) AS samples,round(avg(EXTRACT(EPOCH FROM ready_at-started_at))) AS mean_seconds
        FROM (SELECT started_at,ready_at FROM public.kitchen_tickets WHERE station_id=k.id AND ready_at IS NOT NULL AND started_at IS NOT NULL
              ORDER BY ready_at DESC LIMIT 30) recent
      ) timings ON manages_queue
    ) s),'[]'),
    'products',CASE WHEN actor_role='Admin' THEN COALESCE((SELECT jsonb_agg(to_jsonb(p)) FROM (
      SELECT x.id,x.name,r.station_id FROM public.products x LEFT JOIN public.kitchen_product_routes r ON r.product_id=x.id ORDER BY x.name,x.id
    ) p),'[]') ELSE '[]' END,
    'tickets',COALESCE((SELECT jsonb_agg(to_jsonb(t)) FROM (
      SELECT k.id,k.station_id,k.order_id,k.dish,k.quantity,k.variant,k.extras,k.note,k.status,k.version,k.queued_at,
        k.started_at,k.ready_at,k.served_at,o.order_type,d.table_number
      FROM public.kitchen_tickets k JOIN public.orders o ON o.id=k.order_id LEFT JOIN public.tables d ON d.id=o.table_id
      WHERE k.status IN ('queued','preparing','ready') AND (manages_queue OR o.staff_id=p_actor)
        AND (p_station IS NULL OR k.station_id=p_station)
      ORDER BY CASE k.status WHEN 'preparing' THEN 0 WHEN 'ready' THEN 1 ELSE 2 END,k.queued_at,k.id LIMIT 151
    ) t),'[]'));
END $$;

CREATE FUNCTION public.kitchen_advance_ticket(p_actor uuid,p_ticket uuid,p_version integer,p_action text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE actor_role text := public.kitchen_actor_role(p_actor);
  ticket public.kitchen_tickets; station public.kitchen_stations; order_row public.orders;
  next_status text; transition_at timestamptz;
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('start','ready','serve') OR p_version IS NULL THEN
    RAISE EXCEPTION 'Invalid kitchen action' USING ERRCODE='22023';
  END IF;
  SELECT o.* INTO order_row FROM public.orders o JOIN public.kitchen_tickets k ON k.order_id=o.id WHERE k.id=p_ticket FOR NO KEY UPDATE OF o;
  IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen ticket not found' USING ERRCODE='P0002'; END IF;
  IF actor_role NOT IN ('Admin','Manager') AND (p_action<>'serve' OR order_row.staff_id IS DISTINCT FROM p_actor) THEN
    RAISE EXCEPTION 'Kitchen action is not allowed for this account' USING ERRCODE='42501';
  END IF;
  SELECT s.* INTO STRICT station FROM public.kitchen_stations s JOIN public.kitchen_tickets k ON k.station_id=s.id
    WHERE k.id=p_ticket FOR NO KEY UPDATE OF s;
  SELECT * INTO STRICT ticket FROM public.kitchen_tickets WHERE id=p_ticket FOR UPDATE;
  next_status := CASE p_action WHEN 'start' THEN 'preparing' WHEN 'ready' THEN 'ready' ELSE 'served' END;
  IF ticket.status=next_status AND ticket.version=p_version+1 THEN RETURN; END IF;
  IF ticket.version<>p_version OR order_row.status NOT IN ('active','billed','paid')
    OR ticket.status<>(CASE p_action WHEN 'start' THEN 'queued' WHEN 'ready' THEN 'preparing' ELSE 'ready' END) THEN
    RAISE EXCEPTION 'This ticket changed. Refresh the board and try again.' USING ERRCODE='40001';
  END IF;
  IF p_action='start' AND (NOT station.accepting_work OR station.capacity <= (
    SELECT count(*) FROM public.kitchen_tickets WHERE station_id=station.id AND status='preparing'
  )) THEN
    RAISE EXCEPTION 'This station is paused or all its preparation slots are busy.' USING ERRCODE='40001';
  END IF;
  transition_at := clock_timestamp();
  UPDATE public.kitchen_tickets SET status=next_status,version=version+1,
    started_at=CASE WHEN p_action='start' THEN transition_at ELSE started_at END,
    started_by=CASE WHEN p_action='start' THEN p_actor ELSE started_by END,
    ready_at=CASE WHEN p_action='ready' THEN transition_at ELSE ready_at END,
    served_at=CASE WHEN p_action='serve' THEN transition_at ELSE served_at END,
    served_by=CASE WHEN p_action='serve' THEN p_actor ELSE served_by END WHERE id=p_ticket;
  INSERT INTO public.kitchen_ticket_events(ticket_id,version,status,occurred_at,actor_id)
    VALUES(p_ticket,ticket.version+1,next_status,transition_at,p_actor);
  IF p_action='ready' AND NOT EXISTS (SELECT 1 FROM public.kitchen_tickets WHERE order_id=order_row.id AND status IN ('queued','preparing')) THEN
    INSERT INTO public.team_alerts(recipient_id,kind,title,message,system_ref)
      SELECT id,'kitchen_ready','Order ready','Order #'||upper(right(order_row.id::text,6))||' is ready for service or handover.','kitchen-ready:'||p_ticket
      FROM public.users WHERE id=order_row.staff_id AND status='active'
      ON CONFLICT(recipient_id,system_ref) DO NOTHING;
  END IF;
END $$;

CREATE FUNCTION public.kitchen_save_station(p_actor uuid,p_id uuid,p_name text,p_capacity integer,p_accepting boolean) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE saved uuid;
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF p_name IS NULL OR length(trim(p_name)) NOT BETWEEN 1 AND 60 OR p_capacity IS NULL OR p_capacity NOT BETWEEN 1 AND 20 OR p_accepting IS NULL THEN
    RAISE EXCEPTION 'Enter a station name and 1–20 preparation slots' USING ERRCODE='22023';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.kitchen_stations(name,capacity,accepting_work) VALUES(trim(p_name),p_capacity,p_accepting) RETURNING id INTO saved;
  ELSE
    PERFORM 1 FROM public.kitchen_stations WHERE id=p_id FOR NO KEY UPDATE;
    IF p_capacity < (SELECT count(*) FROM public.kitchen_tickets WHERE station_id=p_id AND status='preparing') THEN
      RAISE EXCEPTION 'Finish current preparation before reducing this station’s capacity' USING ERRCODE='40001';
    END IF;
    UPDATE public.kitchen_stations SET name=trim(p_name),capacity=p_capacity,accepting_work=p_accepting WHERE id=p_id RETURNING id INTO saved;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kitchen station not found' USING ERRCODE='P0002'; END IF;
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'KITCHEN_STATION_SAVED','kitchen_station',saved::text,jsonb_build_object('capacity',p_capacity,'accepting_work',p_accepting));
  RETURN saved;
END $$;

CREATE FUNCTION public.kitchen_route_product(p_actor uuid,p_product uuid,p_station uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF public.kitchen_actor_role(p_actor)<>'Admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501'; END IF;
  IF p_station IS NULL THEN
    DELETE FROM public.kitchen_product_routes WHERE product_id=p_product;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM public.products WHERE id=p_product) OR NOT EXISTS (SELECT 1 FROM public.kitchen_stations WHERE id=p_station) THEN
      RAISE EXCEPTION 'Dish or kitchen station not found' USING ERRCODE='P0002';
    END IF;
    INSERT INTO public.kitchen_product_routes(product_id,station_id) VALUES(p_product,p_station)
      ON CONFLICT(product_id) DO UPDATE SET station_id=EXCLUDED.station_id;
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'KITCHEN_DISH_ROUTED','product',p_product::text,jsonb_build_object('station_id',p_station));
END $$;

-- Preserve the established void/refund path. Restore only the part of each
-- recipe that has not entered preparation, using the accepted recipe snapshot.
CREATE OR REPLACE FUNCTION public.void_order(p_order_id uuid,p_reason text,p_approved_by uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_admin boolean; o public.orders; movement record; restore_quantity numeric;
BEGIN
  v_admin := public.assert_actor(p_approved_by,'orders','void');
  SELECT * INTO o FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found' USING ERRCODE='P0002'; END IF;
  IF NOT v_admin AND o.staff_id IS DISTINCT FROM p_approved_by THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
  IF o.status NOT IN ('draft','active','billed','paid') THEN RAISE EXCEPTION 'Order is already closed' USING ERRCODE='40001'; END IF;
  IF o.status='paid' OR EXISTS(SELECT 1 FROM public.payments WHERE order_id=o.id AND status='completed') THEN
    PERFORM public.assert_actor(p_approved_by,'orders','refund');
  END IF;
  IF COALESCE(length(trim(p_reason)),0) NOT BETWEEN 5 AND 300 THEN
    RAISE EXCEPTION 'Void reason must be 5-300 characters' USING ERRCODE='22023';
  END IF;
  IF o.inventory_confirmed_at IS NULL AND EXISTS(SELECT 1 FROM public.stock_transactions WHERE reference_id=o.id AND type='deduction')
     AND NOT EXISTS(SELECT 1 FROM public.order_stock_movements WHERE order_id=o.id) THEN
    RAISE EXCEPTION 'Historical stock deductions require reconciliation before voiding this order' USING ERRCODE='40001';
  END IF;
  IF o.table_id IS NOT NULL THEN PERFORM 1 FROM public.tables WHERE id=o.table_id FOR UPDATE; END IF;
  FOR movement IN
    WITH used AS (
      SELECT ingredient.key::uuid AS ingredient_id,sum(t.quantity*ingredient.value::numeric) AS quantity
      FROM public.kitchen_tickets t JOIN public.order_recipe_snapshots s ON s.order_id=t.order_id AND s.product_id=t.product_id
      CROSS JOIN LATERAL jsonb_each_text(s.recipe) ingredient
      WHERE t.order_id=o.id AND t.started_at IS NOT NULL AND t.status<>'cancelled' GROUP BY ingredient.key
    )
    SELECT m.ingredient_id,m.quantity,COALESCE(u.quantity,0) prepared
    FROM public.order_stock_movements m LEFT JOIN used u ON m.ingredient_id=u.ingredient_id
    WHERE m.order_id=o.id AND m.reversed_at IS NULL ORDER BY m.ingredient_id FOR UPDATE OF m
  LOOP
    restore_quantity := greatest(movement.quantity-movement.prepared,0);
    IF restore_quantity>0 THEN
      UPDATE public.ingredients SET quantity_available=quantity_available+restore_quantity WHERE id=movement.ingredient_id;
      INSERT INTO public.stock_transactions(ingredient_id,type,quantity,reference_id,performed_by,notes)
      VALUES(movement.ingredient_id,'adjustment',restore_quantity,o.id,p_approved_by,'Voided order reversal');
    END IF;
    UPDATE public.order_stock_movements SET reversed_at=now() WHERE order_id=o.id AND ingredient_id=movement.ingredient_id;
  END LOOP;
  UPDATE public.orders SET status='void',void_reason=trim(p_reason),void_approved_by=p_approved_by WHERE id=o.id;
  UPDATE public.payments SET status='refunded' WHERE order_id=o.id AND status='completed';
  PERFORM public.refresh_table_occupancy(o.table_id);
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_approved_by,'VOID_ORDER','order',o.id::text,jsonb_build_object('reason',p_reason,'previous_status',o.status));
END $$;

REVOKE ALL ON FUNCTION public.kitchen_order_lines(uuid),public.kitchen_sync_order(uuid),public.kitchen_sync_order_trigger(),public.kitchen_actor_role(uuid),
  public.kitchen_workspace(uuid,uuid),public.kitchen_advance_ticket(uuid,uuid,integer,text),
  public.kitchen_save_station(uuid,uuid,text,integer,boolean),public.kitchen_route_product(uuid,uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.kitchen_workspace(uuid,uuid),public.kitchen_advance_ticket(uuid,uuid,integer,text),
  public.kitchen_save_station(uuid,uuid,text,integer,boolean),public.kitchen_route_product(uuid,uuid,uuid) TO service_role;

UPDATE public.operations_features SET ready=true,enabled=true,updated_at=clock_timestamp() WHERE key='kitchen';
-- Existing open tickets are available on day one. Their queue time is the time
-- this board first observed them, since historical prep timestamps do not exist.
DO $$ DECLARE order_ref uuid; BEGIN
  FOR order_ref IN SELECT id FROM public.orders WHERE status IN ('active','billed') AND inventory_confirmed_at IS NOT NULL ORDER BY id
  LOOP PERFORM public.kitchen_sync_order(order_ref); END LOOP;
END $$;
COMMIT;
