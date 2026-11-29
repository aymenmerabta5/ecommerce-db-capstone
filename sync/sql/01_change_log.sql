-- ===========================================================================
-- 01_change_log.sql - the Postgres side of the incremental Neo4j projection
--
-- One row per business change, written in the same transaction as the change.
-- The relay reads seq > watermark, applies a batch to Neo4j, and advances the
-- watermark in the same Neo4j transaction. The initial load is a driver-side
-- snapshot (src/bootstrap.ts); this log is the steady state.
--
-- CONTRACT: the trigger argument lists below and sync/src/cypher.ts are two
-- halves of one schema. If a column used by the graph is added, renamed or
-- removed, update the trigger projection and the corresponding UPSERT together.
-- Otherwise the graph silently keeps the old shape.
--
-- The script is idempotent: it is safe to run on every relay start.
-- ===========================================================================

CREATE SCHEMA IF NOT EXISTS sync;

CREATE TABLE IF NOT EXISTS sync.change_log (
    seq        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity     text        NOT NULL,
    op         char(1)     NOT NULL CHECK (op IN ('I','U','D')),
    entity_key text        NOT NULL,
    payload    jsonb       NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE sync.change_log IS
    'Outbox for the Neo4j projection. One row per business change; pruned after the Neo4j watermark advances.';

-- ---------------------------------------------------------------------------
-- Generic row trigger. TG_ARGV[0] is the key column; the remaining arguments
-- are the columns projected into the event. The key is part of the payload too:
-- the relay needs it to MERGE the node. Keeping an explicit column list means
-- email/phone never leave Postgres and the event stays small.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sync.log_row() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_row     jsonb;
    v_payload jsonb := '{}'::jsonb;
    v_key     text;
    i         int;
BEGIN
    v_row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
    v_key := v_row ->> TG_ARGV[0];

    FOR i IN 0 .. coalesce(array_length(TG_ARGV, 1), 1) - 1 LOOP
        v_payload := v_payload || jsonb_build_object(TG_ARGV[i], v_row -> TG_ARGV[i]);
    END LOOP;

    INSERT INTO sync.change_log (entity, op, entity_key, payload)
    VALUES (TG_TABLE_NAME, left(TG_OP, 1), TG_TABLE_NAME || ':' || v_key, v_payload);

    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS customer_sync ON shop.customer;
CREATE TRIGGER customer_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.customer
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'customer_id', 'full_name', 'ship_address', 'is_active');

DROP TRIGGER IF EXISTS product_sync ON shop.product;
CREATE TRIGGER product_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.product
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'product_id', 'sku', 'name', 'category_id', 'price', 'is_active');

DROP TRIGGER IF EXISTS category_sync ON shop.category;
CREATE TRIGGER category_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.category
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'category_id', 'name', 'parent_id');

DROP TRIGGER IF EXISTS review_sync ON shop.review;
CREATE TRIGGER review_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.review
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'review_id', 'product_id', 'customer_id', 'rating');

-- ---------------------------------------------------------------------------
-- Orders need the whole basket. The order row is inserted before its lines,
-- so a plain row trigger would see an empty basket. A deferred constraint
-- trigger fires at commit, after sp_place_order has inserted order_item, and
-- still inside the same transaction: the event and the order commit together.
-- DELETE is handled by a BEFORE trigger (below) because the FK cascade removes
-- order_item before a deferred trigger could read it.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sync.log_order() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_items jsonb;
    v_delta int := 0;
BEGIN
    IF TG_OP = 'DELETE' THEN
        -- Not reached: orders_sync is INSERT/UPDATE only. Kept as a guard so
        -- an accidental trigger definition cannot emit a basket-less delete.
        RETURN NULL;
    END IF;

    SELECT coalesce(
             jsonb_agg(jsonb_build_object(
                 'product_id', oi.product_id,
                 'qty',        oi.qty,
                 'unit_price', oi.unit_price
             ) ORDER BY oi.product_id),
             '[]'::jsonb)
      INTO v_items
      FROM shop.order_item oi
     WHERE oi.order_id = NEW.order_id;

    IF TG_OP = 'INSERT' THEN
        -- An order inserted already cancelled never contributed pairs.
        v_delta := CASE WHEN NEW.status IN ('cancelled','refunded') THEN 0 ELSE 1 END;
    ELSIF TG_OP = 'UPDATE' THEN
        IF NEW.status IN ('cancelled','refunded')
           AND OLD.status NOT IN ('cancelled','refunded') THEN
            v_delta := -1;      -- cancellation removes the pairs
        ELSIF NEW.status NOT IN ('cancelled','refunded')
           AND OLD.status IN ('cancelled','refunded') THEN
            v_delta := 1;       -- reopened order adds them back
        END IF;
    END IF;

    INSERT INTO sync.change_log (entity, op, entity_key, payload)
    VALUES ('order', left(TG_OP, 1), 'order:' || NEW.order_id,
            jsonb_build_object(
                'order_id',    NEW.order_id,
                'customer_id', NEW.customer_id,
                'status',      NEW.status,
                'ordered_at',  NEW.ordered_at,
                'total',       NEW.total,
                'items',       v_items,
                'pair_delta',  v_delta
            ));

    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS orders_sync ON shop.orders;
CREATE CONSTRAINT TRIGGER orders_sync
AFTER INSERT OR UPDATE ON shop.orders
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION sync.log_order();

-- ---------------------------------------------------------------------------
-- Hard delete. A BEFORE DELETE row trigger still sees order_item: the FK
-- cascade runs after the row trigger, so the basket can be captured here.
-- RETURN OLD is required; returning NULL would cancel the delete.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sync.log_order_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_items jsonb;
BEGIN
    SELECT coalesce(
             jsonb_agg(jsonb_build_object(
                 'product_id', oi.product_id,
                 'qty',        oi.qty,
                 'unit_price', oi.unit_price
             ) ORDER BY oi.product_id),
             '[]'::jsonb)
      INTO v_items
      FROM shop.order_item oi
     WHERE oi.order_id = OLD.order_id;

    INSERT INTO sync.change_log (entity, op, entity_key, payload)
    VALUES ('order', 'D', 'order:' || OLD.order_id,
            jsonb_build_object(
                'order_id',   OLD.order_id,
                'status',     OLD.status,
                'items',      v_items,
                'pair_delta', CASE WHEN OLD.status IN ('cancelled','refunded')
                                   THEN 0 ELSE -1 END
            ));

    RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS orders_delete_sync ON shop.orders;
CREATE TRIGGER orders_delete_sync
BEFORE DELETE ON shop.orders
FOR EACH ROW EXECUTE FUNCTION sync.log_order_delete();
