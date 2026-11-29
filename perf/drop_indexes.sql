-- Restore the honest "before" state: no performance indexes.
DROP INDEX IF EXISTS shop.idx_orders_customer_date;
DROP INDEX IF EXISTS shop.idx_orders_ordered_at;
DROP INDEX IF EXISTS shop.idx_product_tags;
DROP INDEX IF EXISTS shop.idx_order_item_product;
DROP INDEX IF EXISTS shop.idx_product_category;
DROP INDEX IF EXISTS shop.idx_review_product_date;

ANALYZE shop.orders;
ANALYZE shop.order_item;
ANALYZE shop.product;
ANALYZE shop.review;
