BEGIN;

CREATE TABLE public.recipe_cost_yields (
  product_id uuid PRIMARY KEY REFERENCES public.products(id) ON DELETE CASCADE,
  usable_percent integer NOT NULL CHECK (usable_percent BETWEEN 1 AND 100),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.recipe_cost_yields ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.recipe_cost_yields FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.save_recipe_cost_yield(p_actor uuid,p_product uuid,p_percent integer,p_previous integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE current_percent integer;
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF p_percent IS NULL OR p_percent NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'Enter a usable yield from 1 to 100 percent' USING ERRCODE='22023'; END IF;
  PERFORM 1 FROM public.products WHERE id=p_product FOR NO KEY UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Menu item not found' USING ERRCODE='P0002'; END IF;
  SELECT usable_percent INTO current_percent FROM public.recipe_cost_yields WHERE product_id=p_product;
  IF current_percent IS DISTINCT FROM p_previous THEN RAISE EXCEPTION 'This yield changed. Refresh and try again.' USING ERRCODE='40001'; END IF;
  IF current_percent IS NOT DISTINCT FROM p_percent THEN RETURN; END IF;
  INSERT INTO public.recipe_cost_yields(product_id,usable_percent) VALUES(p_product,p_percent)
    ON CONFLICT(product_id) DO UPDATE SET usable_percent=EXCLUDED.usable_percent,updated_at=clock_timestamp();
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
    VALUES(p_actor,'RECIPE_COST_YIELD_SAVED','product',p_product::text,jsonb_build_object('usable_percent',p_percent));
END $$;

CREATE FUNCTION public.inventory_serving_cost(p_actor uuid,p_product uuid,p_size text,p_extras integer[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE config jsonb; recipe jsonb; result jsonb; currency_code text; usable integer;
  unknown_size boolean; unknown_extras integer; cutoff timestamptz:=now()-interval '30 days';
BEGIN
  config:=public.recipe_options_workspace(p_actor,p_product);
  IF p_size IS NOT NULL AND NOT (config->'variants') ? p_size THEN
    RAISE EXCEPTION 'Choose a current size' USING ERRCODE='22023'; END IF;
  IF p_extras IS NULL OR cardinality(p_extras)>20 OR cardinality(p_extras)<>(
    SELECT count(DISTINCT m.id) FROM public.modifiers m WHERE m.id=ANY(p_extras) AND m.product_id=p_product AND m.is_active
  ) THEN RAISE EXCEPTION 'Choose up to 20 different extras for this dish' USING ERRCODE='22023'; END IF;
  unknown_size:=p_size IS NOT NULL AND NOT (config->'options'->'variants') ? p_size;
  SELECT count(*)::integer INTO unknown_extras FROM unnest(p_extras) e(id) WHERE NOT (config->'options'->'modifiers') ? e.id::text;
  SELECT usable_percent INTO usable FROM public.recipe_cost_yields WHERE product_id=p_product;
  SELECT COALESCE((SELECT value->>'code' FROM public.system_settings WHERE key='currency'),'USD') INTO currency_code;
  recipe:=config->'options'->'variants'->p_size;
  IF recipe IS NULL THEN
    SELECT COALESCE(jsonb_object_agg(ingredient_id,quantity_used),'{}') INTO recipe FROM public.product_ingredients WHERE product_id=p_product;
  END IF;

  WITH portions AS (
    SELECT key,value::numeric FROM jsonb_each_text(recipe)
    UNION ALL
    SELECT delta.key,delta.value::numeric FROM unnest(p_extras) e(id)
    CROSS JOIN LATERAL jsonb_each_text(COALESCE(config->'options'->'modifiers'->e.id::text,'{}')) delta
  ), totals AS (SELECT key::uuid AS ingredient,sum(value) AS quantity FROM portions GROUP BY key),
  priced AS (
    SELECT t.quantity,p.cost_per_stock_unit,p.recorded_at
    FROM totals t LEFT JOIN LATERAL (
      SELECT r.cost_per_stock_unit,r.recorded_at FROM public.purchase_lines l
      JOIN public.purchase_orders o ON o.id=l.purchase_id AND o.currency=currency_code
      JOIN public.purchase_receipts r ON r.line_id=l.id
      JOIN public.ingredients i ON i.id=l.ingredient_id AND i.unit=l.stock_unit
      WHERE l.ingredient_id=t.ingredient ORDER BY r.recorded_at DESC,r.id DESC LIMIT 1
    ) p ON t.quantity>0
  ), coverage AS (
    SELECT count(*) FILTER (WHERE quantity>0)::int AS ingredients,
      count(*) FILTER (WHERE quantity>0 AND recorded_at IS NULL)::int AS missing,
      count(*) FILTER (WHERE quantity>0 AND recorded_at<cutoff)::int AS stale,
      COALESCE(bool_or(quantity<0),false) AS invalid,
      sum(quantity*cost_per_stock_unit) FILTER (WHERE quantity>0) AS subtotal FROM priced
  )
  SELECT jsonb_build_object('currency',currency_code,'yield',usable,'variants',config->'variants','extras',config->'modifiers',
    'missing',missing,'stale',stale,'invalid',invalid,'ingredients',ingredients,'unknownSize',unknown_size,'unknownExtras',unknown_extras,
    'cost',CASE WHEN ingredients>0 AND missing=0 AND stale=0 AND NOT invalid AND NOT unknown_size AND unknown_extras=0
      THEN round(subtotal*100/COALESCE(usable,100),2) END) INTO result FROM coverage;
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.save_recipe_cost_yield(uuid,uuid,integer,integer),public.inventory_serving_cost(uuid,uuid,text,integer[])
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.save_recipe_cost_yield(uuid,uuid,integer,integer),public.inventory_serving_cost(uuid,uuid,text,integer[])
  TO service_role;

COMMIT;
