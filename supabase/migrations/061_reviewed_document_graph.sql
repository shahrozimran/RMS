BEGIN;

CREATE TRIGGER rms_graph_reviewed_document AFTER INSERT OR DELETE OR UPDATE OF state,title,scope,version ON public.review_documents
FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();
CREATE TRIGGER rms_graph_reviewed_recipe AFTER INSERT OR UPDATE OR DELETE ON public.review_document_candidates
FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();

CREATE OR REPLACE FUNCTION public.restaurant_graph_source() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
  SELECT jsonb_build_object('restaurant',(SELECT id FROM public.operations_restaurants),
    'revision',g.revision,'date',current_date,
    'ingredients',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,name,unit FROM public.ingredients ORDER BY id LIMIT 4001) x),'[]'),
    'products',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,name FROM public.products WHERE is_available AND NOT is_86d ORDER BY id LIMIT 4001) x),'[]'),
    'recipes',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT r.id,r.product_id,r.ingredient_id,r.quantity_used FROM public.product_ingredients r
       JOIN public.products p ON p.id=r.product_id AND p.is_available AND NOT p.is_86d ORDER BY r.id LIMIT 4001) x),'[]'),
    'orders',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,status FROM public.orders WHERE status IN ('draft','active','billed') ORDER BY id LIMIT 4001) x),'[]'),
    'order_lines',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT l.id,l.order_id,l.product_id,l.quantity FROM public.order_items l
       JOIN public.orders o ON o.id=l.order_id AND o.status IN ('draft','active','billed') ORDER BY l.id LIMIT 4001) x),'[]'),
    'suppliers',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,name FROM public.suppliers WHERE active ORDER BY id LIMIT 4001) x),'[]'),
    'offers',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT o.id,o.supplier_id,o.ingredient_id,o.lead_days,o.effective_from,o.effective_until FROM public.supplier_offers o
       JOIN public.suppliers s ON s.id=o.supplier_id AND s.active WHERE o.available ORDER BY o.id LIMIT 4001) x),'[]'),
    'staff',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,name FROM public.users WHERE status='active' ORDER BY id LIMIT 4001) x),'[]'),
    'stations',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,name FROM public.kitchen_stations WHERE accepting_work ORDER BY id LIMIT 4001) x),'[]'),
    'qualifications',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.staff_id,x.station_id) FROM
      (SELECT q.staff_id,q.station_id FROM public.staff_station_qualifications q JOIN public.users u ON u.id=q.staff_id AND u.status='active'
       JOIN public.kitchen_stations s ON s.id=q.station_id AND s.accepting_work ORDER BY q.staff_id,q.station_id LIMIT 4001) x),'[]'),
    'policies',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT id,title,scope FROM public.agent_knowledge_documents WHERE archived_at IS NULL ORDER BY id LIMIT 4001) x),'[]'),
    'reviewed_documents',COALESCE((SELECT jsonb_agg(to_jsonb(d) ORDER BY d.id) FROM
      (SELECT id,title,scope,version FROM public.review_documents WHERE state='approved' ORDER BY id LIMIT 4001) d),'[]'),
    'reviewed_recipe_facts',COALESCE((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.id) FROM
      (SELECT c.id,c.document_id,c.ingredient_id,c.product_id,c.normalized_quantity,c.normalized_unit,c.anchor
       FROM public.review_document_candidates c JOIN public.review_documents d ON d.id=c.document_id AND d.state='approved'
       JOIN public.ingredients i ON i.id=c.ingredient_id AND i.unit=c.normalized_unit
       JOIN public.products p ON p.id=c.product_id AND p.is_available AND NOT p.is_86d
       WHERE c.status='approved' ORDER BY c.id LIMIT 4001) c),'[]'),
    'order_products',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT DISTINCT p.id,p.name FROM public.products p JOIN public.order_items l ON l.product_id=p.id
       JOIN public.orders o ON o.id=l.order_id AND o.status IN ('draft','active','billed') ORDER BY p.id LIMIT 4001) x),'[]'))
  FROM (SELECT 1+count(*) AS revision FROM public.restaurant_graph_changes) g WHERE NOT EXISTS(
    SELECT 1 FROM public.restaurant_graph_snapshots s WHERE s.revision=g.revision);
$$;

INSERT INTO public.restaurant_graph_changes(transaction_id) VALUES(txid_current()) ON CONFLICT DO NOTHING;

COMMIT;
