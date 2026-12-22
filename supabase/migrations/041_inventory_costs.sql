BEGIN;

CREATE FUNCTION public.inventory_costs(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE currency_code text; fresh_since timestamptz:=now()-interval '30 days'; result jsonb;
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','read') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  SELECT COALESCE((SELECT value->>'code' FROM public.system_settings WHERE key='currency'),'USD') INTO currency_code;
  WITH latest AS (
    SELECT DISTINCT ON (l.ingredient_id) l.ingredient_id,r.cost_per_stock_unit,r.recorded_at
    FROM public.purchase_receipts r JOIN public.purchase_lines l ON l.id=r.line_id
    JOIN public.purchase_orders p ON p.id=l.purchase_id AND p.currency=currency_code
    JOIN public.ingredients i ON i.id=l.ingredient_id AND i.unit=l.stock_unit
    ORDER BY l.ingredient_id,r.recorded_at DESC,r.id DESC
  ), costs AS (
    SELECT p.id,p.name,COUNT(pi.ingredient_id)::integer AS ingredients,
      COUNT(pi.ingredient_id) FILTER (WHERE l.recorded_at IS NULL)::integer AS missing,
      COUNT(l.recorded_at) FILTER (WHERE l.recorded_at<fresh_since)::integer AS stale,
      CASE WHEN count(pi.ingredient_id)>0 AND count(pi.ingredient_id)=count(l.recorded_at) AND min(l.recorded_at)>=fresh_since
        THEN round(sum(pi.quantity_used*l.cost_per_stock_unit),2) END AS cost
    FROM public.products p LEFT JOIN public.product_ingredients pi ON pi.product_id=p.id
    LEFT JOIN latest l ON l.ingredient_id=pi.ingredient_id GROUP BY p.id,p.name
  ), history AS (
    SELECT r.id,i.name,l.stock_unit,r.stock_quantity,r.cost_per_stock_unit,p.currency,r.recorded_at
    FROM public.purchase_receipts r JOIN public.purchase_lines l ON l.id=r.line_id
    JOIN public.purchase_orders p ON p.id=l.purchase_id JOIN public.ingredients i ON i.id=l.ingredient_id
    ORDER BY r.recorded_at DESC,r.id DESC LIMIT 100
  )
  SELECT jsonb_build_object('currency',currency_code,'recipes',COALESCE((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.name,c.id) FROM costs c),'[]'),
    'purchases',COALESCE((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.recorded_at DESC,h.id DESC) FROM history h),'[]')) INTO result;
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.inventory_costs(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.inventory_costs(uuid) TO service_role;

COMMIT;
