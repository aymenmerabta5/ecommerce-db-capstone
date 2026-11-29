-- ===========================================================================
-- Citus schema: customer is a reference table (small, joined everywhere);
-- orders is the hot table, hash-distributed by customer_id.
--
-- Note: Citus requires the distribution column to be part of every unique
-- constraint, so the primary key is (customer_id, order_id) rather than
-- order_id alone. That is a real distributed-design trade-off.
-- ===========================================================================
\set ON_ERROR_STOP on

CREATE SCHEMA IF NOT EXISTS shop;
SET search_path = shop, public;

DROP TABLE IF EXISTS shop.orders CASCADE;
DROP TABLE IF EXISTS shop.customer CASCADE;

CREATE TABLE shop.customer (
    customer_id bigint PRIMARY KEY,
    full_name   text NOT NULL,
    city        text
);

CREATE TABLE shop.orders (
    order_id    bigint NOT NULL,
    customer_id bigint NOT NULL REFERENCES shop.customer(customer_id),
    status      text NOT NULL,
    ordered_at  timestamptz NOT NULL,
    total       numeric(14,2) NOT NULL,
    PRIMARY KEY (customer_id, order_id)
);

SELECT create_reference_table('shop.customer');

-- 32 shards (the default) put 11 tasks on each of the 3 workers for only 1M
-- rows, so the coordinator waits on 11 sequential scans per worker. 12 shards
-- is 4 per worker: less fan-out, larger (cheaper) scans, same total data.
SET citus.shard_count = 12;
SELECT create_distributed_table('shop.orders', 'customer_id');

-- Deliberately no standalone index on ordered_at: the single-node schema does
-- not have one either, so both sides of the comparison run the same plans.

SELECT logicalrelid, partmethod, partkey
FROM pg_dist_partition
ORDER BY logicalrelid::text;
