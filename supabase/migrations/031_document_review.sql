BEGIN;

CREATE TABLE public.review_documents (
  id uuid PRIMARY KEY,
  title text NOT NULL CHECK(length(title) BETWEEN 1 AND 120),
  scope text NOT NULL CHECK(scope IN ('all','order','inventory','kitchen','staff','tables','sales','supervisor')),
  format text NOT NULL CHECK(format IN ('pdf','docx','csv','txt','md')),
  digest text NOT NULL CHECK(digest ~ '^[a-f0-9]{64}$'),
  original bytea NOT NULL CHECK(octet_length(original) BETWEEN 1 AND 2097152),
  version integer NOT NULL DEFAULT 1 CHECK(version>0),
  replaces uuid UNIQUE REFERENCES public.review_documents(id),
  state text NOT NULL CHECK(state IN ('pending_review','needs_ocr','approved','archived')),
  unreadable_pages integer[] NOT NULL CHECK(cardinality(unreadable_pages)<=30),
  created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  reviewed_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  reviewed_at timestamptz
);
CREATE UNIQUE INDEX review_documents_active_digest ON public.review_documents(scope,digest) WHERE state<>'archived';
CREATE TABLE public.review_document_chunks (
  document_id uuid NOT NULL REFERENCES public.review_documents(id),
  position integer NOT NULL CHECK(position BETWEEN 1 AND 150),
  anchor text NOT NULL CHECK(length(anchor) BETWEEN 1 AND 120),
  body text NOT NULL CHECK(length(body) BETWEEN 1 AND 1000),
  keywords tsvector GENERATED ALWAYS AS (to_tsvector('simple',body)) STORED,
  PRIMARY KEY(document_id,position)
);
CREATE INDEX review_document_keywords ON public.review_document_chunks USING gin(keywords);
CREATE TABLE public.review_document_candidates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  document_id uuid NOT NULL REFERENCES public.review_documents(id),
  anchor text NOT NULL CHECK(length(anchor) BETWEEN 1 AND 120),
  ingredient_text text NOT NULL CHECK(length(ingredient_text) BETWEEN 1 AND 120),
  product_text text NOT NULL CHECK(length(product_text) BETWEEN 1 AND 120),
  quantity numeric(10,3) NOT NULL CHECK(quantity>0),
  unit text NOT NULL CHECK(length(unit) BETWEEN 1 AND 20),
  status text NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','approved','rejected')),
  ingredient_id uuid REFERENCES public.ingredients(id) ON DELETE SET NULL,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  normalized_quantity numeric(10,3) CHECK(normalized_quantity>0),
  normalized_unit text,
  reviewed_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  reviewed_at timestamptz
);
CREATE INDEX review_candidates_document ON public.review_document_candidates(document_id);
CREATE TABLE public.review_ingredient_aliases (
  alias text PRIMARY KEY CHECK(length(alias) BETWEEN 1 AND 120),
  ingredient_id uuid NOT NULL REFERENCES public.ingredients(id) ON DELETE CASCADE,
  approved_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  approved_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.review_documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.review_document_chunks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.review_document_candidates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.review_ingredient_aliases ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.review_documents,public.review_document_chunks,public.review_document_candidates,public.review_ingredient_aliases
  FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.review_document_add(p_actor uuid,p_id uuid,p_title text,p_scope text,p_format text,p_digest text,
  p_original bytea,p_chunks jsonb,p_candidates jsonb,p_unreadable integer[],p_replaces uuid DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE existing public.review_documents; old public.review_documents; next_version integer:=1; next_state text;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('review_document_count',0));
  SELECT * INTO existing FROM public.review_documents WHERE id=p_id;
  IF FOUND THEN
    IF (existing.created_by,existing.digest,existing.title,existing.scope,existing.format,existing.replaces) IS NOT DISTINCT FROM
      (p_actor,p_digest,trim(p_title),p_scope,p_format,p_replaces) THEN RETURN p_id; END IF;
    RAISE EXCEPTION 'This upload request was already used' USING ERRCODE='23505';
  END IF;
  IF p_digest IS DISTINCT FROM encode(sha256(p_original),'hex') OR jsonb_typeof(p_chunks) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_chunks)>150 OR jsonb_typeof(p_candidates) IS DISTINCT FROM 'array' OR jsonb_array_length(p_candidates)>100
     OR (jsonb_array_length(p_chunks)=0 AND (p_format<>'pdf' OR cardinality(p_unreadable)=0)) THEN
    RAISE EXCEPTION 'This document has no usable text or exceeds its limits' USING ERRCODE='22023';
  END IF;
  IF (SELECT count(*) FROM public.review_documents)>=500 THEN RAISE EXCEPTION 'The private document library has reached its limit' USING ERRCODE='22023'; END IF;
  IF p_replaces IS NOT NULL THEN
    SELECT * INTO old FROM public.review_documents WHERE id=p_replaces AND state='approved' FOR UPDATE;
    IF NOT FOUND OR old.scope<>p_scope THEN RAISE EXCEPTION 'Choose a published source in the same team to replace' USING ERRCODE='22023'; END IF;
    next_version:=old.version+1;
  END IF;
  next_state:=CASE WHEN cardinality(p_unreadable)>0 THEN 'needs_ocr' ELSE 'pending_review' END;
  INSERT INTO public.review_documents(id,title,scope,format,digest,original,version,replaces,state,unreadable_pages,created_by)
  VALUES(p_id,trim(p_title),p_scope,p_format,p_digest,p_original,next_version,p_replaces,next_state,p_unreadable,p_actor);
  INSERT INTO public.review_document_chunks(document_id,position,anchor,body)
  SELECT p_id,n,x->>'anchor',x->>'text' FROM jsonb_array_elements(p_chunks) WITH ORDINALITY AS rows(x,n);
  INSERT INTO public.review_document_candidates(document_id,anchor,ingredient_text,product_text,quantity,unit)
  SELECT p_id,c.anchor,c.ingredient,c.product,c.quantity,c.unit
  FROM jsonb_to_recordset(p_candidates) AS c(anchor text,ingredient text,product text,quantity numeric,unit text)
  WHERE c.quantity=round(c.quantity,3);
  RETURN p_id;
END $$;

CREATE FUNCTION public.review_document_workspace(p_actor uuid,p_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  RETURN jsonb_build_object('documents',COALESCE((SELECT jsonb_agg(to_jsonb(d) ORDER BY created_at DESC)
    FROM (SELECT id,title,scope,format,version,replaces,state,unreadable_pages,created_at FROM public.review_documents
      WHERE p_id IS NULL OR id=p_id ORDER BY created_at DESC LIMIT 100) d),'[]'),
    'chunks',COALESCE((SELECT jsonb_agg(jsonb_build_object('anchor',anchor,'text',body,'position',position) ORDER BY position)
      FROM public.review_document_chunks WHERE document_id=p_id),'[]'),
    'candidates',COALESCE((SELECT jsonb_agg(to_jsonb(c) || jsonb_build_object('suggested_ingredient',a.ingredient_id) ORDER BY c.anchor,c.id)
      FROM public.review_document_candidates c LEFT JOIN public.review_ingredient_aliases a ON a.alias=lower(trim(c.ingredient_text)) WHERE c.document_id=p_id),'[]'),
    'ingredients',CASE WHEN p_id IS NOT NULL THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('id',id,'name',name,'unit',unit) ORDER BY name)
      FROM public.ingredients),'[]') ELSE '[]' END,
    'products',CASE WHEN p_id IS NOT NULL THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('id',id,'name',name) ORDER BY name)
      FROM public.products),'[]') ELSE '[]' END);
END $$;

CREATE FUNCTION public.review_document_action(p_actor uuid,p_input jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE action text:=p_input->>'action'; d public.review_documents; c public.review_document_candidates;
  i public.ingredients; product uuid; mapped numeric; factor numeric; alias_key text;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  SELECT * INTO d FROM public.review_documents WHERE id=(p_input->>'document')::uuid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Document not found' USING ERRCODE='P0002'; END IF;
  IF action='archive' THEN
    UPDATE public.review_documents SET state='archived',reviewed_by=p_actor,reviewed_at=clock_timestamp() WHERE id=d.id AND state<>'archived';
  ELSIF action='publish' THEN
    IF d.state='approved' THEN RETURN d.id; END IF;
    IF d.state<>'pending_review' OR EXISTS(SELECT 1 FROM public.review_document_candidates WHERE document_id=d.id AND status='pending') THEN
      RAISE EXCEPTION 'Review every candidate and resolve unreadable pages before publishing' USING ERRCODE='40001'; END IF;
    UPDATE public.review_documents SET state='approved',reviewed_by=p_actor,reviewed_at=clock_timestamp() WHERE id=d.id;
    UPDATE public.review_documents SET state='archived',reviewed_by=p_actor,reviewed_at=clock_timestamp() WHERE id=d.replaces AND state='approved';
  ELSIF action IN ('approve_candidate','reject_candidate') THEN
    IF d.state<>'pending_review' THEN RAISE EXCEPTION 'This document is outside the review stage' USING ERRCODE='40001'; END IF;
    SELECT * INTO c FROM public.review_document_candidates WHERE id=(p_input->>'candidate')::uuid AND document_id=d.id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Candidate not found' USING ERRCODE='P0002'; END IF;
    IF action='reject_candidate' THEN
      UPDATE public.review_document_candidates SET status='rejected',ingredient_id=NULL,product_id=NULL,normalized_quantity=NULL,
        normalized_unit=NULL,reviewed_by=p_actor,reviewed_at=clock_timestamp() WHERE id=c.id;
    ELSE
      SELECT * INTO i FROM public.ingredients WHERE id=(p_input->>'ingredient_id')::uuid;
      product:=(p_input->>'product_id')::uuid;
      IF i.id IS NULL OR NOT EXISTS(SELECT 1 FROM public.products WHERE id=product) THEN RAISE EXCEPTION 'Choose a menu item and ingredient' USING ERRCODE='22023'; END IF;
      factor:=CASE WHEN lower(i.unit)=lower(c.unit) AND lower(c.unit) IN ('g','kg','ml','l','pcs') THEN 1
        WHEN (lower(c.unit),lower(i.unit)) IN (('kg','g'),('l','ml')) THEN 1000
        WHEN (lower(c.unit),lower(i.unit)) IN (('g','kg'),('ml','l')) THEN 0.001 END;
      mapped:=c.quantity*factor;
      IF mapped IS NULL OR mapped NOT BETWEEN 0.001 AND 9999999.999 OR mapped<>round(mapped,3)
        OR (i.unit='pcs' AND mapped<>trunc(mapped)) THEN RAISE EXCEPTION 'The source unit cannot be safely converted to this ingredient unit' USING ERRCODE='22023'; END IF;
      alias_key:=lower(trim(c.ingredient_text));
      INSERT INTO public.review_ingredient_aliases(alias,ingredient_id,approved_by) VALUES(alias_key,i.id,p_actor)
      ON CONFLICT(alias) DO UPDATE SET approved_by=excluded.approved_by,approved_at=clock_timestamp() WHERE review_ingredient_aliases.ingredient_id=i.id;
      IF NOT FOUND THEN RAISE EXCEPTION 'That ingredient name is already mapped to a different ingredient' USING ERRCODE='40001'; END IF;
      UPDATE public.review_document_candidates SET status='approved',ingredient_id=i.id,product_id=product,normalized_quantity=mapped,
        normalized_unit=i.unit,reviewed_by=p_actor,reviewed_at=clock_timestamp() WHERE id=c.id;
    END IF;
  ELSE RAISE EXCEPTION 'Choose a supported document action' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id) VALUES(p_actor,'DOCUMENT_'||upper(action),'review_document',d.id::text);
  RETURN d.id;
END $$;

CREATE FUNCTION public.review_document_original(p_actor uuid,p_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE result jsonb;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  SELECT jsonb_build_object('format',format,'bytes',encode(original,'base64')) INTO result FROM public.review_documents WHERE id=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Document not found' USING ERRCODE='P0002'; END IF;
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.review_document_add(uuid,uuid,text,text,text,text,bytea,jsonb,jsonb,integer[],uuid),
  public.review_document_workspace(uuid,uuid),public.review_document_action(uuid,jsonb),public.review_document_original(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.review_document_add(uuid,uuid,text,text,text,text,bytea,jsonb,jsonb,integer[],uuid),
  public.review_document_workspace(uuid,uuid),public.review_document_action(uuid,jsonb),public.review_document_original(uuid,uuid) TO service_role;
UPDATE public.operations_features SET enabled=true,ready=true,updated_at=clock_timestamp() WHERE key='semantic_ingestion';

COMMIT;
