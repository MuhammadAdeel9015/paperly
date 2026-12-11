ALTER TABLE public.inventory_transactions
  DROP CONSTRAINT IF EXISTS inventory_transactions_transaction_type_check,
  DROP CONSTRAINT IF EXISTS inventory_transactions_check6,
  DROP CONSTRAINT IF EXISTS inventory_transactions_customer_order_reservation_check;

ALTER TABLE public.inventory_transactions
  ADD CONSTRAINT inventory_transactions_transaction_type_check
    CHECK (transaction_type IN (
      'opening_balance',
      'purchase_receipt',
      'order_material_reservation',
      'order_material_consumption',
      'production_wastage',
      'order_material_release',
      'production_output',
      'finished_goods_release',
      'dispatch',
      'adjustment',
      'customer_order_reservation'
    )),
  ADD CONSTRAINT inventory_transactions_check6 CHECK (
    (transaction_type = 'purchase_receipt'
      AND quantity_delta > 0 AND reserved_delta = 0)
    OR (transaction_type = 'order_material_reservation'
      AND quantity_delta = 0 AND reserved_delta > 0)
    OR (transaction_type IN ('order_material_consumption', 'production_wastage')
      AND quantity_delta < 0 AND reserved_delta < 0)
    OR (transaction_type IN ('order_material_release', 'finished_goods_release')
      AND quantity_delta = 0 AND reserved_delta < 0)
    OR (transaction_type = 'production_output'
      AND quantity_delta > 0 AND reserved_delta > 0)
    OR (transaction_type = 'dispatch'
      AND quantity_delta < 0 AND reserved_delta < 0)
    OR (transaction_type = 'opening_balance'
      AND quantity_delta >= 0 AND reserved_delta = 0)
    OR (transaction_type = 'adjustment'
      AND (quantity_delta <> 0 OR reserved_delta <> 0))
    OR (transaction_type = 'customer_order_reservation'
      AND quantity_delta = 0 AND reserved_delta > 0)
  ),
  ADD CONSTRAINT inventory_transactions_customer_order_reservation_check
    CHECK (
      transaction_type <> 'customer_order_reservation'
      OR (
        order_id IS NOT NULL
        AND order_item_id IS NOT NULL
        AND product_id IS NOT NULL
        AND raw_material_id IS NULL
        AND production_task_id IS NULL
      )
    );

CREATE UNIQUE INDEX IF NOT EXISTS inventory_transactions_customer_order_reservation_once
  ON public.inventory_transactions (order_item_id, inventory_balance_id)
  WHERE transaction_type = 'customer_order_reservation';

CREATE OR REPLACE FUNCTION public.place_customer_order(
  p_items JSONB,
  p_request_key UUID,
  p_shipping_address JSONB
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_customer_id UUID := auth.uid();
  v_order_id UUID;
  v_existing_signature TEXT;
  v_signature TEXT;
  v_item JSONB;
  v_product_id UUID;
  v_quantity INTEGER;
  v_unit_price NUMERIC(14, 2);
  v_product_name TEXT;
  v_order_item_id UUID;
  v_balance public.inventory_balances%ROWTYPE;
  v_subtotal NUMERIC(14, 2) := 0;
  v_delivery_fee NUMERIC(14, 2) := 150;
  v_order_number TEXT;
BEGIN
  IF v_customer_id IS NULL
    OR public.current_customer_profile_is_active() IS NOT TRUE
  THEN
    RAISE EXCEPTION 'An active customer account is required'
      USING ERRCODE = '42501';
  END IF;

  IF p_request_key IS NULL
    OR p_items IS NULL
    OR p_shipping_address IS NULL
    OR jsonb_typeof(p_items) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_items) < 1
    OR jsonb_array_length(p_items) > 50
    OR jsonb_typeof(p_shipping_address) IS DISTINCT FROM 'object'
  THEN
    RAISE EXCEPTION 'Invalid order request'
      USING ERRCODE = '22023';
  END IF;

  v_signature := md5(p_items::TEXT || p_shipping_address::TEXT);
  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_customer_id::TEXT || ':' || p_request_key::TEXT, 0)
  );

  SELECT o.id, o.request_signature
  INTO v_order_id, v_existing_signature
  FROM public.orders AS o
  WHERE o.customer_id = v_customer_id
    AND o.request_key = p_request_key;

  IF FOUND THEN
    IF v_existing_signature IS DISTINCT FROM v_signature THEN
      RAISE EXCEPTION 'The order idempotency key was reused with different data'
        USING ERRCODE = '22023';
    END IF;
    RETURN v_order_id;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) AS requested(value)
    WHERE jsonb_typeof(requested.value) IS DISTINCT FROM 'object'
      OR COALESCE(requested.value->>'quantity', '') !~ '^[1-9][0-9]{0,4}$'
      OR COALESCE(requested.value->>'product_id', '')
        !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ) THEN
    RAISE EXCEPTION 'Each order item requires a valid product id and positive integer quantity'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT (requested.value->>'product_id')::UUID
    FROM jsonb_array_elements(p_items) AS requested(value)
    GROUP BY (requested.value->>'product_id')::UUID
    HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'An order may contain each product only once'
      USING ERRCODE = '22023';
  END IF;

  v_order_number := 'PB-' || upper(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 12));

  INSERT INTO public.orders (
    order_number, customer_id, status, currency, shipping_address,
    request_key, request_signature, delivery_fee
  )
  VALUES (
    v_order_number, v_customer_id, 'pending', 'PKR', p_shipping_address,
    p_request_key, v_signature, v_delivery_fee
  )
  RETURNING id INTO v_order_id;

  FOR v_item IN
    SELECT requested.value
    FROM jsonb_array_elements(p_items) AS requested(value)
    ORDER BY (requested.value->>'product_id')::UUID
  LOOP
    v_product_id := (v_item->>'product_id')::UUID;
    v_quantity := (v_item->>'quantity')::INTEGER;

    SELECT p.unit_price, p.name
    INTO v_unit_price, v_product_name
    FROM public.products AS p
    JOIN public.categories AS c ON c.id = p.category_id
    WHERE p.id = v_product_id
      AND p.is_active
      AND c.is_active
    FOR SHARE OF p, c;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'A requested product is unavailable'
        USING ERRCODE = '22023';
    END IF;

    SELECT ib.*
    INTO v_balance
    FROM public.inventory_balances AS ib
    WHERE ib.product_id = v_product_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Finished-goods inventory balance is missing'
        USING ERRCODE = '23503';
    END IF;

    IF v_balance.quantity_on_hand - v_balance.quantity_reserved < v_quantity THEN
      RAISE EXCEPTION 'Insufficient available product stock'
        USING ERRCODE = '23514';
    END IF;

    INSERT INTO public.order_items (
      order_id, product_id, product_name_snapshot, quantity, unit_price
    )
    VALUES (
      v_order_id, v_product_id, v_product_name, v_quantity, v_unit_price
    )
    RETURNING id INTO v_order_item_id;

    UPDATE public.inventory_balances
    SET quantity_reserved = quantity_reserved + v_quantity,
        updated_at = now()
    WHERE id = v_balance.id
      AND quantity_on_hand - quantity_reserved >= v_quantity;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Insufficient available product stock'
        USING ERRCODE = '23514';
    END IF;

    INSERT INTO public.inventory_transactions (
      inventory_balance_id, product_id, transaction_type,
      quantity_delta, reserved_delta, unit_cost, value_delta,
      order_id, order_item_id, idempotency_key, actor_profile_id, note
    )
    VALUES (
      v_balance.id, v_product_id, 'customer_order_reservation',
      0, v_quantity, v_balance.average_unit_cost, 0,
      v_order_id, v_order_item_id, gen_random_uuid(), v_customer_id,
      'Finished goods reserved at customer checkout'
    );

    v_subtotal := v_subtotal + (v_unit_price * v_quantity);
  END LOOP;

  UPDATE public.orders
  SET status = 'ready',
      subtotal = v_subtotal,
      delivery_fee = v_delivery_fee,
      total = v_subtotal + v_delivery_fee,
      updated_at = now()
  WHERE id = v_order_id;

  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (
    v_order_id, v_customer_id, NULL, 'ready',
    'Order placed with existing finished-goods stock reserved'
  );

  INSERT INTO public.notifications (
    user_id, notification_type, title, body, order_id
  )
  SELECT o.customer_id, 'order_ready', 'Order ready',
         'Your order is ready for dispatch.', o.id
  FROM public.orders AS o
  WHERE o.id = v_order_id
    AND NOT EXISTS (
      SELECT 1
      FROM public.notifications AS n
      WHERE n.order_id = o.id
        AND n.notification_type = 'order_ready'
    );

  RETURN v_order_id;
END;
$$;

REVOKE ALL ON FUNCTION public.place_customer_order(JSONB, UUID, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.place_customer_order(JSONB, UUID, JSONB)
  TO authenticated;
