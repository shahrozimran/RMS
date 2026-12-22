BEGIN;

ALTER TABLE public.operations_entity_versions DROP CONSTRAINT operations_entity_versions_entity_type_check;
ALTER TABLE public.operations_entity_versions ADD CONSTRAINT operations_entity_versions_entity_type_check
  CHECK(entity_type IN ('order','order_item','payment','ingredient','stock_movement','qr_request','table','shift','task',
  'kitchen_ticket','preparation_step','floor_party','floor_visit','supplier_offer','purchase','purchase_receipt','approved_action','action_outcome'));

CREATE FUNCTION public.ops_capture_domain() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE row_now jsonb; previous jsonb; safe jsonb; original jsonb; kind text; fields text[]; correlation uuid; entity_ref text;
BEGIN
  IF NOT COALESCE((SELECT enabled FROM public.operations_features WHERE key='event_capture'),false) THEN RETURN NULL; END IF;
  row_now:=CASE WHEN TG_OP='DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
  previous:=CASE WHEN TG_OP='UPDATE' THEN to_jsonb(OLD) ELSE '{}'::jsonb END;
  CASE TG_TABLE_NAME
    WHEN 'kitchen_tickets' THEN kind:='kitchen_ticket'; fields:=ARRAY['order_id','station_id','product_id','quantity','status','version','queued_at','started_at','ready_at','served_at','cancelled_at']; correlation:=(row_now->>'order_id')::uuid;
    WHEN 'kitchen_ticket_steps' THEN kind:='preparation_step'; fields:=ARRAY['ticket_id','position','status','started_at','completed_at']; correlation:=(row_now->>'ticket_id')::uuid;
    WHEN 'floor_parties' THEN kind:='floor_party'; fields:=ARRAY['size','status','arrived_at','first_seated_at','closed_at'];
    WHEN 'floor_sessions' THEN kind:='floor_visit'; fields:=ARRAY['party_id','table_id','seated_at','departed_at','end_reason','released_at']; correlation:=(row_now->>'party_id')::uuid;
    WHEN 'supplier_offers' THEN kind:='supplier_offer'; fields:=ARRAY['supplier_id','ingredient_id','units_per_pack','pack_price_cents','currency','lead_days','available','revision'];
    WHEN 'purchase_orders' THEN kind:='purchase'; fields:=ARRAY['supplier_id','status','currency','approved_at','expected_on','cancelled_at'];
    WHEN 'purchase_receipts' THEN kind:='purchase_receipt'; fields:=ARRAY['line_id','packs','stock_quantity','cost_per_stock_unit','recorded_at'];
    WHEN 'agent_action_requests' THEN kind:='approved_action'; fields:=ARRAY['run_id','task_id','task_version','status','expires_at','decided_at','completed_at']; correlation:=(row_now->>'task_id')::uuid;
    WHEN 'agent_action_outcomes' THEN kind:='action_outcome'; fields:=ARRAY['action_id','status','measured_at','task_finished_at','elapsed_seconds']; correlation:=(row_now->>'action_id')::uuid;
    ELSE RAISE EXCEPTION 'Unsupported operational event source' USING ERRCODE='22023';
  END CASE;
  SELECT COALESCE(jsonb_object_agg(key,value),'{}') INTO safe FROM jsonb_each(row_now) WHERE key=ANY(fields);
  SELECT COALESCE(jsonb_object_agg(key,value),'{}') INTO original FROM jsonb_each(previous) WHERE key=ANY(fields);
  IF TG_OP='UPDATE' AND safe=original THEN RETURN NULL; END IF;
  entity_ref:=CASE kind WHEN 'preparation_step' THEN concat(row_now->>'ticket_id',':',row_now->>'position')
    WHEN 'action_outcome' THEN row_now->>'action_id' ELSE row_now->>'id' END;
  PERFORM public.ops_emit_event(kind,entity_ref,kind||'.'||lower(TG_OP),
    safe||jsonb_build_object('deleted',TG_OP='DELETE'),gen_random_uuid()::text,NULL,NULL,correlation);
  RETURN NULL;
END $$;

DO $$ DECLARE target text; BEGIN
  FOREACH target IN ARRAY ARRAY['kitchen_tickets','kitchen_ticket_steps','floor_parties','floor_sessions',
    'supplier_offers','purchase_orders','purchase_receipts','agent_action_requests','agent_action_outcomes'] LOOP
    EXECUTE format('CREATE TRIGGER rms_capture_domain AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.ops_capture_domain()',target);
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.ops_capture_domain() FROM PUBLIC,anon,authenticated,service_role;

COMMIT;
