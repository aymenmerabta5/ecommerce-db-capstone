\set ON_ERROR_STOP on
BEGIN;

-- Q1: a customer's recent orders. Composite B-tree, most selective first.
CREATE INDEX IF NOT EXISTS idx_orders_customer_date
    ON shop.orders (customer_id, ordered_at DESC);

-- Q2: array containment on tags. GIN is the only index type that serves @>.
CREATE INDEX IF NOT EXISTS idx_product_tags
    ON shop.product USING gin (tags);

-- Q3: sales history of one product (join support on the 3M-row table).
CREATE INDEX IF NOT EXISTS idx_order_item_product
    ON shop.order_item (product_id);

-- Category roll-ups and review lookups (read-side support, no write cost on
-- the checkout path).
CREATE INDEX IF NOT EXISTS idx_product_category
    ON shop.product (category_id);
CREATE INDEX IF NOT EXISTS idx_review_product_date
    ON shop.review (product_id, created_at DESC);

COMMIT;

ANALYZE shop.orders;
ANALYZE shop.order_item;
ANALYZE shop.product;
ANALYZE shop.review;
