BEGIN;

CREATE TABLE public.ingredient_waste (
  id uuid PRIMARY KEY REFERENCES public.stock_transactions(id) ON DELETE RESTRICT,
  ingredient_id uuid NOT NULL REFERENCES public.ingredients(id) ON DELETE RESTRICT,
  quantity numeric(10,3) NOT NULL CHECK (quantity > 0),
  unit text NOT NULL,
  reason text NOT NULL CHECK (reason IN ('spoiled','prep_loss','damaged','other')),
  note text CHECK (length(note) <= 200),
  unit_cost numeric(10,2),
  recorded_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ingredient_waste_recent ON public.ingredient_waste(recorded_at DESC,id);
ALTER TABLE public.ingredient_waste ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ingredient_waste FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.record_ingredient_waste(p_actor uuid,p_ingredient uuid,p_quantity numeric,p_reason text,p_note text,p_request uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE stock public.ingredients; existing public.ingredient_waste; note_text text := NULLIF(trim(p_note),'');
BEGIN
  IF NOT public.assert_actor(p_actor,'inventory','write') THEN
    RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501';
  END IF;
  IF p_request IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 0.001 AND 9999999.999
      OR p_quantity <> round(p_quantity,3) OR p_reason IS NULL
      OR p_reason NOT IN ('spoiled','prep_loss','damaged','other') OR length(note_text)>200
      OR (p_reason='other' AND note_text IS NULL) THEN
    RAISE EXCEPTION 'Enter a valid waste quantity and reason.' USING ERRCODE='22023';
  END IF;
  SELECT * INTO stock FROM public.ingredients WHERE id=p_ingredient FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Ingredient not found' USING ERRCODE='P0002'; END IF;
  SELECT * INTO existing FROM public.ingredient_waste WHERE id=p_request;
  IF FOUND THEN
    IF existing.ingredient_id IS DISTINCT FROM p_ingredient OR existing.quantity IS DISTINCT FROM p_quantity
       OR existing.reason IS DISTINCT FROM p_reason OR existing.note IS DISTINCT FROM note_text
       OR existing.recorded_by IS DISTINCT FROM p_actor THEN
      RAISE EXCEPTION 'This waste entry was already used for different details.' USING ERRCODE='23505';
    END IF;
    RETURN existing.id;
  END IF;
  IF stock.quantity_available < p_quantity THEN
    RAISE EXCEPTION 'Waste cannot exceed the current stock count.' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.stock_transactions(id,ingredient_id,type,quantity,performed_by,notes)
  VALUES(p_request,p_ingredient,'adjustment',-p_quantity,p_actor,
    CASE p_reason WHEN 'spoiled' THEN 'Waste: spoiled' WHEN 'prep_loss' THEN 'Waste: preparation loss'
      WHEN 'damaged' THEN 'Waste: damaged' ELSE 'Waste: other' END);
  INSERT INTO public.ingredient_waste(id,ingredient_id,quantity,unit,reason,note,unit_cost,recorded_by)
  VALUES(p_request,p_ingredient,p_quantity,stock.unit,p_reason,note_text,stock.cost_per_unit,p_actor);
  UPDATE public.ingredients SET quantity_available=quantity_available-p_quantity WHERE id=p_ingredient;
  INSERT INTO public.activity_logs(user_id,action,entity_type,entity_id,details)
  VALUES(p_actor,'INGREDIENT_WASTE_RECORDED','ingredient',p_ingredient::text,jsonb_build_object('waste_id',p_request));
  RETURN p_request;
END $$;

CREATE FUNCTION public.inventory_workspace_with_waste(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE workspace jsonb;
BEGIN
  workspace := public.inventory_workspace(p_actor);
  RETURN workspace || jsonb_build_object('waste',COALESCE((
    SELECT jsonb_agg(to_jsonb(w) ORDER BY w.recorded_at DESC,w.id) FROM (
      SELECT e.id,i.name,e.quantity,e.unit,e.reason,e.note,e.unit_cost,e.recorded_at,u.name AS recorded_by
      FROM public.ingredient_waste e JOIN public.ingredients i ON i.id=e.ingredient_id
      LEFT JOIN public.users u ON u.id=e.recorded_by ORDER BY e.recorded_at DESC,e.id LIMIT 50
    ) w
  ),'[]'::jsonb));
END $$;

REVOKE ALL ON FUNCTION public.record_ingredient_waste(uuid,uuid,numeric,text,text,uuid),public.inventory_workspace_with_waste(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_ingredient_waste(uuid,uuid,numeric,text,text,uuid),public.inventory_workspace_with_waste(uuid) TO service_role;
COMMIT;
