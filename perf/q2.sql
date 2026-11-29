\echo 'Q2 - products tagged collectible AND kitchen (array containment)'
EXPLAIN (ANALYZE, BUFFERS)
SELECT product_id, sku, name, price
FROM shop.product
WHERE tags @> ARRAY['collectible','kitchen']
ORDER BY price DESC
LIMIT 50;
