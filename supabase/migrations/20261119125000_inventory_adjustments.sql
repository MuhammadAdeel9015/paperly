CREATE OR REPLACE FUNCTION public.adjust_inventory_balance(
  p_inventory_balance_id UUID,
  p_quantity_delta NUMERIC,
  p_unit_cost NUMERIC,
  p_idempotency_key UUID,
  p_note TEXT
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_balance public.inventory_balances%ROWTYPE;
  v_existing public.inventory_transactions%ROWTYPE;
  v_transaction_id UUID;
  v_value_delta NUMERIC(14, 2);
  v_unit_cost NUMERIC(18, 6);
  v_new_quantity NUMERIC(14, 4);
  v_new_value NUMERIC(18, 2);
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;

  IF p_inventory_balance_id IS NULL
    OR p_quantity_delta IS NULL
    OR p_quantity_delta = 0
    OR p_idempotency_key IS NULL
    OR p_note IS NULL
    OR length(trim(p_note)) = 0
    OR length(p_note) > 1000
    OR p_quantity_delta <> round(p_quantity_delta, 4)
  THEN
    RAISE EXCEPTION 'Invalid inventory adjustment request'
      USING ERRCODE = '22023';
  END IF;

  IF p_quantity_delta > 0
    AND (
      p_unit_cost IS NULL
      OR p_unit_cost < 0
      OR p_unit_cost <> round(p_unit_cost, 6)
    )
  THEN
    RAISE EXCEPTION 'A non-negative unit cost is required for stock increases'
      USING ERRCODE = '22023';
  END IF;
  IF p_quantity_delta < 0 AND p_unit_cost IS NOT NULL THEN
    RAISE EXCEPTION 'Unit cost is determined by the inventory valuation for reductions'
      USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_actor_id::TEXT || ':' || p_idempotency_key::TEXT, 0)
  );

  SELECT it.*
  INTO v_existing
  FROM public.inventory_transactions AS it
  WHERE it.idempotency_key = p_idempotency_key;

  IF FOUND THEN
    IF v_existing.transaction_type IS DISTINCT FROM 'adjustment'
      OR v_existing.inventory_balance_id IS DISTINCT FROM p_inventory_balance_id
      OR v_existing.quantity_delta IS DISTINCT FROM p_quantity_delta
      OR v_existing.unit_cost IS DISTINCT FROM p_unit_cost
      OR v_existing.actor_profile_id IS DISTINCT FROM v_actor_id
      OR v_existing.note IS DISTINCT FROM p_note
    THEN
      RAISE EXCEPTION 'Inventory idempotency key was reused with different data'
        USING ERRCODE = '22023';
    END IF;
    RETURN v_existing.id;
  END IF;

  SELECT ib.*
  INTO v_balance
  FROM public.inventory_balances AS ib
  WHERE ib.id = p_inventory_balance_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory balance not found'
      USING ERRCODE = 'P0002';
  END IF;

  v_new_quantity := v_balance.quantity_on_hand + p_quantity_delta;
  IF v_new_quantity < v_balance.quantity_reserved THEN
    RAISE EXCEPTION 'Stock adjustment cannot consume reserved inventory'
      USING ERRCODE = '23514';
  END IF;

  IF p_quantity_delta > 0 THEN
    v_unit_cost := p_unit_cost;
    v_value_delta := round(p_quantity_delta * v_unit_cost, 2);
  ELSE
    v_unit_cost := v_balance.average_unit_cost;
    v_value_delta := -CASE
      WHEN v_new_quantity = 0 THEN v_balance.inventory_value
      ELSE least(
        v_balance.inventory_value,
        round(abs(p_quantity_delta) * v_balance.average_unit_cost, 2)
      )
    END;
  END IF;

  v_new_value := v_balance.inventory_value + v_value_delta;
  IF v_new_value < 0 THEN
    RAISE EXCEPTION 'Inventory adjustment would create a negative stock value'
      USING ERRCODE = '23514';
  END IF;

  UPDATE public.inventory_balances
  SET quantity_on_hand = v_new_quantity,
      inventory_value = v_new_value,
      average_unit_cost = CASE
        WHEN v_new_quantity = 0 THEN 0
        ELSE round(v_new_value / v_new_quantity, 6)
      END,
      updated_at = now()
  WHERE id = p_inventory_balance_id;

  INSERT INTO public.inventory_transactions (
    inventory_balance_id, product_id, raw_material_id, transaction_type,
    quantity_delta, reserved_delta, unit_cost, value_delta,
    idempotency_key, actor_profile_id, note
  )
  VALUES (
    v_balance.id, v_balance.product_id, v_balance.raw_material_id, 'adjustment',
    p_quantity_delta, 0, v_unit_cost, v_value_delta,
    p_idempotency_key, v_actor_id, p_note
  )
  RETURNING id INTO v_transaction_id;

  RETURN v_transaction_id;
END;
$$;

REVOKE ALL ON FUNCTION public.adjust_inventory_balance(
  UUID, NUMERIC, NUMERIC, UUID, TEXT
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.adjust_inventory_balance(
  UUID, NUMERIC, NUMERIC, UUID, TEXT
) TO authenticated;
