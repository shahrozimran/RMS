BEGIN;

CREATE TABLE public.recipe_option_versions (
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  version integer NOT NULL CHECK(version>0),
  options jsonb NOT NULL CHECK(jsonb_typeof(options)='object' AND octet_length(options::text)<=65536),
  created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(product_id,version)
);
CREATE TABLE public.order_recipe_option_snapshots (
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  product_id uuid NOT NULL,
  option_version integer,
  options jsonb NOT NULL,
  PRIMARY KEY(order_id,product_id)
);
ALTER TABLE public.recipe_option_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_recipe_option_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.recipe_option_versions,public.order_recipe_option_snapshots FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.save_recipe_options(p_actor uuid,p_product uuid,p_version integer,p_options jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE product public.products; current_version integer; recipe_map jsonb; selected record; entry record; amount numeric; stock_unit text;
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  SELECT * INTO product FROM public.products WHERE id=p_product FOR NO KEY UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Menu item not found' USING ERRCODE='P0002'; END IF;
  SELECT COALESCE(max(version),0) INTO current_version FROM public.recipe_option_versions WHERE product_id=p_product;
  IF current_version IS DISTINCT FROM p_version THEN RAISE EXCEPTION 'The recipe changed. Refresh and try again.' USING ERRCODE='40001'; END IF;
  IF jsonb_typeof(p_options) IS DISTINCT FROM 'object' OR (p_options-'variants'-'modifiers')<>'{}'
    OR jsonb_typeof(p_options->'variants') IS DISTINCT FROM 'object' OR jsonb_typeof(p_options->'modifiers') IS DISTINCT FROM 'object'
    OR octet_length(p_options::text)>65536 THEN RAISE EXCEPTION 'Invalid recipe options' USING ERRCODE='22023'; END IF;
  FOR selected IN SELECT key,value,'variant' AS kind FROM jsonb_each(p_options->'variants')
    UNION ALL SELECT key,value,'modifier' FROM jsonb_each(p_options->'modifiers') LOOP
    IF (selected.kind='variant' AND NOT EXISTS(SELECT FROM jsonb_array_elements(COALESCE(product.price_variants,'[]')) v WHERE v->>'label'=selected.key))
      OR (selected.kind='modifier' AND NOT EXISTS(SELECT FROM public.modifiers m WHERE m.product_id=p_product AND m.is_active AND m.id::text=selected.key))
      OR jsonb_typeof(selected.value) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Choose a current size or extra and up to 40 ingredients' USING ERRCODE='22023'; END IF;
    recipe_map:=selected.value;
    IF (SELECT count(*) FROM jsonb_each(recipe_map))>40 THEN RAISE EXCEPTION 'Choose up to 40 ingredients per size or extra' USING ERRCODE='22023'; END IF;
    FOR entry IN SELECT * FROM jsonb_each(recipe_map) LOOP
      IF jsonb_typeof(entry.value) IS DISTINCT FROM 'number' OR entry.key!~'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'Choose a valid ingredient and quantity' USING ERRCODE='22023'; END IF;
      SELECT unit INTO stock_unit FROM public.ingredients WHERE id=entry.key::uuid;
      IF NOT FOUND THEN RAISE EXCEPTION 'Choose a valid ingredient' USING ERRCODE='22023'; END IF;
      amount:=(entry.value::text)::numeric;
      IF amount NOT BETWEEN -9999999.999 AND 9999999.999 OR amount<>round(amount,3) OR amount=0 OR (selected.kind='variant' AND amount<0) THEN
        RAISE EXCEPTION 'Sizes use positive quantities. Extras can add or remove an amount.' USING ERRCODE='22023'; END IF;
      IF stock_unit='pcs' AND amount<>trunc(amount) THEN
        RAISE EXCEPTION 'Enter whole numbers for ingredients measured in pieces' USING ERRCODE='22023'; END IF;
    END LOOP;
  END LOOP;
  INSERT INTO public.recipe_option_versions(product_id,version,options,created_by) VALUES(p_product,current_version+1,p_options,p_actor);
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_actor,'RECIPE_OPTIONS_SAVED','product',p_product::text,jsonb_build_object('version',current_version+1));
  RETURN current_version+1;
END $$;

CREATE FUNCTION public.order_line_recipe(p_order uuid,p_product uuid,p_variant text,p_modifiers jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=public,pg_temp AS $$
DECLARE recipe jsonb; options jsonb; result jsonb; minimum numeric;
BEGIN
  SELECT s.recipe,COALESCE(v.options,'{}') INTO recipe,options FROM public.order_recipe_snapshots s
    LEFT JOIN public.order_recipe_option_snapshots v USING(order_id,product_id) WHERE s.order_id=p_order AND s.product_id=p_product;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  IF p_variant IS NOT NULL AND (options->'variants') ? p_variant THEN recipe:=options->'variants'->p_variant; END IF;
  WITH portions AS (
    SELECT key, value::numeric FROM jsonb_each_text(recipe)
    UNION ALL
    SELECT delta.key,delta.value::numeric FROM jsonb_array_elements(COALESCE(p_modifiers,'[]')) m
    CROSS JOIN LATERAL jsonb_each_text(COALESCE(options->'modifiers'->(m->>'id'),'{}')) delta
  ), totals AS (SELECT key,sum(value) AS quantity FROM portions GROUP BY key)
  SELECT COALESCE(jsonb_object_agg(key,quantity) FILTER (WHERE quantity>0),'{}'),min(quantity) INTO result,minimum FROM totals;
  IF minimum<0 THEN RAISE EXCEPTION 'Selected extras remove more than the recipe contains' USING ERRCODE='22023'; END IF;
  RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.sync_order_ingredients(p_order uuid,p_actor uuid,p_items jsonb,p_note text) RETURNS void
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
DECLARE line record; stock public.ingredients; delta numeric;
BEGIN
  -- Capture options only when the base snapshot is first established. Existing
  -- confirmed snapshots retain the base-only calculation used when accepted.
  WITH products AS (
    SELECT (x->>'product_id')::uuid product_id,bool_or(x ? 'variant_label' OR x ? 'selected_modifiers') AS has_options
    FROM jsonb_array_elements(p_items) x GROUP BY 1
  ), added AS (
    INSERT INTO public.order_recipe_snapshots(order_id,product_id,recipe)
    SELECT p_order,product_id,COALESCE((SELECT jsonb_object_agg(pi.ingredient_id,pi.quantity_used)
      FROM public.product_ingredients pi WHERE pi.product_id=items.product_id),'{}')
    FROM products items WHERE product_id IS NOT NULL
    ON CONFLICT(order_id,product_id) DO NOTHING RETURNING product_id
  )
  INSERT INTO public.order_recipe_option_snapshots(order_id,product_id,option_version,options)
  SELECT p_order,p.product_id,v.version,COALESCE(v.options,'{}') FROM added p JOIN products items USING(product_id) LEFT JOIN LATERAL (
    SELECT version,options FROM public.recipe_option_versions v WHERE v.product_id=p.product_id ORDER BY version DESC LIMIT 1
  ) v ON items.has_options;

  FOR line IN WITH desired AS (
    SELECT usage.key::uuid ingredient_id,sum((x->>'quantity')::integer*usage.value::numeric) quantity
    FROM jsonb_array_elements(p_items) x CROSS JOIN LATERAL jsonb_each_text(public.order_line_recipe(p_order,(x->>'product_id')::uuid,
      x->>'variant_label',x->'selected_modifiers')) usage GROUP BY usage.key
  ), previous AS (
    SELECT ingredient_id,quantity FROM public.order_stock_movements WHERE order_id=p_order AND reversed_at IS NULL
  ) SELECT ingredient_id,COALESCE(desired.quantity,0) needed,COALESCE(previous.quantity,0) recorded
    FROM desired FULL JOIN previous USING(ingredient_id) WHERE COALESCE(desired.quantity,0)<>COALESCE(previous.quantity,0) ORDER BY ingredient_id
  LOOP
    SELECT * INTO STRICT stock FROM public.ingredients WHERE id=line.ingredient_id FOR UPDATE;
    delta:=line.needed-line.recorded;
    IF delta>0 AND stock.quantity_available<delta THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE=format(
        'Insufficient ingredient stock. %s needs %s %s more for this order, and %s %s is available. Reduce the order or update stock.',
        left(stock.name,120),trim_scale(delta),left(stock.unit,50),trim_scale(stock.quantity_available),left(stock.unit,50));
    END IF;
    UPDATE public.ingredients SET quantity_available=quantity_available-delta WHERE id=stock.id;
    IF line.needed>0 THEN
      INSERT INTO public.order_stock_movements(order_id,ingredient_id,quantity) VALUES(p_order,stock.id,line.needed)
      ON CONFLICT(order_id,ingredient_id) DO UPDATE SET quantity=EXCLUDED.quantity,reversed_at=NULL;
    ELSE DELETE FROM public.order_stock_movements WHERE order_id=p_order AND ingredient_id=stock.id;
    END IF;
    INSERT INTO public.stock_transactions(ingredient_id,type,quantity,reference_id,performed_by,notes)
    VALUES(stock.id,CASE WHEN delta>0 THEN 'deduction' ELSE 'adjustment' END,abs(delta),p_order,p_actor,p_note);
  END LOOP;
END $$;

CREATE FUNCTION public.prepared_order_ingredients(p_order uuid,p_waste_only boolean) RETURNS TABLE(ingredient_id uuid,quantity numeric)
LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
  WITH ticket_items AS (
    SELECT t.product_id,t.quantity,t.variant,d.selected_modifiers
    FROM public.kitchen_tickets t LEFT JOIN public.kitchen_order_lines(p_order) d
      ON d.signature=t.signature AND d.occurrence=t.occurrence
    WHERE t.order_id=p_order AND t.started_at IS NOT NULL AND t.status<>'cancelled'
      AND (NOT p_waste_only OR t.status IN ('preparing','ready'))
  ) SELECT ingredient.key::uuid,sum(t.quantity*ingredient.value::numeric) FROM ticket_items t
    CROSS JOIN LATERAL jsonb_each_text(public.order_line_recipe(p_order,t.product_id,t.variant,t.selected_modifiers)) ingredient
  GROUP BY ingredient.key;
$$;

CREATE OR REPLACE FUNCTION public.record_prepared_order_cancellation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  INSERT INTO public.prepared_order_waste(order_id,ingredient_id,quantity,unit,unit_cost,recorded_by)
  SELECT OLD.id,used.ingredient_id,LEAST(used.quantity,m.quantity),i.unit,i.cost_per_unit,NEW.void_approved_by
  FROM public.prepared_order_ingredients(OLD.id,true) used
  JOIN public.order_stock_movements m ON m.order_id=OLD.id AND m.ingredient_id=used.ingredient_id
  JOIN public.ingredients i ON i.id=used.ingredient_id WHERE used.quantity>0
  ON CONFLICT(order_id,ingredient_id) DO NOTHING;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.void_order(p_order_id uuid,p_reason text,p_approved_by uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_admin boolean; o public.orders; movement record; restore_quantity numeric;
BEGIN
  v_admin:=public.assert_actor(p_approved_by,'orders','void');
  SELECT * INTO o FROM public.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found' USING ERRCODE='P0002'; END IF;
  IF NOT v_admin AND o.staff_id IS DISTINCT FROM p_approved_by THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
  IF o.status NOT IN ('draft','active','billed','paid') THEN RAISE EXCEPTION 'Order is already closed' USING ERRCODE='40001'; END IF;
  IF o.status='paid' OR EXISTS(SELECT 1 FROM public.payments WHERE order_id=o.id AND status='completed') THEN
    PERFORM public.assert_actor(p_approved_by,'orders','refund');
  END IF;
  IF COALESCE(length(trim(p_reason)),0) NOT BETWEEN 5 AND 300 THEN RAISE EXCEPTION 'Void reason must be 5-300 characters' USING ERRCODE='22023'; END IF;
  IF o.inventory_confirmed_at IS NULL AND EXISTS(SELECT 1 FROM public.stock_transactions WHERE reference_id=o.id AND type='deduction')
    AND NOT EXISTS(SELECT 1 FROM public.order_stock_movements WHERE order_id=o.id) THEN
    RAISE EXCEPTION 'Historical stock deductions require reconciliation before voiding this order' USING ERRCODE='40001';
  END IF;
  IF o.table_id IS NOT NULL THEN PERFORM 1 FROM public.tables WHERE id=o.table_id FOR UPDATE; END IF;
  FOR movement IN SELECT m.ingredient_id,m.quantity,COALESCE(used.quantity,0) prepared FROM public.order_stock_movements m
    LEFT JOIN public.prepared_order_ingredients(o.id,false) used ON used.ingredient_id=m.ingredient_id
    WHERE m.order_id=o.id AND m.reversed_at IS NULL ORDER BY m.ingredient_id FOR UPDATE OF m
  LOOP
    restore_quantity:=greatest(movement.quantity-movement.prepared,0);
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

CREATE FUNCTION public.recipe_options_workspace(p_actor uuid,p_product uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE result jsonb;
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  SELECT jsonb_build_object('version',COALESCE(v.version,0),'options',jsonb_build_object(
    'variants',COALESCE((SELECT jsonb_object_agg(o.key,o.value) FROM jsonb_each(v.options->'variants') o
      WHERE EXISTS(SELECT FROM jsonb_array_elements(COALESCE(p.price_variants,'[]')) x WHERE x->>'label'=o.key)),'{}'),
    'modifiers',COALESCE((SELECT jsonb_object_agg(o.key,o.value) FROM jsonb_each(v.options->'modifiers') o
      WHERE EXISTS(SELECT FROM public.modifiers m WHERE m.product_id=p.id AND m.is_active AND m.id::text=o.key)),'{}')),
    'variants',COALESCE((SELECT jsonb_agg(x->>'label') FROM jsonb_array_elements(COALESCE(p.price_variants,'[]')) x),'[]'),
    'modifiers',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',m.id,'name',m.name) ORDER BY m.id)
      FROM public.modifiers m WHERE m.product_id=p.id AND m.is_active),'[]')) INTO result
  FROM public.products p LEFT JOIN LATERAL (SELECT version,options FROM public.recipe_option_versions v WHERE v.product_id=p.id ORDER BY version DESC LIMIT 1) v ON true
  WHERE p.id=p_product;
  IF result IS NULL THEN RAISE EXCEPTION 'Menu item not found' USING ERRCODE='P0002'; END IF;
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.order_line_recipe(uuid,uuid,text,jsonb),public.prepared_order_ingredients(uuid,boolean),public.save_recipe_options(uuid,uuid,integer,jsonb),
  public.recipe_options_workspace(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.save_recipe_options(uuid,uuid,integer,jsonb),public.recipe_options_workspace(uuid,uuid) TO service_role;

COMMIT;
