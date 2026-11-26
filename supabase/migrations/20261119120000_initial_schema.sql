CREATE TABLE public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name TEXT NOT NULL DEFAULT 'Paperly User',
  phone TEXT,
  role TEXT NOT NULL DEFAULT 'customer'
    CHECK (role IN ('admin', 'employee', 'customer')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  disabled_at TIMESTAMPTZ
);

CREATE TABLE public.employees (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL UNIQUE
    REFERENCES public.profiles(id) ON DELETE RESTRICT,
  employee_number TEXT NOT NULL UNIQUE,
  department TEXT,
  job_title TEXT,
  hired_at DATE,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.categories (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL UNIQUE,
  slug TEXT NOT NULL UNIQUE,
  description TEXT,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (length(trim(name)) > 0),
  CHECK (length(trim(slug)) > 0)
);

CREATE TABLE public.products (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  category_id UUID NOT NULL
    REFERENCES public.categories(id) ON DELETE RESTRICT,
  sku TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  description TEXT,
  unit_price NUMERIC(14, 2) NOT NULL CHECK (unit_price >= 0),
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (length(trim(sku)) > 0),
  CHECK (length(trim(name)) > 0)
);

CREATE TABLE public.raw_materials (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sku TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  unit_of_measure TEXT NOT NULL,
  reorder_level NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (reorder_level >= 0),
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (length(trim(sku)) > 0),
  CHECK (length(trim(name)) > 0),
  CHECK (length(trim(unit_of_measure)) > 0)
);

CREATE TABLE public.bill_of_materials (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID NOT NULL
    REFERENCES public.products(id) ON DELETE RESTRICT,
  raw_material_id UUID NOT NULL
    REFERENCES public.raw_materials(id) ON DELETE RESTRICT,
  quantity_required NUMERIC(14, 4) NOT NULL
    CHECK (quantity_required > 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (product_id, raw_material_id)
);

CREATE TABLE public.orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_number TEXT NOT NULL UNIQUE,
  customer_id UUID NOT NULL
    REFERENCES public.profiles(id) ON DELETE RESTRICT,
  status TEXT NOT NULL DEFAULT 'pending'
    CHECK (status IN (
      'pending', 'processing', 'ready', 'dispatched', 'delivered', 'cancelled'
    )),
  currency CHAR(3) NOT NULL DEFAULT 'PKR' CHECK (currency = 'PKR'),
  subtotal NUMERIC(14, 2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  total NUMERIC(14, 2) NOT NULL DEFAULT 0 CHECK (total >= 0),
  shipping_address JSONB NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(shipping_address) = 'object'),
  request_key UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (customer_id, request_key),
  CHECK (length(trim(order_number)) > 0)
);

CREATE TABLE public.order_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL
    REFERENCES public.orders(id) ON DELETE RESTRICT,
  product_id UUID NOT NULL
    REFERENCES public.products(id) ON DELETE RESTRICT,
  product_name_snapshot TEXT NOT NULL,
  quantity INTEGER NOT NULL CHECK (quantity > 0),
  unit_price NUMERIC(14, 2) NOT NULL CHECK (unit_price >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (order_id, product_id),
  UNIQUE (id, order_id),
  UNIQUE (id, order_id, product_id),
  CHECK (length(trim(product_name_snapshot)) > 0)
);

CREATE TABLE public.inventory_balances (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id UUID
    REFERENCES public.products(id) ON DELETE RESTRICT,
  raw_material_id UUID
    REFERENCES public.raw_materials(id) ON DELETE RESTRICT,
  quantity_on_hand NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (quantity_on_hand >= 0),
  quantity_reserved NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (quantity_reserved >= 0 AND quantity_reserved <= quantity_on_hand),
  average_unit_cost NUMERIC(18, 6) NOT NULL DEFAULT 0
    CHECK (average_unit_cost >= 0),
  inventory_value NUMERIC(18, 2) NOT NULL DEFAULT 0
    CHECK (inventory_value >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK ((product_id IS NOT NULL) <> (raw_material_id IS NOT NULL)),
  UNIQUE (id, product_id),
  UNIQUE (id, raw_material_id)
);

CREATE UNIQUE INDEX inventory_balances_product_unique
  ON public.inventory_balances (product_id)
  WHERE product_id IS NOT NULL;

CREATE UNIQUE INDEX inventory_balances_raw_material_unique
  ON public.inventory_balances (raw_material_id)
  WHERE raw_material_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.create_product_inventory_balance()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
BEGIN
  INSERT INTO public.inventory_balances (product_id)
  VALUES (NEW.id);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_raw_material_inventory_balance()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
BEGIN
  INSERT INTO public.inventory_balances (raw_material_id)
  VALUES (NEW.id);
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.create_product_inventory_balance() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_raw_material_inventory_balance() FROM PUBLIC;

CREATE TRIGGER products_create_inventory_balance
  AFTER INSERT ON public.products
  FOR EACH ROW
  EXECUTE FUNCTION public.create_product_inventory_balance();

CREATE TRIGGER raw_materials_create_inventory_balance
  AFTER INSERT ON public.raw_materials
  FOR EACH ROW
  EXECUTE FUNCTION public.create_raw_material_inventory_balance();

CREATE TABLE public.suppliers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  supplier_code TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  email TEXT,
  phone TEXT,
  address JSONB NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(address) = 'object'),
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (length(trim(supplier_code)) > 0),
  CHECK (length(trim(name)) > 0)
);

CREATE TABLE public.purchase_orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  po_number TEXT NOT NULL UNIQUE,
  supplier_id UUID NOT NULL
    REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  status TEXT NOT NULL DEFAULT 'draft'
    CHECK (status IN (
      'draft', 'submitted', 'partially_received', 'received', 'cancelled'
    )),
  currency CHAR(3) NOT NULL DEFAULT 'PKR' CHECK (currency = 'PKR'),
  ordered_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  expected_at TIMESTAMPTZ,
  created_by UUID
    REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (length(trim(po_number)) > 0),
  CHECK (expected_at IS NULL OR expected_at >= ordered_at)
);

CREATE TABLE public.purchase_order_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_order_id UUID NOT NULL
    REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  line_number INTEGER NOT NULL CHECK (line_number > 0),
  raw_material_id UUID NOT NULL
    REFERENCES public.raw_materials(id) ON DELETE RESTRICT,
  quantity_ordered NUMERIC(14, 4) NOT NULL
    CHECK (quantity_ordered > 0),
  unit_of_measure_snapshot TEXT NOT NULL,
  unit_price NUMERIC(14, 4) NOT NULL CHECK (unit_price >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (purchase_order_id, line_number),
  UNIQUE (id, purchase_order_id),
  UNIQUE (id, purchase_order_id, raw_material_id),
  CHECK (length(trim(unit_of_measure_snapshot)) > 0)
);

CREATE TABLE public.goods_receipts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  receipt_number TEXT NOT NULL UNIQUE,
  purchase_order_id UUID NOT NULL
    REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  status TEXT NOT NULL DEFAULT 'draft'
    CHECK (status IN ('draft', 'posted', 'voided')),
  received_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  supplier_delivery_reference TEXT,
  received_by UUID
    REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (id, purchase_order_id),
  CHECK (length(trim(receipt_number)) > 0)
);

CREATE TABLE public.goods_receipt_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  goods_receipt_id UUID NOT NULL,
  purchase_order_id UUID NOT NULL,
  purchase_order_item_id UUID NOT NULL,
  raw_material_id UUID NOT NULL
    REFERENCES public.raw_materials(id) ON DELETE RESTRICT,
  line_number INTEGER NOT NULL CHECK (line_number > 0),
  quantity_received NUMERIC(14, 4) NOT NULL
    CHECK (quantity_received > 0),
  quantity_accepted NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (quantity_accepted >= 0),
  quantity_rejected NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (quantity_rejected >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (goods_receipt_id, line_number),
  UNIQUE (id, purchase_order_id),
  UNIQUE (id, purchase_order_id, raw_material_id),
  FOREIGN KEY (goods_receipt_id, purchase_order_id)
    REFERENCES public.goods_receipts(id, purchase_order_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (purchase_order_item_id, purchase_order_id, raw_material_id)
    REFERENCES public.purchase_order_items(id, purchase_order_id, raw_material_id)
    ON DELETE RESTRICT,
  CHECK (quantity_accepted + quantity_rejected = quantity_received)
);

CREATE TABLE public.production_tasks (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL
    REFERENCES public.orders(id) ON DELETE RESTRICT,
  order_item_id UUID NOT NULL,
  product_id UUID NOT NULL,
  assigned_employee_id UUID NOT NULL
    REFERENCES public.employees(id) ON DELETE RESTRICT,
  quantity INTEGER NOT NULL CHECK (quantity > 0),
  task_status TEXT NOT NULL DEFAULT 'assigned'
    CHECK (task_status IN (
      'assigned', 'in_progress', 'completed', 'cancelled'
    )),
  due_date DATE NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  FOREIGN KEY (order_item_id, order_id, product_id)
    REFERENCES public.order_items(id, order_id, product_id)
    ON DELETE RESTRICT,
  UNIQUE (id, order_id),
  UNIQUE (id, order_id, order_item_id)
);

CREATE TABLE public.order_material_allocations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL
    REFERENCES public.orders(id) ON DELETE RESTRICT,
  order_item_id UUID NOT NULL,
  raw_material_id UUID NOT NULL
    REFERENCES public.raw_materials(id) ON DELETE RESTRICT,
  required_quantity NUMERIC(14, 4) NOT NULL
    CHECK (required_quantity > 0),
  consumed_quantity NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (consumed_quantity >= 0),
  wasted_quantity NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (wasted_quantity >= 0),
  released_quantity NUMERIC(14, 4) NOT NULL DEFAULT 0
    CHECK (released_quantity >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  FOREIGN KEY (order_item_id, order_id)
    REFERENCES public.order_items(id, order_id) ON DELETE RESTRICT,
  UNIQUE (order_item_id, raw_material_id),
  CHECK (
    consumed_quantity + wasted_quantity + released_quantity
      <= required_quantity
  )
);

CREATE TABLE public.inventory_transactions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  inventory_balance_id UUID NOT NULL
    REFERENCES public.inventory_balances(id) ON DELETE RESTRICT,
  product_id UUID
    REFERENCES public.products(id) ON DELETE RESTRICT,
  raw_material_id UUID
    REFERENCES public.raw_materials(id) ON DELETE RESTRICT,
  transaction_type TEXT NOT NULL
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
      'adjustment'
    )),
  quantity_delta NUMERIC(14, 4) NOT NULL DEFAULT 0,
  reserved_delta NUMERIC(14, 4) NOT NULL DEFAULT 0,
  unit_cost NUMERIC(18, 6) CHECK (unit_cost IS NULL OR unit_cost >= 0),
  value_delta NUMERIC(18, 2) NOT NULL DEFAULT 0,
  currency CHAR(3) NOT NULL DEFAULT 'PKR' CHECK (currency = 'PKR'),
  order_id UUID
    REFERENCES public.orders(id) ON DELETE RESTRICT,
  purchase_order_id UUID
    REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  order_item_id UUID,
  production_task_id UUID,
  goods_receipt_item_id UUID,
  actor_profile_id UUID
    REFERENCES public.profiles(id) ON DELETE SET NULL,
  idempotency_key UUID NOT NULL UNIQUE,
  reversal_of_id UUID
    REFERENCES public.inventory_transactions(id) ON DELETE RESTRICT,
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK ((product_id IS NOT NULL) <> (raw_material_id IS NOT NULL)),
  CHECK (quantity_delta <> 0 OR reserved_delta <> 0),
  FOREIGN KEY (inventory_balance_id, product_id)
    REFERENCES public.inventory_balances(id, product_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (inventory_balance_id, raw_material_id)
    REFERENCES public.inventory_balances(id, raw_material_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (order_item_id, order_id)
    REFERENCES public.order_items(id, order_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (order_item_id, order_id, product_id)
    REFERENCES public.order_items(id, order_id, product_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (production_task_id, order_id)
    REFERENCES public.production_tasks(id, order_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (production_task_id, order_id, order_item_id)
    REFERENCES public.production_tasks(id, order_id, order_item_id)
    ON DELETE RESTRICT,
  FOREIGN KEY (goods_receipt_item_id, purchase_order_id, raw_material_id)
    REFERENCES public.goods_receipt_items(id, purchase_order_id, raw_material_id)
    ON DELETE RESTRICT,
  UNIQUE (id, raw_material_id),
  CHECK (
    (transaction_type = 'purchase_receipt'
      AND goods_receipt_item_id IS NOT NULL
      AND purchase_order_id IS NOT NULL
      AND raw_material_id IS NOT NULL)
    OR
    (transaction_type <> 'purchase_receipt'
      AND goods_receipt_item_id IS NULL
      AND purchase_order_id IS NULL)
  ),
  CHECK (
    (transaction_type IN (
      'order_material_reservation',
      'order_material_consumption',
      'production_wastage',
      'order_material_release'
    )
      AND order_id IS NOT NULL
      AND order_item_id IS NOT NULL
      AND raw_material_id IS NOT NULL)
    OR
    (transaction_type NOT IN (
      'order_material_reservation',
      'order_material_consumption',
      'production_wastage',
      'order_material_release'
    ))
  ),
  CHECK (
    (transaction_type IN (
      'order_material_consumption', 'production_wastage', 'production_output'
    )
      AND production_task_id IS NOT NULL)
    OR
    (transaction_type NOT IN (
      'order_material_consumption', 'production_wastage', 'production_output'
    ))
  ),
  CHECK (
    (transaction_type IN ('production_output', 'dispatch', 'finished_goods_release')
      AND order_id IS NOT NULL
      AND order_item_id IS NOT NULL
      AND product_id IS NOT NULL)
    OR
    (transaction_type NOT IN (
      'production_output', 'dispatch', 'finished_goods_release'
    ))
  ),
  CHECK (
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
  )
);

CREATE UNIQUE INDEX inventory_transactions_receipt_item_unique
  ON public.inventory_transactions (goods_receipt_item_id)
  WHERE goods_receipt_item_id IS NOT NULL;

CREATE UNIQUE INDEX inventory_transactions_material_reservation_once
  ON public.inventory_transactions (order_item_id, inventory_balance_id)
  WHERE transaction_type = 'order_material_reservation';

CREATE UNIQUE INDEX inventory_transactions_production_output_once
  ON public.inventory_transactions (production_task_id, inventory_balance_id)
  WHERE transaction_type = 'production_output';

CREATE UNIQUE INDEX inventory_transactions_dispatch_once
  ON public.inventory_transactions (order_item_id, inventory_balance_id)
  WHERE transaction_type = 'dispatch';

CREATE UNIQUE INDEX inventory_transactions_reversal_unique
  ON public.inventory_transactions (reversal_of_id)
  WHERE reversal_of_id IS NOT NULL;

CREATE TABLE public.production_wastage (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL,
  production_task_id UUID NOT NULL,
  raw_material_id UUID NOT NULL,
  inventory_transaction_id UUID NOT NULL UNIQUE,
  quantity NUMERIC(14, 4) NOT NULL CHECK (quantity > 0),
  reason_code TEXT NOT NULL
    CHECK (reason_code IN (
      'setup', 'defect', 'handling', 'damage', 'other'
    )),
  note TEXT,
  actor_profile_id UUID
    REFERENCES public.profiles(id) ON DELETE SET NULL,
  idempotency_key UUID NOT NULL UNIQUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  FOREIGN KEY (production_task_id, order_id)
    REFERENCES public.production_tasks(id, order_id) ON DELETE RESTRICT,
  FOREIGN KEY (inventory_transaction_id, raw_material_id)
    REFERENCES public.inventory_transactions(id, raw_material_id)
    ON DELETE RESTRICT
);

CREATE TABLE public.order_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id UUID NOT NULL
    REFERENCES public.orders(id) ON DELETE RESTRICT,
  changed_by UUID
    REFERENCES public.profiles(id) ON DELETE SET NULL,
  old_status TEXT
    CHECK (old_status IS NULL OR old_status IN (
      'pending', 'processing', 'ready', 'dispatched', 'delivered', 'cancelled'
    )),
  new_status TEXT NOT NULL
    CHECK (new_status IN (
      'pending', 'processing', 'ready', 'dispatched', 'delivered', 'cancelled'
    )),
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX employees_profile_id_idx ON public.employees (profile_id);
CREATE INDEX products_category_active_idx
  ON public.products (category_id, is_active);
CREATE INDEX raw_materials_active_idx ON public.raw_materials (is_active);
CREATE INDEX bill_of_materials_raw_material_idx
  ON public.bill_of_materials (raw_material_id);
CREATE INDEX orders_customer_created_idx
  ON public.orders (customer_id, created_at DESC);
CREATE INDEX orders_status_created_idx
  ON public.orders (status, created_at DESC);
CREATE INDEX order_items_order_idx ON public.order_items (order_id);
CREATE INDEX order_items_product_idx ON public.order_items (product_id);
CREATE INDEX production_tasks_employee_status_due_idx
  ON public.production_tasks (assigned_employee_id, task_status, due_date);
CREATE INDEX production_tasks_order_status_idx
  ON public.production_tasks (order_id, task_status);
CREATE INDEX order_material_allocations_order_idx
  ON public.order_material_allocations (order_id);
CREATE INDEX order_material_allocations_material_idx
  ON public.order_material_allocations (raw_material_id);
CREATE INDEX inventory_transactions_balance_created_idx
  ON public.inventory_transactions (inventory_balance_id, created_at DESC);
CREATE INDEX inventory_transactions_order_idx
  ON public.inventory_transactions (order_id)
  WHERE order_id IS NOT NULL;
CREATE INDEX inventory_transactions_purchase_order_idx
  ON public.inventory_transactions (purchase_order_id)
  WHERE purchase_order_id IS NOT NULL;
CREATE INDEX inventory_transactions_task_idx
  ON public.inventory_transactions (production_task_id)
  WHERE production_task_id IS NOT NULL;
CREATE INDEX production_wastage_task_created_idx
  ON public.production_wastage (production_task_id, created_at DESC);
CREATE INDEX suppliers_active_idx ON public.suppliers (is_active);
CREATE INDEX purchase_orders_supplier_ordered_idx
  ON public.purchase_orders (supplier_id, ordered_at DESC);
CREATE INDEX purchase_orders_status_ordered_idx
  ON public.purchase_orders (status, ordered_at DESC);
CREATE INDEX purchase_order_items_material_idx
  ON public.purchase_order_items (raw_material_id);
CREATE INDEX goods_receipts_po_received_idx
  ON public.goods_receipts (purchase_order_id, received_at DESC);
CREATE INDEX goods_receipt_items_po_item_idx
  ON public.goods_receipt_items (purchase_order_item_id);
CREATE INDEX order_history_order_created_idx
  ON public.order_history (order_id, created_at DESC);
