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
    AND p.disabled_at IS NULL
$$;

CREATE OR REPLACE FUNCTION public.current_profile_is_active()
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles AS p
    WHERE p.id = (SELECT auth.uid())
      AND p.disabled_at IS NULL
  )
$$;

CREATE OR REPLACE FUNCTION public.current_customer_profile_is_active()
RETURNS BOOLEAN
LANGUAGE SQL
STABLE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles AS p
    WHERE p.id = (SELECT auth.uid())
      AND p.role = 'customer'
      AND p.disabled_at IS NULL
  )
$$;

REVOKE ALL ON FUNCTION public.current_app_role() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.current_profile_is_active() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.current_customer_profile_is_active() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.current_app_role() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_profile_is_active() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_customer_profile_is_active()
  TO authenticated;

DROP POLICY IF EXISTS profiles_read_self_or_admin ON public.profiles;
CREATE POLICY profiles_read_self_or_admin
  ON public.profiles FOR SELECT TO authenticated
  USING (
    (id = (SELECT auth.uid()) AND public.current_profile_is_active())
    OR public.current_app_role() = 'admin'
  );

DROP POLICY IF EXISTS employees_read_self ON public.employees;
CREATE POLICY employees_read_self
  ON public.employees FOR SELECT TO authenticated
  USING (id = public.current_employee_id());

DROP POLICY IF EXISTS orders_read_owner_or_admin ON public.orders;
CREATE POLICY orders_read_owner_or_admin
  ON public.orders FOR SELECT TO authenticated
  USING (
    (
      customer_id = (SELECT auth.uid())
      AND public.current_customer_profile_is_active()
    )
    OR public.current_app_role() = 'admin'
  );

DROP POLICY IF EXISTS order_items_read_owner_or_admin ON public.order_items;
CREATE POLICY order_items_read_owner_or_admin
  ON public.order_items FOR SELECT TO authenticated
  USING (
    (
      EXISTS (
        SELECT 1
        FROM public.orders AS o
        WHERE o.id = order_items.order_id
          AND o.customer_id = (SELECT auth.uid())
      )
      AND public.current_customer_profile_is_active()
    )
    OR public.current_app_role() = 'admin'
  );

DROP POLICY IF EXISTS order_history_read_owner_or_admin ON public.order_history;
CREATE POLICY order_history_read_owner_or_admin
  ON public.order_history FOR SELECT TO authenticated
  USING (
    (
      EXISTS (
        SELECT 1
        FROM public.orders AS o
        WHERE o.id = order_history.order_id
          AND o.customer_id = (SELECT auth.uid())
      )
      AND public.current_customer_profile_is_active()
    )
    OR public.current_app_role() = 'admin'
  );

DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.employees AS e
    JOIN public.profiles AS p ON p.id = e.profile_id
    WHERE p.role <> 'employee'
  ) THEN
    RAISE EXCEPTION
      'Employee/profile role mismatch exists; reconcile it before remediation';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_employee_profile_role()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_role TEXT;
BEGIN
  SELECT p.role
  INTO v_role
  FROM public.profiles AS p
  WHERE p.id = NEW.profile_id
  FOR SHARE;

  IF v_role IS DISTINCT FROM 'employee' THEN
    RAISE EXCEPTION 'Employee records must reference employee profiles'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_employee_profile_role_mismatch()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
BEGIN
  IF NEW.role IS DISTINCT FROM 'employee'
    AND EXISTS (
      SELECT 1
      FROM public.employees AS e
      WHERE e.profile_id = NEW.id
    )
  THEN
    RAISE EXCEPTION
      'A profile linked to an employee record must retain the employee role'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_active_employee_assignment()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_eligible BOOLEAN;
BEGIN
  IF TG_OP = 'UPDATE'
    AND NEW.assigned_employee_id IS NOT DISTINCT FROM OLD.assigned_employee_id
  THEN
    RETURN NEW;
  END IF;

  SELECT (
      e.is_active
      AND p.role = 'employee'
      AND p.disabled_at IS NULL
    )
  INTO v_eligible
  FROM public.employees AS e
  JOIN public.profiles AS p ON p.id = e.profile_id
  WHERE e.id = NEW.assigned_employee_id
  FOR SHARE OF e, p;

  IF NOT FOUND OR v_eligible IS NOT TRUE THEN
    RAISE EXCEPTION
      'New production task assignments require an active employee profile'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_employee_profile_role() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prevent_employee_profile_role_mismatch() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.enforce_active_employee_assignment() FROM PUBLIC;

DROP TRIGGER IF EXISTS employees_require_employee_profile_role
  ON public.employees;
CREATE TRIGGER employees_require_employee_profile_role
  BEFORE INSERT OR UPDATE OF profile_id ON public.employees
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_employee_profile_role();

DROP TRIGGER IF EXISTS profiles_prevent_employee_role_mismatch
  ON public.profiles;
CREATE TRIGGER profiles_prevent_employee_role_mismatch
  BEFORE UPDATE OF role ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_employee_profile_role_mismatch();

DROP TRIGGER IF EXISTS production_tasks_require_active_employee
  ON public.production_tasks;
CREATE TRIGGER production_tasks_require_active_employee
  BEFORE INSERT OR UPDATE OF assigned_employee_id ON public.production_tasks
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_active_employee_assignment();

CREATE OR REPLACE FUNCTION public.validate_production_wastage_transaction()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
DECLARE
  v_order_item_id UUID;
  v_transaction_type TEXT;
  v_raw_material_id UUID;
  v_order_id UUID;
  v_production_task_id UUID;
  v_transaction_order_item_id UUID;
  v_quantity_delta NUMERIC(14, 4);
  v_reserved_delta NUMERIC(14, 4);
  v_idempotency_key UUID;
BEGIN
  SELECT t.order_item_id
  INTO v_order_item_id
  FROM public.production_tasks AS t
  WHERE t.id = NEW.production_task_id
    AND t.order_id = NEW.order_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wastage task does not belong to the supplied order'
      USING ERRCODE = '23514';
  END IF;

  SELECT
    it.transaction_type,
    it.raw_material_id,
    it.order_id,
    it.production_task_id,
    it.order_item_id,
    it.quantity_delta,
    it.reserved_delta,
    it.idempotency_key
  INTO
    v_transaction_type,
    v_raw_material_id,
    v_order_id,
    v_production_task_id,
    v_transaction_order_item_id,
    v_quantity_delta,
    v_reserved_delta,
    v_idempotency_key
  FROM public.inventory_transactions AS it
  WHERE it.id = NEW.inventory_transaction_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wastage inventory transaction does not exist'
      USING ERRCODE = '23503';
  END IF;

  IF v_transaction_type IS DISTINCT FROM 'production_wastage'
    OR v_raw_material_id IS DISTINCT FROM NEW.raw_material_id
    OR v_order_id IS DISTINCT FROM NEW.order_id
    OR v_production_task_id IS DISTINCT FROM NEW.production_task_id
    OR v_transaction_order_item_id IS DISTINCT FROM v_order_item_id
    OR v_quantity_delta IS DISTINCT FROM (-NEW.quantity)
    OR v_reserved_delta IS DISTINCT FROM (-NEW.quantity)
    OR v_idempotency_key IS DISTINCT FROM NEW.idempotency_key
  THEN
    RAISE EXCEPTION
      'Wastage record must exactly match its production-wastage transaction'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.require_wastage_record_for_transaction()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'Inventory transaction identifiers are immutable'
      USING ERRCODE = '55000';
  END IF;

  IF NEW.transaction_type = 'production_wastage'
    OR EXISTS (
      SELECT 1
      FROM public.production_wastage AS w
      WHERE w.inventory_transaction_id = NEW.id
    )
  THEN
    IF NEW.transaction_type IS DISTINCT FROM 'production_wastage'
      OR NOT EXISTS (
      SELECT 1
      FROM public.production_wastage AS w
      JOIN public.production_tasks AS t
        ON t.id = w.production_task_id
       AND t.order_id = w.order_id
      WHERE w.inventory_transaction_id = NEW.id
        AND w.raw_material_id = NEW.raw_material_id
        AND w.order_id = NEW.order_id
        AND w.production_task_id = NEW.production_task_id
        AND t.order_item_id = NEW.order_item_id
        AND w.quantity = -NEW.quantity_delta
        AND w.quantity = -NEW.reserved_delta
        AND w.idempotency_key = NEW.idempotency_key
      )
    THEN
      RAISE EXCEPTION
        'Production-wastage transactions require a matching wastage record'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_production_wastage_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $$
BEGIN
  RAISE EXCEPTION 'Production wastage records are not deletable'
    USING ERRCODE = '55000';

  RETURN OLD;
END;
$$;

REVOKE ALL ON FUNCTION public.validate_production_wastage_transaction()
  FROM PUBLIC;
REVOKE ALL ON FUNCTION public.require_wastage_record_for_transaction()
  FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prevent_production_wastage_delete() FROM PUBLIC;

DROP TRIGGER IF EXISTS production_wastage_validate_transaction
  ON public.production_wastage;
CREATE TRIGGER production_wastage_validate_transaction
  BEFORE INSERT OR UPDATE ON public.production_wastage
  FOR EACH ROW
  EXECUTE FUNCTION public.validate_production_wastage_transaction();

DROP TRIGGER IF EXISTS production_wastage_prevent_delete
  ON public.production_wastage;
CREATE TRIGGER production_wastage_prevent_delete
  BEFORE DELETE ON public.production_wastage
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_production_wastage_delete();

DROP TRIGGER IF EXISTS inventory_transactions_require_wastage_record
  ON public.inventory_transactions;
CREATE CONSTRAINT TRIGGER inventory_transactions_require_wastage_record
  AFTER INSERT OR UPDATE ON public.inventory_transactions
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  EXECUTE FUNCTION public.require_wastage_record_for_transaction();

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.production_wastage, public.inventory_transactions
  FROM anon, authenticated;
