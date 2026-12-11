DO $migration$
BEGIN
  LOCK TABLE public.orders IN SHARE ROW EXCLUSIVE MODE;

  IF EXISTS (
    SELECT 1
    FROM public.orders
    WHERE NOT ((
      jsonb_typeof(shipping_address) = 'object'
      AND jsonb_typeof(shipping_address->'address_line1') = 'string'
      AND btrim(COALESCE(shipping_address->>'address_line1', '')) <> ''
      AND jsonb_typeof(shipping_address->'city') = 'string'
      AND btrim(COALESCE(shipping_address->>'city', '')) <> ''
      AND (
        shipping_address->>'postal_code' IS NULL
        OR (
          jsonb_typeof(shipping_address->'postal_code') = 'string'
          AND btrim(shipping_address->>'postal_code') ~ '^[0-9]{5}$'
        )
      )
    ) IS TRUE)
  ) THEN
    RAISE EXCEPTION 'Existing orders have invalid shipping addresses; resolve them before adding the constraint.';
  END IF;

  ALTER TABLE public.orders
    DROP CONSTRAINT IF EXISTS orders_shipping_address_delivery_fields_check;

  ALTER TABLE public.orders
    ADD CONSTRAINT orders_shipping_address_delivery_fields_check
    CHECK ((
      jsonb_typeof(shipping_address) = 'object'
      AND jsonb_typeof(shipping_address->'address_line1') = 'string'
      AND btrim(COALESCE(shipping_address->>'address_line1', '')) <> ''
      AND jsonb_typeof(shipping_address->'city') = 'string'
      AND btrim(COALESCE(shipping_address->>'city', '')) <> ''
      AND (
        shipping_address->>'postal_code' IS NULL
        OR (
          jsonb_typeof(shipping_address->'postal_code') = 'string'
          AND btrim(shipping_address->>'postal_code') ~ '^[0-9]{5}$'
        )
      )
    ) IS TRUE) NOT VALID;
END;
$migration$;
