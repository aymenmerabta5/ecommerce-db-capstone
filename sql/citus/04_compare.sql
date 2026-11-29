\echo 'Citus: shard placement'
SELECT nodename, count(*) AS shards
FROM citus_shards
GROUP BY nodename
ORDER BY nodename;

\echo 'Citus: customer revenue, Q1 2025 (grouped on the distribution column)'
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

\echo 'Citus: full-scan aggregation (parallel across shards)'
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) AS orders, sum(total)::numeric(18,2) AS revenue
FROM shop.orders;
