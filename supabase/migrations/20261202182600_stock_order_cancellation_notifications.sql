CREATE UNIQUE INDEX IF NOT EXISTS inventory_transactions_finished_goods_release_once
  ON public.inventory_transactions (order_item_id, inventory_balance_id)
  WHERE transaction_type = 'finished_goods_release';

CREATE OR REPLACE FUNCTION public.cancel_order(
  p_order_id UUID,
  p_note TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_admin_id UUID := auth.uid();
  v_status TEXT;
  v_stock_backed BOOLEAN := FALSE;
  v_allocation RECORD;
  v_item RECORD;
  v_balance public.inventory_balances%ROWTYPE;
  v_release NUMERIC(14, 4);
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;

  SELECT o.status INTO v_status
  FROM public.orders AS o
  WHERE o.id = p_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_status = 'cancelled' THEN
    RETURN p_order_id;
  END IF;

  IF v_status = 'ready' THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.order_items AS oi
      WHERE oi.order_id = p_order_id
    ) OR EXISTS (
      SELECT 1
      FROM public.order_items AS oi
      WHERE oi.order_id = p_order_id
        AND NOT EXISTS (
          SELECT 1
          FROM public.inventory_transactions AS it
          JOIN public.inventory_balances AS ib
            ON ib.id = it.inventory_balance_id
           AND ib.product_id = oi.product_id
          WHERE it.order_id = p_order_id
            AND it.order_item_id = oi.id
            AND it.product_id = oi.product_id
            AND it.transaction_type = 'customer_order_reservation'
            AND it.quantity_delta = 0
            AND it.reserved_delta = oi.quantity
        )
    ) OR EXISTS (
      SELECT 1
      FROM public.inventory_transactions AS it
      WHERE it.order_id = p_order_id
        AND it.transaction_type = 'dispatch'
    ) OR EXISTS (
      SELECT 1
      FROM public.inventory_transactions AS it
      WHERE it.order_id = p_order_id
        AND it.transaction_type = 'finished_goods_release'
    ) OR EXISTS (
      SELECT 1
      FROM public.production_tasks AS t
      WHERE t.order_id = p_order_id
    ) OR EXISTS (
      SELECT 1
      FROM public.order_material_allocations AS a
      WHERE a.order_id = p_order_id
    ) THEN
      RAISE EXCEPTION 'Only undispatched stock-backed orders can be cancelled from ready'
        USING ERRCODE = '23514';
    END IF;
    v_stock_backed := TRUE;
  ELSIF v_status NOT IN ('pending', 'processing') THEN
    RAISE EXCEPTION 'This order is no longer eligible for cancellation'
      USING ERRCODE = '23514';
  END IF;

  FOR v_allocation IN
    SELECT a.*, ib.id AS balance_id
    FROM public.order_material_allocations AS a
    JOIN public.inventory_balances AS ib
      ON ib.raw_material_id = a.raw_material_id
    WHERE a.order_id = p_order_id
      AND a.required_quantity
        > a.consumed_quantity + a.wasted_quantity + a.released_quantity
    ORDER BY a.raw_material_id, a.order_item_id
    FOR UPDATE OF a, ib
  LOOP
    v_release := v_allocation.required_quantity
      - v_allocation.consumed_quantity
      - v_allocation.wasted_quantity
      - v_allocation.released_quantity;

    UPDATE public.inventory_balances
    SET quantity_reserved = quantity_reserved - v_release,
        updated_at = now()
    WHERE id = v_allocation.balance_id
      AND quantity_reserved >= v_release;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Reserved material balance is inconsistent'
        USING ERRCODE = '23514';
    END IF;

    UPDATE public.order_material_allocations
    SET released_quantity = released_quantity + v_release,
        updated_at = now()
    WHERE id = v_allocation.id;

    INSERT INTO public.inventory_transactions (
      inventory_balance_id, raw_material_id, transaction_type,
      quantity_delta, reserved_delta, order_id, order_item_id,
      idempotency_key, actor_profile_id, note
    )
    VALUES (
      v_allocation.balance_id, v_allocation.raw_material_id,
      'order_material_release', 0, -v_release, p_order_id,
      v_allocation.order_item_id, gen_random_uuid(), v_admin_id,
      COALESCE(p_note, 'Unused reservation released on cancellation')
    );
  END LOOP;

  IF v_stock_backed THEN
    FOR v_item IN
      SELECT oi.id AS order_item_id, oi.product_id, oi.quantity
      FROM public.order_items AS oi
      WHERE oi.order_id = p_order_id
      ORDER BY oi.product_id
    LOOP
      SELECT ib.*
      INTO v_balance
      FROM public.inventory_balances AS ib
      WHERE ib.product_id = v_item.product_id
      FOR UPDATE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Finished-goods inventory balance is missing'
          USING ERRCODE = '23503';
      END IF;
      IF v_balance.quantity_reserved < v_item.quantity THEN
        RAISE EXCEPTION 'Reserved finished-goods stock is inconsistent'
          USING ERRCODE = '23514';
      END IF;

      UPDATE public.inventory_balances
      SET quantity_reserved = quantity_reserved - v_item.quantity,
          updated_at = now()
      WHERE id = v_balance.id
        AND quantity_reserved >= v_item.quantity;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Reserved finished-goods stock is inconsistent'
          USING ERRCODE = '23514';
      END IF;

      INSERT INTO public.inventory_transactions (
        inventory_balance_id, product_id, transaction_type,
        quantity_delta, reserved_delta, order_id, order_item_id,
        idempotency_key, actor_profile_id, note
      )
      VALUES (
        v_balance.id, v_item.product_id, 'finished_goods_release',
        0, -v_item.quantity, p_order_id, v_item.order_item_id,
        gen_random_uuid(), v_admin_id,
        COALESCE(p_note, 'Finished goods reservation released on cancellation')
      );
    END LOOP;
  END IF;

  INSERT INTO public.production_task_history (
    production_task_id, changed_by, event_type, old_status, new_status,
    old_quantity_completed, new_quantity_completed, note
  )
  SELECT
    t.id, v_admin_id, 'status_changed', t.task_status, 'cancelled',
    t.quantity_completed, t.quantity_completed,
    COALESCE(p_note, 'Task cancelled with its order')
  FROM public.production_tasks AS t
  WHERE t.order_id = p_order_id
    AND t.task_status <> 'cancelled';

  UPDATE public.production_tasks
  SET task_status = 'cancelled', updated_at = now()
  WHERE order_id = p_order_id
    AND task_status <> 'cancelled';

  UPDATE public.orders
  SET status = 'cancelled', updated_at = now()
  WHERE id = p_order_id;
  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (p_order_id, v_admin_id, v_status, 'cancelled', p_note);

  RETURN p_order_id;
END;
$$;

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
