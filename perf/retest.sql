\set ON_ERROR_STOP on
DROP INDEX IF EXISTS shop.idx_product_tags;
DROP INDEX IF EXISTS shop.idx_order_item_product;
ANALYZE shop.product;
ANALYZE shop.order_item;

\echo '=== Q2 BEFORE (collectible + kitchen) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT product_id, sku, name, price
FROM shop.product
WHERE tags @> ARRAY['collectible','kitchen']
ORDER BY price DESC
LIMIT 50;

\echo '=== Q3 BEFORE (sales history of one product) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT o.order_id, o.ordered_at, oi.qty, oi.unit_price
FROM shop.order_item oi
JOIN shop.orders o ON o.order_id = oi.order_id
WHERE oi.product_id = 4242
ORDER BY o.ordered_at DESC
LIMIT 20;

CREATE INDEX idx_product_tags ON shop.product USING gin (tags);
CREATE INDEX idx_order_item_product ON shop.order_item (product_id);
ANALYZE shop.product;
ANALYZE shop.order_item;

\echo '=== Q2 AFTER ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT product_id, sku, name, price
FROM shop.product
WHERE tags @> ARRAY['collectible','kitchen']
ORDER BY price DESC
LIMIT 50;

\echo '=== Q3 AFTER ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT o.order_id, o.ordered_at, oi.qty, oi.unit_price
FROM shop.order_item oi
JOIN shop.orders o ON o.order_id = oi.order_id
WHERE oi.product_id = 4242
ORDER BY o.ordered_at DESC
LIMIT 20;
