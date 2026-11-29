# Decision log — why and how

Every architectural choice and every optimisation in this project, with the
reason it was made and the mechanism that implements it. It is backfilled from
the whole build session, including the wrong turns that measurement exposed.
Paths are relative to the project root; the raw evidence lives in
`perf/results/` and `nosql/`.

Use it in the defense as an index: each entry answers a "why did you do that?"
question with a mechanism and, where possible, a number.

---

## 1. Scope and platform

### D01 · Domain: e-commerce marketplace
**Why.** The brief names e-commerce as a domain where all three engines have a
genuine role: an object-relational core (orders, stock, payments), a graph
(co-purchase recommendations and category hierarchy), and a hot table worth
distributing (orders). Choosing it avoids inventing a domain and lets the NoSQL
slice be derived from the same data instead of being a separate exercise.
**How.** One `shop` schema in PostgreSQL, a graph built from the first 20,000
orders, and a Citus distribution of the `orders` table.

### D02 · Database-only deliverable
**Why.** The brief grades schema, PL/pgSQL, security, NoSQL modelling and
tuning — not an API or a UI. A server or ORM would add moving parts that cannot
be defended line by line and would hide the database behaviour behind
application code.
**How.** All logic is SQL/Cypher. The "application" is a set of psql, pgbench and
cypher-shell scripts; the roles (`app_read`, `app_write`, `admin`) show how a
real application would connect.

### D03 · Engine versions pinned to the newest stable line
**Why.** The project must be fast and defensible; using the newest stable
PostgreSQL 17.x gives the current planner, `MERGE`/`RETURNING` improvements,
`security_invoker` views and zstd WAL compression. Citus 14.2 ships a
`pg17` image, so the distributed bonus runs the same major version as the core.
Neo4j 2026.10 is the current community line with the Cypher 25 runtime.
**How.** `postgres:17.12`, `citusdata/citus:14.2-pg17`,
`neo4j:2026.10.2-community` in `docker-compose.yml`. Nothing floats on
`latest`; a rebuild months later resolves to the same image tags.
**Trade-off.** The course lab may ship older images. The SQL avoids
version-specific syntax except where 17 is required (procedure `OUT`
placeholder, `security_invoker`), so porting down is mechanical.

### D04 · One Compose project, host port 5433 for PostgreSQL
**Why.** A local PostgreSQL already listens on 5432 on the development machine.
Publishing the container on 5433 avoids a silent connection to the wrong
server; Citus gets 5434 so both can run at once.
**How.** `ports: "${PG_PORT:-5433}:5432"` and `"${CITUS_PORT:-5434}:5432"`;
Neo4j keeps 7474/7687. The Citus workers are internal-only.
**Trade-off.** The README must state 5433 explicitly; `psql` without `-p 5433`
connects to the host server.

### D05 · Named volumes, no bind-mounted data directory
**Why.** PostgreSQL and Neo4j both need a writable data directory; bind mounts
on Windows introduce permission and fsync semantics that distort measurements.
Named volumes keep the I/O path inside the Docker VM and make `down -v` a true
clean rebuild.
**How.** `pgdata`, `neo4jdata`, `citus_coord`, `citus_w1..w3`. Only code
directories are bind-mounted (`:ro` for SQL and `nosql`); the graph is
projected through the drivers, so there is no Neo4j import directory to chown.
**Trade-off.** The data is not visible in the project folder; inspection goes
through `docker compose exec`.

### D06 · Citus behind a Compose profile
**Why.** The core stack must stay light enough to benchmark honestly. Four
extra PostgreSQL instances compete for the same 12 cores and the same virtual
disk; leaving them up during the single-node study changes the result (measured:
4,987 tps with the Citus checkpoint running vs 12,737 tps after stopping it).
**How.** `profiles: ["citus"]` on the coordinator and workers;
`docker compose --profile citus up -d` starts them, `docker compose stop
citus-coordinator citus-worker-1 citus-worker-2 citus-worker-3` stops only them.
**Evidence.** The confounded run is preserved in the session log; the clean run
is `perf/results/stress.txt`.

---

## 2. Schema and data model

### D07 · Nine tables in 3NF, plus two inheritance children
**Why.** The domain needs entities (customer, product, category), a hot mutable
row (inventory), events (orders, order_item, review), settlement (payment) and
an audit trail (stock_movement). Keeping them separate avoids repeating
customer or product attributes on every order line.
**How.** `sql/01_schema.sql`: `customer`, `category`, `product`, `inventory`,
`orders`, `order_item`, `review`, `payment` (parent), `card_payment`,
`bank_transfer`, `stock_movement`. Every table has a primary key; every
relationship has a foreign key; CHECK/UNIQUE constraints are listed in D13.
**Trade-off.** More joins than a document store; the joins are all on indexed
keys and the read models (D24) hide them.

### D08 · Composite type `shop.address_t`
**Why.** An address has no identity of its own: it is always read and written
with its owner, and a separate `address` table would add a join for no
normalisation benefit. A composite type also snapshots the shipping address on
the order, which is historically correct when the customer later moves.
**How.** `CREATE TYPE shop.address_t AS (street, city, postal_code, country)`;
`customer.ship_address` and `orders.ship_address` use it. The checkout copies
the customer's current address into the order.
**Evidence.** The smoke test displays `(ship_address).city` and the order keeps
its original address after a customer update.

### D09 · Array column `product.tags` with a cardinality CHECK
**Why.** Tags are a small multi-valued attribute with no attributes of their
own; a `product_tag` junction table would add a join and a table for a value
that is always read with the product. The array also gives component C its
required GIN index and a genuine `@>` query.
**How.** `tags text[] NOT NULL DEFAULT '{}'`, `CHECK (cardinality(tags) <= 20)`,
GIN index in `06_indexes.sql`. Q2 uses `tags @> '{collectible,kitchen}'`.
**Trade-off.** Updating one tag rewrites the array and its GIN entry; products
are read-mostly, so this cost is off the checkout path.

### D10 · Inheritance for payments
**Why.** A payment shares order, amount, time and method, but a card payment has
last-4/brand/auth code while a transfer has IBAN/bank. Inheritance models the
"is-a" relationship and lets a query on `payment` see every method once.
**How.** `payment` is the parent; `card_payment` and `bank_transfer` inherit and
add their columns. Each child has a CHECK forcing the matching `method`
(`card`/`transfer`). Seed inserts into the children only, never the parent.
**Evidence.** 150,000 card + 50,000 transfer rows; `SELECT method, count(*) FROM
payment GROUP BY method` returns both. A direct insert into `payment` with a
child-only column is impossible, which is the point.
**Trade-off.** Constraints are not inherited; each child declares its own
`method` CHECK. That is explicit and cheap.

### D11 · Cached `orders.total` (deliberate denormalisation)
**Why.** Order history is the most common read, and recomputing it would
aggregate three million `order_item` rows per page. The total is stable after
checkout, so caching it is safe if exactly one code path writes it.
**How.** `orders.total numeric(14,2)` with a COMMENT explaining the invariant;
`sp_place_order` computes it from the validated prices and inserts the order
once. `fn_order_total(order_id)` recomputes it for audits; the smoke test checks
`total = fn_order_total(order_id)`.
**Evidence.** `perf/results/smoke.txt` shows `total_ok = t` for the demo order.
**Trade-off.** A bug that inserts lines without updating the total would drift.
The procedure is the only writer and the recompute function makes drift
detectable.

### D12 · `inventory` as its own table
**Why.** Stock is the only row updated in place on every checkout; putting
`qty_on_hand` on `product` would rewrite a wide row (name, tags, JSONB, price)
and its indexes on every sale. A narrow table keeps the hot update cheap and
lets us give it a different fillfactor and autovacuum policy.
**How.** `inventory(product_id PK, qty_on_hand, updated_at)` with
`CHECK (qty_on_hand >= 0)`. The CHECK is the last line of defence; the
conditional UPDATE is the first.
**Evidence.** 100,000 rows, 8 MB; 100% HOT updates under load (D63).

### D13 · Constraints that encode business rules
**Why.** Data quality enforced in the database cannot be bypassed by a script,
an import or a future application. Each constraint also documents the rule.
**How.** Email regex and name length on `customer`; `price >= 0` and
`cardinality(tags) <= 20` on `product`; `qty BETWEEN 1 AND 1000` and
`unit_price >= 0` on `order_item`; `rating BETWEEN 1 AND 5` and one review per
product/customer; status/method/reason enums; `delta <> 0`; `parent_id <>
category_id`; `total >= 0`; `qty_on_hand >= 0`.
**Trade-off.** Every CHECK is evaluated per write. They are simple scalar
comparisons; the measured checkout still sustains 12.7k tps.

### D14 · `stock_movement` audit table
**Why.** Stock changes must be explainable: a sale, a restock, a return or an
adjustment. The trigger writes the row in the same transaction as the stock
update, so the audit cannot diverge from the balance.
**How.** `movement_id`, `product_id`, `delta`, `reason`, nullable `order_id`
(`ON DELETE SET NULL`), `created_at`. The trigger reads the transaction-local
`app.order_id` GUC to tag sales.
**Evidence.** The smoke test shows two movements for the two-line checkout,
with `delta = -2` and `-1` and the correct order id.

### D15 · `timestamptz` everywhere, container timezone UTC
**Why.** Order dates cross time zones and the analysis queries use date ranges;
`timestamp` without a zone would silently shift. UTC in the container makes
logs, sync timestamps and Citus comparisons consistent.
**How.** All event columns are `timestamptz`; `TZ: UTC` on every service;
the bootstrap and the Citus export format with `AT TIME ZONE 'UTC'`.

---

## 3. Business logic and the critical operation

### D16 · Three read functions with `STABLE`
**Why.** Order total, available stock and customer lifetime value are derived
values used by more than one query. Functions keep the definition in one place
and `STABLE` lets the planner inline or cache them within a statement.
**How.** `fn_order_total(bigint)` sums `qty * unit_price`;
`fn_available_stock(int)` returns 0 for a missing row; `fn_customer_ltv(bigint)`
sums non-cancelled orders. All are SQL-language functions, not PL/pgSQL, so the
planner can inline them.
**Trade-off.** `fn_customer_ltv` scans a customer's orders; it is a reporting
helper, not a hot-path call.

### D17 · Audit trigger keyed on `UPDATE OF qty_on_hand`
**Why.** Auditing every update on `inventory` would write noise when only
`updated_at` changes. The trigger fires only when stock actually changes, and
skips rows where the value is unchanged.
**How.** `BEFORE UPDATE OF qty_on_hand ... FOR EACH ROW`; if
`NEW.qty_on_hand = OLD.qty_on_hand` return early; otherwise insert the delta and
set `updated_at = now()`. The order id comes from
`current_setting('app.order_id', true)`.
**Evidence.** 391,034 updates produced 391,034 audit rows in the metrics window,
all tagged with the right order; no spurious rows.

### D18 · Checkout shaped as validate → insert once → decrement → insert lines
**Why.** The first version inserted the order as `pending`, inserted lines one
by one, then updated the total. That is three write phases and N+1 statements
per basket. The final shape does one order INSERT with the final total, one
set-based line INSERT, and only the stock updates remain per item.
**How.** Pass 1 groups duplicate products, validates and prices every item in
`product_id` order, and accumulates the total. One `INSERT INTO orders ...
RETURNING order_id`. `set_config('app.order_id', ..., true)`. Pass 2 decrements
stock. One `INSERT INTO order_item SELECT ... FROM unnest(...)`.
**Evidence.** The procedure is the top statement at 391,034 calls and 0.896 ms
mean wall time; the checkout sustained 12.7k tps with zero failures.
**Trade-off.** The total is computed before the order exists; a price change
between validation and insert would use the validated price, which is the
correct behaviour for a checkout.

### D19 · Conditional UPDATE is the concurrency guard
**Why.** A read-then-write (`SELECT qty; if qty >= n then UPDATE`) has a window
between the read and the write; two transactions can both pass the check and
oversell. The conditional UPDATE makes the check and the lock one statement.
**How.** `UPDATE inventory SET qty_on_hand = qty_on_hand - v_qty WHERE
product_id = ... AND qty_on_hand >= v_qty;` then `IF NOT FOUND THEN RAISE
EXCEPTION 'insufficient stock...'`. At READ COMMITTED, a second writer blocks on
the row lock and re-evaluates the WHERE clause against the committed row
(EvalPlanQual); if stock is gone, it updates zero rows and the transaction
rolls back.
**Evidence.** `perf/results/concurrency.txt`: naive 2 orders / 2 units from
stock 1 / stock 0 / audit delta −1 (lost update); fixed 1 order / 1 unit /
stock 0 / audit delta −1, second client gets `insufficient stock for product 1`.
**Trade-off.** The losing transaction does work and then rolls back; that is the
correct price of not overselling.

### D20 · Items processed in `product_id` order
**Why.** Two baskets that share products can acquire row locks in opposite
orders and deadlock. A total order on the lock keys removes the cycle.
**How.** Both passes `ORDER BY product_id` (the first groups by product id, the
second orders the unnest). The order is stable regardless of the JSON array
order.
**Evidence.** 0 deadlocks in 1.15M checkouts (`perf/results/metrics.txt`).

### D21 · `app.order_id` as a transaction-local GUC
**Why.** The inventory trigger needs to know which order caused the movement,
but passing it as a trigger argument is impossible (the id is generated inside
the transaction). A GUC is the standard way to pass transaction context.
**How.** `PERFORM set_config('app.order_id', p_order_id::text, true)` — the
third argument `true` makes it transaction-local, so it cannot leak to the next
transaction on a pooled connection. The trigger reads it with
`current_setting('app.order_id', true)` and NULLIFs an empty string.
**Trade-off.** A session that calls the trigger outside the procedure gets a
NULL order id; the column is nullable for exactly that case.

### D22 · One set-based line INSERT
**Why.** N line inserts mean N round trips and N plan executions per basket.
The procedure already has the validated arrays, so one `unnest` insert is both
simpler and faster.
**How.** Three parallel arrays (`v_pids`, `v_qtys`, `v_prices`) are unnested
into `order_item` in a single statement.
**Evidence.** The checkout's server-side time is 0.896 ms for the benchmark's
one-line basket, including the stock update and the audit trigger; the smoke
test exercises a two-line basket and checks the recomputed total.

### D23 · `sp_restock` as a separate procedure
**Why.** The benchmark and the demo need to reset stock without pretending a
customer bought the goods. Restocking also exercises the trigger's `restock`
branch and the `INSERT ... IF NOT FOUND` path for a product with no inventory
row.
**How.** `UPDATE inventory SET qty_on_hand = qty_on_hand + p_qty`; if no row,
insert one. The trigger records `reason = 'restock'` with a NULL order id.

### D24 · Two views and one materialized view
**Why.** The views package the common joins (order + customer + line count;
product + category + stock). The materialized view precomputes product sales,
which is an expensive aggregate over 3M lines and is allowed to be stale.
**How.** `v_order_summary`, `v_product_catalog`, `mv_product_sales` with a
unique index on `product_id` so `REFRESH MATERIALIZED VIEW CONCURRENTLY` is
possible; `fn_refresh_sales()` wraps the refresh. `v_order_summary` is
`security_invoker` (D31).
**Trade-off.** The matview must be refreshed; the seed and the demo call
`fn_refresh_sales()` explicitly rather than pretending it is real-time.

### D25 · READ COMMITTED plus the row lock, not SERIALIZABLE
**Why.** The only shared mutable row in checkout is the inventory row. The
conditional UPDATE serialises exactly those writers; SERIALIZABLE would abort
unrelated transactions and force retry loops for no additional safety here.
**How.** The default isolation level; the conditional UPDATE and the
`product_id` lock order provide the guarantee. The anomaly prevented is
lost update / oversell, named in the README and proved in `concurrency.txt`.

---

## 4. Security model

### D26 · Three NOLOGIN roles with least privilege
**Why.** The brief requires three roles. Separating read, write and admin means
a compromised read credential cannot change stock, and the application role
cannot alter the schema.
**How.** `app_read` (SELECT on catalog and its own orders), `app_write`
(SELECT + the writes checkout needs), `admin` (ALL + `BYPASSRLS`). All are
`NOLOGIN`; a deployment grants them to real login roles. `GRANT USAGE ON SCHEMA
shop` is explicit.
**Trade-off.** `NOLOGIN` means the demo must `SET ROLE`; that is also what makes
the privilege boundary visible in the smoke test.

### D27 · RLS on `orders` keyed on `app.customer_id`
**Why.** A customer must not see another customer's orders, and the rule must
hold even if an application query forgets a WHERE clause. RLS enforces it in the
database.
**How.** `ENABLE` + `FORCE ROW LEVEL SECURITY`; a SELECT policy for
`app_read, app_write` and an ALL policy for `app_write`, both comparing
`customer_id` to `NULLIF(current_setting('app.customer_id', true), '')::bigint`.
`admin` has `BYPASSRLS`.
**Evidence.** No GUC → 0 rows; customer 42 → 106 orders, 0 foreign rows; admin →
1,000,002 (`perf/results/smoke.txt`).

### D28 · RLS on `order_item` as well
**Why.** `app_read` had a blanket SELECT grant, so it could read every
customer's order lines directly even though `orders` was filtered. The README
originally claimed this was covered; the claim was false until this policy was
added. The fix was found while writing this log.
**How.** `ENABLE` + `FORCE`; a SELECT policy for `app_read, app_write` and an
INSERT policy for `app_write`, both `EXISTS (SELECT 1 FROM orders o WHERE
o.order_id = order_item.order_id AND o.customer_id = ...)`. The EXISTS probe
uses the `order_item` primary-key prefix `(order_id, product_id)`, so it is an
index lookup.
**Evidence.** Customer 42 sees 307 lines, exactly the owner-computed expected
307; no GUC sees 0; admin sees 2,912,376.
**Trade-off.** The benchmark runs as the table owner, who bypasses RLS, so the
policy's per-row EXISTS is **not** included in the 12.7k tps number. That is
stated rather than hidden; an `app_write` deployment would pay one cached PK
probe per line.

### D29 · Revoke `UPDATE` on `orders` and `order_item`
**Why.** The rewritten checkout inserts the order once with its final total and
inserts the lines once; it never updates either table. Keeping UPDATE was
unnecessary privilege. The revoke is written explicitly so re-running
`03_security.sql` on an older database converges.
**How.** `REVOKE UPDATE ON shop.orders, shop.order_item FROM app_write;` then
`GRANT INSERT` on both. The RLS ALL policy still covers INSERT.
**Evidence.** `information_schema.role_table_grants` shows only INSERT/SELECT on
the two tables; a rolled-back `app_write` checkout still succeeds.

### D30 · Settlement tables are not readable by `app_read`
**Why.** Payment amounts, card last-4 and IBAN are financial data; the
customer-facing read role does not need them. A blanket grant would leak them
across customers because `payment` has no customer column of its own.
**How.** `REVOKE SELECT ON shop.payment, shop.card_payment,
shop.bank_transfer FROM app_read;`. `admin` keeps access; `app_write` keeps the
INSERT grants used by a real payment step.
**Evidence.** `SELECT count(*) FROM shop.payment` as `app_read` raises
`permission denied for table payment`.

### D31 · `security_invoker` on `v_order_summary`
**Why.** A PostgreSQL view runs with its owner's rights by default. Because the
owner is the superuser, `app_read` querying the view would bypass RLS on
`orders` and `order_item` and see every customer's rows. That is a subtle and
common security bug.
**How.** `ALTER VIEW shop.v_order_summary SET (security_invoker = true);` after
the view is created. `app_read` then needs SELECT on the underlying tables
(which it has) and the policies apply.
**Evidence.** As customer 42, the view returns 106 rows, not 1,000,002.

### D32 · `admin` bypasses RLS, application roles do not
**Why.** Operations and the smoke test need an unfiltered view; the application
must never get one. `BYPASSRLS` is a role attribute, not a policy exception, so
it is visible in `\du`.
**How.** `ALTER ROLE admin BYPASSRLS;`; `app_read` and `app_write` do not have
it. `FORCE ROW LEVEL SECURITY` makes the table owner subject too (superusers
still bypass, which is why the benchmark as owner is unaffected).

### D33 · Execute grants only on the routines each role needs
**Why.** PostgreSQL grants EXECUTE to PUBLIC by default; leaving it means the
routine API is wider than intended and relies only on table privileges to stop a
caller. An explicit revoke plus grants makes the surface intentional and keeps a
future `SECURITY DEFINER` routine from silently inheriting a public API.
**How.** `REVOKE EXECUTE ON ALL ROUTINES IN SCHEMA shop FROM PUBLIC;` and
`ALTER DEFAULT PRIVILEGES IN SCHEMA shop REVOKE EXECUTE ON ROUTINES FROM
PUBLIC;` first, then read functions to all three roles; `sp_place_order` and
`sp_restock` to `app_write, admin`; `fn_refresh_sales` to `admin` only.
**Evidence.** `information_schema.routine_privileges` has no PUBLIC grantee;
`app_read` calling `sp_place_order` raises `permission denied for procedure
sp_place_order`, while `fn_order_total` still works for customer 42.

### D111 · RLS on `customer` as well (late addition)
**Why.** The blanket `GRANT SELECT ON ALL TABLES` made `app_read` able to read
all 10,000 customers' email, phone and postal address. That is PII and it is not
needed for the catalog or for the customer's own order history. The original
security proof checked `orders` and `order_item` but not `customer`; the gap was
found while auditing the security section for the report.
**How.** `ENABLE` + `FORCE` RLS on `shop.customer`; a SELECT policy for
`app_read, app_write` using the same
`NULLIF(current_setting('app.customer_id', true), '')::bigint` predicate. The
checkout's `SELECT ship_address FROM customer` now also fails closed if the
session GUC does not match `p_customer_id`. `stock_movement` is revoked from
`app_read` at the same time: current stock is catalog data, movement history is
operational.
**Evidence.** `perf/results/security_extra.txt`: no GUC → 0 customers, 0 orders,
0 lines, 0 view rows; customer 42 → 1 customer, 106 orders, 307 lines, 106 view
rows; admin → 10,000 / 1,000,002; `app_read` reading `stock_movement` raises
`permission denied`; an `app_write` session with GUC 43 calling checkout for
customer 42 is rejected with `customer 42 not found or inactive`.
**Trade-off.** `app_read` can no longer resolve other customers' names for
public review listings. That is the correct default for this domain; a public
"reviewer display name" would be a separate projection, not the customer row.

### D34 · The RLS predicate fails closed on a missing GUC
**Why.** `current_setting('app.customer_id')` without the `missing_ok` flag
raises an error; with it, the value is NULL. `NULLIF(..., '')::bigint` turns
both "unset" and "empty" into NULL, and `customer_id = NULL` is never true, so
the role sees zero rows instead of an error or everything.
**How.** The same expression is used in every policy. The smoke test starts with
`SET app.customer_id = ''` and gets 0 rows.

---

## 5. Seed data

### D35 · Deterministic seeds (`setseed`)
**Why.** Before/after measurements and the graph build must be repeatable; a
different random basket distribution would change Q2's result count and the
graph's edge weights.
**How.** `SELECT setseed(0.42)` before reference data and `setseed(0.4242)`
before the bulk load.
**Trade-off.** The data is reproducible but not "real"; the distributions are
documented instead of pretending it is production data.

### D36 · Volumes: 1M orders, ~3M lines, 100k products, 10k customers
**Why.** The brief's main event table target is 100k–1M rows, and the "before"
query must be visibly slow without an index. 1M orders is the top of the range;
3 lines per order gives a 3M-row child table, which makes the missing FK index
on `order_item` hurt (Q3: 94.795 ms before).
**How.** `generate_series(1, 1000000)` for orders, a 3-line basket per order,
200k payments, 300k review attempts. Final counts: 1,000,002 orders (two smoke
checkouts), 2,912,376 lines, 299,954 reviews, 100,000 products, 10,000
customers, 108 categories, 735 MB database.

### D37 · 200 inactive customers
**Why.** The checkout validates `is_active`; without inactive customers that
branch is never exercised. 1 in 50 (`g % 50 = 0`) is 2%, enough to test without
distorting the order distribution.
**How.** `is_active = (g % 50) <> 0` in `04_seed_reference.sql`. The procedure
raises `customer % not found or inactive`.

### D38 · Orders spread over two years
**Why.** A time-range query on a single day would not exercise the index or the
Citus partition pruning; two years gives a realistic date distribution and makes
the Q1 2025 revenue query meaningful.
**How.** `2024-01-01 + random() * 730 days + random() * 86400 seconds`.

### D39 · Category-coherent, popularity-skewed baskets
**Why.** A uniform random product per line produces a degenerate co-purchase
graph: almost every pair co-occurs once, so `BOUGHT_WITH` (frequency ≥ 2) has no
signal. Purely single-category baskets are degenerate the other way: 108
disconnected cliques with no path between categories. Q2 (two-hop) and Q4
(shortest path) were empty on an earlier generator for exactly this reason.
**How.** Each line: 90% uses the order's theme category, 10% a random other
category (bridges); 85% draws from the category's 20 best sellers, 15% from its
926-product range (long tail). Theme category =
`1 + (order_id * 7919) % 108`, so it is stable per order.
**Evidence.** 9,149 bootstrap pairs / 18,298 directed `BOUGHT_WITH` edges; Q1
returns 10 rows, Q2 returns 2 recommendations with 6 and 1 paths, Q4 finds a
2-hop path.

### D40 · Materialise the random picks in a temp table
**Why.** `random()` is volatile; a LATERAL subquery that does not reference the
outer row is evaluated once, so every line would get the same product. The picks
must be fixed per (order, line) before the join.
**How.** `basket_pick` is built with `CROSS JOIN generate_series(1,3)` and an
indexed `cat_product(category_id, ord)` lookup; then one INSERT joins them.
**Trade-off.** A temporary table and index cost disk during the seed; they are
dropped immediately.

### D41 · `ON CONFLICT DO NOTHING` on order lines
**Why.** Two independently drawn lines can hit the same product; the primary key
`(order_id, product_id)` allows one line per product, and the basket should
merge quantities rather than fail.
**How.** The INSERT uses `ON CONFLICT (order_id, product_id) DO NOTHING`. The
3-line basket therefore yields 2,912,372 lines for 1M orders (some duplicates).

### D42 · Payments only for the first 200k orders, 75/25 card/transfer
**Why.** The inheritance hierarchy needs both children populated and a
realistic method split, but paying all 1M orders adds 1M rows that no query in
the study uses. 200k is enough to make the parent/child scans meaningful.
**How.** `generate_series(1, 200000)` joined to orders; `g % 4 <> 0` → card
(150k), `g % 4 = 0` → transfer (50k); amount = order total.

### D43 · 300k review attempts, unique per product/customer
**Why.** Reviews are a read-side table used by the graph projection and the
`idx_review_product_date` index; 300k attempts with duplicates exercises the
unique constraint.
**How.** Random product/customer with `ON CONFLICT (product_id, customer_id) DO
NOTHING`; 299,954 rows survive.

### D44 · Move sequences past the seeded ids
**Why.** The seed inserts explicit ids; without `setval`, the first checkout
would try `order_id = 1` and collide.
**How.** `setval(pg_get_serial_sequence(...), max(id))` for customer, category,
product, orders, review; payment to 200,000.

### D45 · `VACUUM (ANALYZE)` and refresh the matview at the end of the seed
**Why.** The "before" EXPLAIN must run on accurate statistics, and the matview
must be populated for the demo. Leaving the seed's dead tuples would distort the
first measurement.
**How.** `VACUUM (ANALYZE)` on the six large tables, `ANALYZE` on the small
ones, `REFRESH MATERIALIZED VIEW shop.mv_product_sales`, then `ANALYZE` it.

### D46 · No performance indexes during the seed
**Why.** Component C needs an honest "before": if the indexes existed during the
load, the before plans would already be fast and the study would be fake.
**How.** `load.ps1` runs `01`–`05` and `09` only; `06_indexes.sql` is applied by
`perf.ps1` after the before measurement.
**Trade-off.** The seed is slower (index maintenance is deferred), which is the
right trade for a defensible before/after.

---

## 6. Index study

### D47 · Q1: composite B-tree `(customer_id, ordered_at DESC)`
**Why.** The query is "one customer's orders since a date, newest first". A
single-column index on `customer_id` would find the rows but still sort them; a
single-column index on `ordered_at` would scan every customer's recent orders.
The composite matches the equality + range + order pattern.
**How.** `idx_orders_customer_date ON orders (customer_id, ordered_at DESC)`.
**Evidence.** 66.366 ms (parallel seq scan) → 0.404 ms (index scan), 164×.

### D48 · Q2: GIN on `product.tags`
**Why.** `tags @> '{collectible,kitchen}'` is array containment; only GIN (with
the array operator class) can answer it without scanning all 100k products.
**How.** `idx_product_tags USING gin (tags)`.
**Evidence.** 19.795 ms (seq scan, 100k rows) → 7.195 ms (bitmap index scan,
2,500 rows), 2.75×. The gain is smaller than Q1/Q3 because the predicate matches
2.5% of the table and the heap fetch dominates.
**Trade-off.** GIN is the most expensive index to maintain; products are
read-mostly, so the cost is off the checkout path.

### D49 · Q3: B-tree on `order_item(product_id)`
**Why.** The query is one product's sales history on the 3M-row line table.
Without an index it is a parallel seq scan; with it, the planner probes the
product's lines and joins orders by primary key.
**How.** `idx_order_item_product ON order_item (product_id)`.
**Evidence.** 94.795 ms → 0.500 ms, 190×.
**Trade-off.** Three index inserts per basket; the read path is part of the
required study, so it is kept.

### D50 · Two read-side indexes with no checkout cost
**Why.** Category roll-ups (`product.category_id`) and recent reviews per
product (`review(product_id, created_at DESC)`) are common reads; neither table
is written by checkout, so the indexes are free on the hot path.
**How.** `idx_product_category`, `idx_review_product_date` in
`06_indexes.sql`.

### D51 · No standalone index on `orders(ordered_at)`
**Why.** It was added, measured, and dropped: no query in the study needs it,
and every index on the hot append table costs one more tuple write per
checkout. The composite `(customer_id, ordered_at DESC)` already serves the
"recent orders for a customer" path.
**How.** Removed from `06_indexes.sql`; the Citus schema deliberately omits it
too, so both sides of the comparison run the same plans.
**Trade-off.** A global "orders in the last hour" dashboard would need it; that
is not a query in this system.

### D52 · Keep constraint-backed indexes even at 0 scans
**Why.** The unused-index report shows `order_item_pkey` (126 MB),
`review_once_uk`, `product_sku_uk`, `customer_email_uk`, `category_name_uk`,
`mv_product_sales_uk`, `review_pkey`, `stock_movement_pkey` with `idx_scan = 0`.
They cannot be dropped: they enforce primary keys and uniqueness. An index that
exists for correctness is not "unused".
**How.** The report is read as a list of candidates, then each is checked
against its constraint. No removable index was found.
**Evidence.** `perf/results/metrics.txt`, section 7.

### D53 · The index trade-off is stated, not hidden
**Why.** The brief asks for one trade-off. The honest one is write
amplification: the `order_item(product_id)` index adds three index inserts per
basket and 126 MB of storage, and the GIN index adds maintenance on product
updates.
**How.** Documented in README §4.2 and here; the benefit is measured (190× and
2.75×), the cost is bounded by the workload (products read-mostly, lines
append-only).

### D54 · Index foreign keys only when a query needs them
**Why.** PostgreSQL does not auto-index FK columns. Indexing every FK would add
write cost to the hot path for joins that are already served by a primary key or
a composite. The study added only the access paths that appear in Q1–Q3 and the
read models.
**How.** `order_item.product_id`, `product.category_id`, `review.product_id`
are indexed; `orders.customer_id` is the leading column of the composite;
`inventory.product_id` is the primary key.

---

## 7. Physical tuning

### D55 · `shared_buffers = 2GB`
**Why.** The hot working set (inventory 8 MB, product 28 MB, customer 2.5 MB,
plus the active slice of orders) fits comfortably; a larger buffer pool reduces
reads on a 24 MB/s disk. The container has 15.6 GB, so 2 GB leaves room for the
OS page cache, Neo4j and the Citus profile.
**How.** `-c shared_buffers=2GB` in `docker-compose.yml`.
**Evidence.** 100.000% buffer hit ratio (11 reads vs 22,012,907 hits) in the
controlled window.

### D56 · `effective_cache_size = 6GB`
**Why.** This is a planner hint, not an allocation; it tells the planner how much
cache it can expect across PostgreSQL and the OS, which makes index scans look
cheaper. Setting it too low pushes the planner to seq scans.
**How.** `-c effective_cache_size=6GB`; the value is a conservative estimate of
the 15.6 GB host after the other services.

### D57 · `work_mem = 64MB`, `maintenance_work_mem = 1GB`
**Why.** The analytics queries sort/aggregate a customer's orders; 64 MB avoids
spilling without multiplying memory by 200 connections. Index builds and
vacuums get 1 GB so they finish before the next measurement point.
**How.** Both in `docker-compose.yml`.
**Trade-off.** A single complex query can use several `work_mem` grants; the
benchmark's checkout uses almost none.

### D58 · `random_page_cost = 1.1`, `effective_io_concurrency = 200`
**Why.** The data lives on SSD-backed virtual storage; the default 4.0 assumes
spinning disks and penalises index scans. 1.1 is the standard SSD setting.
`effective_io_concurrency` lets the planner overlap reads.
**How.** `-c random_page_cost=1.1 -c effective_io_concurrency=200`.
**Evidence.** The after plans choose index/bitmap scans as expected; the before
plans are seq scans because the indexes do not exist, not because of cost.

### D59 · `max_connections = 200`
**Why.** The stress run uses 50–100 clients; 200 leaves headroom for monitoring
and the Citus coordinator without exhausting the backend slots. Each backend's
base memory is small; the big allocations are per-query.
**How.** `-c max_connections=200`.

### D60 · WAL sizing: 4 GB max, 1 GB min, 15 min checkpoint, 64 MB buffers, zstd
**Why.** On a 24 MB/s disk, frequent checkpoints are the enemy: each one
flushes dirty pages and competes with the commit fsyncs. A 4 GB `max_wal_size`
and 15-minute timeout spread checkpoints out; 64 MB `wal_buffers` avoids
`wal_buffers_full` stalls; zstd compresses the WAL before it hits the disk.
**How.** `-c max_wal_size=4GB -c min_wal_size=1GB -c checkpoint_timeout=15min
-c wal_buffers=64MB -c wal_compression=zstd`.
**Evidence.** `wal_buffers_full` fell from 3,426 to 0 in the final window; the
30 s metrics window recorded 0 checkpoints, so the throughput number is not a
checkpoint artifact.

### D61 · `commit_delay = 500`, `commit_siblings = 5`, `synchronous_commit = on`
**Why.** With `synchronous_commit=on`, every commit waits for its own WAL
fsync; on a slow disk that caps throughput. `commit_delay` makes a committing
backend sleep briefly when enough siblings are committing, so one fsync can
cover several commits (group commit) — without giving up durability.
**How.** `-c commit_delay=500 -c commit_siblings=5`, leaving
`synchronous_commit=on` (the default).
**Evidence.** 12,737 tps for 60 s with durable commits; `synchronous_commit=off`
was measured at 17,230 / 16,599 / 14,545 tps in earlier runs, i.e. ~35% faster
but with up to ~0.5 s of commits lost on an OS crash. The shipped configuration
keeps durability; the faster knob is documented, not enabled.
**Trade-off.** Up to 0.5 ms of added commit latency; the p99 is still 8.9 ms.

### D62 · `jit = off`
**Why.** JIT compilation pays off on long analytical queries, not on a
sub-millisecond checkout that runs millions of times. The compile time would be
charged to every short transaction.
**How.** `-c jit=off` on PostgreSQL and Citus.
**Trade-off.** A one-off large analytical query would be faster with JIT; it can
be enabled per session.

### D63 · `inventory.fillfactor = 70`
**Why.** The row is updated in place on every sale. With the default 100, an
update that does not fit on the page moves the tuple and writes a new index
entry (non-HOT). Reserving 30% free space keeps the new version on the same page
and lets HOT updates skip index maintenance.
**How.** `ALTER TABLE shop.inventory SET (fillfactor = 70)`; `VACUUM (FULL,
ANALYZE)` applies it to existing pages.
**Evidence.** 391,034 / 391,034 HOT updates (100%) in the metrics window; WAL
per checkout ~920 bytes.

### D64 · Inventory autovacuum: scale 0.02, cost_delay 0, cost_limit 10000
**Why.** At ~13k checkouts/s, the 8 MB table accumulates dead tuples within
seconds. The default 20% threshold would let bloat build; 2% triggers a vacuum
quickly. Because the table is tiny, the vacuum can run at full speed instead of
trickling behind the writers (the default cost delay would make it last for
seconds).
**How.** `autovacuum_vacuum_scale_factor = 0.02`,
`autovacuum_vacuum_cost_delay = 0`, `autovacuum_vacuum_cost_limit = 10000`.

### D65 · Inventory `autovacuum_analyze_scale_factor = 0.5`
**Why.** Autoanalyze on a table under constant update is pure overhead: the
checkout query is a primary-key lookup and does not depend on fresh statistics.
An earlier 0.01 setting re-analyzed every ~1,000 changes and measurably
destroyed throughput; 0.5 keeps the stats roughly right without the churn.
**How.** `ALTER TABLE shop.inventory SET (autovacuum_analyze_scale_factor =
0.5)`.

### D66 · `orders`/`order_item` vacuum 0.05, analyze 0.1
**Why.** These tables are append-only during checkout, but the seed rewrites
every order total once. A moderate threshold cleans that up in short batches
without adding I/O to the hot path.
**How.** `ALTER TABLE ... SET (autovacuum_vacuum_scale_factor = 0.05,
autovacuum_analyze_scale_factor = 0.1)`.

### D67 · `VACUUM (FULL, ANALYZE) shop.inventory` after the fillfactor change
**Why.** `fillfactor` only affects newly written pages; the existing pages were
packed at 100%. A one-time full vacuum rewrites them with the free space, so the
first benchmark already benefits.
**How.** At the end of `09_tuning.sql`, after the ALTER.

### D68 · `track_io_timing = on`
**Why.** The dashboard reports read/write/fsync milliseconds per backend; without
it those columns are zero and the disk bottleneck is invisible.
**How.** `-c track_io_timing=on`.

### D69 · `log_min_duration_statement = 2000ms`
**Why.** Logging every statement would add I/O and distort the benchmark;
logging only >2 s catches the pathological cases (a missing index, a lock wait)
without noise.
**How.** `-c log_min_duration_statement=2000ms`.

---

## 8. Measurement methodology

### D70 · 60-second runs with 10-second progress
**Why.** A 10-second run can land entirely inside a checkpoint or an autovacuum
pass; 60 seconds averages over the checkpoint cycle and shows whether throughput
is stable. The progress lines expose a dip instead of hiding it in the average.
**How.** `pgbench -T 60` in `scripts/stress.ps1`; the output is
`perf/results/stress.txt`.

### D71 · Restock and activate customers before a benchmark
**Why.** A checkout decrements stock; after a few hundred thousand checkouts,
products run out and every transaction fails with `insufficient stock`. The
benchmark would measure the error path, not the engine.
**How.** `perf/restock_all.sql` sets every product to 1,000,000 units with the
audit trigger disabled (so the bulk restock does not flood `stock_movement`),
then re-enables it and activates every customer (so the 2% inactive branch does
not turn into failed transactions). The `sp_restock` procedure remains the
single-product demo path.
**Trade-off.** The bulk update is not the procedure, so it does not exercise the
trigger; that is intentional for a reset, and the smoke test still covers the
procedure and the audit trail.

### D72 · Settle before measuring: wait for autovacuum, VACUUM ANALYZE, CHECKPOINT
**Why.** The seed and the restock leave dead tuples and dirty pages. On a slow
disk, that background I/O would be charged to the first pgbench window and make
the result look worse than the steady state.
**How.** The scripts poll `pg_stat_activity` for `autovacuum worker`, then run
`VACUUM (ANALYZE)` on the hot tables and `CHECKPOINT` before the run.

### D73 · A 30-second controlled window with statistics reset
**Why.** The cumulative counters (`pg_stat_database`, `pg_stat_wal`,
`pg_stat_statements`) include the seed and every earlier run. To attribute cache
hits, WAL, HOT and deadlocks to the checkout workload, the counters must start
at zero.
**How.** `perf/metrics_run.sh` calls `pg_stat_reset()`,
`pg_stat_statements_reset()` and the shared resets, then runs 30 s of 50
clients and samples wait events. The window is shorter than the 60 s headline
because the resets are cluster-wide; it is used for ratios, not for the tps
headline.
**Trade-off.** `pg_stat_reset()` wipes cluster-wide counters; it is only run
inside this controlled window.

### D74 · pgbench with 50 clients, 8 threads, a custom checkout script
**Why.** The workload must be the real procedure, not a `SELECT 1`. 50 clients
is enough to saturate the disk while leaving cores for PostgreSQL's background
workers; 8 threads map to the 12 vCPUs without oversubscribing the client.
**How.** `pgbench -c 50 -j 8 -T 30 -f /perf/checkout_pgbench.sql`; the script
calls `sp_place_order` with a random customer and one random product at qty 1.
**Trade-off.** The one-line basket is a deliberate hot-path microbenchmark; it
isolates the procedure, stock update and trigger. It is not the average basket
size of the seed (three lines), so the tps number is an upper bound for
basket-heavy traffic. pgbench also runs as the owner (superuser), so RLS is
bypassed; the number measures the engine, not the policy overhead (D28).

### D75 · Percentiles from the pgbench log, not just the average
**Why.** An average hides the tail; the user asked for a high-concurrency
system, and p99/p99.9 show whether concurrency causes stalls. The 30 s window
produced p50 3.579 / p95 6.359 / p99 8.871 / p99.9 14.610 / max 63.600 ms.
**How.** `pgbench -l` writes one line per transaction; the script sorts the
latency column and indexes the percentiles.

### D76 · CPU and memory from the cgroup, not `docker stats`
**Why.** `docker stats` samples and rounds; the cgroup counters give exact
`usage_usec` over the window. The CPU percentage is normalised by `nproc` (12),
so 68.4% means 8.2 cores busy.
**How.** Read `/sys/fs/cgroup/cpu.stat` before/after, divide by elapsed
microseconds and by `nproc`; read `memory.current` for MiB.
**Evidence.** 68.4% CPU, 3,138 MiB. The 0.896 ms per CALL is wall time including
waits; 391,034 calls over 30 s implies ~11.7 sessions active, of which 8.2 are
running — the difference is lock/WAL wait, not missing CPU.

### D77 · Measure the disk ceiling with `dd conv=fsync`
**Why.** Before blaming the schema, establish what the hardware can do. A
512 MB fsync'd write to `pgdata` sustained 24.2–24.5 MB/s. The workload emits
~11 MB/s of WAL plus checkpoint writes, so the disk is the plausible ceiling.
**How.** `dd if=/dev/zero of=/var/lib/postgresql/data/ddtest bs=1M count=512
conv=fsync`, then delete the file.

### D78 · Stop Citus before the single-node benchmark
**Why.** The first 60 s run after the Citus load produced 4,987 tps; the Citus
cluster was still flushing its post-load checkpoint to the same virtual disk.
That is a measurement confound, not a PostgreSQL property.
**How.** Stop the four Citus containers (volumes preserved), wait for the disk
to settle, then rerun: 12,737 tps, 0 failed, 3.891 ms. The Citus comparison is
run separately.
**Evidence.** The clean run is `perf/results/stress.txt`; the confounded run is
documented in the session log.

### D79 · Sample wait events during the window
**Why.** Throughput alone does not say where the time goes. `pg_stat_activity`
grouped by wait event shows `WALWrite`/`WALInsert` dominating, with
`BufferContent` and `ClientRead` appearing — the signature of group commit and
buffer contention, not of a missing index.
**How.** Three samples, 8 s apart, in `perf/metrics_run.sh`.

### D80 · Read the unused-index report as candidates, not verdicts
**Why.** `idx_scan = 0` can mean "useless" or "enforces a constraint". The
report lists `order_item_pkey` (126 MB) and four unique indexes; all are
constraint-backed and cannot be dropped. The exercise is to check each one, not
to drop by scan count.
**How.** `sql/10_metrics.sql` section 7; the README documents the conclusion.

### D81 · Treat the scaling curve as a shape, not an A/B at each point
**Why.** The 10/25/50/100 curve is one continuous session; each point inherits
the rows written by the previous ones. The 50-client point in that session
coincided with background vacuum/checkpoint I/O (latency doubled while tps
fell), so it is not comparable to the isolated 50-client headline. Reporting it
as if it were a controlled A/B would be dishonest.
**How.** `perf/results/scale.txt` keeps the raw curve; the README labels the 50
row as the isolated run and explains the 100-client point (9,399 tps, 10.64 ms)
as the knee. The headline remains 12,737 tps.

---

## 9. Neo4j graph

### D82 · Build the initial graph from the first 20,000 orders
**Why.** The brief asks for a few thousand order nodes with real relationships,
not a copy of the 1M-row warehouse. 20k orders are enough for multi-hop
traversals, and the reference data (all products and customers) is small enough
to load completely so later orders can always link.
**How.** `sync/src/bootstrap.ts` reads Postgres with `pg` and writes through the
Neo4j driver: categories, products, customers, orders (with their baskets),
reviews, then the co-purchase pairs. `BOOTSTRAP_ORDER_CUTOFF` and
`BOOTSTRAP_REVIEW_CUTOFF` control the window. No CSV, no `neo4j-admin`, no
intermediate files.

### D83 · Native graph model, not a table copy
**Why.** The graph's value is the edges: `PLACED`, `CONTAINS`, `IN_CATEGORY`,
`CHILD_OF`, `REVIEWED` and the derived `BOUGHT_WITH`. Storing rows as isolated
nodes would make every query a join and lose the point of choosing Neo4j.
**How.** `nosql/model.cypher` now defines only the four labels' constraints and
the `strength` index; `sync/src/bootstrap.ts` creates the nodes and edges. The
category hierarchy is a two-pass load (nodes, then `CHILD_OF`) because a child
may reference a parent loaded later.

### D84 · `BOUGHT_WITH` derived from co-occurrence, weight ≥ 2, bidirectional
**Why.** "Who bought also bought" is the recommendation edge; it is expensive to
recompute per request in SQL (self-join over 3M lines) and cheap to traverse
once materialised. Requiring frequency ≥ 2 removes one-off noise. Storing both
directions lets a traversal start from either product without knowing the edge
orientation.
**How.** Bootstrap: a Postgres self-join over `order_item` with `p1 < p2`,
`count(*) >= 2`, excluding cancelled/refunded orders, then `MERGE` both
directions with `b.count = freq`. Steady state: each order event carries
`pair_delta` (+1 on placement, -1 on cancellation/refund) and the relay
increments both directions.
**Evidence.** 9,149 pairs / 18,298 directed edges; Q1 returns the top-10
neighbours of the strongest product; Q2 propagates weights two hops and returns
scores 47 (6 paths) and 12 (1 path).

### D85 · Uniqueness constraints on every node id
**Why.** `MERGE` needs an index-backed uniqueness constraint to be fast and
idempotent; without it, a rebuild scans the label for every row.
**How.** `CREATE CONSTRAINT ... REQUIRE ... IS UNIQUE` for Customer.customer_id,
Order.order_id, Product.product_id, Category.category_id, Product.sku.
**Evidence.** `SHOW INDEXES` lists five RANGE constraints, the `product_strength`
RANGE index, and the two lookup indexes, all ONLINE.

### D86 · Outbox + relay instead of CSV snapshots
**Why.** A CSV export is a full snapshot: it cannot keep Neo4j current without
re-reading the whole database, and at 1M rows the export/copy/load cycle is the
bottleneck. The graph is a derived read model, so it only needs the changes.
**How.** `sync/sql/01_change_log.sql` creates `sync.change_log`; row triggers
insert one event per change in the same transaction as the change.
`sync/src/relay.ts` polls `seq > last_seq`, groups events by entity, applies
the Cypher in one Neo4j transaction, and advances
`:SyncState {name:'ecommerce', last_seq}` in that same transaction.
**Trade-off.** Every write pays one small insert; one relay process must be
running. In exchange, the graph is current within a poll interval and the
steady-state work is proportional to the delta, not to the database size.
Logical decoding/Kafka is the scale-out path if several consumers appear.

### D87 · Deferred constraint trigger for orders
**Why.** `sp_place_order` inserts the order row before its lines. A plain
`AFTER INSERT` trigger on `orders` would capture an empty basket. The event must
contain the whole basket and must commit atomically with the order.
**How.** `CREATE CONSTRAINT TRIGGER orders_sync AFTER INSERT OR UPDATE OR
DELETE ON shop.orders DEFERRABLE INITIALLY DEFERRED` calls `sync.log_order()`
at commit. The function aggregates `shop.order_item` into the payload and
computes `pair_delta` from the status transition.
**Consequence.** One event per order transaction, not one per line; the relay
never sees a half-written basket.

### D88 · Seven queries covering traversal, hierarchy, path and aggregation
**Why.** The brief asks for at least five meaningful queries including a
traversal/aggregation. Seven give a spread: Q1 one-hop weighted neighbourhood,
Q2 two-hop recommendation, Q3 variable-depth category hierarchy, Q4
`shortestPath`, Q5 revenue by category, Q6 weighted degree, Q7 customer spend.
**How.** `nosql/queries.cypher`; each is independent and documented with the SQL
equivalent it replaces.
**Evidence.** All seven return rows (`nosql/results.txt`); Q2 and Q4 were empty
on the first basket generator and were fixed by D39.

### D89 · `PROFILE` dbHits/rows as the graph scan-to-return ratio
**Why.** Wall time includes planning and cache state; dbHits (page-cache
accesses) per returned row is the stable measure of whether a traversal does
proportional work. It is the graph analogue of the relational
scan-to-return ratio.
**How.** `nosql/metrics.cypher` runs `PROFILE` for Q1, Q2 and Q4 and prints
Time, DbHits, Rows, Memory.

### D90 · Precompute `strength` and `degree` off the request path
**Why.** Q1/Q2 originally found the strongest product by aggregating every
`BOUGHT_WITH` edge on every request: 135,047 dbHits for 10 returned rows. The
seed's identity is stable, so it belongs on the node, not in the query.
**How.** `sync/src/aggregates.ts` runs `MATCH (p)-[b:BOUGHT_WITH]->() WHERE
b.count >= 2 WITH p, sum(b.count) AS strength, count(*) AS degree SET
p.strength = strength, p.degree = degree;` then `CREATE INDEX
product_strength`. The bootstrap calls it once; the relay calls it after a pair
change (throttled) and every five minutes when idle.
**Evidence.** Q1 135,047 → 78 dbHits (1,731× fewer); Q2 135,732 → 5,831 (23×
fewer, with the `count >= 2` filter and `NOT EXISTS` anti-join); Q6 now reads
the stored degree instead of expanding every edge.

### D91 · `WHERE p.strength IS NOT NULL` after the precompute
**Why.** Cypher sorts nulls **first** in `DESC` order. The seed lookup picked a
product with no `BOUGHT_WITH` edges, so Q1/Q2 returned zero rows. Filtering
nulls also lets the new index serve the lookup.
**How.** Added to Q1, Q2, Q6 and the three `PROFILE` queries. Q1 is back to the
same 10 rows and Q2 to the same 2 recommendations.
**Evidence.** The bug and the fix are visible in the session: 0 rows before,
10/2 after; 78/5,831 dbHits.

### D92 · Report dbHits, not `PROFILE` Time, for the graph comparison
**Why.** `PROFILE` Time includes planning (77–107 ms on these queries); the
server caches plans, so the first-run time is not the steady-state cost. dbHits
and rows are stable across runs.
**How.** The README table uses dbHits/rows; the full plans are in
`nosql/metrics.txt`.

### D93 · Neo4j memory: 1 GB heap + 1 GB page cache
**Why.** The graph is small (39k nodes, 110k edges); 1 GB page cache holds it
entirely, and 1 GB heap is enough for the traversals. Larger heaps would take
memory from PostgreSQL on the same laptop.
**How.** `NEO4J_server_memory_heap_max__size=1G`,
`NEO4J_server_memory_pagecache_size=1G`.

### D94 · `MATCH (n) DETACH DELETE n` at the start of the model
**Why.** The script is the single source of truth; without the delete, a rebuild
would merge into the previous graph and keep stale edges.
**How.** First statement of `nosql/model.cypher`, before the constraints.

---

## 10. Citus bonus

### D95 · `customer` as a reference table
**Why.** It is small (10k rows) and joined by every order query; replicating it
to every worker makes those joins local and avoids shipping the table on every
task.
**How.** `create_reference_table('shop.customer')` after creating the table with
its primary key.

### D96 · Distribute `orders` by `customer_id`
**Why.** The natural tenant key: orders for one customer co-locate on one
shard, so "revenue by customer" is a shard-local aggregation and the join to
`customer` is local. A distribution by `order_id` would scatter a customer's
orders across all shards.
**How.** `SET citus.shard_count = 12; SELECT
create_distributed_table('shop.orders', 'customer_id');`.

### D97 · Primary key `(customer_id, order_id)` in the distributed table
**Why.** Citus requires the distribution column to be part of every unique
constraint; a PK on `order_id` alone is not enforceable across shards. The
composite key is the price of distribution.
**How.** `PRIMARY KEY (customer_id, order_id)` in `sql/citus/02_schema.sql`;
the single-node table keeps `order_id` alone, which is a real design difference,
not a detail.

### D98 · 12 shards instead of the default 32
**Why.** 32 shards put ~11 tasks per worker on 3 workers for only 1M rows; the
coordinator waits on 11 sequential scans per worker. 12 shards is 4 order
shards per worker plus the reference copy: less fan-out, larger (cheaper) scans,
same total data.
**How.** `SET citus.shard_count = 12` before `create_distributed_table`.
**Evidence.** The fan-out revenue query went from 86.5 ms (32 tasks) to 54.8 ms
(12 tasks); the final comparison is 54.843 ms distributed vs 97.209 ms
single-node.

### D99 · No `ordered_at` index on either side
**Why.** The single-node schema deliberately has no standalone `ordered_at`
index (D51); adding one only to Citus would make the comparison unfair. Both
sides run the same plans: a seq scan or the composite where applicable.
**How.** Omitted from `sql/citus/02_schema.sql` with a comment explaining why.

### D100 · Export exactly the seeded 1M orders
**Why.** Stress and smoke tests add rows above 1,000,000; exporting everything
would give Citus more data than the single-node side and invalidate the
comparison.
**How.** `WHERE order_id <= 1000000` in `sql/citus/00_export.sql`; both sides
then have 1M orders and 10k customers.

### D101 · Measure the same two queries on both sides
**Why.** The comparison must isolate distribution, not query shape. Both sides
run (a) revenue by customer for Q1 2025 and (b) a full-scan count + revenue,
with `EXPLAIN (ANALYZE, BUFFERS)`.
**How.** `perf/citus_single.sql` and `sql/citus/04_compare.sql`.
**Evidence.** Revenue: 97.209 ms single-node → 54.843 ms distributed (1.77×);
full scan: 74.010 → 49.504 ms (1.49×); 12 tasks, per-shard 16.799 / 19.211 ms.

### D102 · State the single-host caveat
**Why.** All three workers share the same 12 cores and the same 24 MB/s virtual
disk. Distribution adds capacity (more buffer pools, more connections, a path to
separate hosts), not free single-query latency. Claiming linear scale-out would
be false.
**How.** README §7 and D102 here; the numbers are reported with the caveat
attached.

### D103 · The coordinator also holds a reference shard
**Why.** Citus places a copy of the reference table on the coordinator as well
as on each worker; the placement output shows 1 + 5 + 5 + 5 shards (12 order
shards + 4 reference copies). That is expected, not a bug, but it means the
coordinator participates in the reference join.
**How.** Documented in the Citus section; a production cluster would exclude
the coordinator from shard placement if it is meant to be a pure router.

---

## 11. Reproducibility and documentation

### D104 · PowerShell and bash twins for every script
**Why.** The project is developed on Windows and must run on the Linux lab.
The SQL is shared; only the driver differs.
**How.** `scripts/load.ps1` / `load.sh`, `perf.ps1` / `perf.sh`, `stress`,
`scale`, `metrics`, `neo4j`, `citus`. Both call the same `.sql` / `.cypher`
files.

### D105 · Force UTF-8 logs and strip BOMs
**Why.** PowerShell 5.1's `Out-File -Encoding utf8` writes a BOM; bash and
`psql` treat it as part of the first token and fail. The first runs produced
mojibake in `perf/results/concurrency.txt`.
**How.** PowerShell writes with `[System.Text.UTF8Encoding($false)]` or
`Out-File -Encoding utf8` plus a BOM strip; the `.sh` files are saved without a
BOM. The evidence files are now clean UTF-8.

### D106 · Every number has an evidence file
**Why.** A report number that cannot be reproduced is a liability in the
defense. Each script writes its output to `perf/results/` or `nosql/`, and the
README maps each number to the command that produced it.
**How.** `before.txt`, `after.txt`, `concurrency.txt`, `stress.txt`,
`scale.txt`, `metrics.txt`, `citus_single.txt`, `citus_cluster.txt`,
`smoke.txt`, `nosql/results.txt`, `nosql/metrics.txt`.

### D107 · Idempotent SQL
**Why.** A rebuild and a re-run must both work: the grader may run the scripts
twice, and the developer re-applies security or indexes after a change.
**How.** `CREATE ... IF NOT EXISTS`, `DROP POLICY IF EXISTS`, `DROP SCHEMA IF
EXISTS ... CASCADE`, explicit `REVOKE` before `GRANT`, `CREATE OR REPLACE`
functions/views/procedures.

### D108 · `docker compose down -v` + `load.ps1` is the clean rebuild
**Why.** The brief's marker runs a clean rebuild. Named volumes make `down -v`
a true reset; the load script is the single entry point.
**How.** README §2; `load.ps1` starts postgres + neo4j, waits for readiness,
runs `01`–`05` and `09`, then builds the sync image, forces the graph bootstrap
and starts the relay. `perf.ps1` applies the performance index layer afterwards
so the before/after study stays honest.

### D109 · README + this decision log
**Why.** The README is the runbook (commands, results, limits); this log is the
"why" appendix for the defense. The brief asks for a written report and a slide
deck; these two documents are the source material for both.
**How.** README §1–§10; DECISIONS.md (this file). The report, question bank and
deck are built from `docs/` by D112: `report/REPORT.pdf`,
`report/DEFENSE-QA.pdf`, `report/SLIDES.pdf`.

### D110 · Final state
**Why.** The shipped database should be the clean 1M baseline plus the verified
demo rows, not the multi-million-row stress state.
**How.** Final rebuild, then two smoke-test checkouts: 1,000,002 orders,
2,912,376 lines, 299,954 reviews, 735 MB; graph bootstrap from the first 20k
orders (130,109 nodes / 216,597 edges); all seven Cypher queries and the
PROFILE plans captured. The relay appends orders placed after the cutoff.

### D112 · One diagram source, three deliverables
**Why.** The report, the slide deck and the question bank must quote the same
numbers and show the same diagrams; re-drawing a figure for each format is how
documents drift out of sync.
**How.** Mermaid sources in `docs/diagrams/*.mmd` render to `.svg` with the
local `@mermaid-js/mermaid-cli`; both files stay in the folder. `docs/build.mjs`
turns Markdown into styled HTML and prints it with Chrome to
`report/REPORT.pdf` (16 pages, named `@page landscape` for the ER) and
`report/DEFENSE-QA.pdf` (21 pages). `docs/slides.html` is a self-contained
16:9 deck printed to `report/SLIDES.pdf` (14 slides). Every figure in the PDFs
is the same SVG that sits in `docs/diagrams/`, so the examiner can open the
source as well as the rendered page.

---

## 12. What measurement changed (the wrong turns)

These are the decisions that were reversed or corrected after evidence, kept
here because they are the most useful part of the story.

1. **`orders(ordered_at)` index added, then dropped.** No measured query needed
   it; every index on the append table costs a tuple write per checkout.
2. **GIN `idx_product_tags` accidentally removed, then restored.** Q2 regressed
   without it; the array containment query is the reason the index exists.
3. **Inventory `autovacuum_analyze_scale_factor = 0.01` destroyed throughput.**
   Re-analyzing every ~1,000 changes on a constantly updated 8 MB table is pure
   overhead; 0.5 fixed it.
4. **Citus default 32 shards was slower than 12.** ~11 tasks per worker on 1M
   rows; 4 per worker cut the fan-out query from 86.5 ms to 54.8 ms.
5. **Neo4j seed lookup picked a null-strength product.** Cypher sorts nulls
   first in `DESC`; `WHERE p.strength IS NOT NULL` fixed the zero-row result and
   let the index serve the lookup.
6. **The first Neo4j basket generator produced a disconnected graph.** Uniform
   random products made every pair co-occur once; the 90/10 category mix and
   85/15 popularity skew fixed Q2/Q4.
7. **The first Citus comparison was unfair.** The single node had 1.39M rows
   (stress leftovers) and no `ordered_at` index while Citus had 1M and an index.
   A clean 1M rebuild and matching schemas fixed it.
8. **The first 60 s stress run was 4,987 tps because Citus was checkpointing.**
   Stopping the profile produced 12,737 tps; the confound is documented.
9. **The README claimed RLS on `order_item` before the policy existed.**
   `app_read` could read every customer's lines; the policy and the
   `security_invoker` view were added, and the smoke test now proves 307 = 307.
10. **WAL per checkout was quoted as 877 bytes using decimal MB.** `343 MiB /
    391,034` is ~920 bytes; the README and this log use the binary figure.
11. **The scaling table mixed sources and invented a 100-client number.** The
    50 row was the isolated run while 10/25 came from the curve, and "~11,400"
    was not in any artifact. The table now labels every row and uses the
    measured 9,399 tps for 100 clients.
12. **The 0.896 ms per CALL was read as CPU time.** It is wall time including
    lock/WAL waits; the cgroup's 8.2 busy cores vs ~11.7 active sessions
    reconciles the two, and both numbers are now stated.
13. **PUBLIC still had EXECUTE on every routine.** The role grants were correct,
    but PostgreSQL's default PUBLIC grant left the API wider than intended;
    `REVOKE EXECUTE ON ALL ROUTINES ... FROM PUBLIC` closed it, and `app_read`
    is now explicitly denied the checkout procedure.
14. **`app_read` could read every customer's PII.** RLS covered `orders` and
    `order_item` but not `customer`, so the blanket SELECT grant exposed 10,000
    emails and addresses. The report audit found it; `customer` now has the same
    session-scoped policy, and a cross-customer checkout is rejected.

---

## 13. Open limits (what this design does not claim)

- **One laptop, one disk.** 24 MB/s is the measured ceiling; the schema is not
  the bottleneck at 12.7k tps. A real deployment would separate WAL and data
  onto different devices.
- **No replication.** Single PostgreSQL and single Neo4j; there is no replica
  lag to report. The Citus cluster is a single-host cluster.
- **Neo4j Community.** No clustering, no causal consistency; the graph is a
  recommendation slice, not the warehouse.
- **RLS is outside the benchmark.** The benchmark runs as the owner, who
  bypasses RLS; the policy cost is one cached PK probe per line for
  `app_write`, not included in 12.7k tps.
- **The graph is a 20k-order slice.** It is sized for traversal demos, not for
  the full 1M-order history.
- **`synchronous_commit=off` is a documented knob, not the default.** It is
  ~35% faster and loses up to ~0.5 s on an OS crash; the shipped configuration
  keeps durable commits.
