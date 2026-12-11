ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_fee NUMERIC(14, 2) NOT NULL DEFAULT 0,
  ADD CONSTRAINT orders_delivery_fee_nonnegative CHECK (delivery_fee >= 0);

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
    SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object'
      OR COALESCE(v_item->>'quantity', '') !~ '^[1-9][0-9]{0,4}$'
    THEN
      RAISE EXCEPTION 'Each order item requires a positive integer quantity'
        USING ERRCODE = '22023';
    END IF;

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

    INSERT INTO public.order_items (
      order_id, product_id, product_name_snapshot, quantity, unit_price
    )
    VALUES (
      v_order_id, v_product_id, v_product_name, v_quantity, v_unit_price
    );

    v_subtotal := v_subtotal + (v_unit_price * v_quantity);
  END LOOP;

  UPDATE public.orders
  SET subtotal = v_subtotal,
      delivery_fee = v_delivery_fee,
      total = v_subtotal + v_delivery_fee,
      updated_at = now()
  WHERE id = v_order_id;

  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (
    v_order_id, v_customer_id, NULL, 'pending', 'Order placed'
  );

  RETURN v_order_id;
END;
$$;
