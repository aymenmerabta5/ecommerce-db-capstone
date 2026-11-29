# Component A — PostgreSQL Object-Relational Core

### A complete walkthrough of the SQL layer: schema, types, routines, transactions, views and security

> This document teaches the *why* behind every object in `sql/01_schema.sql`, `sql/02_logic.sql` and `sql/03_security.sql`. Every claim is traceable to a file and line.
>
> Companion: [`NEO4J-WALKTHROUGH.md`](NEO4J-WALKTHROUGH.md) for the graph layer.

---

## Contents

1. [The mental model](#1-the-mental-model)
2. [Nine tables in 3NF, with PK, FK, CHECK and UNIQUE](#2-nine-tables-in-3nf-with-pk-fk-check-and-unique)
3. [Composite type, array and inheritance](#3-composite-type-array-and-inheritance)
4. [Functions, trigger and procedure](#4-functions-trigger-and-procedure)
5. [The critical operation is transaction-safe](#5-the-critical-operation-is-transaction-safe)
6. [One view and one materialized view](#6-one-view-and-one-materialized-view)
7. [Roles, grants and row-level security](#7-roles-grants-and-row-level-security)
8. [How the files fit together](#8-how-the-files-fit-together)
9. [The proof table](#9-the-proof-table)
10. [Ten sentences to remember](#10-ten-sentences-to-remember)

---

## 1. The mental model

Component A is the **correctness layer**. Component C (the indexes) is the **speed layer**. The rubric is really asking one question:

> **Can you model a domain, encode its business rules inside the database, and prove that concurrent users cannot corrupt it?**

The project answers that with four ideas:

- **Normalize the facts** so each one lives once.
- **Constrain the rules** so bad data is impossible, not merely discouraged.
- **Put the critical operation in one transaction** so it is all-or-nothing.
- **Scope access in the database** so the application cannot leak another customer's rows.

The physical build, measured on the shipped 1M-order database:

| Object | Rows | Heap | Indexes |
|---|---:|---:|---:|
| `orders` | 999,149 | 244 MB | 73 MB |
| `order_item` | 2,912,374 | 145 MB | 137 MB |
| `review` | 299,954 | 32 MB | 27 MB |
| `product` | 100,000 | 21 MB | 6.5 MB |
| `card_payment` | 150,000 | 13 MB | 0 |
| `inventory` | 100,000 | 6.2 MB | 2.2 MB |
| `customer` | 10,000 | 1.6 MB | 0.9 MB |

`order_item`'s indexes are almost as large as its data. That is the real price of indexing, and it is why Component C treats every index as a measured trade-off.

---

## 2. Nine tables in 3NF, with PK, FK, CHECK and UNIQUE

### 2.1 What 3NF means

- **1NF** — every column holds one atomic value; no repeating groups.
- **2NF** — every non-key column depends on the *whole* primary key, not part of it.
- **3NF** — no non-key column depends on another non-key column (no transitive dependency).

The goal: **every fact is stored exactly once**, so an update cannot leave two copies disagreeing.

### 2.2 The model

```
customer 1──n orders 1──n order_item n──1 product n──1 category
                                  │                    │
                                  │                    └──1 inventory
                                  └──n review n──1 customer
orders 1──n payment ──inherits──> card_payment
                              └──> bank_transfer
product 1──n stock_movement
category 1──n category (self-reference)
```

### 2.3 Table-by-table: key, facts, and why it is in 3NF

| Table | Primary key | Non-key facts | Verdict |
|---|---|---|---|
| `customer` | `customer_id` | email, name, phone, address, created_at, is_active | 3NF. Address is a composite *value*, not a duplicated city/country table. |
| `category` | `category_id` | name, parent_id | 3NF. `parent_id` is a FK; the parent's name is not copied. |
| `product` | `product_id` | sku, name, category_id, price, tags, attrs, is_active | 3NF. Category name lives only in `category`. |
| `inventory` | `product_id` (also FK) | qty_on_hand, updated_at | 3NF. 1:1 with product; no product attribute is duplicated. |
| `orders` | `order_id` | customer_id, status, ordered_at, **total**, ship_address, note | 3NF **except `total`**, a documented cached aggregate. |
| `order_item` | `(order_id, product_id)` | qty, unit_price | 3NF. `unit_price` is a *snapshot at purchase time*, not the current product price. |
| `review` | `review_id` | product_id, customer_id, rating, title, body, created_at | 3NF. The pair `(product_id, customer_id)` is unique. |
| `payment` | `payment_id` | order_id, amount, paid_at, method | 3NF. Shared payment facts live here. |
| `card_payment` | inherits | card_last4, brand, auth_code | 3NF. Subtype facts depend on `payment_id`. |
| `bank_transfer` | inherits | iban, bank_name | 3NF. Same. |
| `stock_movement` | `movement_id` | product_id, delta, reason, order_id, created_at | Event log. Each row is one immutable fact; no update anomaly. |

### 2.4 The three honest exceptions

**`orders.total` — deliberate 3NF violation.** `total` is derived from `order_item(qty × unit_price)`. Formally it is transitively dependent on the lines. It exists so order-history reads never aggregate 3M rows. The risk is a stale total if a line is changed outside the procedure. Controls: the procedure is the only writer, `app_write` has no `UPDATE` on `orders`/`order_item`, the column has a `COMMENT` explaining it, and the smoke test recomputes it with `fn_order_total()` and compares.

**`product.tags text[]` — technically not 1NF.** An array is a repeating group. The rubric explicitly asks for an array/collection, so this is a deliberate object-relational choice. It is bounded (`cardinality(tags) <= 20`), always read with the product, and queried by containment (`@>`), which a GIN index serves well. The normalized alternative is `product_tag(product_id, tag)`, which would be 1NF but adds a join and 100k×N rows.

**`orders.ship_address` and `order_item.unit_price` — snapshots, not violations.** The shipping address at order time and the price at purchase time are *facts about the event*. If you joined to the current `customer.ship_address` or `product.price`, changing an address or a price would silently rewrite history and change past totals. Copying them is correct temporal modeling.

### 2.5 Every meaningful constraint and the business rule it encodes

| Constraint | Rule it enforces |
|---|---|
| `customer_email_uk` | One account per email — login identity |
| `customer_email_ck` | Email has the shape `x@y.z` (basic, not full RFC 5322) |
| `customer_name_ck` | Name is at least 2 characters after trimming |
| `category_name_uk` | No two categories with the same label |
| `category_parent_ck` | A category cannot be its own parent |
| `product_sku_uk` | SKU is the business key; no duplicates |
| `product_price_ck` | Price is never negative |
| `product_tags_ck` | At most 20 tags — bounds the array |
| `inventory_qty_ck` | Stock never goes negative — the last defence against overselling |
| `orders_status_ck` | Only the six lifecycle states; no `'pendign'` typos |
| `orders_total_ck` | Total is never negative |
| `order_item_qty_ck` | A line is between 1 and 1,000 units — no zero, no absurd bulk order |
| `order_item_price_ck` | Unit price is never negative |
| `review_rating_ck` | Rating is 1–5 |
| `review_once_uk` | One review per customer per product |
| `payment_amount_ck` | A payment of 0 is meaningless; amount must be > 0 |
| `payment_method_ck` | Only `card`, `transfer`, `cash` |
| `card_last4_ck` | Exactly four digits — never store the full card number |
| `card_brand_ck` | Only visa/mastercard/amex |
| `card_method_ck` / `transfer_method_ck` | The subtype agrees with the parent's `method` |
| `stock_movement_delta_ck` | A movement that moves nothing is noise |
| `stock_movement_reason_ck` | Only `restock`, `sale`, `return`, `adjustment` — makes the audit queryable |

These are in [`sql/01_schema.sql`](../sql/01_schema.sql). The point is not that constraints exist; the point is that **each one names a business rule the database refuses to violate**, even if the application has a bug.

### 2.6 Foreign keys encode retention policy

This is the part most students miss. The `ON DELETE` action is a business decision:

| FK | Action | Meaning |
|---|---|---|
| `orders.customer_id → customer` | NO ACTION | You cannot delete a customer who has orders. Financial history survives; use `is_active` for soft delete. |
| `order_item.order_id → orders` | CASCADE | Lines have no meaning without their order. |
| `order_item.product_id → product` | NO ACTION | You cannot delete a product that has been sold. Soft-delete via `is_active`. |
| `review.product_id → product` | CASCADE | Reviews die with the product. |
| `review.customer_id → customer` | CASCADE | Reviews die with the customer (privacy-friendly). |
| `inventory.product_id → product` | CASCADE | The stock row dies with the product. |
| `stock_movement.product_id → product` | NO ACTION | The audit trail must survive; a product with movements cannot be deleted. |
| `stock_movement.order_id → orders` | SET NULL | If an order is ever deleted, the audit row survives but loses the link. |
| `payment.order_id → orders` | CASCADE | Payments die with the order. |
| `category.parent_id → category` | SET NULL | Deleting a parent category orphans its children rather than deleting them. |
| `product.category_id → category` | NO ACTION | You cannot delete a category that still has products. |

That single table answers "why is everything in its place": **the schema is a set of business rules, not just storage.**

### 2.7 Three gaps to know (and admit)

1. **Category cycles are not prevented.** `category_parent_ck` stops `A → A`, but not `A → B → A`. A `CHECK` cannot see other rows; you would need a trigger or a recursive check.
2. **Status transitions are not enforced.** The CHECK allows `delivered → pending` if someone writes it. A trigger would enforce the lifecycle.
3. **Email uniqueness is case-sensitive.** `User@x.com` and `user@x.com` are two accounts. The regex is case-insensitive (`~*`), but the UNIQUE index is not. Fix: a unique index on `lower(email)` or `citext`.

---

## 3. Composite type, array and inheritance

### 3.1 Composite type `shop.address_t`

```sql
CREATE TYPE shop.address_t AS (
    street text, city text, postal_code text, country text
);
```

Used in `customer.ship_address` and `orders.ship_address`.

**Concept:** a composite type is a *value object* — a bundle of fields with no identity of its own. An address is always read and written with its owner, so a separate `address` table would add a join to every customer and order read for no benefit.

**Access:** `SELECT (ship_address).city FROM shop.customer;`

**Trade-off:** you cannot index a subfield directly. If "find all customers in Constantine" becomes a real query, you add an expression index: `CREATE INDEX ON customer (((ship_address).city));`. The project does not need it, so it does not exist.

**Why `orders.ship_address` is a copy, not a FK:** the order must remember where it shipped. If the customer moves, the old order's address must not change.

### 3.2 Array column `product.tags`

```sql
tags text[] NOT NULL DEFAULT '{}',
CONSTRAINT product_tags_ck CHECK (cardinality(tags) <= 20)
```

**Concept:** an array is a collection in one column. It fits when the collection is small, bounded, always read with the row, and queried as a set.

**The enabling index:** `CREATE INDEX ... USING gin (tags)` in [`sql/06_indexes.sql`](../sql/06_indexes.sql). GIN is the only index type that answers `tags @> ARRAY['collectible','kitchen']`. Without it, that predicate scans all 100k products.

**Trade-off:** no referential integrity on tag values (a typo is just a new tag), no per-tag metadata, and updating the array rewrites the whole row. If tags become first-class entities with descriptions and synonyms, normalize to `product_tag(product_id, tag)`.

### 3.3 Inheritance: `payment` → `card_payment` / `bank_transfer`

```sql
CREATE TABLE shop.payment (payment_id bigserial PRIMARY KEY, order_id ..., amount ..., paid_at ..., method ...);
CREATE TABLE shop.card_payment (card_last4 ..., brand ..., auth_code ...) INHERITS (shop.payment);
CREATE TABLE shop.bank_transfer (iban ..., bank_name ...) INHERITS (shop.payment);
```

**Concept:** PostgreSQL inheritance is physical, not object-oriented magic. The child table contains **all parent columns plus its own**. `SELECT * FROM payment` scans the parent and all children (Append); `SELECT * FROM ONLY payment` scans only the parent.

**Why it fits here:** a payment has a shared shape and two subtypes with different attributes. A single wide table would be full of NULLs (`iban` NULL for card payments, `card_last4` NULL for transfers) and would not enforce "a card payment must have a card". Inheritance gives each subtype its own NOT NULL columns and a subtype CHECK (`method = 'card'`).

**What is inherited, and what is not:**

| Inherited | Not inherited |
|---|---|
| Columns | PRIMARY KEY |
| Column defaults | UNIQUE |
| NOT NULL | FOREIGN KEY |
| CHECK constraints | Indexes |

This explains two subtle design choices:

- **`payment_id` is `bigserial`, not `GENERATED ... AS IDENTITY`.** Identity is *not* inherited; a serial default (`nextval(...)`) *is*. The live catalog confirms both children default to `shop.payment_payment_id_seq`. If the parent used identity, inserting into a child without an ID would fail.
- **The children have no PK and no FK on `order_id`.** The live catalog confirms `card_payment` and `bank_transfer` have only CHECK constraints. A direct insert into a child with a bad `order_id` would succeed. The project avoids this by inserting only valid orders and by using the parent for shared queries. If settlement became critical, you would add per-child PK/FK or a trigger.

**Proof it works:** [`sql/08_smoke_test.sql`](../sql/08_smoke_test.sql) queries `shop.payment` and gets both methods, then counts each child.

### 3.4 Reasoned exclusions

- **No separate address table** — the address has no identity and is always read with its owner.
- **No tag join table** — tags are a bounded set, read with the product, and GIN handles containment.
- **No partitioning** — 1M orders is large but fits one node; partitioning would complicate the checkout path without a measured need.

---

## 4. Functions, trigger and procedure

### 4.1 The three functions

```sql
fn_order_total(order_id)    -- recompute the true total from the lines
fn_available_stock(pid)     -- current stock, or 0 if never stocked
fn_customer_ltv(cid)        -- lifetime value, excluding cancelled/refunded
```

**Why SQL, not PL/pgSQL:** they are single queries. SQL functions can be inlined by the planner and marked `STABLE`, which tells PostgreSQL "this does not write, and it sees one snapshot for the whole statement." That allows the planner to optimize and cache the result within a query.

**Why `fn_order_total` exists:** it is the *oracle* for the cached `orders.total`. The smoke test compares `o.total = fn_order_total(o.order_id)`.

**Why `fn_available_stock` uses `COALESCE`:** a product with no inventory row is not an error; it has zero stock. The scalar subquery returns NULL, `COALESCE` turns it into 0.

**Why `fn_customer_ltv` filters status:** cancelled and refunded orders are not revenue.

### 4.2 The trigger

```sql
CREATE TRIGGER trg_inventory_audit
BEFORE UPDATE OF qty_on_hand ON shop.inventory
FOR EACH ROW EXECUTE FUNCTION shop.fn_inventory_audit();
```

The function:

1. If `NEW.qty_on_hand = OLD.qty_on_hand`, return immediately — no audit row for a no-op.
2. Read `app.order_id` from the transaction-local GUC; `NULLIF(..., '')` handles the empty-string reset.
3. Insert into `stock_movement`: `delta = NEW - OLD`, `reason = 'sale'` if it went down, `'restock'` if it went up, and the order id if there is one.
4. Set `NEW.updated_at = now()` and return `NEW`.

**Why BEFORE, not AFTER:** a BEFORE trigger can modify `NEW` (the `updated_at`) and return it, and it runs inside the same statement. An AFTER trigger cannot change the row, so you would need a second UPDATE.

**Why `UPDATE OF qty_on_hand`:** the trigger only fires when that column is in the SET list. Updating some other inventory column would not create a fake movement.

**Why the audit is trustworthy:** it is written in the same transaction as the stock change. If the checkout rolls back, the audit row rolls back too. There is no window where stock changed but the audit did not.

**Why `app.order_id` is transaction-local:** `set_config(..., true)` is `SET LOCAL`. A pooled connection cannot leak order 42's id into the next transaction.

### 4.3 The checkout procedure, line by line

```sql
CALL shop.sp_place_order(42, '[{"product_id":1,"qty":2},{"product_id":2,"qty":1}]', NULL);
```

**Why a procedure, not a function:** it performs multiple writes and is invoked with `CALL`; procedures can also manage transactions. Here the caller's transaction is the boundary.

**Step 1 — validate the input.** Reject NULL, non-array, empty array. Reject any item missing `product_id` or with `qty <= 0`. This is cheaper than discovering it halfway through.

**Step 2 — validate the customer.** `SELECT ship_address INTO v_addr FROM customer WHERE customer_id = ... AND is_active`. If not found, raise `foreign_key_violation`. The address is captured once for the order snapshot.

**Step 3 — pass 1: dedupe, price, total.**

```sql
FOR v_item IN
    SELECT (e->>'product_id')::int, sum((e->>'qty')::int)::int
    FROM jsonb_array_elements(p_items) e
    GROUP BY 1 ORDER BY 1
LOOP ...
```

Two things happen here:

- **Dedupe:** if the JSON contains product 1 twice, `GROUP BY` merges them into one line. The `order_item` PK `(order_id, product_id)` would reject a duplicate, so this is required.
- **Lock order:** `ORDER BY product_id` fixes the order in which stock rows will be locked. That is the deadlock prevention, explained below.

Inside the loop, `SELECT price FROM product WHERE product_id = ... AND is_active`; if not found, raise. Accumulate `v_total`, and push ids/qtys/prices into arrays.

**Step 4 — insert the order once.**

```sql
INSERT INTO orders (customer_id, status, ship_address, total)
VALUES (p_customer_id, 'paid', v_addr, v_total)
RETURNING order_id INTO p_order_id;
```

The order is born `paid` with its final total. The naive shape would insert `pending`, then update to `paid` and update the total — two extra writes and a window where the row is wrong.

**Step 5 — tag the transaction for the trigger.**

```sql
PERFORM set_config('app.order_id', p_order_id::text, true);
```

Now the inventory trigger can attach the order id to each movement.

**Step 6 — pass 2: the critical conditional UPDATE.**

```sql
UPDATE inventory
   SET qty_on_hand = qty_on_hand - v_item.qty
 WHERE product_id = v_item.product_id
   AND qty_on_hand >= v_item.qty;

IF NOT FOUND THEN
    RAISE EXCEPTION 'insufficient stock for product %', v_item.product_id;
END IF;
```

This is the heart of the whole project. The check and the write are **one statement**. There is no read-then-write window.

**Step 7 — insert the lines set-based.**

```sql
INSERT INTO order_item (order_id, product_id, qty, unit_price)
SELECT p_order_id, t.product_id, t.qty, t.unit_price
FROM unnest(v_pids, v_qtys, v_prices) AS t(...);
```

One statement, not N inserts. The arrays built in pass 1 are reused here.

### 4.4 `sp_restock`

```sql
UPDATE inventory SET qty_on_hand = qty_on_hand + p_qty WHERE product_id = p_product_id;
IF NOT FOUND THEN INSERT INTO inventory (...) VALUES (...); END IF;
```

This is the demo reset path. It has a small race: two concurrent restocks of a *missing* product could both see `NOT FOUND` and both insert, and one gets a unique violation. The robust form is `INSERT ... ON CONFLICT (product_id) DO UPDATE SET qty_on_hand = inventory.qty_on_hand + EXCLUDED.qty_on_hand`. It is not on the checkout path, so the simpler form is acceptable — but know the fix if asked.

---

## 5. The critical operation is transaction-safe

### 5.1 The anomaly, named

The operation is **checkout**. The anomaly is the **lost update**, which produces **overselling**:

1. T1 reads stock = 1.
2. T2 reads stock = 1.
3. Both decide "1 is enough".
4. Both write stock = 0.
5. Two orders are created for one unit. One sale is lost; the item is oversold.

This is also a form of **write skew**: each transaction's check is valid against the snapshot it read, but the combination is invalid.

### 5.2 The naive version proves it

[`perf/naive_procedure.sql`](../perf/naive_procedure.sql) does exactly the bad thing:

```sql
SELECT qty_on_hand INTO v_stock FROM inventory WHERE product_id = ...;
PERFORM pg_sleep(1);              -- widen the race window
IF v_stock < p_qty THEN RAISE ...; END IF;
...
UPDATE inventory SET qty_on_hand = v_stock - p_qty WHERE product_id = ...;
```

The final UPDATE writes a value computed from the **stale read**, overwriting whatever the other transaction committed.

Measured result from the project:

| Implementation | Orders | Units sold | Stock after | Audit delta |
|---|---:|---:|---:|---:|
| naive read-then-write | 2 | 2 | 0 | **−1 (oversold)** |
| conditional UPDATE | 1 | 1 | 0 | −1 (correct) |

### 5.3 Why the fixed version cannot oversell

At `READ COMMITTED` (the default):

1. T1's `UPDATE` finds the row and takes a **row lock**. The lock is held until T1 commits or rolls back.
2. T2's `UPDATE` reaches the same row and **blocks** on the lock.
3. T1 commits. T2 wakes up and, because the row changed, re-evaluates its `WHERE` clause against the **new committed version** (this is EvalPlanQual).
4. If the new `qty_on_hand` is still enough, T2 updates it. If not, the row no longer matches, the UPDATE affects **zero rows**, `FOUND` is false, and the procedure raises `insufficient stock`.
5. The exception rolls back T2's entire transaction — no order, no lines, no stock change, no audit row.

The key sentence for a defense: **the stock check and the stock write are the same statement, so there is no window between them.**

### 5.4 Atomicity: all or nothing

One `CALL` is one transaction (in autocommit). The order, its lines, the stock decrements, and the audit rows either all commit or all roll back. If product 3 is out of stock after products 1 and 2 were decremented, the exception rolls back 1 and 2 as well. There is no partial order.

### 5.5 Deadlock prevention

Two baskets that share products could deadlock if they lock in opposite orders:

- T1 locks product 1, then product 2.
- T2 locks product 2, then product 1.
- Each waits for the other → deadlock.

The procedure sorts by `product_id` in **both** passes. Every transaction acquires locks in the same global order, so a cycle is impossible. Measured: **0 deadlocks in 1.15M checkouts**.

### 5.6 Defence in depth

- The procedure is the **first** line: conditional UPDATE.
- `CHECK (qty_on_hand >= 0)` is the **last** line: even a direct `UPDATE inventory SET qty_on_hand = -5` is rejected by the table.
- The audit trigger is in the same transaction, so the audit cannot drift from the stock.

### 5.7 Likely questions

**"Why not `SELECT ... FOR UPDATE` then update?"**
It would also be safe, but it is two statements and a round trip. `FOR UPDATE` on a missing row locks nothing, and the UPDATE would affect zero rows anyway. The conditional UPDATE combines the check, the lock, and the write in one statement.

**"Why not `SERIALIZABLE`?"**
The invariant is a single-row check-and-set. The conditional UPDATE is atomic at READ COMMITTED. SERIALIZABLE would add predicate locks and force retries for no benefit on this access path. At REPEATABLE READ, a concurrent update would raise a serialization failure instead; that is safe but pushes retry logic to the client.

**"What if the server crashes mid-checkout?"**
The transaction is atomic and WAL-logged. On recovery, uncommitted changes are rolled back. The client gets an error; there is no half order.

**"What if the same product appears twice in the JSON?"**
Pass 1 groups by `product_id` and sums the quantities, so it becomes one line. Without that, the composite PK would reject the duplicate.

---

## 6. One view and one materialized view

### 6.1 The concept

- A **view** is a named query. It stores no data; it runs every time you select from it.
- A **materialized view** stores the result on disk. It is fast to read but **stale** until refreshed.

### 6.2 `v_order_summary`

```sql
SELECT o.order_id, o.customer_id, c.full_name, o.status, o.ordered_at, o.total,
       count(oi.product_id) AS line_count,
       coalesce(sum(oi.qty), 0) AS units
FROM orders o
JOIN customer c ON ...
LEFT JOIN order_item oi ON ...
GROUP BY ...
```

**Why it exists:** one place for the order + customer + line aggregate, so the application does not repeat the join. `LEFT JOIN` means an order with no lines still appears with `line_count = 0`.

**The security detail:** `ALTER VIEW shop.v_order_summary SET (security_invoker = true);` in [`sql/03_security.sql`](../sql/03_security.sql). By default a view runs with the **owner's** rights, which would bypass RLS. `security_invoker` makes it run as the caller, so a customer sees only their own orders through the view.

**Performance caveat:** `SELECT count(*) FROM v_order_summary` aggregates all 3M lines. Filter by `order_id` or `customer_id` when you only need one order.

### 6.3 `v_product_catalog`

Product + category + stock, filtered to `is_active`. `LEFT JOIN inventory` so a product with no stock row still appears (with NULL quantity); `fn_available_stock` is the "0 if missing" alternative.

### 6.4 `mv_product_sales`

```sql
SELECT p.product_id, p.sku, p.name, p.category_id,
       count(*) AS line_count,
       count(DISTINCT oi.order_id) AS order_count,
       sum(oi.qty)::bigint AS units_sold,
       sum(oi.qty * oi.unit_price)::numeric(16,2) AS revenue,
       max(o.ordered_at) AS last_sold_at
FROM product p
JOIN order_item oi ON ...
JOIN orders o ON ...
GROUP BY ...
```

**Why a matview:** the aggregate walks 3M order lines. A normal view would recompute it on every request. The matview computes it once (98,935 products with sales) and stores it.

**The unique index is not optional:**

```sql
CREATE UNIQUE INDEX mv_product_sales_uk ON shop.mv_product_sales (product_id);
```

`REFRESH MATERIALIZED VIEW CONCURRENTLY` **requires** a unique index. Without it, PostgreSQL refuses.

**The refresh function:**

```sql
CREATE OR REPLACE FUNCTION shop.fn_refresh_sales() RETURNS void AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY shop.mv_product_sales;
END $$;
```

Granted only to `admin`. `CONCURRENTLY` does not block reads, but it is slower and **cannot run inside a transaction block**.

**The trade-off:** the matview is stale between refreshes. That is acceptable for a nightly sales dashboard; it would not be acceptable for "stock available right now" (which reads `inventory`, not the matview).

---

## 7. Roles, grants and row-level security

### 7.1 The three roles

| Role | Can do | Cannot do |
|---|---|---|
| `app_read` | SELECT catalog/reference data; SELECT own customer, orders, lines via RLS | Read settlement tables, audit trail, other customers |
| `app_write` | SELECT; INSERT orders/lines; UPDATE inventory; INSERT stock_movement; execute checkout | UPDATE orders/lines (insert-once design), DELETE |
| `admin` | Everything; `BYPASSRLS` | — |

All three are `NOLOGIN`: they are privilege containers. A real login role would be granted membership and `SET ROLE`.

### 7.2 Least privilege in practice

- `GRANT SELECT ON ALL TABLES` then `REVOKE SELECT ON payment, card_payment, bank_transfer FROM app_read` — settlement is not customer-facing.
- `REVOKE SELECT ON stock_movement FROM app_read` — the audit trail is operational.
- `REVOKE UPDATE ON orders, order_item FROM app_write` — the procedure inserts once; the app role never needs to rewrite history.
- `GRANT INSERT, UPDATE ON inventory` — checkout must decrement stock; no DELETE.
- `GRANT USAGE, SELECT ON ALL SEQUENCES` — identity/serial values.
- `REVOKE EXECUTE ON ALL ROUTINES FROM PUBLIC` plus `ALTER DEFAULT PRIVILEGES` — a future `SECURITY DEFINER` routine cannot accidentally become a public API.

### 7.3 How RLS works

```sql
ALTER TABLE shop.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE shop.orders FORCE ROW LEVEL SECURITY;

CREATE POLICY orders_customer_select ON shop.orders
    FOR SELECT TO app_read, app_write
    USING (customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint);
```

- **ENABLE** turns RLS on.
- **FORCE** makes even the table owner subject to it (superusers and `BYPASSRLS` roles still bypass — `admin` has `BYPASSRLS` by design).
- **USING** filters which rows are visible for SELECT/UPDATE/DELETE.
- **WITH CHECK** validates rows being inserted/updated.
- `current_setting('app.customer_id', true)` returns NULL if the GUC is unset; `NULLIF(..., '')` turns the empty-string reset into NULL. `customer_id = NULL` is NULL, so **no rows** — fail closed.

The application sets `SET app.customer_id = '<id>'` after authentication.

### 7.4 The `order_item` policy is the clever one

`order_item` has no `customer_id` column. The policy probes the parent:

```sql
USING (EXISTS (
    SELECT 1 FROM shop.orders o
    WHERE o.order_id = order_item.order_id
      AND o.customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint
))
```

The probe uses `orders_pkey` on `order_id` — an index lookup, not a scan. Without this policy, `app_read` could read every customer's lines directly even though `orders` is filtered.

### 7.5 What the smoke test proves

[`sql/08_smoke_test.sql`](../sql/08_smoke_test.sql) runs the whole matrix:

- `app_read` with no GUC → 0 customers, 0 orders, 0 lines, 0 summary rows.
- `app_read` as customer 42 → 1 customer, 106 orders, 307 lines, 106 summary rows, 0 rows for other customers.
- `admin` → 10,000 customers, 1,000,002 orders.
- `app_read` cannot read `payment` (caught as `insufficient_privilege`).
- The view returns only the caller's rows because of `security_invoker`.

### 7.6 The honest caveat

The GUC is **client-controlled**. If a client can run `SET app.customer_id = '43'`, it can impersonate customer 43. The trust boundary is the application/auth layer: the app must set the GUC only after verifying the user. For stronger isolation, derive the customer inside a `SECURITY DEFINER` function from a signed token, or have a trusted connection pooler set it. This is the right answer to "is RLS enough?" — RLS enforces the boundary **once the session identity is trusted**; it does not authenticate the user.

A second caveat: `app_write` still has `SELECT` on settlement tables (only `app_read` was revoked). If payment confidentiality matters for the write role too, revoke it there as well.

---

## 8. How the files fit together

| File | Role | Why this order |
|---|---|---|
| `01_schema.sql` | Types, tables, constraints | Everything depends on it |
| `02_logic.sql` | Functions, trigger, procedure, views, matview | Needs the tables |
| `03_security.sql` | Roles, grants, RLS | Needs the objects to grant on |
| `04_seed_reference.sql` | Categories, products, customers, inventory | Reference data first |
| `05_seed_bulk.sql` | 1M orders, 2.9M lines, payments, reviews | Needs reference data |
| `09_tuning.sql` | fillfactor, autovacuum | Physical settings for the hot path |
| `06_indexes.sql` | Performance indexes | **After** the "before" measurement, so the study is honest |
| `sync/sql/01_change_log.sql` | Outbox table + row/deferred triggers | Applied by the `sync` service once `shop` exists; no CSV export |
| `08_smoke_test.sql` | End-to-end proof | Runs against the final state |

The deliberate sequencing is itself a rubric answer: `06_indexes.sql` is not part of the load because the before/after EXPLAIN must be real. See `scripts/load.ps1` and `scripts/perf.ps1`.

---

## 9. The proof table

What to run in the defense:

| Rubric item | Artifact | One command that proves it |
|---|---|---|
| 6+ tables in 3NF | `01_schema.sql` | `\d+ shop.orders` (shows PK/FK/CHECK) |
| Composite type | `address_t` | `SELECT (ship_address).city FROM shop.customer LIMIT 3;` |
| Array | `product.tags` | `SELECT name FROM shop.product WHERE tags @> ARRAY['collectible'];` |
| Inheritance | `payment` children | `SELECT method, count(*) FROM shop.payment GROUP BY 1;` |
| Functions | `fn_order_total`, etc. | `SELECT shop.fn_order_total(1);` |
| Trigger | `trg_inventory_audit` | `CALL sp_restock(1, 5); SELECT * FROM stock_movement ORDER BY 1 DESC LIMIT 1;` |
| Procedure | `sp_place_order` | `CALL shop.sp_place_order(42, '[{"product_id":1,"qty":1}]', NULL);` |
| Transaction safety | `sp_place_order` + concurrency demo | Run the naive and fixed versions with stock = 1; compare orders/units |
| View | `v_order_summary` | `SELECT * FROM shop.v_order_summary LIMIT 3;` |
| Matview | `mv_product_sales` | `SELECT count(*) FROM shop.mv_product_sales;` |
| Roles/grants | `03_security.sql` | `\dp shop.orders` |
| RLS | policies | `SET ROLE app_read; SET app.customer_id='42'; SELECT count(*) FROM shop.orders;` |

---

## 10. Ten sentences to remember

1. **3NF means each fact lives once**; `orders.total` is the one documented exception, and the procedure is its only writer.
2. **`order_item.unit_price` and `orders.ship_address` are snapshots**, not denormalization — they preserve history.
3. **Constraints are business rules**, not decoration: the database refuses bad data even if the app has a bug.
4. **The composite type is a value object**; a separate address table would only add joins.
5. **The array is a bounded, GIN-indexed set**; normalize it only if tags become entities.
6. **Inheritance gives each payment subtype its own NOT NULL columns**, but PK/FK/indexes are not inherited — know the gap.
7. **The trigger audits every stock change in the same transaction**, so the audit cannot drift.
8. **Checkout is safe because the check and the write are one conditional UPDATE**; the row lock plus EvalPlanQual closes the lost-update window.
9. **Locking in `product_id` order prevents deadlocks**; the CHECK on stock is the last line of defence.
10. **RLS fails closed** when `app.customer_id` is unset, and `security_invoker` stops the view from bypassing it — but the GUC itself must be set by a trusted auth layer.
