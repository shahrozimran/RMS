BEGIN;

CREATE OR REPLACE FUNCTION public.floor_party_action(p_actor uuid,p_party uuid,p_action text,p_table integer DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE party public.floor_parties; current_session public.floor_sessions; target public.tables;
  held_at integer; new_session uuid; owner_ref uuid; seat_time timestamptz; can_move_any boolean; transferred uuid[]:='{}'; order_row public.orders;
BEGIN
  can_move_any:=public.floor_require_staff(p_actor);
  IF p_action IS NULL OR p_action NOT IN ('hold','unhold','seat','move','service','depart','cancel','no_show') THEN
    RAISE EXCEPTION 'Choose a valid floor action' USING ERRCODE='22023';
  END IF;
  SELECT * INTO party FROM public.floor_parties WHERE id=p_party FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Party not found' USING ERRCODE='P0002'; END IF;
  SELECT * INTO current_session FROM public.floor_sessions WHERE party_id=p_party AND departed_at IS NULL;
  SELECT table_id INTO held_at FROM public.floor_holds WHERE party_id=p_party;
  PERFORM 1 FROM public.tables WHERE id IN (current_session.table_id,held_at,p_table) ORDER BY id FOR UPDATE;

  IF p_action IN ('hold','seat','move') THEN
    SELECT * INTO target FROM public.tables WHERE id=p_table;
    IF NOT FOUND THEN RAISE EXCEPTION 'Choose a table' USING ERRCODE='P0002'; END IF;
    IF p_action IN ('seat','move') AND current_session.table_id=p_table THEN RETURN; END IF;
    IF p_action='hold' AND held_at=p_table THEN RETURN; END IF;
    IF (p_action='move' AND (party.status<>'seated' OR current_session.id IS NULL))
      OR (p_action<>'move' AND party.status<>'waiting') OR (held_at IS NOT NULL AND held_at<>p_table) THEN
      RAISE EXCEPTION 'This party changed. Refresh the floor and try again.' USING ERRCODE='40001';
    END IF;
    IF target.capacity IS NULL OR target.capacity<party.size THEN RAISE EXCEPTION 'There are not enough seats at this table' USING ERRCODE='22023'; END IF;
    IF (target.status<>'free' AND NOT (target.status='reserved' AND held_at IS NOT DISTINCT FROM p_table))
      OR EXISTS(SELECT 1 FROM public.floor_sessions WHERE table_id=p_table AND released_at IS NULL)
      OR EXISTS(SELECT 1 FROM public.orders WHERE table_id=p_table AND status IN ('draft','active','billed')) THEN
      RAISE EXCEPTION 'This table is no longer available' USING ERRCODE='40001';
    END IF;
    IF p_action='hold' THEN
      INSERT INTO public.floor_holds(table_id,party_id) VALUES(p_table,p_party);
      UPDATE public.tables SET status='reserved' WHERE id=p_table;
      INSERT INTO public.floor_events(party_id,table_id,actor_id,kind) VALUES(p_party,p_table,p_actor,'held');
      RETURN;
    END IF;
    IF p_action='move' THEN
      -- POS and checkout lock each order before its table. Fail and retry if
      -- either is working, instead of waiting with both tables locked here.
      FOR order_row IN SELECT * FROM public.orders WHERE table_id=current_session.table_id
        AND status IN ('draft','active','billed') ORDER BY id FOR UPDATE NOWAIT
      LOOP
        IF NOT can_move_any AND order_row.staff_id IS DISTINCT FROM p_actor THEN
          RAISE EXCEPTION 'Ask the order owner or an administrator to move this party' USING ERRCODE='42501';
        END IF;
        IF NOT EXISTS(SELECT 1 FROM public.floor_events
          WHERE session_id=current_session.id AND order_id=order_row.id AND kind IN ('order_linked','billed')) THEN
          RAISE EXCEPTION 'Check that every open order belongs to this visit before moving the party' USING ERRCODE='40001';
        END IF;
        IF EXISTS(SELECT 1 FROM public.guest_bill_plans WHERE order_id=order_row.id AND cancelled_at IS NULL) THEN
          RAISE EXCEPTION 'Finish split checkout before moving this party' USING ERRCODE='40001';
        END IF;
        transferred:=array_append(transferred,order_row.id);
      END LOOP;
      UPDATE public.orders SET table_id=p_table WHERE id=ANY(transferred);
      PERFORM public.floor_end_seating(current_session.id,p_actor,'moved');
    END IF;
    DELETE FROM public.floor_holds WHERE party_id=p_party;
    SELECT s.owner_id INTO owner_ref FROM public.floor_section_owners s JOIN public.users u ON u.id=s.owner_id AND u.status='active'
      WHERE s.section=target.section AND EXISTS(SELECT 1 FROM public.shifts WHERE staff_id=u.id AND clock_out IS NULL
        AND clock_in<=clock_timestamp() AND break_started_at IS NULL);
    INSERT INTO public.floor_sessions(party_id,table_id,table_number,owner_id) VALUES(p_party,p_table,target.table_number,COALESCE(owner_ref,p_actor))
      RETURNING id,seated_at INTO new_session,seat_time;
    UPDATE public.floor_parties SET status='seated',first_seated_at=COALESCE(first_seated_at,seat_time) WHERE id=p_party;
    UPDATE public.tables SET status='occupied' WHERE id=p_table;
    INSERT INTO public.floor_events(party_id,session_id,table_id,actor_id,kind) VALUES(p_party,new_session,p_table,p_actor,'seated');
    INSERT INTO public.floor_events(party_id,session_id,table_id,order_id,actor_id,kind)
      SELECT p_party,new_session,p_table,id,p_actor,CASE WHEN status='billed' THEN 'billed' ELSE 'order_linked' END
      FROM public.orders WHERE id=ANY(transferred) AND status IN ('active','billed');
    RETURN;
  END IF;

  IF p_action IN ('depart','service') THEN
    IF p_action='depart' AND party.status='departed' THEN RETURN; END IF;
    IF party.status<>'seated' OR current_session.id IS NULL THEN RAISE EXCEPTION 'This party is no longer seated' USING ERRCODE='40001'; END IF;
    IF p_action='service' THEN
      INSERT INTO public.floor_events(party_id,session_id,table_id,actor_id,kind)
        SELECT p_party,current_session.id,current_session.table_id,p_actor,'service'
        WHERE NOT EXISTS(SELECT 1 FROM public.floor_events WHERE session_id=current_session.id AND kind='service');
    ELSE
      PERFORM public.floor_end_seating(current_session.id,p_actor,'departed');
      UPDATE public.floor_parties SET status='departed',closed_at=clock_timestamp() WHERE id=p_party;
    END IF;
    RETURN;
  END IF;

  IF (p_action='cancel' AND party.status='cancelled') OR (p_action='no_show' AND party.status='no_show') THEN RETURN; END IF;
  IF party.status<>'waiting' THEN RAISE EXCEPTION 'Only waiting parties can be removed or unheld' USING ERRCODE='40001'; END IF;
  IF held_at IS NOT NULL THEN
    DELETE FROM public.floor_holds WHERE party_id=p_party;
    PERFORM public.refresh_table_occupancy(held_at);
    INSERT INTO public.floor_events(party_id,table_id,actor_id,kind) VALUES(p_party,held_at,p_actor,'hold_released');
  END IF;
  IF p_action IN ('cancel','no_show') THEN
    UPDATE public.floor_parties SET status=CASE WHEN p_action='cancel' THEN 'cancelled' ELSE 'no_show' END,closed_at=clock_timestamp() WHERE id=p_party;
    INSERT INTO public.floor_events(party_id,actor_id,kind) VALUES(p_party,p_actor,CASE WHEN p_action='cancel' THEN 'cancelled' ELSE 'no_show' END);
  END IF;
END $$;

COMMIT;
