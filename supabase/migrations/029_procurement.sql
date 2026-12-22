BEGIN;

CREATE TABLE public.suppliers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 100),
  active boolean NOT NULL DEFAULT true
);
CREATE UNIQUE INDEX supplier_name_unique ON public.suppliers(lower(trim(name)));

CREATE TABLE public.supplier_offers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id),
  ingredient_id uuid NOT NULL REFERENCES public.ingredients(id),
  supplier_code text NOT NULL CHECK (length(trim(supplier_code)) BETWEEN 1 AND 60),
  stock_unit text NOT NULL,
  units_per_pack numeric(10,3) NOT NULL CHECK (units_per_pack>0),
  pack_price_cents bigint NOT NULL CHECK (pack_price_cents BETWEEN 1 AND 9999999999),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  min_packs integer NOT NULL CHECK (min_packs BETWEEN 1 AND 100000),
  pack_multiple integer NOT NULL CHECK (pack_multiple BETWEEN 1 AND 100000),
  lead_days integer CHECK (lead_days BETWEEN 0 AND 365),
  available boolean NOT NULL,
  effective_from date NOT NULL,
  effective_until date,
  revision bigint NOT NULL DEFAULT 1,
  UNIQUE(supplier_id,supplier_code),
  CHECK (effective_until IS NULL OR effective_until>=effective_from)
);
CREATE TABLE public.ingredient_reorder_policies (
  ingredient_id uuid PRIMARY KEY REFERENCES public.ingredients(id),
  preferred_offer uuid REFERENCES public.supplier_offers(id),
  safety_quantity numeric(10,3) NOT NULL CHECK (safety_quantity>=0),
  target_quantity numeric(10,3) NOT NULL CHECK (target_quantity>=safety_quantity),
  daily_demand numeric(10,3) NOT NULL CHECK (daily_demand>=0)
);
CREATE TABLE public.purchase_orders (
  id uuid PRIMARY KEY,
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','approved','partial','received','cancelled')),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  approved_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  approved_at timestamptz,
  expected_on date,
  cancelled_at timestamptz,
  cancellation_reason text CHECK (length(cancellation_reason)<=200),
  request jsonb NOT NULL
);
CREATE TABLE public.purchase_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_id uuid NOT NULL REFERENCES public.purchase_orders(id),
  offer_id uuid NOT NULL REFERENCES public.supplier_offers(id),
  offer_revision bigint NOT NULL,
  ingredient_id uuid NOT NULL REFERENCES public.ingredients(id),
  stock_unit text NOT NULL,
  units_per_pack numeric(10,3) NOT NULL CHECK (units_per_pack>0),
  pack_price_cents bigint NOT NULL CHECK (pack_price_cents>0),
  ordered_packs integer NOT NULL CHECK (ordered_packs BETWEEN 1 AND 100000),
  received_packs integer NOT NULL DEFAULT 0 CHECK (received_packs BETWEEN 0 AND ordered_packs),
  UNIQUE(purchase_id,offer_id)
);
CREATE TABLE public.purchase_receipts (
  id uuid PRIMARY KEY REFERENCES public.stock_transactions(id),
  line_id uuid NOT NULL REFERENCES public.purchase_lines(id),
  packs integer NOT NULL CHECK (packs>0),
  stock_quantity numeric(10,3) NOT NULL CHECK (stock_quantity>0),
  cost_per_stock_unit numeric(21,9) NOT NULL CHECK (cost_per_stock_unit>0),
  batch text CHECK (length(batch)<=60),
  expires_on date,
  note text CHECK (length(note)<=200),
  recorded_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX purchase_lines_inbound ON public.purchase_lines(ingredient_id,purchase_id);
CREATE INDEX purchase_receipts_history ON public.purchase_receipts(line_id,recorded_at DESC);
CREATE INDEX supplier_offers_ingredient ON public.supplier_offers(ingredient_id) WHERE available;

ALTER TABLE public.suppliers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_offers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ingredient_reorder_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.suppliers,public.supplier_offers,public.ingredient_reorder_policies,
  public.purchase_orders,public.purchase_lines,public.purchase_receipts FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.procurement_workspace(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  RETURN jsonb_build_object('suppliers',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY name) FROM public.suppliers s),'[]'),
    'offers',COALESCE((SELECT jsonb_agg(to_jsonb(o) ORDER BY supplier_code) FROM public.supplier_offers o),'[]'),
    'ingredients',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',id,'name',name,'unit',unit,'quantity',quantity_available) ORDER BY name)
       FROM public.ingredients),'[]'),
    'policies',COALESCE((SELECT jsonb_agg(to_jsonb(p) ORDER BY ingredient_id) FROM public.ingredient_reorder_policies p),'[]'),
    'purchases',COALESCE((SELECT jsonb_agg(to_jsonb(p)-'request' || jsonb_build_object('lines',
      (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.purchase_lines l WHERE l.purchase_id=p.id)) ORDER BY p.created_at DESC)
      FROM (SELECT * FROM public.purchase_orders ORDER BY created_at DESC,id LIMIT 100) p),'[]'),
    'receipts',COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.recorded_at DESC)
      FROM (SELECT * FROM public.purchase_receipts ORDER BY recorded_at DESC,id LIMIT 100) r),'[]'),
    'suggestions',COALESCE((WITH inbound AS (
      SELECT l.ingredient_id,sum((l.ordered_packs-l.received_packs)*l.units_per_pack) AS units
      FROM public.purchase_lines l JOIN public.purchase_orders p ON p.id=l.purchase_id
      WHERE p.status IN ('approved','partial') GROUP BY l.ingredient_id
    ), available AS (
      SELECT i.id,i.name,i.unit,i.quantity_available,COALESCE(b.units,0) AS inbound,o.id AS offer_id,o.min_packs,o.pack_multiple,
        o.units_per_pack,o.lead_days,COALESCE(p.daily_demand,0) AS daily_demand,
        COALESCE(p.safety_quantity,i.reorder_threshold) AS safety,COALESCE(p.target_quantity,i.reorder_threshold) AS target
      FROM public.ingredients i LEFT JOIN public.ingredient_reorder_policies p ON p.ingredient_id=i.id
      LEFT JOIN inbound b ON b.ingredient_id=i.id LEFT JOIN LATERAL (
        SELECT o.* FROM public.supplier_offers o JOIN public.suppliers s ON s.id=o.supplier_id AND s.active
        WHERE o.ingredient_id=i.id AND o.stock_unit=i.unit AND o.available AND current_date>=o.effective_from
          AND (o.effective_until IS NULL OR current_date<=o.effective_until)
        ORDER BY (o.id=p.preferred_offer) DESC NULLS LAST,o.lead_days NULLS LAST,o.currency,o.pack_price_cents/o.units_per_pack,o.id LIMIT 1
      ) o ON true
    ), demand AS (
      SELECT *, GREATEST(0,target+daily_demand*COALESCE(lead_days,0)-quantity_available-inbound) AS shortage
      FROM available WHERE quantity_available+inbound<=safety+daily_demand*COALESCE(lead_days,0)
    ) SELECT jsonb_agg(jsonb_build_object('ingredient_id',id,'name',name,'unit',unit,'quantity',quantity_available,'inbound',inbound,
      'offer_id',offer_id,'lead_days',lead_days,'packs',CASE WHEN offer_id IS NOT NULL THEN
        ceil(GREATEST(min_packs,shortage/units_per_pack)/pack_multiple)*pack_multiple END) ORDER BY shortage DESC,name)
      FROM demand WHERE shortage>0),'[]'));
END $$;

CREATE FUNCTION public.procurement_change(p_actor uuid,p_input jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE action text:=p_input->>'action'; result uuid; supplier public.suppliers; stock public.ingredients; offer public.supplier_offers;
  purchase public.purchase_orders; line public.purchase_lines; prior public.purchase_receipts; item record;
  packs integer; units numeric; price bigint; currency_code text; offer_version bigint; note text; batch text; expiry date;
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501'; END IF;
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid purchase action' USING ERRCODE='22023'; END IF;
  CASE action
    WHEN 'supplier' THEN
      INSERT INTO public.suppliers(id,name,active) VALUES(COALESCE((p_input->>'id')::uuid,gen_random_uuid()),trim(p_input->>'name'),COALESCE((p_input->>'active')::boolean,true))
      ON CONFLICT(id) DO UPDATE SET name=excluded.name,active=excluded.active RETURNING id INTO result;
    WHEN 'offer' THEN
      SELECT * INTO stock FROM public.ingredients WHERE id=(p_input->>'ingredient_id')::uuid FOR SHARE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Ingredient not found' USING ERRCODE='P0002'; END IF;
      result:=COALESCE((p_input->>'id')::uuid,gen_random_uuid());
      offer_version:=(p_input->>'revision')::bigint;
      units:=(p_input->>'units_per_pack')::numeric;
      IF units IS NULL OR units<>round(units,3) OR (stock.unit='pcs' AND units<>trunc(units)) THEN RAISE EXCEPTION 'Enter a pack size in the ingredient stock unit' USING ERRCODE='22023'; END IF;
      INSERT INTO public.supplier_offers(id,supplier_id,ingredient_id,supplier_code,stock_unit,units_per_pack,pack_price_cents,currency,
        min_packs,pack_multiple,lead_days,available,effective_from,effective_until)
      VALUES(result,(p_input->>'supplier_id')::uuid,stock.id,trim(p_input->>'supplier_code'),stock.unit,units,
        (p_input->>'pack_price_cents')::bigint,p_input->>'currency',(p_input->>'min_packs')::integer,(p_input->>'pack_multiple')::integer,
        (p_input->>'lead_days')::integer,COALESCE((p_input->>'available')::boolean,true),COALESCE((p_input->>'effective_from')::date,current_date),(p_input->>'effective_until')::date)
      ON CONFLICT(id) DO UPDATE SET supplier_code=excluded.supplier_code,stock_unit=excluded.stock_unit,units_per_pack=excluded.units_per_pack,
        pack_price_cents=excluded.pack_price_cents,currency=excluded.currency,min_packs=excluded.min_packs,pack_multiple=excluded.pack_multiple,
        lead_days=excluded.lead_days,available=excluded.available,effective_from=excluded.effective_from,effective_until=excluded.effective_until,
        revision=supplier_offers.revision+1
      WHERE supplier_offers.revision=offer_version AND supplier_offers.supplier_id=excluded.supplier_id AND supplier_offers.ingredient_id=excluded.ingredient_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'The catalog entry changed. Refresh it first.' USING ERRCODE='40001'; END IF;
    WHEN 'policy' THEN
      result:=(p_input->>'ingredient_id')::uuid;
      IF p_input->>'preferred_offer' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.supplier_offers WHERE id=(p_input->>'preferred_offer')::uuid AND ingredient_id=result) THEN
        RAISE EXCEPTION 'Choose an offer for this ingredient' USING ERRCODE='22023';
      END IF;
      INSERT INTO public.ingredient_reorder_policies VALUES(result,(p_input->>'preferred_offer')::uuid,(p_input->>'safety_quantity')::numeric,
         (p_input->>'target_quantity')::numeric,(p_input->>'daily_demand')::numeric)
      ON CONFLICT(ingredient_id) DO UPDATE SET preferred_offer=excluded.preferred_offer,safety_quantity=excluded.safety_quantity,
        target_quantity=excluded.target_quantity,daily_demand=excluded.daily_demand;
    WHEN 'draft' THEN
      result:=(p_input->>'id')::uuid;
      IF result IS NULL OR jsonb_typeof(p_input->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_input->'lines') NOT BETWEEN 1 AND 50 THEN
        RAISE EXCEPTION 'Choose 1–50 catalog entries' USING ERRCODE='22023'; END IF;
      SELECT * INTO supplier FROM public.suppliers WHERE id=(p_input->>'supplier_id')::uuid FOR SHARE;
      IF NOT FOUND OR NOT supplier.active THEN RAISE EXCEPTION 'Supplier is unavailable' USING ERRCODE='22023'; END IF;
      PERFORM pg_advisory_xact_lock(hashtextextended('purchase-draft:'||result,0));
      SELECT * INTO purchase FROM public.purchase_orders WHERE id=result;
      IF FOUND THEN
        IF purchase.created_by=p_actor AND purchase.request=p_input THEN RETURN result; END IF;
        RAISE EXCEPTION 'This purchase request already exists' USING ERRCODE='23505';
      END IF;
      FOR item IN SELECT * FROM jsonb_to_recordset(p_input->'lines') AS x(offer_id uuid,packs integer) ORDER BY offer_id LOOP
        SELECT * INTO offer FROM public.supplier_offers WHERE id=item.offer_id AND supplier_id=supplier.id FOR SHARE;
        IF NOT FOUND OR NOT offer.available OR current_date<offer.effective_from OR current_date>offer.effective_until
          OR item.packs IS NULL OR item.packs NOT BETWEEN offer.min_packs AND 100000 OR mod(item.packs,offer.pack_multiple)<>0
          OR (currency_code IS NOT NULL AND currency_code<>offer.currency) THEN
          RAISE EXCEPTION 'Check pack size, minimum, availability and currency' USING ERRCODE='22023'; END IF;
        currency_code:=offer.currency;
        INSERT INTO public.purchase_orders(id,supplier_id,currency,created_by,request) VALUES(result,supplier.id,currency_code,p_actor,p_input)
          ON CONFLICT(id) DO NOTHING;
        INSERT INTO public.purchase_lines(purchase_id,offer_id,offer_revision,ingredient_id,stock_unit,units_per_pack,pack_price_cents,ordered_packs)
          VALUES(result,offer.id,offer.revision,offer.ingredient_id,offer.stock_unit,offer.units_per_pack,offer.pack_price_cents,item.packs);
      END LOOP;
    WHEN 'approve','cancel','receive' THEN
      SELECT * INTO purchase FROM public.purchase_orders WHERE id=(p_input->>'purchase_id')::uuid FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found' USING ERRCODE='P0002'; END IF;
      result:=purchase.id;
      IF action='approve' THEN
        IF purchase.status='approved' THEN RETURN result; END IF;
        IF purchase.status<>'draft' THEN RAISE EXCEPTION 'Only a draft can be approved' USING ERRCODE='40001'; END IF;
        SELECT * INTO supplier FROM public.suppliers WHERE id=purchase.supplier_id FOR SHARE;
        PERFORM 1 FROM public.supplier_offers WHERE id IN (SELECT offer_id FROM public.purchase_lines WHERE purchase_id=purchase.id) ORDER BY id FOR SHARE;
        IF NOT supplier.active OR EXISTS(SELECT 1 FROM public.purchase_lines l JOIN public.supplier_offers o ON o.id=l.offer_id
          WHERE l.purchase_id=purchase.id AND (l.offer_revision<>o.revision OR NOT o.available OR current_date<o.effective_from OR current_date>o.effective_until)) THEN
          RAISE EXCEPTION 'Supplier terms changed. Create a new draft for approval.' USING ERRCODE='40001'; END IF;
        UPDATE public.purchase_orders SET status='approved',approved_by=p_actor,approved_at=clock_timestamp(),
          expected_on=(SELECT CASE WHEN count(o.lead_days)=count(*) THEN current_date+max(o.lead_days) END
            FROM public.purchase_lines l JOIN public.supplier_offers o ON o.id=l.offer_id WHERE l.purchase_id=purchase.id) WHERE id=purchase.id;
      ELSIF action='cancel' THEN
        IF purchase.status='cancelled' THEN RETURN result; END IF;
        note:=nullif(trim(p_input->>'note'),'');
        IF purchase.status='received' OR note IS NULL OR length(note)>200 THEN
          RAISE EXCEPTION 'Enter a reason to cancel the remaining purchase' USING ERRCODE='22023'; END IF;
        UPDATE public.purchase_orders SET status='cancelled',cancelled_at=clock_timestamp(),cancellation_reason=note WHERE id=purchase.id;
      ELSE
        result:=(p_input->>'id')::uuid; packs:=(p_input->>'packs')::integer; note:=nullif(trim(p_input->>'note'),'');
        batch:=nullif(trim(p_input->>'batch'),''); expiry:=(p_input->>'expires_on')::date;
        SELECT * INTO line FROM public.purchase_lines WHERE id=(p_input->>'line_id')::uuid AND purchase_id=purchase.id;
        IF NOT FOUND THEN RAISE EXCEPTION 'Purchase line not found' USING ERRCODE='P0002'; END IF;
        SELECT * INTO prior FROM public.purchase_receipts WHERE id=result;
        IF FOUND THEN
          IF (prior.line_id,prior.packs,prior.recorded_by,prior.note,prior.batch,prior.expires_on) IS NOT DISTINCT FROM
             (line.id,packs,p_actor,note,batch,expiry) THEN RETURN result; END IF;
          RAISE EXCEPTION 'This delivery reference was already recorded' USING ERRCODE='23505';
        END IF;
        IF purchase.status NOT IN ('approved','partial') THEN RAISE EXCEPTION 'Approve this purchase before receiving stock' USING ERRCODE='40001'; END IF;
        IF result IS NULL OR packs IS NULL OR packs NOT BETWEEN 1 AND line.ordered_packs-line.received_packs OR length(note)>200
          OR length(batch)>60 OR expiry<current_date THEN RAISE EXCEPTION 'Check delivery quantity, expiry and notes' USING ERRCODE='22023'; END IF;
        SELECT * INTO stock FROM public.ingredients WHERE id=line.ingredient_id FOR UPDATE;
        units:=packs*line.units_per_pack; price:=line.pack_price_cents;
        IF stock.unit<>line.stock_unit OR stock.quantity_available+units>9999999.999 OR units>9999999.999 THEN
          RAISE EXCEPTION 'Confirm the stock unit and count before receiving this delivery' USING ERRCODE='40001'; END IF;
        INSERT INTO public.stock_transactions(id,ingredient_id,type,quantity,reference_id,performed_by,notes)
          VALUES(result,stock.id,'top_up',units,purchase.id,p_actor,'Supplier delivery');
        INSERT INTO public.purchase_receipts(id,line_id,packs,stock_quantity,cost_per_stock_unit,batch,expires_on,note,recorded_by)
          VALUES(result,line.id,packs,units,price/(100.0*line.units_per_pack),batch,expiry,note,p_actor);
        UPDATE public.ingredients SET quantity_available=quantity_available+units,
          cost_per_unit=CASE WHEN purchase.currency=COALESCE((SELECT value->>'code' FROM public.system_settings WHERE key='currency'),'USD') THEN
            round((COALESCE(cost_per_unit,price/(100.0*line.units_per_pack))*quantity_available+packs*price/100.0)/(quantity_available+units),2)
            ELSE cost_per_unit END WHERE id=stock.id;
        UPDATE public.purchase_lines SET received_packs=received_packs+packs WHERE id=line.id;
        UPDATE public.purchase_orders SET status=CASE WHEN EXISTS(SELECT 1 FROM public.purchase_lines
          WHERE purchase_id=purchase.id AND received_packs<ordered_packs) THEN 'partial' ELSE 'received' END WHERE id=purchase.id;
      END IF;
    ELSE RAISE EXCEPTION 'Invalid purchase action' USING ERRCODE='22023';
  END CASE;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_actor,'PROCUREMENT_'||upper(action),'procurement',result::text,jsonb_build_object('purchase_id',p_input->>'purchase_id'));
  RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.procurement_workspace(uuid),public.procurement_change(uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.procurement_workspace(uuid),public.procurement_change(uuid,jsonb) TO service_role;
UPDATE public.operations_features SET enabled=true,ready=true,updated_at=clock_timestamp() WHERE key='procurement';

COMMIT;
