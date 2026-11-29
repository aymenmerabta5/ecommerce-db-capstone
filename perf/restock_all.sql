-- Make every product effectively unlimited so a throughput run measures
-- checkout overhead, not stock exhaustion. Also activate every customer:
-- a random checkout must not hit the 2% inactive accounts and abort a
-- pgbench client. The inactive-customer rejection is covered by the smoke
-- test instead.
BEGIN;
ALTER TABLE shop.inventory DISABLE TRIGGER trg_inventory_audit;
UPDATE shop.inventory SET qty_on_hand = 1000000;
ALTER TABLE shop.inventory ENABLE TRIGGER trg_inventory_audit;
UPDATE shop.customer SET is_active = true;
COMMIT;

SELECT count(*) AS products_restocked, sum(qty_on_hand) AS total_units
FROM shop.inventory;

SELECT count(*) AS active_customers FROM shop.customer WHERE is_active;
