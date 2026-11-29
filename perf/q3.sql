\echo 'Q3 - sales history of product 4242 (3M-line table, no FK index)'
EXPLAIN (ANALYZE, BUFFERS)
SELECT o.order_id, o.ordered_at, oi.qty, oi.unit_price
FROM shop.order_item oi
JOIN shop.orders o ON o.order_id = oi.order_id
WHERE oi.product_id = 4242
ORDER BY o.ordered_at DESC
LIMIT 20;
