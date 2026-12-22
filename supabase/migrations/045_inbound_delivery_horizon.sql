BEGIN;

CREATE OR REPLACE FUNCTION public.procurement_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  RETURN jsonb_build_object('suppliers',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY name) FROM public.suppliers s),'[]'),
    'offers',COALESCE((SELECT jsonb_agg(to_jsonb(o) ORDER BY supplier_code) FROM public.supplier_offers o),'[]'),
    'ingredients',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',id,'name',name,'unit',unit,'quantity',quantity_available) ORDER BY name)
       FROM public.ingredients),'[]'),
    'policies',COALESCE((SELECT jsonb_agg(to_jsonb(p) ORDER BY ingredient_id) FROM public.ingredient_reorder_policies p),'[]'),
    'purchases',COALESCE((SELECT jsonb_agg(to_jsonb(p)-'request' || jsonb_build_object('lines',
      (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.purchase_lines l WHERE l.purchase_id=p.id)) ORDER BY p.created_at DESC)
      FROM (SELECT * FROM public.purchase_orders ORDER BY created_at DESC,id LIMIT 100) p),'[]'),
    'receipts',COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.recorded_at DESC)
      FROM (SELECT * FROM public.purchase_receipts ORDER BY recorded_at DESC,id LIMIT 100) r),'[]'),
    'suggestions',COALESCE((WITH available AS (
      SELECT i.id,i.name,i.unit,i.quantity_available,COALESCE(b.due,0) AS inbound,COALESCE(b.unconfirmed,0) AS inbound_unconfirmed,o.id AS offer_id,o.min_packs,o.pack_multiple,
        o.units_per_pack,o.lead_days,COALESCE(p.daily_demand,0) AS daily_demand,
        COALESCE(p.safety_quantity,i.reorder_threshold) AS safety,COALESCE(p.target_quantity,i.reorder_threshold) AS target
      FROM public.ingredients i LEFT JOIN public.ingredient_reorder_policies p ON p.ingredient_id=i.id
      LEFT JOIN LATERAL (
        SELECT o.* FROM public.supplier_offers o JOIN public.suppliers s ON s.id=o.supplier_id AND s.active
        WHERE o.ingredient_id=i.id AND o.stock_unit=i.unit AND o.available AND current_date>=o.effective_from
          AND (o.effective_until IS NULL OR current_date<=o.effective_until)
        ORDER BY (o.id=p.preferred_offer) DESC NULLS LAST,o.lead_days NULLS LAST,o.currency,o.pack_price_cents/o.units_per_pack,o.id LIMIT 1
      ) o ON true
      LEFT JOIN LATERAL (
        SELECT sum(q.remaining) FILTER (WHERE q.covered) AS due,
          sum(q.remaining) FILTER (WHERE NOT q.covered) AS unconfirmed
        FROM (
          SELECT (l.ordered_packs-l.received_packs)*l.units_per_pack AS remaining,
            COALESCE(o.lead_days IS NOT NULL AND po.expected_on BETWEEN current_date AND current_date+o.lead_days,false) AS covered
          FROM public.purchase_lines l JOIN public.purchase_orders po ON po.id=l.purchase_id
          WHERE l.ingredient_id=i.id AND l.stock_unit=i.unit AND po.status IN ('approved','partial')
        ) q
      ) b ON true
    ), demand AS (
      SELECT *, GREATEST(0,target+daily_demand*COALESCE(lead_days,0)-quantity_available-inbound) AS shortage
      FROM available WHERE quantity_available+inbound<=safety+daily_demand*COALESCE(lead_days,0)
    ) SELECT jsonb_agg(jsonb_build_object('ingredient_id',id,'name',name,'unit',unit,'quantity',quantity_available,'inbound',inbound,'inbound_unconfirmed',inbound_unconfirmed,
      'offer_id',offer_id,'lead_days',lead_days,'packs',CASE WHEN offer_id IS NOT NULL AND lead_days IS NOT NULL THEN
        ceil(GREATEST(min_packs,shortage/units_per_pack)/pack_multiple)*pack_multiple END) ORDER BY shortage DESC,name)
      FROM demand WHERE shortage>0),'[]'));
END $$;

COMMIT;
