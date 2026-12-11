CREATE OR REPLACE FUNCTION public.customer_delivery_fee()
RETURNS NUMERIC(14, 2)
LANGUAGE sql
IMMUTABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT 150::NUMERIC(14, 2);
$$;

REVOKE ALL ON FUNCTION public.customer_delivery_fee() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.customer_delivery_fee() TO anon, authenticated;
