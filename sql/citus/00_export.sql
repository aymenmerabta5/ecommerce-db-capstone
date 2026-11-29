-- Export the exact same rows from the single-node database for a fair test.
\set ON_ERROR_STOP on

COPY (
    SELECT customer_id, full_name, (ship_address).city AS city
    FROM shop.customer
) TO '/data/customers_citus.csv' WITH (FORMAT csv, HEADER true);

COPY (
    SELECT order_id,
           customer_id,
           status,
           to_char(ordered_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS ordered_at,
           total
    FROM shop.orders
    WHERE order_id <= 1000000   -- the seeded 1M; excludes stress/demo rows
) TO '/data/orders_citus.csv' WITH (FORMAT csv, HEADER true);

\echo 'Citus CSV export complete.'
