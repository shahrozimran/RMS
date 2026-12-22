BEGIN;

CREATE TABLE public.agent_action_outcomes (
  action_id uuid PRIMARY KEY REFERENCES public.agent_action_requests(id),
  status text NOT NULL CHECK(status IN ('assignment_failed','waiting_for_task','task_completed','task_cancelled')),
  measured_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  task_finished_at timestamptz,
  elapsed_seconds integer CHECK(elapsed_seconds>=0),
  feedback text CHECK(length(feedback)<=500),
  feedback_by uuid REFERENCES public.users(id),
  feedback_at timestamptz
);
ALTER TABLE public.agent_action_outcomes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.agent_action_outcomes FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.refresh_action_outcomes() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE affected integer;
BEGIN
  INSERT INTO public.agent_action_outcomes(action_id,status,task_finished_at,elapsed_seconds)
  SELECT a.id,CASE WHEN a.status='failed' THEN 'assignment_failed' WHEN t.status='completed' THEN 'task_completed'
    WHEN t.status='cancelled' THEN 'task_cancelled' ELSE 'waiting_for_task' END,
    CASE WHEN a.status='completed' AND t.status IN ('completed','cancelled') THEN COALESCE(t.completed_at,t.updated_at) END,
    CASE WHEN a.status='completed' AND t.completed_at IS NOT NULL THEN GREATEST(0,round(extract(epoch from t.completed_at-a.completed_at)))::integer END
  FROM public.agent_action_requests a JOIN public.operations_tasks t ON t.id=a.task_id
  LEFT JOIN public.agent_action_outcomes prior ON prior.action_id=a.id
  WHERE a.status IN ('completed','failed') AND (prior.action_id IS NULL OR (prior.status='waiting_for_task' AND t.status IN ('completed','cancelled')))
  ORDER BY a.completed_at LIMIT 200
  ON CONFLICT(action_id) DO UPDATE SET status=excluded.status,task_finished_at=excluded.task_finished_at,
    elapsed_seconds=excluded.elapsed_seconds,measured_at=clock_timestamp() WHERE agent_action_outcomes.status='waiting_for_task';
  GET DIAGNOSTICS affected=ROW_COUNT;
  RETURN affected;
END $$;

CREATE FUNCTION public.operations_outcomes_report(p_actor uuid,p_days integer DEFAULT 30) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE cutoff timestamptz:=now()-make_interval(days=>p_days);
BEGIN
  IF NOT public.assert_actor(p_actor,'reports','read') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'Choose a reporting period between 1 and 90 days' USING ERRCODE='22023'; END IF;
  RETURN jsonb_build_object('days',p_days,'from',cutoff,'observed_at',now(),
    'tickets',(SELECT jsonb_build_object('samples',count(*),'average_minutes',round(avg(extract(epoch from ready_at-started_at))/60,2))
      FROM public.kitchen_tickets WHERE ready_at>=cutoff AND started_at IS NOT NULL AND ready_at>=started_at),
    'seating',(SELECT jsonb_build_object('samples',count(*),'average_minutes',round(avg(extract(epoch from first_seated_at-arrived_at))/60,2))
      FROM public.floor_parties WHERE first_seated_at>=cutoff AND first_seated_at>=arrived_at),
    'cleaning',(SELECT jsonb_build_object('samples',count(*),'average_minutes',round(avg(extract(epoch from released_at-departed_at))/60,2))
      FROM public.floor_sessions WHERE released_at>=cutoff AND released_at>=departed_at),
    'outcomes',COALESCE((SELECT jsonb_agg(to_jsonb(o) ORDER BY o.measured_at DESC) FROM (
      SELECT m.*,t.title FROM public.agent_action_outcomes m JOIN public.agent_action_requests a ON a.id=m.action_id
      JOIN public.operations_tasks t ON t.id=a.task_id WHERE m.measured_at>=cutoff ORDER BY m.measured_at DESC LIMIT 50) o),'[]'),
    'daily_demand',COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.day) FROM (
      SELECT day::date AS day,COALESCE(sum(i.quantity),0) AS sold_items,
        count(DISTINCT o.id) AS paid_orders FROM generate_series((now() AT TIME ZONE 'UTC')::date-p_days,
          (now() AT TIME ZONE 'UTC')::date-1,interval '1 day') day
      LEFT JOIN public.orders o ON o.created_at>=day AT TIME ZONE 'UTC' AND o.created_at<(day+interval '1 day') AT TIME ZONE 'UTC' AND o.status='paid'
      LEFT JOIN public.order_items i ON i.order_id=o.id GROUP BY day) x),'[]'));
END $$;

CREATE FUNCTION public.record_action_outcome_feedback(p_actor uuid,p_action uuid,p_feedback text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'reports','read') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF COALESCE(length(trim(p_feedback)),0) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Enter a short outcome note' USING ERRCODE='22023'; END IF;
  UPDATE public.agent_action_outcomes SET feedback=trim(p_feedback),feedback_by=p_actor,feedback_at=clock_timestamp() WHERE action_id=p_action;
  IF NOT FOUND THEN RAISE EXCEPTION 'Outcome not found' USING ERRCODE='P0002'; END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id) VALUES(p_actor,'OUTCOME_FEEDBACK','agent_action',p_action::text);
END $$;

REVOKE ALL ON FUNCTION public.refresh_action_outcomes(),public.operations_outcomes_report(uuid,integer),
  public.record_action_outcome_feedback(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.refresh_action_outcomes(),public.operations_outcomes_report(uuid,integer),
  public.record_action_outcome_feedback(uuid,uuid,text) TO service_role;

COMMIT;
