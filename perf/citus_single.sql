\echo 'Single node: customer revenue, Q1 2025'
EXPLAIN (ANALYZE, BUFFERS)
SELECT customer_id,
       count(*) AS orders,
       sum(total)::numeric(16,2) AS revenue
FROM shop.orders
WHERE ordered_at >= timestamptz '2025-01-01'
  AND ordered_at <  timestamptz '2025-04-01'
GROUP BY customer_id
ORDER BY revenue DESC
LIMIT 20;

\echo 'Single node: full-scan aggregation'
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) AS orders, sum(total)::numeric(18,2) AS revenue
FROM shop.orders;
