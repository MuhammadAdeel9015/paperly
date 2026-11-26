CREATE OR REPLACE FUNCTION public.current_app_role()
RETURNS TEXT
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT p.role
  FROM public.profiles AS p
  WHERE p.id = (SELECT auth.uid())
$$;

CREATE OR REPLACE FUNCTION public.current_employee_id()
RETURNS UUID
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT e.id
  FROM public.employees AS e
JOIN public.profiles AS p ON p.id = e.profile_id
WHERE e.profile_id = (SELECT auth.uid())
    AND e.is_active
  AND p.role = 'employee'
  AND p.disabled_at IS NULL
$$;

CREATE OR REPLACE FUNCTION public.employee_is_assigned_to_task(p_task_id UUID)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.production_tasks AS t
    WHERE t.id = p_task_id
      AND t.assigned_employee_id = public.current_employee_id()
  )
$$;

CREATE OR REPLACE FUNCTION public.employee_is_assigned_to_order_item(
  p_order_item_id UUID
)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.production_tasks AS t
    WHERE t.order_item_id = p_order_item_id
      AND t.assigned_employee_id = public.current_employee_id()
  )
$$;

CREATE OR REPLACE FUNCTION public.employee_is_assigned_to_product(
  p_product_id UUID
)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.production_tasks AS t
    WHERE t.product_id = p_product_id
      AND t.assigned_employee_id = public.current_employee_id()
      AND t.task_status <> 'cancelled'
  )
$$;

CREATE OR REPLACE FUNCTION public.employee_can_view_raw_material(
  p_raw_material_id UUID
)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.bill_of_materials AS b
    JOIN public.production_tasks AS t ON t.product_id = b.product_id
    WHERE b.raw_material_id = p_raw_material_id
      AND t.assigned_employee_id = public.current_employee_id()
      AND t.task_status <> 'cancelled'
  )
$$;

CREATE OR REPLACE FUNCTION public.employee_can_view_inventory_balance(
  p_balance_id UUID
)
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.inventory_balances AS b
    WHERE b.id = p_balance_id
      AND (
        (b.product_id IS NOT NULL
          AND public.employee_is_assigned_to_product(b.product_id))
        OR
        (b.raw_material_id IS NOT NULL
          AND public.employee_can_view_raw_material(b.raw_material_id))
      )
  )
$$;

REVOKE ALL ON FUNCTION public.current_app_role() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.current_employee_id() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.employee_is_assigned_to_task(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.employee_is_assigned_to_order_item(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.employee_is_assigned_to_product(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.employee_can_view_raw_material(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.employee_can_view_inventory_balance(UUID) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.current_app_role() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_employee_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.employee_is_assigned_to_task(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.employee_is_assigned_to_order_item(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.employee_is_assigned_to_product(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.employee_can_view_raw_material(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.employee_can_view_inventory_balance(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_customer_profile_for_auth_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, role)
  VALUES (
    NEW.id,
    COALESCE(
      NULLIF(trim(NEW.raw_user_meta_data ->> 'full_name'), ''),
      'Paperly User'
    ),
    'customer'
  )
  ON CONFLICT (id) DO NOTHING;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.create_customer_profile_for_auth_user() FROM PUBLIC;

CREATE TRIGGER on_auth_user_created_create_customer_profile
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.create_customer_profile_for_auth_user();

INSERT INTO public.profiles (id, full_name, role)
SELECT
  u.id,
  COALESCE(
    NULLIF(trim(u.raw_user_meta_data ->> 'full_name'), ''),
    'Paperly User'
  ),
  'customer'
FROM auth.users AS u
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.employees ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.raw_materials ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_of_materials ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_balances ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_material_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_wastage ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.suppliers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.goods_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.goods_receipt_items ENABLE ROW LEVEL SECURITY;

CREATE POLICY profiles_read_self_or_admin
  ON public.profiles FOR SELECT TO authenticated
  USING (id = (SELECT auth.uid()) OR public.current_app_role() = 'admin');

CREATE POLICY profiles_admin_update
  ON public.profiles FOR UPDATE TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY employees_admin_manage
  ON public.employees FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY employees_read_self
  ON public.employees FOR SELECT TO authenticated
  USING (profile_id = (SELECT auth.uid()));

CREATE POLICY categories_read_active
  ON public.categories FOR SELECT TO anon, authenticated
  USING (is_active);

CREATE POLICY categories_admin_read_all
  ON public.categories FOR SELECT TO authenticated
  USING (public.current_app_role() = 'admin');

CREATE POLICY categories_admin_manage
  ON public.categories FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY products_read_active
  ON public.products FOR SELECT TO anon, authenticated
  USING (
    is_active
    AND EXISTS (
      SELECT 1
      FROM public.categories AS c
      WHERE c.id = products.category_id
        AND c.is_active
    )
  );

CREATE POLICY products_admin_read_all
  ON public.products FOR SELECT TO authenticated
  USING (public.current_app_role() = 'admin');

CREATE POLICY products_employee_read_assigned
  ON public.products FOR SELECT TO authenticated
  USING (public.employee_is_assigned_to_product(id));

CREATE POLICY products_admin_manage
  ON public.products FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY raw_materials_admin_manage
  ON public.raw_materials FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY raw_materials_employee_read_assigned
  ON public.raw_materials FOR SELECT TO authenticated
  USING (public.employee_can_view_raw_material(id));

CREATE POLICY bill_of_materials_admin_manage
  ON public.bill_of_materials FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY bill_of_materials_employee_read_assigned
  ON public.bill_of_materials FOR SELECT TO authenticated
  USING (public.employee_is_assigned_to_product(product_id));

CREATE POLICY orders_read_owner_or_admin
  ON public.orders FOR SELECT TO authenticated
  USING (
    customer_id = (SELECT auth.uid())
    OR public.current_app_role() = 'admin'
  );

CREATE POLICY order_items_read_owner_or_admin
  ON public.order_items FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.orders AS o
      WHERE o.id = order_items.order_id
        AND o.customer_id = (SELECT auth.uid())
    )
    OR public.current_app_role() = 'admin'
  );

CREATE POLICY order_history_read_owner_or_admin
  ON public.order_history FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.orders AS o
      WHERE o.id = order_history.order_id
        AND o.customer_id = (SELECT auth.uid())
    )
    OR public.current_app_role() = 'admin'
  );

CREATE POLICY inventory_balances_read_admin_or_assigned_employee
  ON public.inventory_balances FOR SELECT TO authenticated
  USING (
    public.current_app_role() = 'admin'
    OR public.employee_can_view_inventory_balance(id)
  );

CREATE POLICY inventory_transactions_read_admin_or_assigned_employee
  ON public.inventory_transactions FOR SELECT TO authenticated
  USING (
    public.current_app_role() = 'admin'
    OR (
      production_task_id IS NOT NULL
      AND public.employee_is_assigned_to_task(production_task_id)
    )
  );

CREATE POLICY order_material_allocations_read_admin_or_assigned_employee
  ON public.order_material_allocations FOR SELECT TO authenticated
  USING (
    public.current_app_role() = 'admin'
    OR public.employee_is_assigned_to_order_item(order_item_id)
  );

CREATE POLICY production_tasks_admin_manage
  ON public.production_tasks FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY production_tasks_employee_read_assigned
  ON public.production_tasks FOR SELECT TO authenticated
  USING (assigned_employee_id = public.current_employee_id());

CREATE POLICY production_wastage_read_admin_or_assigned_employee
  ON public.production_wastage FOR SELECT TO authenticated
  USING (
    public.current_app_role() = 'admin'
    OR public.employee_is_assigned_to_task(production_task_id)
  );

CREATE POLICY suppliers_admin_manage
  ON public.suppliers FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY purchase_orders_admin_manage
  ON public.purchase_orders FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY purchase_order_items_admin_manage
  ON public.purchase_order_items FOR ALL TO authenticated
  USING (public.current_app_role() = 'admin')
  WITH CHECK (public.current_app_role() = 'admin');

CREATE POLICY goods_receipts_admin_read
  ON public.goods_receipts FOR SELECT TO authenticated
  USING (public.current_app_role() = 'admin');

CREATE POLICY goods_receipt_items_admin_read
  ON public.goods_receipt_items FOR SELECT TO authenticated
  USING (public.current_app_role() = 'admin');

REVOKE ALL ON TABLE
  public.profiles,
  public.employees,
  public.categories,
  public.products,
  public.raw_materials,
  public.bill_of_materials,
  public.orders,
  public.order_items,
  public.order_history,
  public.inventory_balances,
  public.inventory_transactions,
  public.order_material_allocations,
  public.production_tasks,
  public.production_wastage,
  public.suppliers,
  public.purchase_orders,
  public.purchase_order_items,
  public.goods_receipts,
  public.goods_receipt_items
FROM anon, authenticated;

GRANT USAGE ON SCHEMA public TO anon, authenticated;

GRANT SELECT ON TABLE
  public.categories,
  public.products
TO anon;

GRANT SELECT ON TABLE
  public.profiles,
  public.employees,
  public.categories,
  public.products,
  public.raw_materials,
  public.bill_of_materials,
  public.orders,
  public.order_items,
  public.order_history,
  public.inventory_balances,
  public.inventory_transactions,
  public.order_material_allocations,
  public.production_tasks,
  public.production_wastage,
  public.suppliers,
  public.purchase_orders,
  public.purchase_order_items,
  public.goods_receipts,
  public.goods_receipt_items
TO authenticated;

GRANT UPDATE ON TABLE public.profiles TO authenticated;

GRANT INSERT, UPDATE ON TABLE
  public.employees,
  public.categories,
  public.products,
  public.raw_materials,
  public.bill_of_materials,
  public.production_tasks,
  public.suppliers,
  public.purchase_orders,
  public.purchase_order_items
TO authenticated;
