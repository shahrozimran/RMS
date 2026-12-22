BEGIN;

CREATE FUNCTION public.pos_stock_alternatives(p_actor uuid,p_product uuid,p_quantity integer,p_remaining jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE dish public.products; remaining jsonb; result jsonb;
BEGIN
  PERFORM public.assert_actor(p_actor,'orders','write');
  IF p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 100 OR jsonb_typeof(p_remaining) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_remaining)>99 THEN RAISE EXCEPTION 'Check the order quantities' USING ERRCODE='22023'; END IF;
  SELECT * INTO dish FROM public.products WHERE id=p_product;
  IF NOT FOUND THEN RAISE EXCEPTION 'Dish not found' USING ERRCODE='P0002'; END IF;
  IF dish.category_id IS NULL THEN RETURN '[]'; END IF;
  remaining:=CASE WHEN p_remaining='[]' THEN '[]'::jsonb ELSE public.price_order_items(p_remaining) END;
  -- Every retained line must have a known base recipe before claiming that
  -- an alternative and the remainder of the basket fit the current stock.
  IF EXISTS(SELECT FROM jsonb_array_elements(remaining) x WHERE x->>'variant_label' IS NOT NULL
    OR jsonb_array_length(x->'selected_modifiers')>0
    OR NOT EXISTS(SELECT FROM public.product_ingredients pi WHERE pi.product_id=(x->>'product_id')::uuid)
  ) THEN RETURN '[]'; END IF;

  WITH demand AS (
    SELECT pi.ingredient_id,sum(pi.quantity_used*(line->>'quantity')::integer) AS needed
    FROM jsonb_array_elements(remaining) line JOIN public.product_ingredients pi ON pi.product_id=(line->>'product_id')::uuid
    GROUP BY pi.ingredient_id
  ), candidates AS (
    SELECT p.id,p.name,p.base_price FROM public.products p
    WHERE p.id<>dish.id AND p.category_id=dish.category_id AND p.is_available AND NOT p.is_86d
      AND jsonb_array_length(COALESCE(p.price_variants,'[]'))=0
      AND EXISTS(SELECT FROM public.product_ingredients WHERE product_id=p.id)
      AND NOT EXISTS(
        SELECT FROM public.product_ingredients pi JOIN public.ingredients i ON i.id=pi.ingredient_id
        LEFT JOIN demand d ON d.ingredient_id=i.id
        WHERE pi.product_id=p.id AND i.quantity_available<pi.quantity_used*p_quantity+COALESCE(d.needed,0)
      )
      AND NOT EXISTS(SELECT FROM demand d JOIN public.ingredients i ON i.id=d.ingredient_id WHERE i.quantity_available<d.needed)
    ORDER BY abs(p.base_price-dish.base_price),p.name,p.id LIMIT 3
  ) SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name) ORDER BY abs(base_price-dish.base_price),name,id),'[]') INTO result FROM candidates;
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.pos_stock_alternatives(uuid,uuid,integer,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.pos_stock_alternatives(uuid,uuid,integer,jsonb) TO service_role;

COMMIT;
