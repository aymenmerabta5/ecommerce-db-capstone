\echo 'Q1 - a customer order history (customer 4242, since 2025-01-01)'
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, ordered_at, status, total
FROM shop.orders
WHERE customer_id = 4242
  AND ordered_at >= timestamptz '2025-01-01'
ORDER BY ordered_at DESC
LIMIT 20;
