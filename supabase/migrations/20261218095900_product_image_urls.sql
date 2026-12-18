DO $migration$
DECLARE
  updated_products INTEGER;
BEGIN
  UPDATE public.products AS product
  SET image_url = image_mapping.image_url
  FROM (
    VALUES
      ('NB-185285-12', '/assets/images/products/notebook.jpg'),
      ('NB-185285-25', '/assets/images/products/notebook.jpg'),
      ('NB-185285-33', '/assets/images/products/notebook.jpg'),
      ('RG-1524-18', '/assets/images/products/register.jpg'),
      ('RG-1524-25', '/assets/images/products/register.jpg'),
      ('RG-1524-35', '/assets/images/products/register.jpg'),
      ('RR-1626-66', '/assets/images/products/ruff-register.jpg'),
      ('AS-REAM', '/assets/images/products/answer-sheet-ream.jpg')
  ) AS image_mapping(sku, image_url)
  WHERE product.sku = image_mapping.sku;

  GET DIAGNOSTICS updated_products = ROW_COUNT;
  IF updated_products <> 8 THEN
    RAISE EXCEPTION 'Expected to update image URLs for 8 SKUs; updated %', updated_products;
  END IF;
END;
$migration$;
