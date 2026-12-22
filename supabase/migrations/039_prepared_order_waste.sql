BEGIN;

-- Prepared ingredients have already been deducted at confirmation. Record their
-- disposal separately so the stock ledger does not deduct the same food twice.
CREATE TABLE public.prepared_order_waste (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id),
  ingredient_id uuid NOT NULL REFERENCES public.ingredients(id),
  quantity numeric(14,3) NOT NULL CHECK(quantity>0),
  unit text NOT NULL,
  unit_cost numeric(10,2),
  recorded_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  UNIQUE(order_id,ingredient_id)
);
CREATE INDEX prepared_order_waste_recent ON public.prepared_order_waste(recorded_at DESC,id);
ALTER TABLE public.prepared_order_waste ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.prepared_order_waste FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.record_prepared_order_cancellation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
  INSERT INTO public.prepared_order_waste(order_id,ingredient_id,quantity,unit,unit_cost,recorded_by)
  SELECT OLD.id,used.ingredient_id,LEAST(used.quantity,m.quantity),i.unit,i.cost_per_unit,NEW.void_approved_by
  FROM (
    SELECT recipe.key::uuid AS ingredient_id,sum(t.quantity*recipe.value::numeric) AS quantity
    FROM public.kitchen_tickets t JOIN public.order_recipe_snapshots s ON s.order_id=t.order_id AND s.product_id=t.product_id
    CROSS JOIN LATERAL jsonb_each_text(s.recipe) recipe
    WHERE t.order_id=OLD.id AND t.started_at IS NOT NULL AND t.status IN ('preparing','ready') GROUP BY recipe.key
  ) used
  JOIN public.order_stock_movements m ON m.order_id=OLD.id AND m.ingredient_id=used.ingredient_id
  JOIN public.ingredients i ON i.id=used.ingredient_id
  WHERE used.quantity>0
  ON CONFLICT(order_id,ingredient_id) DO NOTHING;
  RETURN NEW;
END $$;
CREATE TRIGGER record_prepared_order_cancellation BEFORE UPDATE OF status ON public.orders FOR EACH ROW
WHEN(OLD.status IS DISTINCT FROM NEW.status AND NEW.status='void') EXECUTE FUNCTION public.record_prepared_order_cancellation();

CREATE OR REPLACE FUNCTION public.inventory_workspace_with_waste(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE workspace jsonb;
BEGIN
  workspace:=public.inventory_workspace(p_actor);
  RETURN workspace||jsonb_build_object('waste',COALESCE((SELECT jsonb_agg(to_jsonb(w) ORDER BY w.recorded_at DESC,w.id) FROM (
    SELECT combined.* FROM (
      SELECT e.id,i.name,e.quantity,e.unit,e.reason,e.note,e.unit_cost,e.recorded_at,u.name AS recorded_by
        FROM public.ingredient_waste e JOIN public.ingredients i ON i.id=e.ingredient_id LEFT JOIN public.users u ON u.id=e.recorded_by
      UNION ALL
      SELECT e.id,i.name,e.quantity,e.unit,'prep_loss','Cancelled order #'||upper(right(e.order_id::text,6)),e.unit_cost,e.recorded_at,u.name
        FROM public.prepared_order_waste e JOIN public.ingredients i ON i.id=e.ingredient_id LEFT JOIN public.users u ON u.id=e.recorded_by
    ) combined ORDER BY recorded_at DESC,id LIMIT 50
  ) w),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.record_prepared_order_cancellation() FROM PUBLIC,anon,authenticated,service_role;

COMMIT;
