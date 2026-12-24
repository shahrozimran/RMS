BEGIN;

CREATE FUNCTION public.operations_measured_outcomes(p_actor uuid,p_days integer DEFAULT 30) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE report jsonb; accuracy jsonb;
BEGIN
  report:=public.operations_outcomes_report(p_actor,p_days);
  WITH measured AS (
    SELECT t.ready_at,f.ready_from,f.ready_by,f.basis
    FROM public.kitchen_tickets t
    JOIN LATERAL (
      SELECT forecast.ready_from,forecast.ready_by,forecast.basis FROM public.kitchen_forecasts forecast
      WHERE forecast.ticket_id=t.id AND forecast.forecast_at<=t.started_at
        AND forecast.ready_from IS NOT NULL AND forecast.ready_by IS NOT NULL
      ORDER BY forecast.revision DESC LIMIT 1
    ) f ON true
    WHERE t.ready_at>=now()-make_interval(days=>p_days) AND t.started_at IS NOT NULL
      AND t.ready_at>=t.started_at AND t.status IN ('ready','served')
  )
  SELECT jsonb_build_object('samples',count(*),
    'inside_window',count(*) FILTER(WHERE ready_at BETWEEN ready_from AND ready_by),
    'after_window',count(*) FILTER(WHERE ready_at>ready_by),
    'average_late_minutes',round(avg(extract(epoch FROM ready_at-ready_by)/60) FILTER(WHERE ready_at>ready_by),2),
    'timing_history_samples',count(*) FILTER(WHERE basis='measured')) INTO accuracy FROM measured;
  RETURN report||jsonb_build_object('kitchen_forecast_accuracy',accuracy);
END $$;

REVOKE ALL ON FUNCTION public.operations_measured_outcomes(uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.operations_measured_outcomes(uuid,integer) TO service_role;

COMMIT;
