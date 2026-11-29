-- ===========================================================================
-- 03_security.sql - roles, grants, row-level security
--
--   app_read  : SELECT only, sees only its own customer's orders (RLS)
--   app_write : the application role; can execute checkout and write orders
--   admin     : full access, BYPASSRLS
--
-- The application sets  SET app.customer_id = '<id>'  after authentication.
-- ===========================================================================

\set ON_ERROR_STOP on
BEGIN;
SET search_path = shop, public;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_read') THEN
        EXECUTE 'CREATE ROLE app_read NOLOGIN';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_write') THEN
        EXECUTE 'CREATE ROLE app_write NOLOGIN';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'admin') THEN
        EXECUTE 'CREATE ROLE admin NOLOGIN';
    END IF;
END $$;

ALTER ROLE admin BYPASSRLS;

GRANT USAGE ON SCHEMA shop TO app_read, app_write, admin;

-- Read role: catalog/reference data plus the customer's own orders, filtered
-- by RLS. Settlement data (payment and its inheritance children) is not part
-- of the customer-facing read path, so the blanket grant is revoked below.
GRANT SELECT ON ALL TABLES IN SCHEMA shop TO app_read;
GRANT SELECT ON shop.mv_product_sales TO app_read;
REVOKE SELECT ON shop.payment, shop.card_payment, shop.bank_transfer FROM app_read;

-- Write role: least privilege. It may read reference data, create orders and
-- lines, decrement stock, and let the audit trigger write movements.
GRANT SELECT ON ALL TABLES IN SCHEMA shop TO app_write;
-- Checkout inserts the order and its lines once, with the final total, so the
-- application role never needs UPDATE on either table. Revoke keeps this file
-- idempotent on a database that was created by an earlier version.
REVOKE UPDATE ON shop.orders, shop.order_item FROM app_write;
GRANT INSERT ON shop.orders TO app_write;
GRANT INSERT ON shop.order_item TO app_write;
GRANT INSERT, UPDATE ON shop.inventory TO app_write;
GRANT INSERT ON shop.stock_movement TO app_write;
GRANT INSERT ON shop.card_payment, shop.bank_transfer TO app_write;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA shop TO app_write;

-- Admin: full control.
GRANT ALL ON SCHEMA shop TO admin;
GRANT ALL ON ALL TABLES IN SCHEMA shop TO admin;
GRANT ALL ON ALL SEQUENCES IN SCHEMA shop TO admin;
GRANT ALL ON shop.mv_product_sales TO admin;

-- Functions and procedures
-- PostgreSQL grants EXECUTE to PUBLIC by default. Revoke that for the existing
-- routines and for future ones created by this role, so every caller must be
-- named explicitly; a future SECURITY DEFINER routine cannot inherit a public
-- API by accident.
REVOKE EXECUTE ON ALL ROUTINES IN SCHEMA shop FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA shop REVOKE EXECUTE ON ROUTINES FROM PUBLIC;
GRANT EXECUTE ON FUNCTION shop.fn_order_total(bigint)   TO app_read, app_write, admin;
GRANT EXECUTE ON FUNCTION shop.fn_available_stock(int)  TO app_read, app_write, admin;
GRANT EXECUTE ON FUNCTION shop.fn_customer_ltv(bigint)  TO app_read, app_write, admin;
GRANT EXECUTE ON FUNCTION shop.fn_refresh_sales()       TO admin;
GRANT EXECUTE ON PROCEDURE shop.sp_place_order(bigint, jsonb) TO app_write, admin;
GRANT EXECUTE ON PROCEDURE shop.sp_restock(int, int)          TO app_write, admin;

-- ---------------------------------------------------------------------------
-- Row-level security: a customer can only see (and, through the app role,
-- create) its own orders. The GUC is set per session by the application.
-- ---------------------------------------------------------------------------
-- The customer row itself is PII (email, phone, address). The blanket SELECT
-- grant above would expose every customer, so the same session GUC scopes it.
ALTER TABLE shop.customer ENABLE ROW LEVEL SECURITY;
ALTER TABLE shop.customer FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS customer_self_select ON shop.customer;
CREATE POLICY customer_self_select ON shop.customer
    FOR SELECT
    TO app_read, app_write
    USING (customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint);

-- Stock-movement history is operational data, not part of the customer-facing
-- catalog; app_read only needs the current level in inventory.
REVOKE SELECT ON shop.stock_movement FROM app_read;

ALTER TABLE shop.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE shop.orders FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS orders_customer_select ON shop.orders;
CREATE POLICY orders_customer_select ON shop.orders
    FOR SELECT
    TO app_read, app_write
    USING (customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint);

DROP POLICY IF EXISTS orders_customer_write ON shop.orders;
CREATE POLICY orders_customer_write ON shop.orders
    FOR ALL
    TO app_write
    USING (customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint)
    WITH CHECK (customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint);

-- Order lines inherit the same boundary. Without this policy app_read could
-- read every customer's lines directly, even though orders itself is filtered.
-- The EXISTS probe uses the order_item primary-key prefix (order_id), so it is
-- an index lookup, not a scan; the benchmark runs as the owner, who bypasses
-- RLS, so this check is outside the measured checkout throughput.
ALTER TABLE shop.order_item ENABLE ROW LEVEL SECURITY;
ALTER TABLE shop.order_item FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS order_item_customer_select ON shop.order_item;
CREATE POLICY order_item_customer_select ON shop.order_item
    FOR SELECT
    TO app_read, app_write
    USING (EXISTS (
        SELECT 1
          FROM shop.orders o
         WHERE o.order_id = order_item.order_id
           AND o.customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint
    ));

DROP POLICY IF EXISTS order_item_customer_insert ON shop.order_item;
CREATE POLICY order_item_customer_insert ON shop.order_item
    FOR INSERT
    TO app_write
    WITH CHECK (EXISTS (
        SELECT 1
          FROM shop.orders o
         WHERE o.order_id = order_item.order_id
           AND o.customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint
    ));

-- v_order_summary joins orders and order_item. A normal view runs with the
-- owner's rights and would bypass RLS, so make it run as the caller; app_read
-- then sees only its own rows through the view as well.
ALTER VIEW shop.v_order_summary SET (security_invoker = true);

COMMIT;
