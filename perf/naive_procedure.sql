-- ===========================================================================
-- DEMO ONLY - the buggy version of checkout.
--
-- It reads qty_on_hand, sleeps (widening the race window), then writes a value
-- computed from the stale read. Two concurrent calls both see stock = 1 and
-- both write 0: one sale is lost and the item is oversold.
-- ===========================================================================
CREATE OR REPLACE PROCEDURE shop.sp_place_order_naive(
    p_customer_id bigint,
    p_product_id  int,
    p_qty         int
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_stock    int;
    v_price    numeric(12,2);
    v_order_id bigint;
    v_addr     shop.address_t;
BEGIN
    SELECT qty_on_hand INTO v_stock
      FROM shop.inventory
     WHERE product_id = p_product_id;

    PERFORM pg_sleep(1);          -- both transactions now hold the same read

    IF v_stock IS NULL OR v_stock < p_qty THEN
        RAISE EXCEPTION 'insufficient stock for product %', p_product_id;
    END IF;

    SELECT price INTO v_price FROM shop.product WHERE product_id = p_product_id;
    SELECT ship_address INTO v_addr FROM shop.customer WHERE customer_id = p_customer_id;

    INSERT INTO shop.orders (customer_id, status, ship_address, total)
    VALUES (p_customer_id, 'paid', v_addr, p_qty * v_price)
    RETURNING order_id INTO v_order_id;

    PERFORM set_config('app.order_id', v_order_id::text, true);

    INSERT INTO shop.order_item (order_id, product_id, qty, unit_price)
    VALUES (v_order_id, p_product_id, p_qty, v_price);

    -- Lost update: overwrites whatever the other transaction committed.
    UPDATE shop.inventory
       SET qty_on_hand = v_stock - p_qty
     WHERE product_id = p_product_id;
END;
$$;
