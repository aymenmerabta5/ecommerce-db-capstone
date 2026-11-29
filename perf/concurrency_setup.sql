-- Reset the race: one unit of product 1, no recent demo orders or audit rows.
\set ON_ERROR_STOP on

DELETE FROM shop.orders
 WHERE customer_id = 1
   AND ordered_at > now() - interval '1 hour';

BEGIN;
ALTER TABLE shop.inventory DISABLE TRIGGER trg_inventory_audit;
UPDATE shop.inventory SET qty_on_hand = 1 WHERE product_id = 1;
ALTER TABLE shop.inventory ENABLE TRIGGER trg_inventory_audit;
COMMIT;

DELETE FROM shop.stock_movement WHERE product_id = 1;

SELECT qty_on_hand AS stock_before FROM shop.inventory WHERE product_id = 1;
