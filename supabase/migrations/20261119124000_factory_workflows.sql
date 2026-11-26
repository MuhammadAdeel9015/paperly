ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS image_url TEXT;

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS request_signature TEXT;

ALTER TABLE public.production_tasks
  ADD COLUMN IF NOT EXISTS priority TEXT NOT NULL DEFAULT 'normal'
    CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
  ADD COLUMN IF NOT EXISTS instructions TEXT,
  ADD COLUMN IF NOT EXISTS quantity_completed INTEGER NOT NULL DEFAULT 0
    CHECK (quantity_completed >= 0);

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.production_tasks'::regclass
      AND conname = 'production_tasks_completed_quantity_check'
  ) THEN
    ALTER TABLE public.production_tasks
      ADD CONSTRAINT production_tasks_completed_quantity_check
      CHECK (quantity_completed <= quantity);
  END IF;
END;
$$;

ALTER TABLE public.goods_receipts
  ADD COLUMN IF NOT EXISTS request_key UUID;

ALTER TABLE public.goods_receipts
  ADD COLUMN IF NOT EXISTS request_signature TEXT;

ALTER TABLE public.purchase_orders
  ADD COLUMN IF NOT EXISTS request_key UUID,
  ADD COLUMN IF NOT EXISTS request_signature TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS purchase_orders_request_key_unique
  ON public.purchase_orders (request_key)
  WHERE request_key IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS goods_receipts_request_key_unique
  ON public.goods_receipts (request_key)
  WHERE request_key IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.production_task_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  production_task_id UUID NOT NULL
    REFERENCES public.production_tasks(id) ON DELETE RESTRICT,
  changed_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  event_type TEXT NOT NULL
    CHECK (event_type IN (
      'status_changed', 'progress_updated', 'material_consumed', 'wastage_recorded'
    )),
  old_status TEXT,
  new_status TEXT,
  old_quantity_completed INTEGER,
  new_quantity_completed INTEGER,
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS production_task_history_task_created_idx
  ON public.production_task_history (production_task_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  notification_type TEXT NOT NULL,
  title TEXT NOT NULL CHECK (length(trim(title)) > 0),
  body TEXT NOT NULL DEFAULT '',
  order_id UUID REFERENCES public.orders(id) ON DELETE RESTRICT,
  production_task_id UUID
    REFERENCES public.production_tasks(id) ON DELETE RESTRICT,
  read_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS notifications_user_created_idx
  ON public.notifications (user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.purchase_order_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_order_id UUID NOT NULL
    REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  changed_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  old_status TEXT,
  new_status TEXT NOT NULL,
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS purchase_order_history_created_idx
  ON public.purchase_order_history (purchase_order_id, created_at DESC);

ALTER TABLE public.production_task_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_order_history ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  public.production_task_history,
  public.notifications,
  public.purchase_order_history
  FROM anon, authenticated;
GRANT SELECT ON TABLE
  public.production_task_history,
  public.notifications,
  public.purchase_order_history
  TO authenticated;
GRANT UPDATE (read_at) ON TABLE public.notifications TO authenticated;

DROP POLICY IF EXISTS production_task_history_read_assigned_or_admin
  ON public.production_task_history;
CREATE POLICY production_task_history_read_assigned_or_admin
  ON public.production_task_history FOR SELECT TO authenticated
  USING (
    public.current_app_role() = 'admin'
    OR public.employee_is_assigned_to_task(production_task_id)
  );

DROP POLICY IF EXISTS notifications_read_self ON public.notifications;
CREATE POLICY notifications_read_self
  ON public.notifications FOR SELECT TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    AND public.current_profile_is_active()
  );

DROP POLICY IF EXISTS notifications_mark_read_self ON public.notifications;
CREATE POLICY notifications_mark_read_self
  ON public.notifications FOR UPDATE TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    AND public.current_profile_is_active()
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.current_profile_is_active()
  );

DROP POLICY IF EXISTS purchase_order_history_read_admin
  ON public.purchase_order_history;
CREATE POLICY purchase_order_history_read_admin
  ON public.purchase_order_history FOR SELECT TO authenticated
  USING (public.current_app_role() = 'admin');

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.production_tasks, public.purchase_orders, public.purchase_order_items
  FROM anon, authenticated;

REVOKE UPDATE ON TABLE public.profiles FROM authenticated;
GRANT UPDATE (full_name, phone, updated_at)
  ON TABLE public.profiles TO authenticated;

DROP POLICY IF EXISTS profiles_update_self_safe ON public.profiles;
CREATE POLICY profiles_update_self_safe
  ON public.profiles FOR UPDATE TO authenticated
  USING (
    id = (SELECT auth.uid())
    AND public.current_profile_is_active()
  )
  WITH CHECK (
    id = (SELECT auth.uid())
    AND public.current_profile_is_active()
  );

CREATE OR REPLACE FUNCTION public.product_catalog()
RETURNS TABLE (
  id UUID,
  sku TEXT,
  name TEXT,
  description TEXT,
  image_url TEXT,
  unit_price NUMERIC(14, 2),
  category_id UUID,
  category_name TEXT,
  category_slug TEXT,
  available_quantity NUMERIC(14, 4)
)
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT
    p.id,
    p.sku,
    p.name,
    p.description,
    p.image_url,
    p.unit_price,
    c.id,
    c.name,
    c.slug,
    COALESCE(ib.quantity_on_hand - ib.quantity_reserved, 0)
  FROM public.products AS p
  JOIN public.categories AS c ON c.id = p.category_id
  LEFT JOIN public.inventory_balances AS ib ON ib.product_id = p.id
  WHERE p.is_active
    AND c.is_active
$$;

REVOKE ALL ON FUNCTION public.product_catalog() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.product_catalog() TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_dashboard_metrics()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_result JSONB;
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;

  SELECT jsonb_build_object(
    'revenuePkr',
      COALESCE(sum(o.total) FILTER (WHERE o.status = 'delivered'), 0),
    'orderCount', count(o.id),
    'pendingOrders', count(o.id) FILTER (WHERE o.status = 'pending'),
    'processingOrders', count(o.id) FILTER (WHERE o.status = 'processing'),
    'readyOrders', count(o.id) FILTER (WHERE o.status = 'ready'),
    'customerCount', (
      SELECT count(*) FROM public.profiles AS p
      WHERE p.role = 'customer' AND p.disabled_at IS NULL
    ),
    'activeEmployeeCount', (
      SELECT count(*)
      FROM public.employees AS e
      JOIN public.profiles AS p ON p.id = e.profile_id
      WHERE e.is_active AND p.disabled_at IS NULL
    ),
    'activeProductCount', (
      SELECT count(*) FROM public.products AS p WHERE p.is_active
    ),
    'lowStockMaterials', (
      SELECT count(*)
      FROM public.inventory_balances AS ib
      JOIN public.raw_materials AS rm ON rm.id = ib.raw_material_id
      WHERE ib.quantity_on_hand - ib.quantity_reserved <= rm.reorder_level
    )
  )
  INTO v_result
  FROM public.orders AS o;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_dashboard_metrics() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_dashboard_metrics() TO authenticated;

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
    request_key, request_signature
  )
  VALUES (
    v_order_number, v_customer_id, 'pending', 'PKR', p_shipping_address,
    p_request_key, v_signature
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
      total = v_subtotal,
      updated_at = now()
  WHERE id = v_order_id;

  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (v_order_id, v_customer_id, NULL, 'pending', 'Order placed');

  RETURN v_order_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_order_processing(
  p_order_id UUID,
  p_assignments JSONB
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
  v_item_count INTEGER;
  v_assignment JSONB;
  v_order_item_id UUID;
  v_employee_id UUID;
  v_due_date DATE;
  v_priority TEXT;
  v_instructions TEXT;
  v_material RECORD;
  v_allocation RECORD;
  v_balance_id UUID;
  v_on_hand NUMERIC(14, 4);
  v_reserved NUMERIC(14, 4);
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
  IF v_status = 'processing' THEN
    RETURN p_order_id;
  END IF;
  IF v_status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Only pending orders can enter processing'
      USING ERRCODE = '23514';
  END IF;
  IF jsonb_typeof(p_assignments) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Task assignments must be an array'
      USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_item_count
  FROM public.order_items AS oi
  WHERE oi.order_id = p_order_id;

  IF v_item_count = 0
    OR jsonb_array_length(p_assignments) <> v_item_count
    OR (
      SELECT count(DISTINCT value->>'order_item_id')
      FROM jsonb_array_elements(p_assignments)
    ) <> v_item_count
  THEN
    RAISE EXCEPTION 'Provide exactly one assignment for each order item'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_assignments) AS a(value)
    WHERE NOT EXISTS (
      SELECT 1
      FROM public.order_items AS oi
      WHERE oi.id = (a.value->>'order_item_id')::UUID
        AND oi.order_id = p_order_id
    )
  ) THEN
    RAISE EXCEPTION 'An assignment references an item outside this order'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.order_items AS oi
    WHERE oi.order_id = p_order_id
      AND (
        NOT EXISTS (
          SELECT 1
          FROM public.bill_of_materials AS b
          WHERE b.product_id = oi.product_id
        )
        OR EXISTS (
          SELECT 1
          FROM public.bill_of_materials AS b
          JOIN public.raw_materials AS rm ON rm.id = b.raw_material_id
          WHERE b.product_id = oi.product_id
            AND NOT rm.is_active
        )
      )
  ) THEN
    RAISE EXCEPTION 'Every ordered product requires an active bill of materials'
      USING ERRCODE = '23514';
  END IF;

  INSERT INTO public.order_material_allocations (
    order_id, order_item_id, raw_material_id, required_quantity
  )
  SELECT
    oi.order_id,
    oi.id,
    b.raw_material_id,
    b.quantity_required * oi.quantity
  FROM public.order_items AS oi
  JOIN public.bill_of_materials AS b ON b.product_id = oi.product_id
  WHERE oi.order_id = p_order_id;

  FOR v_material IN
    SELECT a.raw_material_id, sum(a.required_quantity) AS required_quantity
    FROM public.order_material_allocations AS a
    WHERE a.order_id = p_order_id
    GROUP BY a.raw_material_id
    ORDER BY a.raw_material_id
  LOOP
    SELECT ib.id, ib.quantity_on_hand, ib.quantity_reserved
    INTO v_balance_id, v_on_hand, v_reserved
    FROM public.inventory_balances AS ib
    WHERE ib.raw_material_id = v_material.raw_material_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Raw-material inventory balance is missing'
        USING ERRCODE = '23503';
    END IF;
    IF v_on_hand - v_reserved < v_material.required_quantity THEN
      RAISE EXCEPTION 'Insufficient raw-material stock'
        USING ERRCODE = '23514';
    END IF;

    UPDATE public.inventory_balances
    SET quantity_reserved = quantity_reserved + v_material.required_quantity,
        updated_at = now()
    WHERE id = v_balance_id;

    FOR v_allocation IN
      SELECT a.order_item_id, a.required_quantity
      FROM public.order_material_allocations AS a
      WHERE a.order_id = p_order_id
        AND a.raw_material_id = v_material.raw_material_id
    LOOP
      INSERT INTO public.inventory_transactions (
        inventory_balance_id, raw_material_id, transaction_type,
        quantity_delta, reserved_delta, order_id, order_item_id,
        idempotency_key, actor_profile_id, note
      )
      VALUES (
        v_balance_id, v_material.raw_material_id,
        'order_material_reservation', 0, v_allocation.required_quantity,
        p_order_id, v_allocation.order_item_id, gen_random_uuid(),
        v_admin_id, 'Order processing reservation'
      );
    END LOOP;
  END LOOP;

  FOR v_assignment IN
    SELECT value FROM jsonb_array_elements(p_assignments)
  LOOP
    v_order_item_id := (v_assignment->>'order_item_id')::UUID;
    v_employee_id := (v_assignment->>'assigned_employee_id')::UUID;
    v_due_date := (v_assignment->>'due_date')::DATE;
    v_priority := COALESCE(v_assignment->>'priority', 'normal');
    v_instructions := NULLIF(v_assignment->>'instructions', '');

    IF v_priority NOT IN ('low', 'normal', 'high', 'urgent') THEN
      RAISE EXCEPTION 'Invalid task priority' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.production_tasks (
      order_id, order_item_id, product_id, assigned_employee_id, quantity,
      due_date, priority, instructions
    )
    SELECT
      oi.order_id, oi.id, oi.product_id, v_employee_id, oi.quantity,
      v_due_date, v_priority, v_instructions
    FROM public.order_items AS oi
    WHERE oi.id = v_order_item_id
      AND oi.order_id = p_order_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Order item assignment was not accepted'
        USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.production_task_history (
      production_task_id, changed_by, event_type, old_status, new_status, note
    )
    SELECT t.id, v_admin_id, 'status_changed', NULL, 'assigned',
           'Task assigned during order processing'
    FROM public.production_tasks AS t
    WHERE t.order_id = p_order_id
      AND t.order_item_id = v_order_item_id;

    INSERT INTO public.notifications (
      user_id, notification_type, title, body, order_id, production_task_id
    )
    SELECT
      e.profile_id, 'task_assigned', 'Production task assigned',
      'A new production task has been assigned to you.',
      p_order_id, t.id
    FROM public.production_tasks AS t
    JOIN public.employees AS e ON e.id = t.assigned_employee_id
    WHERE t.order_id = p_order_id
      AND t.order_item_id = v_order_item_id;
  END LOOP;

  UPDATE public.orders
  SET status = 'processing', updated_at = now()
  WHERE id = p_order_id;
  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (p_order_id, v_admin_id, 'pending', 'processing', 'Processing started');

  RETURN p_order_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_material_usage(
  p_task_id UUID,
  p_raw_material_id UUID,
  p_quantity NUMERIC,
  p_usage_type TEXT,
  p_reason_code TEXT,
  p_idempotency_key UUID,
  p_note TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_employee_id UUID := public.current_employee_id();
  v_task RECORD;
  v_order_status TEXT;
  v_allocation RECORD;
  v_balance RECORD;
  v_existing RECORD;
  v_existing_reason TEXT;
  v_transaction_id UUID;
  v_transaction_type TEXT;
  v_cost NUMERIC(14, 2);
  v_unit_cost NUMERIC(18, 6);
BEGIN
  IF v_employee_id IS NULL OR p_quantity IS NULL OR p_quantity <= 0
    OR p_idempotency_key IS NULL
    OR p_usage_type IS NULL
    OR p_usage_type NOT IN ('consumption', 'wastage')
  THEN
    RAISE EXCEPTION 'Invalid material usage request'
      USING ERRCODE = '22023';
  END IF;
  IF p_usage_type = 'wastage'
    AND (
      p_reason_code IS NULL
      OR p_reason_code NOT IN ('setup', 'defect', 'handling', 'damage', 'other')
    )
  THEN
    RAISE EXCEPTION 'A valid wastage reason is required'
      USING ERRCODE = '22023';
  END IF;

  SELECT t.* INTO v_task
  FROM public.production_tasks AS t
  WHERE t.id = p_task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_task.assigned_employee_id <> v_employee_id THEN
    RAISE EXCEPTION 'Task is not assigned to this employee'
      USING ERRCODE = '42501';
  END IF;

  v_transaction_type := CASE
    WHEN p_usage_type = 'wastage' THEN 'production_wastage'
    ELSE 'order_material_consumption'
  END;

  SELECT it.* INTO v_existing
  FROM public.inventory_transactions AS it
  WHERE it.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing.transaction_type IS DISTINCT FROM v_transaction_type
      OR v_existing.raw_material_id IS DISTINCT FROM p_raw_material_id
      OR v_existing.production_task_id IS DISTINCT FROM p_task_id
      OR v_existing.quantity_delta IS DISTINCT FROM -p_quantity
      OR v_existing.reserved_delta IS DISTINCT FROM -p_quantity
      OR v_existing.actor_profile_id IS DISTINCT FROM v_actor_id
    THEN
      RAISE EXCEPTION 'Idempotency key was reused for a different operation'
        USING ERRCODE = '22023';
    END IF;
    IF p_usage_type = 'wastage' THEN
      SELECT w.reason_code INTO v_existing_reason
      FROM public.production_wastage AS w
      WHERE w.inventory_transaction_id = v_existing.id;
      IF v_existing_reason IS DISTINCT FROM p_reason_code THEN
        RAISE EXCEPTION 'Idempotency key was reused with a different wastage reason'
          USING ERRCODE = '22023';
      END IF;
    END IF;
    RETURN v_existing.id;
  END IF;

  IF v_task.task_status NOT IN ('assigned', 'in_progress') THEN
    RAISE EXCEPTION 'Material cannot be recorded for this task status'
      USING ERRCODE = '23514';
  END IF;

  SELECT o.status INTO v_order_status
  FROM public.orders AS o
  WHERE o.id = v_task.order_id
  FOR SHARE;
  IF v_order_status IS DISTINCT FROM 'processing' THEN
    RAISE EXCEPTION 'The order is not in production'
      USING ERRCODE = '23514';
  END IF;

  SELECT a.* INTO v_allocation
  FROM public.order_material_allocations AS a
  WHERE a.order_item_id = v_task.order_item_id
    AND a.order_id = v_task.order_id
    AND a.raw_material_id = p_raw_material_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Material is not reserved for this task'
      USING ERRCODE = '23514';
  END IF;
  IF v_allocation.consumed_quantity + v_allocation.wasted_quantity
      + v_allocation.released_quantity + p_quantity
      > v_allocation.required_quantity
  THEN
    RAISE EXCEPTION 'Material usage exceeds the order reservation'
      USING ERRCODE = '23514';
  END IF;

  SELECT ib.* INTO v_balance
  FROM public.inventory_balances AS ib
  WHERE ib.raw_material_id = p_raw_material_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Raw-material inventory balance is missing'
      USING ERRCODE = '23503';
  END IF;
  IF v_balance.quantity_on_hand < p_quantity
    OR v_balance.quantity_reserved < p_quantity
  THEN
    RAISE EXCEPTION 'Insufficient reserved raw-material stock'
      USING ERRCODE = '23514';
  END IF;

  v_unit_cost := v_balance.average_unit_cost;
  v_cost := CASE
    WHEN p_quantity = v_balance.quantity_on_hand THEN v_balance.inventory_value
    ELSE round(p_quantity * v_unit_cost, 2)
  END;
  v_cost := least(v_cost, v_balance.inventory_value);

  UPDATE public.inventory_balances
  SET quantity_on_hand = quantity_on_hand - p_quantity,
      quantity_reserved = quantity_reserved - p_quantity,
      inventory_value = inventory_value - v_cost,
      average_unit_cost = CASE
        WHEN quantity_on_hand - p_quantity = 0 THEN 0
        ELSE round((inventory_value - v_cost) / (quantity_on_hand - p_quantity), 6)
      END,
      updated_at = now()
  WHERE id = v_balance.id;

  IF p_usage_type = 'wastage' THEN
    UPDATE public.order_material_allocations
    SET wasted_quantity = wasted_quantity + p_quantity,
        updated_at = now()
    WHERE id = v_allocation.id;
  ELSE
    UPDATE public.order_material_allocations
    SET consumed_quantity = consumed_quantity + p_quantity,
        updated_at = now()
    WHERE id = v_allocation.id;
  END IF;

  INSERT INTO public.inventory_transactions (
    inventory_balance_id, raw_material_id, transaction_type,
    quantity_delta, reserved_delta, unit_cost, value_delta,
    order_id, order_item_id, production_task_id, idempotency_key,
    actor_profile_id, note
  )
  VALUES (
    v_balance.id, p_raw_material_id, v_transaction_type,
    -p_quantity, -p_quantity, v_unit_cost, -v_cost,
    v_task.order_id, v_task.order_item_id, p_task_id, p_idempotency_key,
    v_actor_id, p_note
  )
  RETURNING id INTO v_transaction_id;

  IF p_usage_type = 'wastage' THEN
    INSERT INTO public.production_wastage (
      order_id, production_task_id, raw_material_id, inventory_transaction_id,
      quantity, reason_code, note, actor_profile_id, idempotency_key
    )
    VALUES (
      v_task.order_id, p_task_id, p_raw_material_id, v_transaction_id,
      p_quantity, p_reason_code, p_note, v_actor_id, p_idempotency_key
    );
  END IF;

  IF v_task.task_status = 'assigned' THEN
    UPDATE public.production_tasks
    SET task_status = 'in_progress', updated_at = now()
    WHERE id = p_task_id;
    INSERT INTO public.production_task_history (
      production_task_id, changed_by, event_type, old_status, new_status, note
    )
    VALUES (
      p_task_id, v_actor_id, 'status_changed', 'assigned', 'in_progress',
      'Material usage started the task'
    );
  END IF;

  INSERT INTO public.production_task_history (
    production_task_id, changed_by, event_type, old_status, new_status, note
  )
  VALUES (
    p_task_id, v_actor_id,
    CASE WHEN p_usage_type = 'wastage' THEN 'wastage_recorded' ELSE 'material_consumed' END,
    v_task.task_status, 'in_progress', p_note
  );

  RETURN v_transaction_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.update_production_task_progress(
  p_task_id UUID,
  p_quantity_completed INTEGER,
  p_task_status TEXT,
  p_note TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_employee_id UUID := public.current_employee_id();
  v_task RECORD;
  v_order_status TEXT;
  v_allocation RECORD;
  v_balance RECORD;
  v_output RECORD;
  v_release NUMERIC(14, 4);
  v_cost NUMERIC(14, 2);
  v_unit_cost NUMERIC(18, 6);
  v_history_status TEXT;
BEGIN
  IF v_employee_id IS NULL
    OR p_quantity_completed IS NULL
    OR p_task_status NOT IN ('in_progress', 'completed')
  THEN
    RAISE EXCEPTION 'Invalid task progress request'
      USING ERRCODE = '22023';
  END IF;

  SELECT t.* INTO v_task
  FROM public.production_tasks AS t
  WHERE t.id = p_task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_task.assigned_employee_id <> v_employee_id THEN
    RAISE EXCEPTION 'Task is not assigned to this employee'
      USING ERRCODE = '42501';
  END IF;
  IF v_task.task_status = 'completed' THEN
    IF v_task.quantity_completed = p_quantity_completed
      AND p_task_status = 'completed'
    THEN
      RETURN p_task_id;
    END IF;
    RAISE EXCEPTION 'Completed tasks cannot be changed'
      USING ERRCODE = '23514';
  END IF;
  IF p_quantity_completed < v_task.quantity_completed
    OR p_quantity_completed > v_task.quantity
    OR (p_task_status = 'completed' AND p_quantity_completed <> v_task.quantity)
  THEN
    RAISE EXCEPTION 'Completed quantity must be monotonic and within task quantity'
      USING ERRCODE = '23514';
  END IF;

  SELECT o.status INTO v_order_status
  FROM public.orders AS o
  WHERE o.id = v_task.order_id
  FOR UPDATE;
  IF v_order_status IS DISTINCT FROM 'processing' THEN
    RAISE EXCEPTION 'The order is not in production'
      USING ERRCODE = '23514';
  END IF;

  v_history_status := v_task.task_status;
  UPDATE public.production_tasks
  SET quantity_completed = p_quantity_completed,
      task_status = p_task_status,
      updated_at = now()
  WHERE id = p_task_id;

  INSERT INTO public.production_task_history (
    production_task_id, changed_by, event_type, old_status, new_status,
    old_quantity_completed, new_quantity_completed, note
  )
  VALUES (
    p_task_id, v_actor_id,
    CASE WHEN v_history_status IS DISTINCT FROM p_task_status
      THEN 'status_changed' ELSE 'progress_updated' END,
    v_history_status, p_task_status, v_task.quantity_completed,
    p_quantity_completed, p_note
  );

  IF p_task_status <> 'completed' OR EXISTS (
    SELECT 1
    FROM public.production_tasks AS t
    WHERE t.order_id = v_task.order_id
      AND t.task_status <> 'completed'
  ) THEN
    RETURN p_task_id;
  END IF;

  FOR v_allocation IN
    SELECT a.*, ib.id AS balance_id
    FROM public.order_material_allocations AS a
    JOIN public.inventory_balances AS ib
      ON ib.raw_material_id = a.raw_material_id
    WHERE a.order_id = v_task.order_id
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
      'order_material_release', 0, -v_release, v_task.order_id,
      v_allocation.order_item_id, gen_random_uuid(), v_actor_id,
      'Unused production reservation released'
    );
  END LOOP;

  FOR v_output IN
    SELECT t.id AS task_id, t.order_item_id, oi.product_id, oi.quantity
    FROM public.production_tasks AS t
    JOIN public.order_items AS oi
      ON oi.id = t.order_item_id
     AND oi.order_id = t.order_id
    WHERE t.order_id = v_task.order_id
    ORDER BY oi.product_id
  LOOP
    SELECT ib.* INTO v_balance
    FROM public.inventory_balances AS ib
    WHERE ib.product_id = v_output.product_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Finished-goods inventory balance is missing'
        USING ERRCODE = '23503';
    END IF;

    SELECT COALESCE(sum(-it.value_delta), 0)
    INTO v_cost
    FROM public.inventory_transactions AS it
    WHERE it.order_id = v_task.order_id
      AND it.order_item_id = v_output.order_item_id
      AND it.transaction_type IN ('order_material_consumption', 'production_wastage');
    v_unit_cost := round(v_cost / v_output.quantity, 6);

    UPDATE public.inventory_balances
    SET quantity_on_hand = quantity_on_hand + v_output.quantity,
        quantity_reserved = quantity_reserved + v_output.quantity,
        inventory_value = inventory_value + v_cost,
        average_unit_cost = CASE
          WHEN quantity_on_hand + v_output.quantity = 0 THEN 0
          ELSE round(
            (inventory_value + v_cost) / (quantity_on_hand + v_output.quantity),
            6
          )
        END,
        updated_at = now()
    WHERE id = v_balance.id;

    INSERT INTO public.inventory_transactions (
      inventory_balance_id, product_id, transaction_type,
      quantity_delta, reserved_delta, unit_cost, value_delta,
      order_id, order_item_id, production_task_id, idempotency_key,
      actor_profile_id, note
    )
    VALUES (
      v_balance.id, v_output.product_id, 'production_output',
      v_output.quantity, v_output.quantity, v_unit_cost, v_cost,
      v_task.order_id, v_output.order_item_id, v_output.task_id,
      gen_random_uuid(), v_actor_id, 'Finished goods completed'
    );
  END LOOP;

  UPDATE public.orders
  SET status = 'ready', updated_at = now()
  WHERE id = v_task.order_id;
  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (v_task.order_id, v_actor_id, 'processing', 'ready', 'Production completed');
  INSERT INTO public.notifications (
    user_id, notification_type, title, body, order_id
  )
  SELECT o.customer_id, 'order_ready', 'Order ready',
         'Your order is ready for dispatch.', o.id
  FROM public.orders AS o
  WHERE o.id = v_task.order_id;

  RETURN p_task_id;
END;
$$;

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
  v_allocation RECORD;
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
  IF v_status NOT IN ('pending', 'processing') THEN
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

CREATE OR REPLACE FUNCTION public.dispatch_order(p_order_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_admin_id UUID := auth.uid();
  v_status TEXT;
  v_item RECORD;
  v_balance RECORD;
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
  IF v_status = 'dispatched' THEN
    RETURN p_order_id;
  END IF;
  IF v_status IS DISTINCT FROM 'ready' THEN
    RAISE EXCEPTION 'Only ready orders can be dispatched'
      USING ERRCODE = '23514';
  END IF;

  FOR v_item IN
    SELECT oi.id AS order_item_id, oi.product_id, oi.quantity
    FROM public.order_items AS oi
    WHERE oi.order_id = p_order_id
    ORDER BY oi.product_id
  LOOP
    SELECT ib.* INTO v_balance
    FROM public.inventory_balances AS ib
    WHERE ib.product_id = v_item.product_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Finished-goods inventory balance is missing'
        USING ERRCODE = '23503';
    END IF;
    IF v_balance.quantity_on_hand < v_item.quantity
      OR v_balance.quantity_reserved < v_item.quantity
    THEN
      RAISE EXCEPTION 'Reserved finished-goods stock is insufficient'
        USING ERRCODE = '23514';
    END IF;

    UPDATE public.inventory_balances
    SET quantity_on_hand = quantity_on_hand - v_item.quantity,
        quantity_reserved = quantity_reserved - v_item.quantity,
        inventory_value = CASE
          WHEN quantity_on_hand = v_item.quantity THEN 0
          ELSE greatest(
            0,
            inventory_value - round(v_item.quantity * average_unit_cost, 2)
          )
        END,
        average_unit_cost = CASE
          WHEN quantity_on_hand = v_item.quantity THEN 0
          ELSE average_unit_cost
        END,
        updated_at = now()
    WHERE id = v_balance.id;

    INSERT INTO public.inventory_transactions (
      inventory_balance_id, product_id, transaction_type,
      quantity_delta, reserved_delta, unit_cost, value_delta,
      order_id, order_item_id, idempotency_key, actor_profile_id, note
    )
    VALUES (
      v_balance.id, v_item.product_id, 'dispatch',
      -v_item.quantity, -v_item.quantity, v_balance.average_unit_cost,
      -CASE
        WHEN v_balance.quantity_on_hand = v_item.quantity THEN v_balance.inventory_value
        ELSE least(
          v_balance.inventory_value,
          round(v_item.quantity * v_balance.average_unit_cost, 2)
        )
      END,
      p_order_id, v_item.order_item_id, gen_random_uuid(), v_admin_id,
      'Finished goods dispatched'
    );
  END LOOP;

  UPDATE public.orders
  SET status = 'dispatched', updated_at = now()
  WHERE id = p_order_id;
  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (p_order_id, v_admin_id, 'ready', 'dispatched', 'Order dispatched');

  RETURN p_order_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_purchase_order(
  p_supplier_id UUID,
  p_expected_at TIMESTAMPTZ,
  p_lines JSONB,
  p_request_key UUID
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_admin_id UUID := auth.uid();
  v_supplier_active BOOLEAN;
  v_po_id UUID;
  v_existing_signature TEXT;
  v_signature TEXT;
  v_line JSONB;
  v_raw_material_id UUID;
  v_quantity NUMERIC(14, 4);
  v_unit_price NUMERIC(14, 4);
  v_unit TEXT;
  v_line_number INTEGER := 0;
  v_po_number TEXT;
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;
  IF p_supplier_id IS NULL OR p_request_key IS NULL
    OR p_lines IS NULL
    OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_lines) < 1
    OR jsonb_array_length(p_lines) > 100
  THEN
    RAISE EXCEPTION 'Invalid purchase-order request'
      USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_admin_id::TEXT || ':' || p_request_key::TEXT, 0)
  );
  v_signature := md5(
    p_supplier_id::TEXT || COALESCE(p_expected_at::TEXT, '') || p_lines::TEXT
  );
  SELECT po.id, po.request_signature
  INTO v_po_id, v_existing_signature
  FROM public.purchase_orders AS po
  WHERE po.request_key = p_request_key;
  IF FOUND THEN
    IF v_existing_signature IS DISTINCT FROM v_signature THEN
      RAISE EXCEPTION 'Purchase-order request key was reused with different data'
        USING ERRCODE = '22023';
    END IF;
    RETURN v_po_id;
  END IF;

  SELECT s.is_active INTO v_supplier_active
  FROM public.suppliers AS s
  WHERE s.id = p_supplier_id
  FOR SHARE;
  IF NOT FOUND OR v_supplier_active IS NOT TRUE THEN
    RAISE EXCEPTION 'Supplier is unavailable'
      USING ERRCODE = '23514';
  END IF;

  v_po_number := 'PO-' || upper(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 12));
  INSERT INTO public.purchase_orders (
    po_number, supplier_id, status, currency, expected_at, created_by,
    request_key, request_signature
  )
  VALUES (
    v_po_number, p_supplier_id, 'draft', 'PKR', p_expected_at, v_admin_id,
    p_request_key, v_signature
  )
  RETURNING id INTO v_po_id;

  FOR v_line IN
    SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    IF COALESCE(v_line->>'quantity_ordered', '') !~ '^[0-9]+(\.[0-9]{1,4})?$'
      OR COALESCE(v_line->>'unit_price', '') !~ '^[0-9]+(\.[0-9]{1,4})?$'
    THEN
      RAISE EXCEPTION 'Purchase-order quantities and prices must be valid decimals'
        USING ERRCODE = '22023';
    END IF;
    v_raw_material_id := (v_line->>'raw_material_id')::UUID;
    v_quantity := (v_line->>'quantity_ordered')::NUMERIC;
    v_unit_price := (v_line->>'unit_price')::NUMERIC;
    IF v_quantity <= 0 OR v_unit_price < 0 THEN
      RAISE EXCEPTION 'Purchase-order quantities and prices are out of range'
        USING ERRCODE = '22023';
    END IF;

    SELECT rm.unit_of_measure INTO v_unit
    FROM public.raw_materials AS rm
    WHERE rm.id = v_raw_material_id
      AND rm.is_active
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Purchase order references an inactive raw material'
        USING ERRCODE = '23514';
    END IF;

    v_line_number := v_line_number + 1;
    INSERT INTO public.purchase_order_items (
      purchase_order_id, line_number, raw_material_id, quantity_ordered,
      unit_of_measure_snapshot, unit_price
    )
    VALUES (
      v_po_id, v_line_number, v_raw_material_id, v_quantity, v_unit, v_unit_price
    );
  END LOOP;

  INSERT INTO public.purchase_order_history (
    purchase_order_id, changed_by, old_status, new_status, note
  )
  VALUES (v_po_id, v_admin_id, NULL, 'draft', 'Purchase order created');
  RETURN v_po_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_purchase_order(p_purchase_order_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_admin_id UUID := auth.uid();
  v_status TEXT;
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;
  SELECT po.status INTO v_status
  FROM public.purchase_orders AS po
  WHERE po.id = p_purchase_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase order not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_status = 'submitted' THEN
    RETURN p_purchase_order_id;
  END IF;
  IF v_status IS DISTINCT FROM 'draft'
    OR NOT EXISTS (
      SELECT 1
      FROM public.purchase_order_items AS poi
      WHERE poi.purchase_order_id = p_purchase_order_id
    )
  THEN
    RAISE EXCEPTION 'Only a non-empty draft purchase order can be submitted'
      USING ERRCODE = '23514';
  END IF;

  UPDATE public.purchase_orders
  SET status = 'submitted', updated_at = now()
  WHERE id = p_purchase_order_id;
  INSERT INTO public.purchase_order_history (
    purchase_order_id, changed_by, old_status, new_status, note
  )
  VALUES (p_purchase_order_id, v_admin_id, 'draft', 'submitted', 'Purchase order submitted');
  RETURN p_purchase_order_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_purchase_order(p_purchase_order_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_admin_id UUID := auth.uid();
  v_status TEXT;
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;
  SELECT po.status INTO v_status
  FROM public.purchase_orders AS po
  WHERE po.id = p_purchase_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase order not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_status = 'cancelled' THEN
    RETURN p_purchase_order_id;
  END IF;
  IF v_status NOT IN ('draft', 'submitted', 'partially_received') THEN
    RAISE EXCEPTION 'This purchase order cannot be cancelled'
      USING ERRCODE = '23514';
  END IF;

  UPDATE public.purchase_orders
  SET status = 'cancelled', updated_at = now()
  WHERE id = p_purchase_order_id;
  INSERT INTO public.purchase_order_history (
    purchase_order_id, changed_by, old_status, new_status, note
  )
  VALUES (
    p_purchase_order_id, v_admin_id, v_status, 'cancelled',
    'Purchase order cancelled; previously received stock remains recorded'
  );
  RETURN p_purchase_order_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.post_goods_receipt(
  p_purchase_order_id UUID,
  p_request_key UUID,
  p_lines JSONB,
  p_supplier_delivery_reference TEXT DEFAULT NULL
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
  v_receipt_id UUID;
  v_existing_signature TEXT;
  v_signature TEXT;
  v_line JSONB;
  v_po_item RECORD;
  v_balance RECORD;
  v_po_item_id UUID;
  v_received NUMERIC(14, 4);
  v_accepted NUMERIC(14, 4);
  v_rejected NUMERIC(14, 4);
  v_line_number INTEGER := 0;
  v_received_before NUMERIC(14, 4);
  v_value_delta NUMERIC(14, 2);
  v_receipt_number TEXT;
  v_new_status TEXT;
  v_all_received BOOLEAN;
  v_any_received BOOLEAN;
BEGIN
  IF public.current_app_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Administrator access is required'
      USING ERRCODE = '42501';
  END IF;
  IF p_purchase_order_id IS NULL OR p_request_key IS NULL
    OR p_lines IS NULL
    OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_lines) < 1
    OR jsonb_array_length(p_lines) > 100
  THEN
    RAISE EXCEPTION 'Invalid goods-receipt request'
      USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(p_purchase_order_id::TEXT || ':' || p_request_key::TEXT, 0)
  );
  v_signature := md5(p_purchase_order_id::TEXT || p_lines::TEXT);
  SELECT gr.id, gr.request_signature
  INTO v_receipt_id, v_existing_signature
  FROM public.goods_receipts AS gr
  WHERE gr.request_key = p_request_key;
  IF FOUND THEN
    IF v_existing_signature IS DISTINCT FROM v_signature
      OR NOT EXISTS (
        SELECT 1
        FROM public.goods_receipts AS gr
        WHERE gr.id = v_receipt_id
          AND gr.purchase_order_id = p_purchase_order_id
          AND gr.status = 'posted'
      )
    THEN
      RAISE EXCEPTION 'Goods-receipt request key was reused with different data'
        USING ERRCODE = '22023';
    END IF;
    RETURN v_receipt_id;
  END IF;

  SELECT po.status INTO v_status
  FROM public.purchase_orders AS po
  WHERE po.id = p_purchase_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase order not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_status NOT IN ('submitted', 'partially_received') THEN
    RAISE EXCEPTION 'Only submitted purchase orders can receive goods'
      USING ERRCODE = '23514';
  END IF;
  IF (
    SELECT count(DISTINCT value->>'purchase_order_item_id')
    FROM jsonb_array_elements(p_lines)
  ) <> jsonb_array_length(p_lines)
  THEN
    RAISE EXCEPTION 'Receipt lines cannot repeat a purchase-order item'
      USING ERRCODE = '22023';
  END IF;

  v_receipt_number := 'GR-' || upper(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 12));
  INSERT INTO public.goods_receipts (
    receipt_number, purchase_order_id, status, received_by,
    supplier_delivery_reference, request_key, request_signature
  )
  VALUES (
    v_receipt_number, p_purchase_order_id, 'draft', v_admin_id,
    left(p_supplier_delivery_reference, 200), p_request_key, v_signature
  )
  RETURNING id INTO v_receipt_id;

  FOR v_line IN
    SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    IF COALESCE(v_line->>'quantity_received', '') !~ '^[0-9]+(\.[0-9]{1,4})?$'
      OR COALESCE(v_line->>'quantity_accepted', '') !~ '^[0-9]+(\.[0-9]{1,4})?$'
      OR COALESCE(v_line->>'quantity_rejected', '') !~ '^[0-9]+(\.[0-9]{1,4})?$'
    THEN
      RAISE EXCEPTION 'Receipt quantities must be valid decimals'
        USING ERRCODE = '22023';
    END IF;
    v_po_item_id := (v_line->>'purchase_order_item_id')::UUID;
    v_received := (v_line->>'quantity_received')::NUMERIC;
    v_accepted := (v_line->>'quantity_accepted')::NUMERIC;
    v_rejected := (v_line->>'quantity_rejected')::NUMERIC;
    IF v_received <= 0 OR v_accepted < 0 OR v_rejected < 0
      OR v_accepted + v_rejected <> v_received
    THEN
      RAISE EXCEPTION 'Accepted and rejected quantities must equal received quantity'
        USING ERRCODE = '22023';
    END IF;

    SELECT poi.* INTO v_po_item
    FROM public.purchase_order_items AS poi
    WHERE poi.id = v_po_item_id
      AND poi.purchase_order_id = p_purchase_order_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Receipt line does not belong to this purchase order'
        USING ERRCODE = '23503';
    END IF;

    SELECT COALESCE(sum(gri.quantity_received), 0)
    INTO v_received_before
    FROM public.goods_receipt_items AS gri
    JOIN public.goods_receipts AS gr ON gr.id = gri.goods_receipt_id
    WHERE gri.purchase_order_item_id = v_po_item_id
      AND gr.status = 'posted';
    IF v_received_before + v_received > v_po_item.quantity_ordered THEN
      RAISE EXCEPTION 'Receipt exceeds the remaining purchase-order quantity'
        USING ERRCODE = '23514';
    END IF;

    v_line_number := v_line_number + 1;
    INSERT INTO public.goods_receipt_items (
      goods_receipt_id, purchase_order_id, purchase_order_item_id,
      raw_material_id, line_number, quantity_received,
      quantity_accepted, quantity_rejected
    )
    VALUES (
      v_receipt_id, p_purchase_order_id, v_po_item.id,
      v_po_item.raw_material_id, v_line_number, v_received,
      v_accepted, v_rejected
    );

    IF v_accepted > 0 THEN
      SELECT ib.* INTO v_balance
      FROM public.inventory_balances AS ib
      WHERE ib.raw_material_id = v_po_item.raw_material_id
      FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Raw-material inventory balance is missing'
          USING ERRCODE = '23503';
      END IF;

      v_value_delta := round(v_accepted * v_po_item.unit_price, 2);
      UPDATE public.inventory_balances
      SET quantity_on_hand = quantity_on_hand + v_accepted,
          inventory_value = inventory_value + v_value_delta,
          average_unit_cost = CASE
            WHEN quantity_on_hand + v_accepted = 0 THEN 0
            ELSE round(
              (inventory_value + v_value_delta) / (quantity_on_hand + v_accepted),
              6
            )
          END,
          updated_at = now()
      WHERE id = v_balance.id;

      INSERT INTO public.inventory_transactions (
        inventory_balance_id, raw_material_id, transaction_type,
        quantity_delta, reserved_delta, unit_cost, value_delta,
        purchase_order_id, goods_receipt_item_id, idempotency_key,
        actor_profile_id, note
      )
      SELECT
        v_balance.id, v_po_item.raw_material_id, 'purchase_receipt',
        v_accepted, 0, v_po_item.unit_price, v_value_delta,
        p_purchase_order_id, gri.id, gen_random_uuid(), v_admin_id,
        'Accepted goods receipt'
      FROM public.goods_receipt_items AS gri
      WHERE gri.goods_receipt_id = v_receipt_id
        AND gri.purchase_order_item_id = v_po_item.id
        AND gri.line_number = v_line_number;
    END IF;
  END LOOP;

  UPDATE public.goods_receipts
  SET status = 'posted', updated_at = now()
  WHERE id = v_receipt_id;

  SELECT bool_and(COALESCE(received.total_received, 0) >= poi.quantity_ordered),
         bool_or(COALESCE(received.total_received, 0) > 0)
  INTO v_all_received, v_any_received
  FROM public.purchase_order_items AS poi
  LEFT JOIN (
    SELECT gri.purchase_order_item_id, sum(gri.quantity_received) AS total_received
    FROM public.goods_receipt_items AS gri
    JOIN public.goods_receipts AS gr ON gr.id = gri.goods_receipt_id
    WHERE gr.status = 'posted'
      AND gr.purchase_order_id = p_purchase_order_id
    GROUP BY gri.purchase_order_item_id
  ) AS received ON received.purchase_order_item_id = poi.id
  WHERE poi.purchase_order_id = p_purchase_order_id;

  v_new_status := CASE
    WHEN v_all_received THEN 'received'
    WHEN v_any_received THEN 'partially_received'
    ELSE 'submitted'
  END;
  UPDATE public.purchase_orders
  SET status = v_new_status, updated_at = now()
  WHERE id = p_purchase_order_id;
  IF v_new_status IS DISTINCT FROM v_status THEN
    INSERT INTO public.purchase_order_history (
      purchase_order_id, changed_by, old_status, new_status, note
    )
    VALUES (
      p_purchase_order_id, v_admin_id, v_status, v_new_status,
      'Goods receipt posted'
    );
  END IF;
  RETURN v_receipt_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.deliver_order(p_order_id UUID)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_admin_id UUID := auth.uid();
  v_status TEXT;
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
  IF v_status = 'delivered' THEN
    RETURN p_order_id;
  END IF;
  IF v_status IS DISTINCT FROM 'dispatched' THEN
    RAISE EXCEPTION 'Only dispatched orders can be delivered'
      USING ERRCODE = '23514';
  END IF;

  UPDATE public.orders
  SET status = 'delivered', updated_at = now()
  WHERE id = p_order_id;
  INSERT INTO public.order_history (
    order_id, changed_by, old_status, new_status, note
  )
  VALUES (p_order_id, v_admin_id, 'dispatched', 'delivered', 'Order delivered');
  RETURN p_order_id;
END;
$$;

REVOKE ALL ON FUNCTION public.place_customer_order(JSONB, UUID, JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_dashboard_metrics() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.begin_order_processing(UUID, JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_material_usage(
  UUID, UUID, NUMERIC, TEXT, TEXT, UUID, TEXT
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.update_production_task_progress(
  UUID, INTEGER, TEXT, TEXT
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.cancel_order(UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.dispatch_order(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.deliver_order(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_purchase_order(
  UUID, TIMESTAMPTZ, JSONB, UUID
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_purchase_order(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.cancel_purchase_order(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.post_goods_receipt(
  UUID, UUID, JSONB, TEXT
) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.place_customer_order(JSONB, UUID, JSONB)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.begin_order_processing(UUID, JSONB)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_material_usage(
  UUID, UUID, NUMERIC, TEXT, TEXT, UUID, TEXT
) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_production_task_progress(
  UUID, INTEGER, TEXT, TEXT
) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_order(UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.dispatch_order(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.deliver_order(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_purchase_order(
  UUID, TIMESTAMPTZ, JSONB, UUID
) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_purchase_order(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_purchase_order(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.post_goods_receipt(
  UUID, UUID, JSONB, TEXT
) TO authenticated;
