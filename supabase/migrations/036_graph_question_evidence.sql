BEGIN;

CREATE FUNCTION public.trim_restaurant_graph_snapshots() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  -- Keep a bounded history of renewable graph snapshots and validation reports.
  DELETE FROM public.restaurant_graph_snapshots WHERE id IN (
    SELECT id FROM public.restaurant_graph_snapshots WHERE state=NEW.state ORDER BY revision DESC,id DESC OFFSET 12
  );
  RETURN NULL;
END $$;
CREATE TRIGGER trim_restaurant_graph_snapshots AFTER INSERT ON public.restaurant_graph_snapshots FOR EACH ROW
EXECUTE FUNCTION public.trim_restaurant_graph_snapshots();
ALTER FUNCTION public.restaurant_graph_query(uuid,text,text) STABLE;

CREATE FUNCTION public.restaurant_graph_question_facts(p_actor uuid,p_question text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE question text:=lower(trim(p_question)); ingredient_ids uuid[]; product_ids uuid[];
  subject uuid; check_name text; sample jsonb; row_count integer; title text; excerpt text; observed text;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF COALESCE(length(question),0) NOT BETWEEN 5 AND 800 THEN RETURN '[]'; END IF;
  IF question ~ '\m(supplier|suppliers|order|orders|uses|use|share|sharing)\M' THEN
    SELECT array_agg(id) INTO ingredient_ids FROM (
      SELECT i.id FROM public.ingredients i WHERE length(trim(i.name))>=3
      AND strpos(' '||regexp_replace(question,'[^[:alnum:]]+',' ','g')||' ',
        ' '||regexp_replace(lower(trim(i.name)),'[^[:alnum:]]+',' ','g')||' ')>0 LIMIT 3
    ) matched;
    IF cardinality(ingredient_ids)=1 THEN
      subject:=ingredient_ids[1];
      check_name:=CASE WHEN question ~ '\m(supplier|suppliers)\M' THEN 'suppliers'
        WHEN question ~ '\m(order|orders)\M' THEN 'orders' ELSE 'sharing' END;
    END IF;
  END IF;
  IF check_name IS NULL AND question ~ '\m(ingredient|ingredients|recipe|recipes|require|requires)\M' THEN
    SELECT array_agg(id) INTO product_ids FROM (
      SELECT p.id FROM public.products p WHERE p.is_available AND NOT p.is_86d AND length(trim(p.name))>=3
        AND strpos(' '||regexp_replace(question,'[^[:alnum:]]+',' ','g')||' ',
          ' '||regexp_replace(lower(trim(p.name)),'[^[:alnum:]]+',' ','g')||' ')>0 LIMIT 3
    ) matched;
    IF cardinality(product_ids)=1 THEN subject:=product_ids[1]; check_name:='ingredients'; END IF;
  END IF;
  IF check_name IS NULL THEN RETURN '[]'; END IF;
  sample:=public.restaurant_graph_query(p_actor,check_name,subject::text);
  IF sample->>'state'<>'published' THEN RETURN '[]'; END IF;
  observed:=sample->>'checked_at';
  row_count:=jsonb_array_length(sample->'rows');
  IF row_count=0 THEN RETURN '[]'; END IF;
  title:=CASE check_name WHEN 'ingredients' THEN 'Validated base recipe' WHEN 'suppliers' THEN 'Current catalog offers'
    WHEN 'orders' THEN 'Open orders using this ingredient' ELSE 'Menu items using this ingredient' END;
  SELECT string_agg(entry,'; ' ORDER BY n) INTO excerpt FROM (
    SELECT n,left(CASE check_name WHEN 'ingredients' THEN (x->>'ingredient_name')||': '||(x->>'quantity_used')||' '||(x->>'unit')
      WHEN 'suppliers' THEN (x->>'supplier_name')||' ('||COALESCE((x->>'lead_days')||' days lead time','lead time unknown')||')'
      WHEN 'orders' THEN 'Order #'||upper(right(x->>'id',6))||' ('||(x->>'status')||')' ELSE x->>'name' END,135) AS entry
    FROM jsonb_array_elements(sample->'rows') WITH ORDINALITY AS facts(x,n) WHERE n<=6
  ) display_rows;
  RETURN jsonb_build_array(jsonb_build_object('id','F-G-'||check_name,'kind','live','title',title,
    'excerpt', excerpt|| CASE WHEN row_count>6 THEN '; more matches are available' ELSE '' END,
    'anchor','Validated graph revision '||(sample->>'revision'),'observedAt',observed));
END $$;

REVOKE ALL ON FUNCTION public.trim_restaurant_graph_snapshots(),public.restaurant_graph_question_facts(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.restaurant_graph_question_facts(uuid,text) TO service_role;

COMMIT;
