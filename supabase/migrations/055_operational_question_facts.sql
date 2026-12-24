BEGIN;

CREATE FUNCTION public.operational_question_facts(p_actor uuid,p_question text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE result jsonb; observed timestamptz:=statement_timestamp(); detail text;
BEGIN
  IF NOT public.assert_actor(p_actor,'settings','write') THEN
    RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501';
  END IF;
  result:=public.help_desk_question_facts(p_actor,p_question);

  IF p_question ~* '\m(kitchen|prep|preparing|dishes|cooking|queued)\M' THEN
    SELECT format('%s kitchen tickets are queued, %s are being prepared and %s are ready to serve.',
      count(*) FILTER (WHERE status='queued'),count(*) FILTER (WHERE status='preparing'),
      count(*) FILTER (WHERE status='ready')) INTO detail
    FROM public.kitchen_tickets WHERE status IN ('queued','preparing','ready');
    result:=result||jsonb_build_array(jsonb_build_object('id','F-kitchen-queue','kind','live',
      'title','Kitchen queue and ready tickets','excerpt',detail,'observedAt',observed));
  END IF;

  IF p_question ~* '\m(waitlist|parties|seating)\M' OR p_question ~* '\mwaiting (for a table|to be seated)\M' THEN
    SELECT format('%s parties are waiting to be seated (%s guests).',count(*),COALESCE(sum(size),0)) INTO detail
    FROM public.floor_parties WHERE status='waiting';
    result:=result||jsonb_build_array(jsonb_build_object('id','F-waitlist','kind','live',
      'title','Seating waitlist','excerpt',detail,'observedAt',observed));
  END IF;

  IF p_question ~* '\m(breaks?|clocked|coverage|on[ -]shift)\M' THEN
    SELECT format('%s active team members are clocked in and off break. %s are on break.',
      count(DISTINCT staff_id) FILTER (WHERE break_started_at IS NULL),
      count(DISTINCT staff_id) FILTER (WHERE break_started_at IS NOT NULL)) INTO detail
    FROM public.shifts s JOIN public.users u ON u.id=s.staff_id
    WHERE s.clock_out IS NULL AND s.clock_in<=observed AND u.status='active';
    result:=result||jsonb_build_array(jsonb_build_object('id','F-shift-coverage','kind','live',
      'title','Staff on shift and on break','excerpt',detail,'observedAt',observed));
  END IF;

  IF p_question ~* '\m(procurement|deliveries|inbound|purchases?|supplier)\M' THEN
    SELECT format('%s approved or partially received purchase orders are outstanding. %s are past the expected delivery date and %s have no expected date.',
      count(*), count(*) FILTER (WHERE expected_on<current_date),count(*) FILTER (WHERE expected_on IS NULL))
      INTO detail FROM public.purchase_orders WHERE status IN ('approved','partial');
    result:=result||jsonb_build_array(jsonb_build_object('id','F-inbound-purchases','kind','live',
      'title','Outstanding purchase deliveries','excerpt',detail,'observedAt',observed));
  END IF;

  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.operational_question_facts(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.operational_question_facts(uuid,text) TO service_role;

COMMIT;
