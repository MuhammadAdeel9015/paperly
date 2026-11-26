DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.production_wastage AS w
    LEFT JOIN public.production_tasks AS t
      ON t.id = w.production_task_id
     AND t.order_id = w.order_id
    LEFT JOIN public.inventory_transactions AS it
      ON it.id = w.inventory_transaction_id
    WHERE t.id IS NULL
      OR it.id IS NULL
      OR it.transaction_type IS DISTINCT FROM 'production_wastage'
      OR it.raw_material_id IS DISTINCT FROM w.raw_material_id
      OR it.order_id IS DISTINCT FROM w.order_id
      OR it.production_task_id IS DISTINCT FROM w.production_task_id
      OR it.order_item_id IS DISTINCT FROM t.order_item_id
      OR it.quantity_delta IS DISTINCT FROM -w.quantity
      OR it.reserved_delta IS DISTINCT FROM -w.quantity
      OR it.idempotency_key IS DISTINCT FROM w.idempotency_key
  ) THEN
    RAISE EXCEPTION
      'Existing production wastage records do not match their inventory transactions';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.inventory_transactions AS it
    WHERE it.transaction_type = 'production_wastage'
      AND NOT EXISTS (
        SELECT 1
        FROM public.production_wastage AS w
        JOIN public.production_tasks AS t
          ON t.id = w.production_task_id
         AND t.order_id = w.order_id
        WHERE w.inventory_transaction_id = it.id
          AND w.raw_material_id = it.raw_material_id
          AND w.order_id = it.order_id
          AND w.production_task_id = it.production_task_id
          AND t.order_item_id = it.order_item_id
          AND w.quantity = -it.quantity_delta
          AND w.quantity = -it.reserved_delta
          AND w.idempotency_key = it.idempotency_key
      )
  ) THEN
    RAISE EXCEPTION
      'Existing production-wastage transactions do not have matching wastage records';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_production_wastage_transaction_reassignment()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.inventory_transaction_id IS DISTINCT FROM OLD.inventory_transaction_id THEN
    RAISE EXCEPTION
      'A production wastage record cannot be reassigned to another inventory transaction'
      USING ERRCODE = '55000';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL
  ON FUNCTION public.prevent_production_wastage_transaction_reassignment()
  FROM PUBLIC;

DROP TRIGGER IF EXISTS production_wastage_prevent_transaction_reassignment
  ON public.production_wastage;
CREATE TRIGGER production_wastage_prevent_transaction_reassignment
  BEFORE UPDATE OF inventory_transaction_id ON public.production_wastage
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_production_wastage_transaction_reassignment();
