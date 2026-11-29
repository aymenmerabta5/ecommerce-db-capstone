\set ON_ERROR_STOP on
BEGIN;
SET search_path = shop, public;

-- ---------------------------------------------------------------------------
-- Functions
-- ---------------------------------------------------------------------------

-- Derived value: the true total of an order, computed from its lines.
CREATE OR REPLACE FUNCTION shop.fn_order_total(p_order_id bigint)
RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT coalesce(sum(qty * unit_price), 0)::numeric(14,2)
    FROM shop.order_item
    WHERE order_id = p_order_id;
$$;

-- Derived value: stock currently available for a product (0 if never stocked).
CREATE OR REPLACE FUNCTION shop.fn_available_stock(p_product_id int)
RETURNS int
LANGUAGE sql
STABLE
AS $$
    SELECT coalesce(
        (SELECT qty_on_hand FROM shop.inventory WHERE product_id = p_product_id),
        0
    );
$$;

-- Derived value: lifetime value of a customer, excluding cancelled/refunded.
CREATE OR REPLACE FUNCTION shop.fn_customer_ltv(p_customer_id bigint)
RETURNS numeric
LANGUAGE sql
STABLE
AS $$
    SELECT coalesce(sum(total), 0)::numeric(14,2)
    FROM shop.orders
    WHERE customer_id = p_customer_id
      AND status IN ('paid','shipped','delivered');
$$;

-- ---------------------------------------------------------------------------
-- Trigger: every stock change is audited, and updated_at is maintained.
-- The checkout procedure sets app.order_id (transaction-local) so the audit
-- row can point back to the order that caused the movement.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION shop.fn_inventory_audit()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_order_id bigint;
BEGIN
    IF NEW.qty_on_hand = OLD.qty_on_hand THEN
        RETURN NEW;
    END IF;

    v_order_id := NULLIF(current_setting('app.order_id', true), '')::bigint;

    INSERT INTO shop.stock_movement (product_id, delta, reason, order_id)
    VALUES (
        NEW.product_id,
        NEW.qty_on_hand - OLD.qty_on_hand,
        CASE WHEN NEW.qty_on_hand < OLD.qty_on_hand THEN 'sale' ELSE 'restock' END,
        v_order_id
    );

    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_inventory_audit ON shop.inventory;

CREATE TRIGGER trg_inventory_audit
BEFORE UPDATE OF qty_on_hand ON shop.inventory
FOR EACH ROW
EXECUTE FUNCTION shop.fn_inventory_audit();

-- ---------------------------------------------------------------------------
-- Procedure: the critical operation. Checkout must be atomic:
--   * order + lines + stock decrement commit together or not at all;
--   * concurrent checkouts must not lose an update or oversell.
--
-- Shape matters for throughput:
--   1. validate and price every item once, in product_id order;
--   2. insert the order ONCE with its final total (no pending -> paid update);
--   3. tag the transaction for the audit trigger, then decrement stock with
--      one conditional UPDATE per item, still in product_id order;
--   4. insert all lines with a single set-based statement.
--
-- The stock decrement is a single conditional UPDATE. At READ COMMITTED the
-- second writer blocks on the row lock, then re-evaluates the WHERE clause
-- against the committed row (EvalPlanQual). If stock is now insufficient the
-- UPDATE affects zero rows and the whole transaction is rolled back.
--
-- Items are processed in product_id order so two concurrent baskets that
-- share products acquire locks in the same order and cannot deadlock.
--
-- PostgreSQL 17 requires a placeholder for the OUT argument when calling:
--   CALL shop.sp_place_order(42::bigint, '[...]'::jsonb, NULL);
-- The procedure ignores the placeholder and returns p_order_id.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE shop.sp_place_order(
    p_customer_id bigint,
    p_items       jsonb,
    OUT p_order_id bigint
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_item   record;
    v_price  numeric(12,2);
    v_addr   shop.address_t;
    v_total  numeric(14,2) := 0;
    v_pids   int[]   := '{}';
    v_qtys   int[]   := '{}';
    v_prices numeric[] := '{}';
BEGIN
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'items must be a non-empty JSON array'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_items) AS e
         WHERE (e->>'product_id') IS NULL
            OR (e->>'qty') IS NULL
            OR (e->>'qty')::int <= 0
    ) THEN
        RAISE EXCEPTION 'each item needs product_id and a positive qty'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    SELECT ship_address
      INTO v_addr
      FROM shop.customer
     WHERE customer_id = p_customer_id
       AND is_active;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'customer % not found or inactive', p_customer_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    -- Pass 1: validate products, price them, accumulate the total.
    FOR v_item IN
        SELECT (e->>'product_id')::int        AS product_id,
               sum((e->>'qty')::int)::int     AS qty
          FROM jsonb_array_elements(p_items) AS e
         GROUP BY 1
         ORDER BY 1
    LOOP
        SELECT price
          INTO v_price
          FROM shop.product
         WHERE product_id = v_item.product_id
           AND is_active;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'product % not found or inactive', v_item.product_id
                USING ERRCODE = 'foreign_key_violation';
        END IF;

        v_total  := v_total + v_item.qty * v_price;
        v_pids   := v_pids   || v_item.product_id;
        v_qtys   := v_qtys   || v_item.qty;
        v_prices := v_prices || v_price;
    END LOOP;

    INSERT INTO shop.orders (customer_id, status, ship_address, total)
    VALUES (p_customer_id, 'paid', v_addr, v_total)
    RETURNING order_id INTO p_order_id;

    -- transaction-local: the inventory trigger reads this to tag the audit row
    PERFORM set_config('app.order_id', p_order_id::text, true);

    -- Pass 2: atomic conditional decrement, same product_id order as pass 1.
    FOR v_item IN
        SELECT t.product_id, t.qty
          FROM unnest(v_pids, v_qtys) AS t(product_id, qty)
         ORDER BY t.product_id
    LOOP
        UPDATE shop.inventory
           SET qty_on_hand = qty_on_hand - v_item.qty
         WHERE product_id = v_item.product_id
           AND qty_on_hand >= v_item.qty;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'insufficient stock for product %', v_item.product_id
                USING ERRCODE = 'check_violation';
        END IF;
    END LOOP;

    INSERT INTO shop.order_item (order_id, product_id, qty, unit_price)
    SELECT p_order_id, t.product_id, t.qty, t.unit_price
      FROM unnest(v_pids, v_qtys, v_prices) AS t(product_id, qty, unit_price);
END;
$$;

COMMENT ON PROCEDURE shop.sp_place_order(bigint, jsonb) IS
    'Atomic checkout: validates customer and products, decrements stock with a '
    'conditional UPDATE (row lock), writes order + lines, caches the total. '
    'Prevents lost update / oversell under concurrent execution.';

-- ---------------------------------------------------------------------------
-- Procedure: restock (kept separate so the demo can reset stock levels).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE shop.sp_restock(p_product_id int, p_qty int)
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_qty <= 0 THEN
        RAISE EXCEPTION 'restock qty must be positive'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    UPDATE shop.inventory
       SET qty_on_hand = qty_on_hand + p_qty
     WHERE product_id = p_product_id;

    IF NOT FOUND THEN
        INSERT INTO shop.inventory (product_id, qty_on_hand)
        VALUES (p_product_id, p_qty);
    END IF;
END;
$$;

-- ---------------------------------------------------------------------------
-- Views
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW shop.v_order_summary AS
SELECT o.order_id,
       o.customer_id,
       c.full_name,
       o.status,
       o.ordered_at,
       o.total,
       count(oi.product_id)        AS line_count,
       coalesce(sum(oi.qty), 0)    AS units
FROM shop.orders o
JOIN shop.customer c ON c.customer_id = o.customer_id
LEFT JOIN shop.order_item oi ON oi.order_id = o.order_id
GROUP BY o.order_id, o.customer_id, c.full_name, o.status, o.ordered_at, o.total;

CREATE OR REPLACE VIEW shop.v_product_catalog AS
SELECT p.product_id,
       p.sku,
       p.name,
       c.name AS category,
       p.price,
       p.tags,
       i.qty_on_hand
FROM shop.product p
JOIN shop.category c ON c.category_id = p.category_id
LEFT JOIN shop.inventory i ON i.product_id = p.product_id
WHERE p.is_active;

-- ---------------------------------------------------------------------------
-- Materialized view: product sales, refreshed after bulk load / nightly.
-- The unique index is required for REFRESH ... CONCURRENTLY.
-- ---------------------------------------------------------------------------
DROP MATERIALIZED VIEW IF EXISTS shop.mv_product_sales;

CREATE MATERIALIZED VIEW shop.mv_product_sales AS
SELECT p.product_id,
       p.sku,
       p.name,
       p.category_id,
       count(*)                              AS line_count,
       count(DISTINCT oi.order_id)           AS order_count,
       sum(oi.qty)::bigint                   AS units_sold,
       sum(oi.qty * oi.unit_price)::numeric(16,2) AS revenue,
       max(o.ordered_at)                     AS last_sold_at
FROM shop.product p
JOIN shop.order_item oi ON oi.product_id = p.product_id
JOIN shop.orders o ON o.order_id = oi.order_id
GROUP BY p.product_id, p.sku, p.name, p.category_id;

CREATE UNIQUE INDEX mv_product_sales_uk ON shop.mv_product_sales (product_id);

CREATE OR REPLACE FUNCTION shop.fn_refresh_sales()
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY shop.mv_product_sales;
END;
$$;

COMMIT;
