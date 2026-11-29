\set ON_ERROR_STOP on

-- inventory is the only table updated in place on every checkout: ~36k row
-- updates/s at peak, i.e. every row is rewritten every few seconds.
--
--   fillfactor 70        -> the update stays on the same page (HOT), so no
--                           index tuple is written and far less WAL is emitted.
--                           Measured: 1.04M of 1.27M updates were HOT.
--   vacuum_scale 0.02    -> dead tuples are recycled quickly; the table is
--                           only ~14 MB, so a vacuum pass costs milliseconds.
--   cost_delay 0/limit    -> let that pass finish at full speed instead of
--                           trickling for seconds behind the writers.
--   analyze_scale 0.5    -> autoanalyze on a table under constant update is
--                           pure overhead: the checkout query is a primary-key
--                           lookup and does not depend on fresh statistics.
--                           The earlier 0.01 setting re-analyzed every 1,000
--                           changes and measurably destroyed throughput.
ALTER TABLE shop.inventory SET (
    fillfactor                      = 70,
    autovacuum_vacuum_scale_factor  = 0.02,
    autovacuum_vacuum_cost_delay    = 0,
    autovacuum_vacuum_cost_limit    = 10000,
    autovacuum_analyze_scale_factor = 0.5
);

-- orders and order_item are append-only during checkout. The seed rewrites
-- every order total once, so a moderate threshold cleans that up in short
-- batches. Aggressive analyze settings here only add I/O to the hot path.
ALTER TABLE shop.orders SET (
    autovacuum_vacuum_scale_factor  = 0.05,
    autovacuum_analyze_scale_factor = 0.1
);

ALTER TABLE shop.order_item SET (
    autovacuum_vacuum_scale_factor  = 0.05,
    autovacuum_analyze_scale_factor = 0.1
);

-- Apply the new fillfactor to the pages that already exist.
VACUUM (FULL, ANALYZE) shop.inventory;

SELECT relname,
       reloptions
FROM pg_class
WHERE relnamespace = 'shop'::regnamespace
  AND relname IN ('inventory', 'orders', 'order_item')
ORDER BY relname;
