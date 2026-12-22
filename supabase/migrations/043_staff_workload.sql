BEGIN;

ALTER TABLE public.shifts ADD COLUMN recorded_break_seconds bigint NOT NULL DEFAULT 0 CHECK(recorded_break_seconds>=0);

CREATE FUNCTION public.staff_accumulate_break() RETURNS trigger
LANGUAGE plpgsql SET search_path=public,pg_temp AS $$
BEGIN
  IF OLD.break_started_at IS NOT NULL AND (NEW.break_started_at IS NULL OR NEW.clock_out IS NOT NULL) THEN
    NEW.recorded_break_seconds:=OLD.recorded_break_seconds+greatest(0,
      floor(extract(epoch FROM COALESCE(NEW.clock_out,clock_timestamp())-OLD.break_started_at))::bigint);
    NEW.break_started_at:=NULL;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER staff_accumulate_recorded_break BEFORE UPDATE OF break_started_at,clock_out ON public.shifts
  FOR EACH ROW EXECUTE FUNCTION public.staff_accumulate_break();

CREATE FUNCTION public.staff_workload_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE data jsonb:=public.staff_available_task_workspace(p_actor); observed timestamptz:=clock_timestamp();
BEGIN
  IF (data->>'admin')::boolean IS NOT TRUE THEN RETURN data; END IF;
  RETURN data||jsonb_build_object('workload',true,'team',COALESCE((
    SELECT jsonb_agg(entry.value||jsonb_build_object('open_minutes',work.minutes,'shift_seconds',
      floor(extract(epoch FROM observed-s.clock_in))::bigint,'break_seconds',s.recorded_break_seconds + COALESCE(
      greatest(0,floor(extract(epoch FROM observed-s.break_started_at))::bigint),0)) ORDER BY entry.ordinality)
    FROM jsonb_array_elements(data->'team') WITH ORDINALITY entry
    LEFT JOIN public.shifts s ON s.staff_id=(entry.value->>'id')::uuid AND s.clock_out IS NULL AND s.clock_in<=observed
    CROSS JOIN LATERAL (
      SELECT COALESCE(sum(estimated_minutes),0) AS minutes FROM public.operations_tasks
      WHERE assigned_to=(entry.value->>'id')::uuid AND status IN ('assigned','accepted','started')
    ) work
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.staff_accumulate_break(),public.staff_workload_workspace(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.staff_workload_workspace(uuid) TO service_role;

COMMIT;
