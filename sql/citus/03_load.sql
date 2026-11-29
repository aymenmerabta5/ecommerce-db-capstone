-- Load the single-node export into the distributed tables.
\set ON_ERROR_STOP on

TRUNCATE shop.orders, shop.customer CASCADE;

COPY shop.customer (customer_id, full_name, city)
FROM '/data/customers_citus.csv' WITH (FORMAT csv, HEADER true);

COPY shop.orders (order_id, customer_id, status, ordered_at, total)
FROM '/data/orders_citus.csv' WITH (FORMAT csv, HEADER true);

ANALYZE shop.customer;
ANALYZE shop.orders;

SELECT count(*) AS orders, count(DISTINCT customer_id) AS customers
FROM shop.orders;
