BEGIN;

ALTER TABLE public.agent_questions ADD COLUMN retrieval_trace jsonb NOT NULL DEFAULT '{}' CHECK(octet_length(retrieval_trace::text)<=4000);
ALTER TABLE public.agent_questions ADD COLUMN feedback boolean;

CREATE FUNCTION public.review_document_search(p_actor uuid,p_question text,p_scope text DEFAULT 'all') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE terms tsquery;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF length(p_question) NOT BETWEEN 5 AND 800 OR p_scope NOT IN ('all','order','inventory','kitchen','staff','tables','sales','supervisor') THEN
    RAISE EXCEPTION 'Invalid reference search' USING ERRCODE='22023'; END IF;
  SELECT to_tsquery('simple',string_agg(quote_literal(term),' | ')) INTO terms FROM (
    SELECT unnest(tsvector_to_array(to_tsvector('simple',p_question))) AS term
  ) words WHERE length(term)>2 AND term NOT IN ('the','what','which','where','does','should','when','how','about','with','can','for','are','our','restaurant','show','and','from','please');
  RETURN COALESCE((SELECT jsonb_agg(hit ORDER BY score DESC,document_id,position) FROM (
    SELECT jsonb_build_object('id','L-'||replace(d.id::text,'-','')||'-'||c.position,'kind','document','title',d.title,'excerpt',c.body,
      'documentId',d.id,'chunk',c.position,'anchor',c.anchor,'library','review','version',d.version,'observedAt',d.reviewed_at) AS hit,
      ts_rank_cd(c.keywords,terms) AS score,d.id AS document_id,c.position
    FROM public.review_document_chunks c JOIN public.review_documents d ON d.id=c.document_id
    WHERE d.state='approved' AND (p_scope='all' OR d.scope IN ('all',p_scope)) AND c.keywords@@terms
    ORDER BY score DESC,d.id,c.position LIMIT 5
  ) hits),'[]');
END $$;

CREATE FUNCTION public.question_history_safe(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  RETURN COALESCE((SELECT jsonb_agg((to_jsonb(q)-'asked_by') || CASE WHEN hidden.count>0 THEN jsonb_build_object(
    'sources',hidden.remaining,'answer','A source cited by this answer has since been archived. Ask again for current information.','status','no_evidence')
    ELSE '{}'::jsonb END ORDER BY q.created_at DESC) FROM (
    SELECT * FROM public.agent_questions WHERE asked_by=p_actor ORDER BY created_at DESC LIMIT 50
  ) q CROSS JOIN LATERAL (SELECT count(*) FILTER(WHERE NOT visible) AS count,
    COALESCE(jsonb_agg(s ORDER BY position) FILTER(WHERE visible),'[]') AS remaining
    FROM (SELECT s,position,CASE WHEN s->>'kind'<>'document' THEN true
      WHEN s->>'library'='review' THEN EXISTS(SELECT 1 FROM public.review_documents d WHERE d.id::text=s->>'documentId' AND d.state='approved')
      ELSE EXISTS(SELECT 1 FROM public.agent_knowledge_documents d WHERE d.id::text=s->>'documentId' AND d.archived_at IS NULL) END AS visible
      FROM jsonb_array_elements(q.sources) WITH ORDINALITY x(s,position)) flags) hidden),'[]');
END $$;

REVOKE ALL ON FUNCTION public.review_document_search(uuid,text,text),public.question_history_safe(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.review_document_search(uuid,text,text),public.question_history_safe(uuid) TO service_role;

COMMIT;
