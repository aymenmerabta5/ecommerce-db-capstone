\echo '--- row counts'
SELECT 'customer' AS table_name, count(*) FROM shop.customer
UNION ALL SELECT 'product', count(*) FROM shop.product
UNION ALL SELECT 'orders', count(*) FROM shop.orders
UNION ALL SELECT 'order_item', count(*) FROM shop.order_item
UNION ALL SELECT 'payment', count(*) FROM shop.payment
UNION ALL SELECT 'review', count(*) FROM shop.review
ORDER BY 1;

\echo '--- checkout as app_write (RLS session GUC set to customer 42)'
SET ROLE app_write;
SET app.customer_id = '42';
CALL shop.sp_place_order(
    42::bigint,
    '[{"product_id":1,"qty":2},{"product_id":2,"qty":1}]'::jsonb,
    NULL
);
RESET ROLE;

\echo '--- the new order, its lines, cached total vs recomputed total'
SELECT o.order_id, o.customer_id, o.status, o.total,
       shop.fn_order_total(o.order_id) AS recomputed,
       (o.total = shop.fn_order_total(o.order_id)) AS total_ok
FROM shop.orders o
ORDER BY o.order_id DESC
LIMIT 1;

SELECT order_id, product_id, qty, unit_price
FROM shop.order_item
WHERE order_id = (SELECT max(order_id) FROM shop.orders)
ORDER BY product_id;

\echo '--- trigger audit rows from that checkout'
SELECT movement_id, product_id, delta, reason, order_id
FROM shop.stock_movement
ORDER BY movement_id DESC
LIMIT 5;

\echo '--- inheritance: one logical payment table, two physical child tables'
SELECT method, count(*) FROM shop.payment GROUP BY method ORDER BY method;
SELECT 'card_payment' AS child, count(*) FROM shop.card_payment
UNION ALL SELECT 'bank_transfer', count(*) FROM shop.bank_transfer;

\echo '--- RLS: app_read with no customer GUC sees nothing'
SET ROLE app_read;
SET app.customer_id = '';
SELECT count(*) AS visible_without_guc FROM shop.orders;

\echo '--- RLS: app_read as customer 42 sees only customer 42'
SET app.customer_id = '42';
SELECT count(*) AS visible_as_42 FROM shop.orders;
SELECT count(*) AS other_customers_visible
FROM shop.orders
WHERE customer_id <> 42;
SELECT count(*) AS lines_visible FROM shop.order_item;
SELECT count(*) AS summary_visible FROM shop.v_order_summary;
RESET ROLE;

\echo '--- RLS: customer PII is scoped to the session customer'
SET ROLE app_read;
SET app.customer_id = '';
SELECT count(*) AS customers_without_guc FROM shop.customer;
SET app.customer_id = '42';
SELECT count(*) AS customers_as_42 FROM shop.customer;
RESET ROLE;
SET ROLE admin;
SELECT count(*) AS customers_as_admin FROM shop.customer;
RESET ROLE;

\echo '--- expected line count for customer 42 (owner view, no RLS)'
SELECT count(*) AS expected_lines
FROM shop.order_item
WHERE order_id IN (SELECT order_id FROM shop.orders WHERE customer_id = 42);

\echo '--- RLS: settlement tables are not exposed to app_read'
SET ROLE app_read;
DO $$
BEGIN
    PERFORM 1 FROM shop.payment LIMIT 1;
    RAISE EXCEPTION 'app_read was able to read shop.payment';
EXCEPTION
    WHEN insufficient_privilege THEN
        RAISE NOTICE 'shop.payment correctly denied to app_read';
END $$;
RESET ROLE;

\echo '--- admin bypasses RLS'
SET ROLE admin;
SELECT count(*) AS visible_as_admin FROM shop.orders;
RESET ROLE;

\echo '--- views and materialized view'
SELECT * FROM shop.v_order_summary ORDER BY order_id DESC LIMIT 3;
SELECT * FROM shop.v_product_catalog WHERE product_id = 1;

SELECT count(*) AS matview_products FROM shop.mv_product_sales;
SELECT product_id, sku, units_sold, revenue
FROM shop.mv_product_sales
ORDER BY revenue DESC
LIMIT 5;
