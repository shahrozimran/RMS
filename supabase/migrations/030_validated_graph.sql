BEGIN;

CREATE TABLE public.restaurant_graph_changes (
  transaction_id bigint PRIMARY KEY
);
CREATE TABLE public.restaurant_graph_snapshots (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  revision bigint NOT NULL CHECK (revision>0),
  state text NOT NULL CHECK (state IN ('published','rejected')),
  checked_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  source jsonb,
  triples text CHECK (octet_length(triples)<=16000000),
  issues jsonb NOT NULL CHECK (jsonb_typeof(issues)='array' AND jsonb_array_length(issues)<=30),
  CHECK ((state='published')=(source IS NOT NULL AND triples IS NOT NULL)),
  UNIQUE(revision,state)
);
ALTER TABLE public.restaurant_graph_changes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.restaurant_graph_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.restaurant_graph_changes,public.restaurant_graph_snapshots FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.invalidate_restaurant_graph() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  INSERT INTO public.restaurant_graph_changes(transaction_id) VALUES(txid_current()) ON CONFLICT DO NOTHING;
  RETURN NULL;
END $$;

-- Project only fields selected by the snapshot below. Operational updates that do not alter a
-- projected relationship are excluded. Statement triggers coalesce bulk edits into one revision.
DO $$ DECLARE tbl text; BEGIN
  FOREACH tbl IN ARRAY ARRAY['product_ingredients','staff_station_qualifications','supplier_offers','agent_knowledge_documents','order_items'] LOOP
    EXECUTE format('CREATE TRIGGER rms_graph_invalidate AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph()',tbl);
  END LOOP;
END $$;
CREATE TRIGGER rms_graph_product AFTER INSERT OR DELETE OR UPDATE OF name,is_available,is_86d ON public.products FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();
CREATE TRIGGER rms_graph_ingredient AFTER INSERT OR DELETE OR UPDATE OF name,unit ON public.ingredients FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();
CREATE TRIGGER rms_graph_order AFTER INSERT OR DELETE OR UPDATE OF status ON public.orders FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();
CREATE TRIGGER rms_graph_staff AFTER INSERT OR DELETE OR UPDATE OF name,status ON public.users FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();
CREATE TRIGGER rms_graph_station AFTER INSERT OR DELETE OR UPDATE OF name,accepting_work ON public.kitchen_stations FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();
CREATE TRIGGER rms_graph_supplier AFTER INSERT OR DELETE OR UPDATE OF name,active ON public.suppliers FOR EACH STATEMENT EXECUTE FUNCTION public.invalidate_restaurant_graph();

CREATE FUNCTION public.restaurant_graph_source() RETURNS jsonb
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
    'order_products',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM
      (SELECT DISTINCT p.id,p.name FROM public.products p JOIN public.order_items l ON l.product_id=p.id
       JOIN public.orders o ON o.id=l.order_id AND o.status IN ('draft','active','billed') ORDER BY p.id LIMIT 4001) x),'[]'))
  FROM (SELECT 1+count(*) AS revision FROM public.restaurant_graph_changes) g WHERE NOT EXISTS(
    SELECT 1 FROM public.restaurant_graph_snapshots s WHERE s.revision=g.revision);
$$;

CREATE FUNCTION public.restaurant_graph_publish(p_source jsonb,p_triples text,p_issues jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE next_revision bigint; inserted bigint;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('restaurant_graph_publish',0));
  SELECT 1+count(*) INTO next_revision FROM public.restaurant_graph_changes;
  IF next_revision IS DISTINCT FROM (p_source->>'revision')::bigint THEN RETURN false; END IF;
  IF jsonb_typeof(p_issues) IS DISTINCT FROM 'array' OR jsonb_array_length(p_issues)>30
     OR octet_length(p_source::text)>4000000 OR ((SELECT id FROM public.operations_restaurants)::text) IS DISTINCT FROM p_source->>'restaurant'
     OR ((p_triples IS NULL)=(jsonb_array_length(p_issues)=0)) THEN
    RAISE EXCEPTION 'Invalid graph publication' USING ERRCODE='22023'; END IF;
  INSERT INTO public.restaurant_graph_snapshots(revision,state,source,triples,issues)
  VALUES(next_revision,CASE WHEN p_triples IS NULL THEN 'rejected' ELSE 'published' END,
    CASE WHEN p_triples IS NOT NULL THEN p_source END,p_triples,p_issues) ON CONFLICT DO NOTHING RETURNING id INTO inserted;
  IF inserted IS NOT NULL AND p_triples IS NOT NULL THEN
    UPDATE public.operations_features SET ready=true,enabled=true,updated_at=clock_timestamp() WHERE key='graph_reads' AND NOT ready;
  END IF;
  RETURN inserted IS NOT NULL;
END $$;

CREATE FUNCTION public.restaurant_graph_query(p_actor uuid,p_query text,p_id text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE g public.restaurant_graph_snapshots; requested bigint; rows jsonb;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF p_query IS NULL OR p_query NOT IN ('status','ingredients','sharing','suppliers','qualifications','orders','policies') OR length(p_id)>120 THEN
    RAISE EXCEPTION 'Choose a supported data check' USING ERRCODE='22023'; END IF;
  SELECT 1+count(*) INTO requested FROM public.restaurant_graph_changes;
  SELECT * INTO g FROM public.restaurant_graph_snapshots WHERE revision=requested ORDER BY id DESC LIMIT 1;
  IF p_query='status' THEN
    RETURN jsonb_build_object('revision',requested,'state',COALESCE(g.state,'pending'),'checked_at',g.checked_at,'issues',COALESCE(g.issues,'[]'),
      'last_published',(SELECT max(revision) FROM public.restaurant_graph_snapshots WHERE state='published'));
  END IF;
  IF g.state IS DISTINCT FROM 'published' THEN RETURN jsonb_build_object('revision',requested,'state',COALESCE(g.state,'pending'),'rows','[]'::jsonb); END IF;
  SELECT COALESCE(jsonb_agg(result.value),'[]') INTO rows FROM (
    SELECT value FROM (
      SELECT r.value || jsonb_build_object('ingredient_name',i.value->>'name','unit',i.value->>'unit') AS value
        FROM jsonb_array_elements(g.source->'recipes') r JOIN jsonb_array_elements(g.source->'ingredients') i ON r.value->>'ingredient_id'=i.value->>'id'
        WHERE p_query='ingredients' AND r.value->>'product_id'=p_id
      UNION ALL SELECT m.value FROM jsonb_array_elements(g.source->'products') m
        WHERE p_query='sharing' AND EXISTS(SELECT 1 FROM jsonb_array_elements(g.source->'recipes') r WHERE r.value->>'product_id'=m.value->>'id' AND r.value->>'ingredient_id'=p_id)
      UNION ALL SELECT o.value || jsonb_build_object('supplier_name',s.value->>'name') FROM jsonb_array_elements(g.source->'offers') o
        JOIN jsonb_array_elements(g.source->'suppliers') s ON o.value->>'supplier_id'=s.value->>'id'
        WHERE p_query='suppliers' AND o.value->>'ingredient_id'=p_id AND current_date>=(o.value->>'effective_from')::date
          AND (o.value->>'effective_until' IS NULL OR current_date<=(o.value->>'effective_until')::date)
      UNION ALL SELECT s.value FROM jsonb_array_elements(g.source->'staff') s
        WHERE p_query='qualifications' AND EXISTS(SELECT 1 FROM jsonb_array_elements(g.source->'qualifications') q WHERE q.value->>'staff_id'=s.value->>'id' AND q.value->>'station_id'=p_id)
      UNION ALL SELECT o.value FROM jsonb_array_elements(g.source->'orders') o
        WHERE p_query='orders' AND EXISTS(SELECT 1 FROM jsonb_array_elements(g.source->'order_lines') l JOIN jsonb_array_elements(g.source->'recipes') r
          ON l.value->>'product_id'=r.value->>'product_id' WHERE l.value->>'order_id'=o.value->>'id' AND r.value->>'ingredient_id'=p_id)
      UNION ALL SELECT d.value FROM jsonb_array_elements(g.source->'policies') d WHERE p_query='policies' AND d.value->>'scope' IN ('all',p_id)
    ) facts ORDER BY value->>'id' LIMIT 50
  ) result;
  RETURN jsonb_build_object('revision',requested,'state','published','checked_at',g.checked_at,'rows',rows);
END $$;

REVOKE ALL ON FUNCTION public.invalidate_restaurant_graph(),public.restaurant_graph_source(),public.restaurant_graph_publish(jsonb,text,jsonb),
  public.restaurant_graph_query(uuid,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.restaurant_graph_source(),public.restaurant_graph_publish(jsonb,text,jsonb),public.restaurant_graph_query(uuid,text,text) TO service_role;

COMMIT;
