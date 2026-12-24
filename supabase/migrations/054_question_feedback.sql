BEGIN;

ALTER TABLE public.agent_questions ADD COLUMN feedback_at timestamptz;

CREATE FUNCTION public.record_question_feedback(p_actor uuid,p_question uuid,p_helpful boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE existing public.agent_questions;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  SELECT * INTO existing FROM public.agent_questions WHERE id=p_question AND asked_by=p_actor FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Question not found' USING ERRCODE='P0002'; END IF;
  IF p_helpful IS NULL OR existing.status NOT IN ('answered','no_evidence') OR existing.finished_at IS NULL THEN
    RAISE EXCEPTION 'Feedback is available after the question finishes' USING ERRCODE='22023'; END IF;
  IF existing.feedback IS DISTINCT FROM p_helpful OR existing.feedback_at IS NULL THEN
    UPDATE public.agent_questions SET feedback=p_helpful,feedback_at=clock_timestamp() WHERE id=existing.id RETURNING * INTO existing;
  END IF;
  RETURN jsonb_build_object('id',existing.id,'feedback',existing.feedback,'feedback_at',existing.feedback_at);
END $$;

REVOKE ALL ON FUNCTION public.record_question_feedback(uuid,uuid,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.record_question_feedback(uuid,uuid,boolean) TO service_role;

COMMIT;
