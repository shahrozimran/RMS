BEGIN;

ALTER TABLE public.orders ADD COLUMN bill_version bigint NOT NULL DEFAULT 1;

CREATE TABLE public.guest_bill_plans (
  id uuid PRIMARY KEY,
  order_id uuid NOT NULL REFERENCES public.orders(id),
  created_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  mode text NOT NULL CHECK (mode IN ('equal','items')),
  request jsonb NOT NULL,
  source_version bigint NOT NULL,
  discount_id uuid REFERENCES public.discounts(id) ON DELETE SET NULL,
  subtotal_cents bigint NOT NULL CHECK (subtotal_cents>=0),
  tax_cents bigint NOT NULL CHECK (tax_cents>=0),
  service_cents bigint NOT NULL CHECK (service_cents>=0),
  discount_cents bigint NOT NULL CHECK (discount_cents BETWEEN 0 AND subtotal_cents+tax_cents+service_cents),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  cancelled_at timestamptz
);
CREATE UNIQUE INDEX active_guest_bill_plan ON public.guest_bill_plans(order_id) WHERE cancelled_at IS NULL;

CREATE TABLE public.guest_bills (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  plan_id uuid NOT NULL REFERENCES public.guest_bill_plans(id),
  position integer NOT NULL CHECK (position BETWEEN 1 AND 12),
  items jsonb NOT NULL CHECK (jsonb_typeof(items)='array'),
  subtotal_cents bigint NOT NULL CHECK (subtotal_cents>=0),
  tax_cents bigint NOT NULL CHECK (tax_cents>=0),
  service_cents bigint NOT NULL CHECK (service_cents>=0),
  discount_cents bigint NOT NULL CHECK (discount_cents BETWEEN 0 AND subtotal_cents+tax_cents+service_cents),
  due_cents bigint GENERATED ALWAYS AS (subtotal_cents+tax_cents+service_cents-discount_cents) STORED,
  paid_at timestamptz,
  paid_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  payment_key uuid,
  payment_request jsonb,
  UNIQUE(plan_id,position),
  UNIQUE(plan_id,payment_key)
);
ALTER TABLE public.payments ADD COLUMN guest_bill_id uuid REFERENCES public.guest_bills(id);
CREATE INDEX payments_guest_bill_idx ON public.payments(guest_bill_id) WHERE guest_bill_id IS NOT NULL;
ALTER TABLE public.guest_bill_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.guest_bills ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.guest_bill_plans,public.guest_bills FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.advance_bill_version() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE plan public.guest_bill_plans;
BEGIN
  NEW.bill_version:=OLD.bill_version;
  IF NEW IS NOT DISTINCT FROM OLD THEN RETURN NEW; END IF;
  IF (NEW.subtotal,NEW.tax_amount,NEW.service_charge,NEW.total,NEW.discount_amount,NEW.status,NEW.table_id,NEW.order_type)
    IS DISTINCT FROM (OLD.subtotal,OLD.tax_amount,OLD.service_charge,OLD.total,OLD.discount_amount,OLD.status,OLD.table_id,OLD.order_type)
    OR NEW.updated_at IS DISTINCT FROM OLD.updated_at THEN
    NEW.bill_version:=OLD.bill_version+1;
  END IF;
  SELECT * INTO plan FROM public.guest_bill_plans WHERE order_id=OLD.id AND cancelled_at IS NULL;
  IF FOUND THEN
    IF (NEW.subtotal,NEW.tax_amount,NEW.service_charge,NEW.table_id,NEW.order_type)
       IS DISTINCT FROM (OLD.subtotal,OLD.tax_amount,OLD.service_charge,OLD.table_id,OLD.order_type) THEN
      RAISE EXCEPTION 'Cancel the unpaid split before changing the order' USING ERRCODE='40001';
    END IF;
    IF OLD.status<>'paid' AND NEW.status='paid' THEN
      IF EXISTS(SELECT 1 FROM public.guest_bills WHERE plan_id=plan.id AND paid_at IS NULL)
        OR ((NEW.total+NEW.discount_amount)*100,NEW.discount_amount*100) IS DISTINCT FROM
          (plan.subtotal_cents+plan.tax_cents+plan.service_cents,plan.discount_cents) THEN
        RAISE EXCEPTION 'Settle all guest bills using the split checkout' USING ERRCODE='40001';
      END IF;
    ELSIF (NEW.total,NEW.discount_amount) IS DISTINCT FROM (OLD.total,OLD.discount_amount) THEN
      RAISE EXCEPTION 'The split bill totals are fixed' USING ERRCODE='40001';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER zz_advance_bill_version BEFORE UPDATE ON public.orders FOR EACH ROW EXECUTE FUNCTION public.advance_bill_version();

CREATE FUNCTION public.guard_guest_bill_items() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  IF EXISTS(SELECT 1 FROM public.guest_bill_plans WHERE order_id IN (OLD.order_id,NEW.order_id) AND cancelled_at IS NULL) THEN
    RAISE EXCEPTION 'Cancel the unpaid split before changing items' USING ERRCODE='40001';
  END IF;
  RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER guard_guest_bill_items BEFORE INSERT OR UPDATE OR DELETE ON public.order_items
FOR EACH ROW EXECUTE FUNCTION public.guard_guest_bill_items();

CREATE FUNCTION public.guest_bill_order(p_actor uuid,p_order uuid,p_lock boolean DEFAULT false) RETURNS public.orders
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE o public.orders; admin boolean;
BEGIN
  admin:=public.assert_actor(p_actor,'orders','write');
  IF p_lock THEN SELECT * INTO o FROM public.orders WHERE id=p_order FOR UPDATE;
  ELSE SELECT * INTO o FROM public.orders WHERE id=p_order;
  END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found' USING ERRCODE='P0002'; END IF;
  IF NOT admin AND o.staff_id IS DISTINCT FROM p_actor THEN RAISE EXCEPTION 'Forbidden' USING ERRCODE='42501'; END IF;
  RETURN o;
END $$;

CREATE FUNCTION public.guest_bill_view(p_actor uuid,p_order uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE o public.orders; plan public.guest_bill_plans;
BEGIN
  o:=public.guest_bill_order(p_actor,p_order);
  SELECT * INTO plan FROM public.guest_bill_plans WHERE order_id=o.id AND cancelled_at IS NULL;
  RETURN jsonb_build_object('version',o.bill_version,'order_status',o.status,'plan',CASE WHEN plan.id IS NOT NULL THEN
    jsonb_build_object('id',plan.id,'mode',plan.mode,'bills',COALESCE((SELECT jsonb_agg(
      jsonb_build_object('id',b.id,'position',b.position,'items',b.items,'subtotal_cents',b.subtotal_cents,
        'tax_cents',b.tax_cents,'service_cents',b.service_cents,'discount_cents',b.discount_cents,'due_cents',b.due_cents,
        'paid_at',b.paid_at,'payments',COALESCE((SELECT jsonb_agg(jsonb_build_object('method',p.method,'amount',p.amount,
          'cash_tendered',p.cash_tendered,'change_given',p.change_given,'transaction_ref',p.transaction_ref,'status',p.status)
          ORDER BY p.paid_at,p.id) FROM public.payments p WHERE p.guest_bill_id=b.id),'[]'::jsonb))
      ORDER BY b.position) FROM public.guest_bills b WHERE b.plan_id=plan.id),'[]'::jsonb)) END);
END $$;

CREATE FUNCTION public.create_guest_bill_plan(p_actor uuid,p_order uuid,p_id uuid,p_version bigint,p_mode text,
  p_count integer,p_items jsonb,p_code text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE o public.orders; plan public.guest_bill_plans; d public.discounts; snapshot jsonb;
  promo_code text:=nullif(upper(trim(p_code)),''); item_count integer; sub bigint; tax bigint; service bigint; discount bigint:=0;
BEGIN
  o:=public.guest_bill_order(p_actor,p_order,true);
  IF p_id IS NULL OR p_mode IS NULL OR p_mode NOT IN ('equal','items') OR p_count IS NULL OR p_count NOT BETWEEN 2 AND 12
    OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items)>1200 OR length(promo_code)>30
    OR (p_mode='equal' AND p_items<>'[]'::jsonb) THEN
    RAISE EXCEPTION 'Invalid guest bill setup' USING ERRCODE='22023';
  END IF;
  snapshot:=jsonb_build_object('version',p_version,'mode',p_mode,'count',p_count,'items',p_items,'code',promo_code);
  SELECT * INTO plan FROM public.guest_bill_plans WHERE order_id=o.id AND cancelled_at IS NULL;
  IF FOUND THEN
    IF plan.id=p_id AND plan.request=snapshot THEN RETURN public.guest_bill_view(p_actor,p_order); END IF;
    RAISE EXCEPTION 'This order already has guest bills' USING ERRCODE='40001';
  END IF;
  IF o.bill_version IS DISTINCT FROM p_version OR o.status NOT IN ('active','billed') OR o.discount_amount<>0
     OR EXISTS(SELECT 1 FROM public.payments WHERE order_id=o.id AND status='completed') THEN
    RAISE EXCEPTION 'The order changed or is already closed. Reload the bill.' USING ERRCODE='40001';
  END IF;
  SELECT count(*)::int INTO item_count FROM public.order_items WHERE order_id=o.id;
  IF item_count=0 THEN RAISE EXCEPTION 'Add items before splitting the bill' USING ERRCODE='22023'; END IF;
  IF p_mode='items' AND (
    EXISTS(SELECT 1 FROM jsonb_to_recordset(p_items) AS v(item_id uuid,guest integer,quantity integer)
      LEFT JOIN public.order_items i ON i.id=v.item_id AND i.order_id=o.id
      WHERE i.id IS NULL OR guest IS NULL OR guest NOT BETWEEN 1 AND p_count OR v.quantity IS NULL OR v.quantity NOT BETWEEN 1 AND i.quantity)
    OR EXISTS(SELECT 1 FROM jsonb_to_recordset(p_items) AS v(item_id uuid,guest integer,quantity integer)
      GROUP BY item_id,guest HAVING count(*)>1)
    OR EXISTS(SELECT 1 FROM public.order_items i WHERE i.order_id=o.id AND i.quantity IS DISTINCT FROM
      (SELECT sum(v.quantity) FROM jsonb_to_recordset(p_items) AS v(item_id uuid,guest integer,quantity integer) WHERE v.item_id=i.id))
    OR (SELECT count(DISTINCT guest) FROM jsonb_to_recordset(p_items) AS v(guest integer))<>p_count
  ) THEN
    RAISE EXCEPTION 'Assign every item quantity once and give each guest at least one item' USING ERRCODE='22023';
  END IF;

  sub:=o.subtotal*100; tax:=o.tax_amount*100; service:=o.service_charge*100;
  IF promo_code IS NOT NULL THEN
    SELECT * INTO d FROM public.discounts WHERE code=promo_code FOR UPDATE;
    IF NOT FOUND OR NOT d.is_active OR (d.expires_at IS NOT NULL AND d.expires_at<=now())
      OR (d.max_uses IS NOT NULL AND d.times_used>=d.max_uses) OR o.subtotal<d.min_order_amount
      OR (d.type='percentage' AND d.value>100) THEN
      RAISE EXCEPTION 'Discount is invalid, expired, exhausted or below its minimum' USING ERRCODE='22023';
    END IF;
    discount:=LEAST(sub+tax+service,round(CASE WHEN d.type='percentage' THEN o.subtotal*d.value ELSE d.value*100 END));
    UPDATE public.discounts SET times_used=times_used+1 WHERE id=d.id;
  END IF;
  INSERT INTO public.guest_bill_plans(id,order_id,created_by,mode,request,source_version,discount_id,subtotal_cents,tax_cents,service_cents,discount_cents)
  VALUES(p_id,p_order,p_actor,p_mode,snapshot,p_version,d.id,sub,tax,service,discount);

  IF p_mode='equal' THEN
    -- Assign successive cents round-robin across guests. Discounts remove the last cents
    -- from the same sequence, so the final amounts differ by at most one cent.
    INSERT INTO public.guest_bills(plan_id,position,items,subtotal_cents,tax_cents,service_cents,discount_cents)
    SELECT p_id,n,'[]'::jsonb,
      (sub+p_count-n)/p_count,
      (sub+tax+p_count-n)/p_count-(sub+p_count-n)/p_count,
      (sub+tax+service+p_count-n)/p_count-(sub+tax+p_count-n)/p_count,
      (sub+tax+service+p_count-n)/p_count-(sub+tax+service-discount+p_count-n)/p_count
    FROM generate_series(1,p_count) n;
  ELSE
  WITH line_shares AS (
    SELECT v.guest,v.quantity,i.id,COALESCE(product.name,'Menu item') AS name,i.variant_label,
      i.subtotal*100 AS line_sub,i.tax_amount*100 AS line_tax,i.quantity AS line_quantity,
      sum(v.quantity) OVER(PARTITION BY i.id ORDER BY v.guest) AS cumulative
    FROM jsonb_to_recordset(p_items) AS v(item_id uuid,guest integer,quantity integer)
    JOIN public.order_items i ON i.id=v.item_id AND i.order_id=o.id
    LEFT JOIN public.products product ON product.id=i.product_id
  ), base AS (
    SELECT n,sum(round(line_sub*cumulative/line_quantity)-round(line_sub*(cumulative-quantity)/line_quantity)) AS part_sub,
      sum(round(line_tax*cumulative/line_quantity)-round(line_tax*(cumulative-quantity)/line_quantity)) AS part_tax,
      COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name,'variant_label',variant_label,'quantity',quantity) ORDER BY id)
        FILTER(WHERE id IS NOT NULL),'[]'::jsonb) AS items
    FROM generate_series(1,p_count) n LEFT JOIN line_shares ON guest=n GROUP BY n
  ), weights AS (
    SELECT *, CASE WHEN sub>0 THEN part_sub ELSE 1 END AS weight,
      CASE WHEN sub>0 THEN sub ELSE p_count END AS total_weight FROM base
  ), service_shares AS (
    SELECT *, sum(weight) OVER(ORDER BY n) AS cumulative_weight FROM weights
  ), gross AS (
    SELECT *, round(service*cumulative_weight/total_weight)-round(service*(cumulative_weight-weight)/total_weight) AS part_service
    FROM service_shares
  ), totals AS (
    SELECT *,part_sub+part_tax+part_service AS part_gross,
      sum(part_sub+part_tax+part_service) OVER(ORDER BY n) AS cumulative_gross FROM gross
  )
  INSERT INTO public.guest_bills(plan_id,position,items,subtotal_cents,tax_cents,service_cents,discount_cents)
  SELECT p_id,n,items,part_sub,part_tax,part_service,CASE WHEN sub+tax+service=0 THEN 0 ELSE
    round(discount*cumulative_gross/(sub+tax+service))-round(discount*(cumulative_gross-part_gross)/(sub+tax+service)) END
  FROM totals ORDER BY n;
  END IF;
  IF (SELECT (sum(subtotal_cents),sum(tax_cents),sum(service_cents),sum(discount_cents)) FROM public.guest_bills WHERE plan_id=p_id)
      IS DISTINCT FROM (sub::numeric,tax::numeric,service::numeric,discount::numeric) THEN
    RAISE EXCEPTION 'The stored check does not match its line totals' USING ERRCODE='40001';
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_actor,'SPLIT_BILL','order',o.id::text,jsonb_build_object('plan_id',p_id,'guests',p_count));
  RETURN public.guest_bill_view(p_actor,p_order);
END $$;

CREATE FUNCTION public.cancel_guest_bill_plan(p_actor uuid,p_order uuid,p_plan uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE o public.orders; plan public.guest_bill_plans;
BEGIN
  o:=public.guest_bill_order(p_actor,p_order,true);
  SELECT * INTO plan FROM public.guest_bill_plans WHERE id=p_plan AND order_id=o.id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Guest bill split not found' USING ERRCODE='P0002'; END IF;
  IF plan.cancelled_at IS NOT NULL THEN RETURN public.guest_bill_view(p_actor,p_order); END IF;
  IF EXISTS(SELECT 1 FROM public.guest_bills WHERE plan_id=plan.id AND paid_at IS NOT NULL) THEN
    RAISE EXCEPTION 'A guest bill was already settled. Ask a manager about a refund.' USING ERRCODE='40001';
  END IF;
  UPDATE public.guest_bill_plans SET cancelled_at=clock_timestamp() WHERE id=plan.id;
  UPDATE public.discounts SET times_used=GREATEST(0,times_used-1) WHERE id=plan.discount_id;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_actor,'CANCEL_BILL_SPLIT','order',o.id::text,jsonb_build_object('plan_id',p_plan));
  RETURN public.guest_bill_view(p_actor,p_order);
END $$;

CREATE FUNCTION public.settle_guest_bill(p_actor uuid,p_order uuid,p_bill uuid,p_key uuid,p_payments jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE o public.orders; b public.guest_bills; plan public.guest_bill_plans;
  p jsonb; methods jsonb; legacy_items jsonb; amount numeric; tender numeric; paid numeric:=0; due numeric;
BEGIN
  o:=public.guest_bill_order(p_actor,p_order,true);
  SELECT * INTO plan FROM public.guest_bill_plans WHERE order_id=o.id AND cancelled_at IS NULL;
  SELECT * INTO b FROM public.guest_bills WHERE id=p_bill AND plan_id=plan.id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Guest bill not found' USING ERRCODE='P0002'; END IF;
  IF p_key IS NULL OR jsonb_typeof(p_payments) IS DISTINCT FROM 'array' OR jsonb_array_length(p_payments)>10 THEN
    RAISE EXCEPTION 'Invalid payment allocations' USING ERRCODE='22023';
  END IF;
  IF b.paid_at IS NOT NULL THEN
    IF b.paid_by=p_actor AND b.payment_key=p_key AND b.payment_request=p_payments THEN RETURN public.guest_bill_view(p_actor,p_order); END IF;
    RAISE EXCEPTION 'This guest bill was already settled' USING ERRCODE='40001';
  END IF;
  IF o.status NOT IN ('active','billed') THEN RAISE EXCEPTION 'Order is already closed' USING ERRCODE='40001'; END IF;
  due:=b.due_cents/100.0;
  SELECT value INTO methods FROM public.system_settings WHERE key='payment_methods';
  FOR p IN SELECT value FROM jsonb_array_elements(p_payments) LOOP
    IF p->>'method' NOT IN ('cash','card','upi','wallet','bank_transfer') OR COALESCE(methods->>(p->>'method'),'false')<>'true' THEN
      RAISE EXCEPTION 'Payment method is disabled' USING ERRCODE='22023';
    END IF;
    IF jsonb_typeof(p->'amount') IS DISTINCT FROM 'number' OR (p ? 'cash_tendered' AND jsonb_typeof(p->'cash_tendered') NOT IN ('number','null')) THEN
      RAISE EXCEPTION 'Invalid payment amount' USING ERRCODE='22023';
    END IF;
    amount:=(p->>'amount')::numeric; tender:=(p->>'cash_tendered')::numeric;
    IF amount<=0 OR amount<>round(amount,2) OR amount>99999999
      OR (p->>'method'='cash' AND (tender IS NULL OR tender<amount OR tender<>round(tender,2) OR tender>99999999))
      OR length(COALESCE(p->>'transaction_ref',''))>100 THEN
      RAISE EXCEPTION 'Check the payment amount, cash received and reference' USING ERRCODE='22023';
    END IF;
    paid:=paid+amount;
  END LOOP;
  IF paid<>due THEN RAISE EXCEPTION 'Payment amounts must equal this guest bill' USING ERRCODE='22023'; END IF;
  IF o.table_id IS NOT NULL THEN PERFORM 1 FROM public.tables WHERE id=o.table_id FOR UPDATE; END IF;
  -- Legacy orders can still need their first stock deduction. Do this before recording any share.
  IF o.inventory_confirmed_at IS NULL
    AND NOT EXISTS(SELECT 1 FROM public.order_stock_movements WHERE order_id=o.id)
    AND NOT EXISTS(SELECT 1 FROM public.stock_transactions WHERE reference_id=o.id AND type='deduction') THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('product_id',product_id,'quantity',quantity)),'[]')
      INTO legacy_items FROM public.order_items WHERE order_id=o.id AND product_id IS NOT NULL;
    PERFORM public.sync_order_ingredients(o.id,p_actor,legacy_items,'First guest payment on a legacy order');
    UPDATE public.orders SET inventory_confirmed_at=clock_timestamp() WHERE id=o.id;
  END IF;
  UPDATE public.guest_bills SET paid_at=clock_timestamp(),paid_by=p_actor,payment_key=p_key,payment_request=p_payments WHERE id=b.id;
  INSERT INTO public.payments(order_id,guest_bill_id,method,amount,cash_tendered,change_given,transaction_ref)
  SELECT o.id,b.id,payment->>'method',(payment->>'amount')::numeric,
    CASE WHEN payment->>'method'='cash' THEN (payment->>'cash_tendered')::numeric END,
    CASE WHEN payment->>'method'='cash' THEN (payment->>'cash_tendered')::numeric-(payment->>'amount')::numeric END,
    payment->>'transaction_ref' FROM jsonb_array_elements(p_payments) payment;
  IF NOT EXISTS(SELECT 1 FROM public.guest_bills WHERE plan_id=plan.id AND paid_at IS NULL) THEN
    UPDATE public.orders SET status='paid',discount_amount=plan.discount_cents/100.0,
      total=(plan.subtotal_cents+plan.tax_cents+plan.service_cents-plan.discount_cents)/100.0 WHERE id=o.id;
    PERFORM public.refresh_table_occupancy(o.table_id);
  ELSE
    UPDATE public.orders SET status='billed' WHERE id=o.id AND status='active';
  END IF;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_actor,'SETTLE_GUEST_BILL','order',o.id::text,jsonb_build_object('bill_id',b.id,'total',due));
  RETURN public.guest_bill_view(p_actor,p_order);
END $$;

CREATE FUNCTION public.release_unpaid_guest_bill_discount() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE reserved_discount uuid;
BEGIN
  UPDATE public.guest_bill_plans plan SET cancelled_at=clock_timestamp()
  WHERE order_id=NEW.id AND cancelled_at IS NULL
    AND NOT EXISTS(SELECT 1 FROM public.guest_bills WHERE plan_id=plan.id AND paid_at IS NOT NULL)
  RETURNING discount_id INTO reserved_discount;
  UPDATE public.discounts SET times_used=GREATEST(0,times_used-1) WHERE id=reserved_discount;
  RETURN NULL;
END $$;
CREATE TRIGGER guest_bills_release_on_void AFTER UPDATE OF status ON public.orders FOR EACH ROW
WHEN (NEW.status IN ('void','refunded') AND OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION public.release_unpaid_guest_bill_discount();

REVOKE ALL ON FUNCTION public.advance_bill_version(),public.guard_guest_bill_items(),public.guest_bill_order(uuid,uuid,boolean),
  public.release_unpaid_guest_bill_discount(),
  public.guest_bill_view(uuid,uuid),public.create_guest_bill_plan(uuid,uuid,uuid,bigint,text,integer,jsonb,text),
  public.cancel_guest_bill_plan(uuid,uuid,uuid),public.settle_guest_bill(uuid,uuid,uuid,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.guest_bill_view(uuid,uuid),public.create_guest_bill_plan(uuid,uuid,uuid,bigint,text,integer,jsonb,text),
  public.cancel_guest_bill_plan(uuid,uuid,uuid),public.settle_guest_bill(uuid,uuid,uuid,uuid,jsonb) TO service_role;

COMMIT;
