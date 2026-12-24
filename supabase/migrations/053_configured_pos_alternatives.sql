BEGIN;

CREATE FUNCTION public.resolve_ingredient_recipe(recipe jsonb,options jsonb,p_variant text,p_modifiers jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path=public,pg_temp AS $$
DECLARE result jsonb; minimum numeric;
BEGIN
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

CREATE OR REPLACE FUNCTION public.order_line_recipe(p_order uuid,p_product uuid,p_variant text,p_modifiers jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=public,pg_temp AS $$
DECLARE recipe jsonb; options jsonb;
BEGIN
  SELECT s.recipe,COALESCE(v.options,'{}') INTO recipe,options FROM public.order_recipe_snapshots s
    LEFT JOIN public.order_recipe_option_snapshots v USING(order_id,product_id) WHERE s.order_id=p_order AND s.product_id=p_product;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  RETURN public.resolve_ingredient_recipe(recipe,options,p_variant,p_modifiers);
END $$;

CREATE FUNCTION public.pos_resolved_recipe(p_order uuid,p_product uuid,p_variant text,p_modifiers jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=public,pg_temp AS $$
DECLARE recipe jsonb; options jsonb;
BEGIN
  SELECT s.recipe,v.options INTO recipe,options FROM public.order_recipe_snapshots s
    LEFT JOIN public.order_recipe_option_snapshots v USING(order_id,product_id) WHERE s.order_id=p_order AND s.product_id=p_product;
  IF NOT FOUND THEN
    SELECT COALESCE(jsonb_object_agg(pi.ingredient_id,pi.quantity_used),'{}') INTO recipe FROM public.product_ingredients pi WHERE pi.product_id=p_product;
    SELECT v.options INTO options FROM public.recipe_option_versions v WHERE v.product_id=p_product ORDER BY version DESC LIMIT 1;
  END IF;
  IF (p_variant IS NOT NULL AND NOT COALESCE((options->'variants') ? p_variant,false))
    OR EXISTS(SELECT FROM jsonb_array_elements(p_modifiers) m WHERE NOT COALESCE((options->'modifiers') ? (m->>'id'),false)) THEN
    RETURN NULL;
  END IF;
  RETURN public.resolve_ingredient_recipe(recipe,COALESCE(options,'{}'),p_variant,p_modifiers);
END $$;

CREATE FUNCTION public.pos_configured_alternatives(p_actor uuid,p_product uuid,p_quantity integer,p_remaining jsonb,p_order uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE is_admin boolean; dish public.products; order_row public.orders; remaining jsonb; unrestricted jsonb; result jsonb;
BEGIN
  is_admin:=public.assert_actor(p_actor,'orders','write');
  IF p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 100 OR jsonb_typeof(p_remaining) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_remaining)>99 THEN RAISE EXCEPTION 'Check the order quantities' USING ERRCODE='22023'; END IF;
  IF p_order IS NOT NULL THEN
    SELECT * INTO order_row FROM public.orders WHERE id=p_order FOR SHARE;
    IF NOT FOUND OR (NOT is_admin AND order_row.staff_id IS DISTINCT FROM p_actor) THEN RAISE EXCEPTION 'Order not found' USING ERRCODE='P0002'; END IF;
    IF order_row.status NOT IN ('draft','active','billed') OR EXISTS(SELECT FROM public.guest_bill_plans WHERE order_id=p_order AND cancelled_at IS NULL) THEN
      RAISE EXCEPTION 'This order cannot be changed' USING ERRCODE='40001'; END IF;
    IF EXISTS(SELECT FROM public.kitchen_tickets t WHERE t.order_id=p_order AND t.product_id=p_product AND t.started_at IS NOT NULL AND t.status<>'cancelled') THEN
      RETURN '[]'; END IF;
  END IF;
  SELECT * INTO dish FROM public.products WHERE id=p_product;
  IF NOT FOUND THEN RAISE EXCEPTION 'Dish not found' USING ERRCODE='P0002'; END IF;
  IF dish.category_id IS NULL THEN RETURN '[]'; END IF;
  remaining:=CASE WHEN p_remaining='[]' THEN '[]'::jsonb ELSE public.price_order_items(p_remaining) END;
  WITH lines AS (
    SELECT (x->>'quantity')::integer AS quantity,
      public.pos_resolved_recipe(p_order,(x->>'product_id')::uuid,x->>'variant_label',x->'selected_modifiers') AS recipe
    FROM jsonb_array_elements(remaining) x
  ) SELECT COALESCE(jsonb_agg(jsonb_build_object('quantity',quantity,'recipe',recipe)),'[]') INTO unrestricted FROM lines;
  IF EXISTS(SELECT FROM jsonb_array_elements(unrestricted) x WHERE x->'recipe' IN ('null','{}')) THEN RETURN '[]'; END IF;

  WITH demand AS (
    SELECT ingredient.key::uuid AS id,sum(ingredient.value::numeric*(line->>'quantity')::integer) AS needed
    FROM jsonb_array_elements(unrestricted) line CROSS JOIN LATERAL jsonb_each_text(line->'recipe') ingredient GROUP BY ingredient.key
  ), candidates AS (
    SELECT p.id,p.name,s.label,s.price,public.pos_resolved_recipe(p_order,p.id,s.label,'[]') AS recipe
    FROM public.products p CROSS JOIN LATERAL (
      SELECT NULL::text AS label,p.base_price AS price WHERE jsonb_array_length(COALESCE(p.price_variants,'[]'))=0
      UNION ALL
      SELECT v->>'label',(v->>'price')::numeric FROM jsonb_array_elements(COALESCE(p.price_variants,'[]')) v
      WHERE v->>'label' IS NOT NULL
    ) s
    WHERE p.id<>dish.id AND p.category_id=dish.category_id AND p.is_available AND NOT p.is_86d
      AND (s.label IS NULL OR (SELECT count(*) FROM jsonb_array_elements(p.price_variants) v WHERE v->>'label'=s.label)=1)
  ), feasible AS (
    SELECT c.* FROM candidates c WHERE c.recipe IS NOT NULL AND c.recipe<>'{}' AND NOT EXISTS (
      SELECT FROM demand d FULL JOIN jsonb_each_text(c.recipe) ingredient ON ingredient.key::uuid=d.id
      LEFT JOIN public.ingredients i ON i.id=COALESCE(d.id,ingredient.key::uuid)
      LEFT JOIN public.order_stock_movements credit ON credit.order_id=p_order AND credit.ingredient_id=i.id AND credit.reversed_at IS NULL
      WHERE i.id IS NULL OR i.quantity_available+COALESCE(credit.quantity,0)<COALESCE(d.needed,0)+COALESCE(ingredient.value::numeric*p_quantity,0)
    ) ORDER BY abs(c.price-dish.base_price),c.name,c.label,c.id LIMIT 3
  ) SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name,'variant',label) ORDER BY abs(price-dish.base_price),name,label,id),'[]') INTO result FROM feasible;
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.resolve_ingredient_recipe(jsonb,jsonb,text,jsonb),public.pos_resolved_recipe(uuid,uuid,text,jsonb),
  public.pos_configured_alternatives(uuid,uuid,integer,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.pos_configured_alternatives(uuid,uuid,integer,jsonb,uuid) TO service_role;

COMMIT;
