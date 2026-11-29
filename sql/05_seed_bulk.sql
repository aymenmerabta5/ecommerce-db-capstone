\set ON_ERROR_STOP on
\timing on
SELECT setseed(0.4242);

BEGIN;
SET search_path = shop, public;

-- ---------------------------------------------------------------------------
-- Orders spread over two years
-- ---------------------------------------------------------------------------
INSERT INTO shop.orders (order_id, customer_id, status, ordered_at, total, ship_address)
SELECT s.order_id,
       s.customer_id,
       s.status,
       s.ordered_at,
       0,
       c.ship_address
FROM (
    SELECT g AS order_id,
           (1 + floor(random() * 10000))::int AS customer_id,
           CASE WHEN g % 100 < 55 THEN 'delivered'
                WHEN g % 100 < 80 THEN 'shipped'
                WHEN g % 100 < 95 THEN 'paid'
                ELSE 'cancelled'
           END AS status,
           timestamptz '2024-01-01 00:00:00+00'
             + (random() * 730) * interval '1 day'
             + (random() * 86400) * interval '1 second' AS ordered_at
    FROM generate_series(1, 1000000) AS g
) s
JOIN shop.customer c ON c.customer_id = s.customer_id;

-- ---------------------------------------------------------------------------
-- Three lines per order.
--
-- A uniform random product per line produces a degenerate graph: almost every
-- product pair co-occurs once, so BOUGHT_WITH has no signal. Purely
-- single-category baskets are also degenerate in the other direction: 108
-- disconnected cliques with no path between them.
--
-- Real baskets are category-coherent, popularity-skewed and occasionally
-- mixed. So each line independently:
--   * 90% uses the order's theme category, 10% a random other category
--     (bridges between category communities);
--   * 85% draws from that category's 20 best sellers, 15% from its full
--     926-product range (a long tail that still sells).
-- The picks are materialised first because random() is volatile: a plain
-- LATERAL that does not reference the outer row is evaluated only once.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE cat_product AS
SELECT category_id,
       (row_number() OVER (PARTITION BY category_id ORDER BY product_id) - 1)::int AS ord,
       product_id
FROM shop.product;

CREATE INDEX ON cat_product (category_id, ord);

CREATE TEMP TABLE basket_pick AS
SELECT o.order_id,
       k,
       CASE WHEN random() < 0.10
            THEN 1 + floor(random() * 108)::int
            ELSE 1 + ((o.order_id * 7919) % 108)::int
       END AS category_id,
       CASE WHEN random() < 0.85
            THEN floor(random() * 20)::int
            ELSE floor(random() * 926)::int
       END AS ord
FROM shop.orders o
CROSS JOIN generate_series(1, 3) AS k;

INSERT INTO shop.order_item (order_id, product_id, qty, unit_price)
SELECT b.order_id,
       cp.product_id,
       1 + (b.order_id % 3),
       p.price
FROM basket_pick b
JOIN cat_product cp
  ON cp.category_id = b.category_id
 AND cp.ord         = b.ord
JOIN shop.product p ON p.product_id = cp.product_id
ON CONFLICT (order_id, product_id) DO NOTHING;

DROP TABLE basket_pick;
DROP TABLE cat_product;

-- ---------------------------------------------------------------------------
-- Cache the order total (the procedure maintains it for new orders)
-- ---------------------------------------------------------------------------
UPDATE shop.orders o
SET total = t.total
FROM (
    SELECT order_id, sum(qty * unit_price)::numeric(14,2) AS total
    FROM shop.order_item
    GROUP BY order_id
) t
WHERE t.order_id = o.order_id;

-- ---------------------------------------------------------------------------
-- Payments: 75% card, 25% bank transfer. Insert into the child tables only,
-- so a SELECT on payment sees every row exactly once through inheritance.
-- ---------------------------------------------------------------------------
INSERT INTO shop.card_payment
    (payment_id, order_id, amount, paid_at, method, card_last4, brand, auth_code)
SELECT g,
       g,
       o.total,
       o.ordered_at + interval '5 minutes',
       'card',
       lpad((floor(random() * 10000))::int::text, 4, '0'),
       (ARRAY['visa','mastercard','amex'])[1 + floor(random() * 3)::int],
       'AUTH' || g
FROM generate_series(1, 200000) AS g
JOIN shop.orders o ON o.order_id = g
WHERE g % 4 <> 0
  AND o.total > 0;

INSERT INTO shop.bank_transfer
    (payment_id, order_id, amount, paid_at, method, iban, bank_name)
SELECT g,
       g,
       o.total,
       o.ordered_at + interval '10 minutes',
       'transfer',
       'DZ' || lpad(g::text, 20, '0'),
       (ARRAY['BNA','CPA','BADR','AGB'])[1 + floor(random() * 4)::int]
FROM generate_series(1, 200000) AS g
JOIN shop.orders o ON o.order_id = g
WHERE g % 4 = 0
  AND o.total > 0;

-- ---------------------------------------------------------------------------
-- Reviews
-- ---------------------------------------------------------------------------
INSERT INTO shop.review (product_id, customer_id, rating, title, body, created_at)
SELECT (1 + floor(random() * 100000))::int,
       (1 + floor(random() * 10000))::int,
       (1 + floor(random() * 5))::int,
       (ARRAY['Great','Good','Average','Poor','Excellent'])[1 + floor(random() * 5)::int],
       'Generated review for volume testing.',
       timestamptz '2024-01-01' + (random() * 730) * interval '1 day'
FROM generate_series(1, 300000)
ON CONFLICT (product_id, customer_id) DO NOTHING;

COMMIT;

-- ---------------------------------------------------------------------------
-- Explicit IDs were used above, so move every sequence past the seeded range.
-- Otherwise the first checkout would collide with order_id = 1.
-- ---------------------------------------------------------------------------
SELECT setval(pg_get_serial_sequence('shop.customer', 'customer_id'),
              (SELECT max(customer_id) FROM shop.customer));
SELECT setval(pg_get_serial_sequence('shop.category', 'category_id'),
              (SELECT max(category_id) FROM shop.category));
SELECT setval(pg_get_serial_sequence('shop.product', 'product_id'),
              (SELECT max(product_id) FROM shop.product));
SELECT setval(pg_get_serial_sequence('shop.orders', 'order_id'),
              (SELECT max(order_id) FROM shop.orders));
SELECT setval(pg_get_serial_sequence('shop.review', 'review_id'),
              (SELECT max(review_id) FROM shop.review));
SELECT setval(pg_get_serial_sequence('shop.payment', 'payment_id'), 200000);

-- ---------------------------------------------------------------------------
-- Statistics + materialized view
-- ---------------------------------------------------------------------------
VACUUM (ANALYZE) shop.orders;
VACUUM (ANALYZE) shop.order_item;
VACUUM (ANALYZE) shop.product;
VACUUM (ANALYZE) shop.customer;
VACUUM (ANALYZE) shop.review;
VACUUM (ANALYZE) shop.inventory;
ANALYZE shop.category;
ANALYZE shop.payment;
ANALYZE shop.card_payment;
ANALYZE shop.bank_transfer;

REFRESH MATERIALIZED VIEW shop.mv_product_sales;
ANALYZE shop.mv_product_sales;

SELECT 'orders'      AS table_name, count(*) FROM shop.orders
UNION ALL SELECT 'order_item',  count(*) FROM shop.order_item
UNION ALL SELECT 'payment',     count(*) FROM shop.payment
UNION ALL SELECT 'review',      count(*) FROM shop.review
UNION ALL SELECT 'stock_movement', count(*) FROM shop.stock_movement;
