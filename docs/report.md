<div class="cover">

<div class="cover-kicker">Polyglot Persistence Capstone · Database Systems</div>

<h1>E-commerce at 12,737 transactions per second</h1>

<div class="cover-sub">A PostgreSQL object-relational core, a Neo4j recommendation graph,
and a measured Citus distribution study — with every number traceable to a script.</div>

<div class="cover-meta">
PostgreSQL 17.12 &nbsp;·&nbsp; Neo4j 2026.10.2 &nbsp;·&nbsp; Citus 14.2 &nbsp;·&nbsp; Docker Compose
</div>

<div class="cover-stats">
<div><span class="stat">1,000,000</span><span class="label">seeded orders</span></div>
<div><span class="stat">2,912,372</span><span class="label">order lines</span></div>
<div><span class="stat">12,737</span><span class="label">durable tps, 60 s</span></div>
<div><span class="stat">8.87 ms</span><span class="label">p99 latency</span></div>
<div><span class="stat">0</span><span class="label">oversells · deadlocks</span></div>
</div>

<div class="cover-foot">
Database-only deliverable: no API, no frontend, no ORM. The application is SQL,
PL/pgSQL and Cypher; the roles <code>app_read</code>, <code>app_write</code> and
<code>admin</code> show how a real service would connect.
</div>

<div class="cover-toc">
<div class="toc-title">Contents</div>
<div class="toc-cols">
<div>Abstract<br>1. Domain and scope<br>2. Architecture<br>3. Data model<br>4. Business logic and the critical operation<br>5. Security model</div>
<div>6. Performance study<br>7. Neo4j: the recommendation graph<br>8. Citus: single node vs distributed<br>9. Reflection<br>10. Reproduction<br>Appendix A · Defense questions</div>
</div>
</div>

</div>

<div class="pagebreak"></div>

## Abstract

This project builds an e-commerce marketplace on three engines, each chosen for a
different access pattern. **PostgreSQL 17.12** is the system of record: nine tables
in third normal form, a composite address type, an array of tags, an inheritance
hierarchy for payments, three functions, an audit trigger and the checkout
procedure. **Neo4j 2026.10.2** holds a derived co-purchase graph built from the
first 20,000 orders; it answers multi-hop recommendation and hierarchy queries that
would need a recursive CTE per hop in SQL. **Citus 14.2** distributes a copy of the
same one million orders by `customer_id` and is measured against the single node.

The critical operation is checkout. It is one transaction: validate and price the
basket, insert the order once with its final total, decrement each stock row with a
single conditional `UPDATE`, and insert all lines with one set-based statement.
The conditional update fuses the stock check and the row lock, so two concurrent
buyers of the last unit cannot both succeed; items are processed in `product_id`
order, so baskets that share products cannot form a deadlock cycle. The naive
read-then-write version is included and demonstrably oversells.

On a clean one-million-order build, checkout sustains **12,737 transactions per
second for 60 seconds with `synchronous_commit=on`**, zero failed transactions,
3.891 ms mean and **p99 = 8.87 ms**. The three studied queries improve by **164×**,
**2.75×** and **190×**; the graph queries drop from 135,047 to **78 dbHits** for ten
returned rows; the distributed revenue query improves **1.77×**. The measured
ceiling is the virtual disk at **24.2 MB/s**, not the schema — a limit stated
wherever it could otherwise be over-read.

## 1. Domain and scope

The domain is a marketplace with four workloads that pull in different directions:

| Workload | Shape | Natural engine |
|---|---|---|
| Checkout | short write transaction, contended stock row, strict atomicity | PostgreSQL |
| Order history / sales analysis | joins, range scans, aggregates over millions of rows | PostgreSQL |
| "Customers who bought this also bought…" | weighted multi-hop traversal, variable depth | Neo4j |
| Distribution experiment | shard a hot table, co-locate a dimension, compare plans | Citus |

The deliverable is deliberately **database-only**. Every rule lives in the database:
constraints, the checkout procedure, the audit trigger, row-level security and the
read models. There is no application layer that could hide a race or a missing
predicate, and every claim in this report can be reproduced with `psql`, `pgbench`
or `cypher-shell`.

### 1.1 Requirements map

| Brief requirement | Implementation | Evidence |
|---|---|---|
| ≥ 6 tables in 3NF | 9 tables + 2 inheritance children | `sql/01_schema.sql` |
| Composite type | `shop.address_t` on `customer` and `orders` | §3.2 |
| Array column | `product.tags text[]`, GIN-indexed | §3.2, §6.2 |
| Inheritance | `payment` → `card_payment` / `bank_transfer` | §3.3 |
| ≥ 2 functions, trigger, procedure | 3 functions, `trg_inventory_audit`, 2 procedures | §4 |
| Transaction-safe operation | `sp_place_order`: order + lines + stock + audit | §4.3, §4.4 |
| View + materialized view | `v_order_summary`, `v_product_catalog`, `mv_product_sales` | §4.6 |
| 3 roles + RLS | `app_read`, `app_write`, `admin`; policies on 3 tables | §5 |
| NoSQL native model + ≥ 5 queries | 4 labels, 6 relationship types, 7 Cypher queries | §7 |
| 3 EXPLAIN before/after incl. GIN | Q1, Q2 (GIN), Q3 | §6.2 |
| Index trade-off | write amplification vs 190× read gain | §6.3 |
| Clean rebuild + README | `docker compose down -v` + `scripts/load.ps1` | §10 |

## 2. Architecture

<figure>
<img src="diagrams/architecture.svg" style="width:100%">
<figcaption>Figure 1 — PostgreSQL is the system of record; Neo4j and Citus consume derived copies. There are no dual writes.</figcaption>
</figure>

The important architectural decision is that **only PostgreSQL is authoritative**.
Neo4j is a projection that starts from the first 20,000 orders and then follows the
change log; `scripts/neo4j.ps1` starts Neo4j and the sync relay and waits for the
projection. Citus is a copy of the seeded one million orders, loaded by
`scripts/citus.ps1`. Neither receives writes from the checkout path. That removes
the usual polyglot problem — distributed transactions and dual-write consistency —
from the design. If the graph is lost, it is rebuilt; if the Citus copy is stale, it
is reloaded. The price is that the graph is a slice, not a live replica of all 1M
orders, and the report says so.

Ports are explicit because a local PostgreSQL already owns 5432: the core listens on
**5433**, the Citus coordinator on **5434**, Neo4j on 7474/7687. The Citus profile is
opt-in (`docker compose --profile citus up -d`) so four extra instances do not
compete for the same 12 cores and the same disk during the single-node study. That
was not theoretical: leaving Citus up after its load produced a 4,987 tps run,
because its checkpoint was still flushing to the shared virtual disk.

<div class="landscape">

<h2>3. Data model</h2>

<figure>
<img src="diagrams/er.svg" style="max-height:158mm;max-width:250mm">
<figcaption>Figure 2 — Entity-relationship model. The full column list, checks and indexes are in <code>sql/01_schema.sql</code>.</figcaption>
</figure>

</div>

### 3.1 Third normal form, with two deliberate object-relational exceptions

Every entity has one table, every fact is stored once, and every relationship is a
foreign key. Customer attributes are not repeated on orders; product attributes are
not repeated on order lines; an order line stores the price **at the time of sale**,
which is a fact about the sale, not a copy of the current catalog price.

Two features are intentional denormalisation required by the brief:

* **`address_t` composite** on `customer` and `orders`. An address has no identity
  of its own and is always read with its owner. On the order it is a *snapshot*: if
  the customer moves, the historical order still ships to the address that was
  valid when it was placed.
* **`product.tags text[]`**. Tags are a small multi-valued attribute with no
  attributes of their own. A junction table would add a join and a table for values
  that are always read with the product; the array also gives the required GIN
  index and a genuine `@>` predicate. A `CHECK (cardinality(tags) <= 20)` bounds it.

`orders.total` is a third, smaller redundancy: a cached aggregate of
`qty × unit_price`. It is functionally dependent on the order key, so it does not
violate 3NF formally, but it is derivable. It is safe because **exactly one code
path writes it** (`sp_place_order`), and `fn_order_total(order_id)` recomputes it for
audit; the smoke test asserts `total = fn_order_total(order_id)`.

### 3.2 The hot row is its own table

`inventory(product_id, qty_on_hand, updated_at)` exists separately from `product`
for one reason: stock is the only row updated in place on every checkout. Putting
`qty_on_hand` on `product` would rewrite a wide row (name, tags, JSONB, price) and
its indexes on every sale. The narrow table also gets its own `fillfactor` and
autovacuum policy (§6.5), which is where the 100% HOT-update result comes from.
`CHECK (qty_on_hand >= 0)` is the last line of defence; the conditional `UPDATE` is
the first.

### 3.3 Inheritance for payments

`payment` holds the shared columns (`order_id`, `amount`, `paid_at`, `method`);
`card_payment` adds last-4, brand and auth code; `bank_transfer` adds IBAN and bank
name. A query on `payment` sees every method once, which is the point of the
hierarchy. Each child has a `CHECK` forcing the matching `method`, and the seed
inserts into the children only.

The honest caveat: **PostgreSQL inheritance does not propagate primary keys,
unique constraints or indexes to children.** `payment_pkey` exists on the parent,
not on `card_payment` or `bank_transfer`; global uniqueness of `payment_id` is
guaranteed by the parent sequence and by inserting into exactly one child. A
production design would add a unique index per child (cheap) or use a single table
with a type discriminator. This is a property of the feature, not a bug in the
schema, and it is exactly the kind of trade-off the report is supposed to expose.

### 3.4 Constraints as executable business rules

Email regex and name length on `customer`; `price >= 0`, unique SKU and at most 20
tags on `product`; `qty BETWEEN 1 AND 1000` and `unit_price >= 0` on `order_item`;
`rating BETWEEN 1 AND 5` and one review per product/customer; status, method and
movement-reason enums; `delta <> 0`; `parent_id <> category_id`; `total >= 0`;
`qty_on_hand >= 0`. They are simple scalar checks, evaluated per write; the measured
checkout still sustains 12.7k tps with all of them enabled.

## 4. Business logic and the critical operation

### 4.1 Functions and the audit trigger

Three `STABLE`, SQL-language functions keep derived values in one place:
`fn_order_total(bigint)`, `fn_available_stock(int)` and `fn_customer_ltv(bigint)`.
SQL functions (rather than PL/pgSQL) let the planner inline them.

`trg_inventory_audit` is a `BEFORE UPDATE OF qty_on_hand` row trigger. It returns
early when the value did not change, so only real movements are audited; otherwise
it inserts `(product_id, delta, reason, order_id)` into `stock_movement`, sets
`updated_at`, and returns the row. The order id comes from the transaction-local GUC
`app.order_id`, set by the checkout procedure — the id does not exist until the order
is inserted, so it cannot be a trigger argument.

### 4.2 The checkout shape

The first version inserted the order as `pending`, inserted lines one by one, then
updated the total. That is three write phases and N+1 statements per basket. The
final procedure has four phases:

1. **Validate and price** every distinct product once, in `product_id` order,
   accumulating the total in memory.
2. **Insert the order once**, with status `paid` and the final total, `RETURNING
   order_id`. There is no later `UPDATE`.
3. **Tag the transaction** with `set_config('app.order_id', id, true)` and decrement
   each stock row with one conditional `UPDATE`, still in `product_id` order.
4. **Insert all lines with one statement**, unnesting three parallel arrays.

The result is one order insert, one line insert, and one stock update per distinct
product — the minimum write count for an atomic checkout.

### 4.3 Why it cannot oversell

```sql
UPDATE shop.inventory
   SET qty_on_hand = qty_on_hand - v_item.qty
 WHERE product_id = v_item.product_id
   AND qty_on_hand >= v_item.qty;
IF NOT FOUND THEN
    RAISE EXCEPTION 'insufficient stock for product %', v_item.product_id;
END IF;
```

The stock check and the row lock are **one statement**, so there is no window
between reading the quantity and writing it. Under `READ COMMITTED`, a second writer
blocks on the row lock; when the first commits, PostgreSQL re-evaluates the `WHERE`
clause against the new row version (EvalPlanQual). If stock is now below the
requested quantity, the update affects zero rows, `FOUND` is false, and the
exception rolls the whole transaction back. The `CHECK (qty_on_hand >= 0)` would
also catch a logic error, but it should never be reached.

The isolation level is `READ COMMITTED`, not `SERIALIZABLE`. The only shared mutable
row in checkout is the inventory row; the conditional update serialises exactly the
writers that contend for it. `SERIALIZABLE` would abort unrelated transactions and
force retry loops for no additional safety here.

### 4.4 Why it cannot deadlock

Two baskets that share products can acquire row locks in opposite orders: basket A
locks product 1 then 2, basket B locks 2 then 1. That is a cycle. The procedure
processes items in ascending `product_id` in both passes, and pass 1 groups
duplicate products, so each product is locked exactly once and every transaction
acquires locks in the same global order. The measured result is **0 deadlocks in
1.15 million checkouts**.

### 4.5 Atomicity, proved by the naive version

`scripts/concurrency.ps1` runs two concurrent checkouts against a product with
**stock = 1**. The naive procedure reads the quantity, decides, then updates; the
fixed one uses the conditional update.

| Implementation | Orders | Units sold | Stock after | Audit delta |
|---|---:|---:|---:|---:|
| naive read-then-write | 2 | 2 | 0 | **−1 (oversold)** |
| conditional `UPDATE` | 1 | 1 | 0 | −1 (correct) |

The fixed version's second client receives
`ERROR: insufficient stock for product 1`; its transaction rolls back, so no order,
no line, no stock change and no audit row survive. Full output:
`perf/results/concurrency.txt`.

<figure>
<img src="diagrams/checkout.svg" style="width:100%">
<figcaption>Figure 3 — Checkout sequence. The order is inserted before the stock decrement; any failure rolls back the order, its lines, the stock changes and the audit rows together.</figcaption>
</figure>

### 4.6 Read models

`v_order_summary` joins order, customer and line aggregates; `v_product_catalog`
joins product, category and stock. `mv_product_sales` precomputes units and revenue
per product over three million lines and has a unique index on `product_id`, so
`REFRESH MATERIALIZED VIEW CONCURRENTLY` is possible; `fn_refresh_sales()` wraps it.
The matview is explicitly allowed to be stale — the seed and the demo refresh it,
rather than pretending it is real-time. `v_order_summary` is `security_invoker`, for
the reason in §5.3.

## 5. Security model

### 5.1 Three roles, least privilege

| Role | Can do | Cannot do |
|---|---|---|
| `app_read` | SELECT catalog, inventory, own customer row, own orders/lines | read other customers, payments, stock movements |
| `app_write` | the above plus INSERT orders/lines, UPDATE inventory, INSERT movements and payments, EXECUTE checkout | UPDATE orders/lines, ALTER schema, bypass RLS |
| `admin` | everything, `BYPASSRLS` | — (operations only) |

All three are `NOLOGIN`; a deployment grants them to real login roles. `GRANT USAGE
ON SCHEMA shop` is explicit. `app_write` has **INSERT only** on `orders` and
`order_item`: the checkout never updates them, so the privilege was revoked. Execute
is revoked from `PUBLIC` on every routine, and default privileges do the same for
future routines — otherwise PostgreSQL's default PUBLIC grant would leave the API
wider than intended.

### 5.2 Row-level security on the customer boundary

<figure>
<img src="diagrams/security.svg" style="width:78%">
<figcaption>Figure 4 — The session GUC <code>app.customer_id</code> scopes customer PII, orders and order lines. The view runs as the caller; settlement tables have no grant at all.</figcaption>
</figure>

`customer`, `orders` and `order_item` have `ENABLE` + `FORCE ROW LEVEL SECURITY`.
The predicate is the same everywhere:

```sql
customer_id = NULLIF(current_setting('app.customer_id', true), '')::bigint
```

It fails closed: an unset or empty GUC becomes `NULL`, and `customer_id = NULL` is
never true, so the role sees zero rows rather than an error or everything.
`order_item` cannot use that predicate directly — it has no `customer_id` — so its
policy uses `EXISTS (SELECT 1 FROM orders o WHERE o.order_id = order_item.order_id
AND o.customer_id = ...)`. The probe uses the `order_item` primary-key prefix
`(order_id, product_id)`, so it is an index lookup, not a scan.

`v_order_summary` is set to `security_invoker = true`. A normal view runs with its
owner's rights; because the owner is the superuser, `app_read` querying the view
would otherwise bypass RLS and see every customer's rows. This is a subtle and
common bug, and the view is the proof that it was handled.

### 5.3 Proof

| Session | Customers | Orders | Lines | View rows |
|---|---:|---:|---:|---:|
| `app_read`, no GUC | 0 | 0 | 0 | 0 |
| `app_read`, `app.customer_id = 42` | **1** | **106** | **307** | **106** |
| owner-computed expected lines for 42 | — | — | **307** | — |
| `admin` (BYPASSRLS) | 10,000 | 1,000,002 | 2,912,376 | — |

`app_read` reading `shop.payment` raises `permission denied`; reading
`shop.stock_movement` does the same. An `app_write` session with GUC 43 calling
checkout for customer 42 is rejected with `customer 42 not found or inactive`,
because the customer lookup is itself subject to RLS. Evidence:
`perf/results/smoke.txt` and `perf/results/security_extra.txt`.

### 5.4 The trust boundary, stated honestly

RLS assumes the application sets `app.customer_id` from the **authenticated
identity**, after login, on a connection the end user does not control. A role that
can run arbitrary SQL can also run `SET app.customer_id = '43'`; RLS is
defence-in-depth against a forgotten `WHERE` clause, not a substitute for
authentication. In a deployment the GUC would be set by the connection pooler or a
`SECURITY DEFINER` login function, and end users would never hold database
credentials. The procedure is `SECURITY INVOKER` (the default), so RLS applies
inside it; a `SECURITY DEFINER` version would bypass the policies and would need
explicit ownership checks.

## 6. Performance study

### 6.1 Methodology

Every number comes from a script that writes its output to `perf/results/`:

* **Clean build.** `docker compose down -v` then `scripts/load.ps1`: schema, logic,
  security, 1M orders, 2.9M lines, payments, reviews, tuning. The index layer is
  applied only after the "before" measurement, so the before plans are honest.
* **Restock and activate** before a run (`perf/restock_all.sql`): stock is set to
  1,000,000 units and every customer is active, so the benchmark measures checkout,
  not the out-of-stock error path or the 2% inactive branch.
* **Settle** before measuring: wait for autovacuum, `VACUUM (ANALYZE)` the hot
  tables, `CHECKPOINT`.
* **Isolate.** Citus is stopped; its checkpoint on the shared disk was measured to
  depress a run to 4,987 tps.
* **Drive the real procedure** with `pgbench -c 50 -j 8 -T 60 -f
  perf/checkout_pgbench.sql`. The script calls `sp_place_order` with a random
  customer and one random product at quantity 1.
* **Reset counters** for the 30 s metrics window (`pg_stat_reset`,
  `pg_stat_statements_reset`) so cache, WAL, HOT and deadlock ratios belong to the
  workload, not the seed.
* **Report percentiles** from the pgbench log, not just the mean.

The one-line basket is a deliberate hot-path microbenchmark: it isolates the
procedure, the stock update and the trigger. It is not the seed's three-line average
basket, so the tps number is an upper bound for basket-heavy traffic.

### 6.2 Three queries, before and after

| Query | Before | After | Speed-up | Plan change |
|---|---:|---:|---:|---|
| Q1 — one customer's orders since a date, newest first | 66.366 ms | **0.404 ms** | **164×** | parallel seq scan → index scan on `(customer_id, ordered_at DESC)` |
| Q2 — `tags @> '{collectible,kitchen}'` | 19.795 ms | **7.195 ms** | **2.75×** | seq scan of 100k products → bitmap index scan, 2,500 rows |
| Q3 — sales history of one product | 94.795 ms | **0.500 ms** | **190×** | parallel seq scan of 2.9M lines → index scan + PK join |

Q1's composite index matches equality (`customer_id`) plus range and order
(`ordered_at DESC`), so the sort disappears. Q3 indexes a foreign key that
PostgreSQL does not index automatically; without it, every product history scans
three million lines. Q2 is the interesting one: GIN is the only index type that
serves array containment, and it cuts the candidate set from 100,000 products to
2,500 — but the bitmap heap fetch still touches those rows, which is why the gain is
2.75× rather than two orders of magnitude.

### 6.3 The index trade-off

`idx_order_item_product` adds **three index inserts per three-line basket** and
126 MB of storage, and buys a **190×** read improvement for product sales history.
`idx_product_tags` is a GIN index: the most expensive index to maintain, but
`product` is read-mostly and is never written by checkout, so the cost is off the
hot path. A standalone `orders(ordered_at)` index was added, measured and **dropped**:
no query in the study needed it, and every index on the append table costs one more
tuple write per checkout. The unused-index report lists `order_item_pkey` (126 MB)
and four unique indexes with zero scans; they are constraint-backed and cannot be
dropped. An index that exists for correctness is not "unused".

### 6.4 Throughput and latency

| Measurement | Result |
|---|---|
| 60 s sustained, 50 clients, `synchronous_commit=on` | **12,737 tps**, 764,605 txns, 0 failed, 3.891 ms mean |
| 30 s controlled window, 50 clients | **13,035 tps**, 391,034 txns, 0 failed |
| p50 / p95 / p99 / p99.9 / max | **3.58 / 6.36 / 8.87 / 14.61 / 63.6 ms** |
| server-side mean per `CALL` | 0.896 ms (wall time, including waits) |
| scaling: 10 / 25 / 50 / 100 clients | 4,631 / 9,492 / **12,737** / 9,399 tps |

The 10/25/50/100 curve is one continuous session; each point inherits the rows
written by the previous ones. Its 50-client point (8,522 tps) coincided with
background vacuum/checkpoint I/O, so the table uses the isolated 50-client run as
the headline and labels the source of every row. The 100-client point is not an A/B:
by then the table holds ~2.2M rows. It still shows the shape — beyond the knee, more
concurrency adds queueing, not throughput.

### 6.5 The metrics window

| Dimension | Metric | Measured |
|---|---|---|
| Cache | buffer hit ratio | **100.000%** (11 reads vs 22,012,907 hits) |
| Concurrency | deadlocks / rollbacks | **0 / 0** |
| Write amplification | inventory HOT updates | **100%** (391,034 / 391,034) |
| Write amplification | WAL per checkout | **~920 bytes** (343 MiB / 391,034) |
| WAL | `wal_buffers_full` | **0** (was 3,426 before 64 MB buffers) |
| Checkpoints | in the 30 s window | **0** |
| Resources | CPU / memory | **68.4% of 12 vCPU** / 3,138 MiB |
| Disk ceiling | `dd conv=fsync` | **24.2–24.5 MB/s** |
| Wait events | at 50 clients | `WALWrite`/`WALInsert` dominate; `BufferContent`, `ClientRead` (group commit) |

The 0.896 ms per `CALL` is wall time inside the procedure, not CPU time: 391,034 ×
0.896 ms = 350 s of session time over 30 s wall, i.e. ~11.7 sessions active on
average, of which the cgroup reports 8.2 cores actually running. The gap is wait
time, consistent with `WALWrite` dominating the samples. Both numbers are reported
rather than conflated.

### 6.6 What produced the numbers

| Setting | Value | Effect |
|---|---|---|
| `shared_buffers` / `effective_cache_size` | 2 GB / 6 GB | the hot working set fits; 100% hit ratio |
| `random_page_cost` / `effective_io_concurrency` | 1.1 / 200 | SSD-appropriate plans |
| `max_wal_size` / `checkpoint_timeout` | 4 GB / 15 min | fewer, better-spread checkpoints |
| `wal_buffers` / `wal_compression` | 64 MB / zstd | no buffer-full stalls; smaller WAL |
| `commit_delay` / `commit_siblings` | 500 µs / 5 | group commit; one fsync covers several commits |
| `inventory.fillfactor` | 70 | stock updates stay on the page: **100% HOT** |
| inventory autovacuum | scale 0.02, cost_delay 0, limit 10000 | dead tuples recycled in milliseconds |
| inventory autoanalyze | scale 0.5 | 0.01 re-analyzed every ~1,000 changes and destroyed throughput |
| `jit` | off | compilation is a loss on sub-millisecond transactions |

### 6.7 The durability trade-off

| Configuration | Throughput | Durability |
|---|---:|---|
| fsync per commit, no batching | ~3,800 tps | full |
| **`commit_delay=500` (shipped)** | **12,737 tps** | full; up to 0.5 ms added latency |
| `synchronous_commit=off` | 17,230 / 16,599 / 14,545 tps | up to ~0.5 s of commits lost on OS crash |

The shipped configuration keeps durable commits. `synchronous_commit=off` is
documented as a knob, not silently enabled. That is the single largest remaining
performance lever, and it is a policy decision, not a tuning trick.

### 6.8 The bottleneck, in numbers

At 12,737 tps and ~920 bytes of WAL per transaction, the workload emits about
**11.7 MB/s** of WAL. The virtual disk sustains **24.2 MB/s** with `conv=fsync`; data
page writes and checkpoints share the same device. That is the ceiling. The schema
is not the bottleneck: cache hit is 100%, deadlocks are zero, and the CPU is at 68%
with the remainder waiting on WAL. The last 10 s of a run can dip when a checkpoint
lands, and the 100-client point is no faster, because more clients cannot create
more disk bandwidth.

## 7. Neo4j: the recommendation graph

<figure>
<img src="diagrams/graph.svg" style="width:52%">
<figcaption>Figure 5 — Native graph model. <code>BOUGHT_WITH</code> is derived from co-occurrence in at least two orders and stored in both directions with a weight.</figcaption>
</figure>

The graph holds the first **20,000 orders**: 130,109 nodes and 216,597 relationships
(20,000 orders, 100,000 products, 10,000 customers, 108 categories, one `SyncState`;
58,203 `CONTAINS`, 20,000 `PLACED`, 18,298 `BOUGHT_WITH`, 100,000 `IN_CATEGORY`,
20,000 `REVIEWED`, 96 `CHILD_OF`). It is a recommendation slice, not a copy of the
warehouse; orders placed after the bootstrap are appended by the relay.

Why a graph: the recommendation query is a two-hop traversal with propagated
weights and a path count, excluding direct neighbours. In SQL that is a self-join
over three million order lines plus a recursive CTE per hop and a cycle guard; in
Cypher it is a pattern. The category hierarchy is `CHILD_OF*1..3`; the shortest path
between two products is `shortestPath(...*..6)`. These are the queries where the
graph is not decoration.

| # | Query | What it demonstrates |
|---|---|---|
| Q1 | weighted one-hop co-purchase neighbourhood | adjacency traversal with a stored weight |
| Q2 | two-hop recommendation, excluding direct neighbours | variable-depth path + aggregation |
| Q3 | every product under Electronics, three levels down | variable-length hierarchy |
| Q4 | `shortestPath` between unconnected products | native shortest path |
| Q5 | revenue by category since 2025 | aggregation over graph edges |
| Q6 | weighted degree: products at the centre | stored derived property |
| Q7 | customer spend, repeat buyers only | grouped traversal |

### 7.1 The optimisation that mattered

Q1 and Q2 originally found the strongest product by aggregating all 18,298
`BOUGHT_WITH` edges on **every request**. `PROFILE` showed 135,047 dbHits for ten
returned rows. The fix is graph-native: the bootstrap and the relay derive
`strength` and `degree` off the request path, store them on `Product`, and index
`strength`. The seed lookup becomes O(1) instead of O(E).

| Query | Before (dbHits / rows) | After (dbHits / rows) | Improvement |
|---|---:|---:|---:|
| Q1 | 135,047 / 10 | **78 / 10** | **1,731× fewer** |
| Q2 | 135,732 / 2 | **5,831 / 2** | **23× fewer** |
| Q4 | 113 / 1 | 140 / 1 | already cheap |

One subtle bug was found by the same measurement: Cypher sorts **nulls first** in
`DESC` order, so the seed lookup picked a product with no edges and returned zero
rows. `WHERE p.strength IS NOT NULL` fixed it and let the index serve the lookup.
`PROFILE`'s `Time` includes planning (77–107 ms); dbHits is the stable comparison
because the server caches plans. Full plans: `nosql/metrics.txt`.

## 8. Citus: single node vs distributed

<figure>
<img src="diagrams/citus.svg" style="width:70%">
<figcaption>Figure 6 — <code>orders</code> is distributed by <code>customer_id</code> into 12 shards; <code>customer</code> is a reference table replicated to every node.</figcaption>
</figure>

`customer` is a reference table: 10,000 rows, joined by every order query, so
replicating it makes those joins local. `orders` is distributed by `customer_id`,
the natural tenant key: one customer's orders co-locate on one shard, and "revenue
by customer" is a shard-local aggregation. A distribution by `order_id` would
scatter a customer's orders across all shards.

Citus requires the distribution column in every unique constraint, so the
distributed primary key is **`(customer_id, order_id)`**, not `order_id` alone. That
is a real design difference, not a detail. The default 32 shards put ~11 tasks on
each of three workers for only one million rows; the final configuration uses **12
shards (4 per worker)**, which reduced the fan-out query from 86.5 ms (32 tasks) to
54.8 ms (12 tasks). The coordinator also holds a reference copy, so placement is
1 + 5 + 5 + 5.

| Query (1M orders) | Single node | Distributed, 12 shards | Speed-up |
|---|---:|---:|---:|
| Revenue by customer, Q1 2025 | 97.209 ms | **54.843 ms** | **1.77×** |
| Full-scan count + revenue | 74.010 ms | **49.504 ms** | **1.49×** |

Per-shard work is 16.799 ms (revenue) and 19.211 ms (full scan), 12 tasks each. The
honest caveat: all three workers share the same 12 cores and the same 24 MB/s
virtual disk. Distribution adds **capacity** — more buffer pools, more connections,
a path to separate hosts — not free single-query latency. The 1.5–1.8× gain is what
is achievable when the bottleneck is shared hardware; on three real machines the
full-scan gain would be larger. This is a single-host cluster, and the report does
not claim linear scale-out.

## 9. Reflection

**What I am most proud of.** The checkout is safe by construction, not by luck: the
conditional `UPDATE` fuses the check and the lock, and the `product_id` ordering
removes the deadlock cycle. The naive version is included and visibly oversells, so
the claim is demonstrated rather than asserted. The second is the measurement loop:
the 100% HOT result comes from `fillfactor=70`, which came from watching the update
pattern; the 1,731× graph improvement comes from reading `PROFILE` instead of
guessing; the Citus shard count came from a measured 86.5 → 54.8 ms.

**What I would change.**

* **Separate the WAL device.** The disk is the ceiling. On a real deployment, WAL on
  its own NVMe (or `synchronous_commit=off` where the business accepts it) would
  move the knee far more than any schema change.
* **Run longer, repeated benchmarks.** The 30 s window is long enough for ratios but
  short enough to catch a checkpoint. Three 5-minute runs with confidence intervals
  would make the headline more defensible than one 60 s run.
* **Partition `orders` by month** at 100M rows. At 1M the composite index is enough;
  at 100M, partition pruning and per-partition vacuum become the dominant concerns.
* **Add per-child payment keys.** Inheritance does not propagate the parent primary
  key; a unique index on each child is cheap and closes the caveat in §3.3.
* **Put RLS on `customer` from day one.** It was added late, after the security
  audit, and it is the kind of gap that a checklist should catch before the report.
* **Use a pooler and a trusted GUC setter.** `pgBouncer` in transaction mode plus a
  login function that sets `app.customer_id` would make the trust boundary in §5.4
  explicit in the deployment, not just in the document.

**What I would keep.** The derived-projection architecture (no dual writes), the
single-writer invariant for `orders.total`, the constraint-first schema, and the
habit of attaching an evidence file to every number.

## 10. Reproduction

```bash
docker compose down -v
powershell -ExecutionPolicy Bypass -File scripts/load.ps1   # schema + 1M seed + tuning
powershell -File scripts/perf.ps1                           # before, indexes, after
powershell -File scripts/concurrency.ps1                    # oversell proof
powershell -File scripts/stress.ps1                         # 60 s throughput
powershell -File scripts/metrics.ps1                        # 30 s ratios + percentiles
powershell -File scripts/scale.ps1                          # 10/25/50/100 curve
powershell -File scripts/neo4j.ps1                          # projection + 7 queries + PROFILE
powershell -File scripts/citus.ps1                          # distributed comparison
psql -h localhost -p 5433 -U postgres -d ecommerce -f sql/08_smoke_test.sql
```

| Number | Artifact |
|---|---|
| before/after EXPLAIN | `perf/results/before.txt`, `after.txt` |
| oversell proof | `perf/results/concurrency.txt` |
| 60 s throughput | `perf/results/stress.txt` |
| percentiles, cache, HOT, WAL, CPU | `perf/results/metrics.txt` |
| scaling curve | `perf/results/scale.txt` |
| graph queries and PROFILE | `nosql/results.txt`, `nosql/metrics.txt` |
| Citus comparison | `perf/results/citus_single.txt`, `citus_cluster.txt` |
| RLS, inheritance, views | `perf/results/smoke.txt`, `security_extra.txt` |

## Appendix A — Defense questions (selected)

The full bank, with 187 questions and longer answers, is `DEFENSE-QA.pdf`. These
are the ones most likely to be asked first.

**Why three engines?** Because the workloads disagree. Checkout needs multi-row
atomicity and constraints; recommendations need multi-hop traversal; the
distribution study needs a shardable fact table. Using one engine for all three
would force either recursive CTEs over 3M rows or transactional graph writes. The
graph and the Citus copy are derived, so there is no dual-write consistency problem.

**Why is `orders.total` allowed to be denormalised?** It is a cached aggregate,
written by exactly one procedure and recomputed by `fn_order_total` for audit. It
turns the most common read (order history) from an aggregate over three million
lines into a single row lookup.

**What happens if two customers buy the last unit at the same time?** One
conditional `UPDATE` wins, the other blocks, re-evaluates `WHERE qty >= n` against
the committed row, updates zero rows and raises `insufficient stock`; its whole
transaction rolls back. The naive version is in the repo and oversells, which is
the proof that the fix is necessary.

**Why not `SERIALIZABLE`?** The only shared mutable row is inventory; the
conditional update serialises exactly its writers. `SERIALIZABLE` would abort
unrelated transactions and require retry logic for no extra safety.

**Why process items in `product_id` order?** To impose a global lock order. Two
baskets that share products would otherwise be able to lock them in opposite orders
and deadlock. Measured: 0 deadlocks in 1.15M checkouts.

**Why does `app_read` see 307 lines for customer 42?** That is the owner-computed
number of lines belonging to that customer's 106 orders. The `order_item` policy
uses an `EXISTS` probe on the order primary key; without it, the blanket SELECT
grant exposed every customer's lines.

**Why is `v_order_summary` `security_invoker`?** A view otherwise runs as its owner
(the superuser), bypassing RLS. `security_invoker` makes the policies apply to the
caller; customer 42 sees 106 rows, not 1,000,002.

**Can `app_read` read every customer's email?** Not anymore. `customer` has the
same session-scoped RLS policy; with no GUC it returns 0 rows, with customer 42 it
returns 1. This gap was found during the report audit and closed.

**Is the benchmark fair?** The build is clean, Citus is stopped, stock and customers
are reset, the tables are vacuumed and checkpointed, and counters are reset for the
ratio window. The one-line basket is a hot-path microbenchmark and is labelled as
such; the 100-client point is a continuous curve, not an A/B, and is labelled too.

**Why is 12,737 tps not higher?** The disk. The workload emits ~11.7 MB/s of WAL
against a 24.2 MB/s `dd` ceiling; CPU is at 68% and the rest is WAL wait. The
largest lever is `synchronous_commit=off` (17.2k tps), which trades durability and
is documented, not enabled.

**Why 12 Citus shards?** 32 shards put ~11 tasks on each worker for 1M rows; 12
shards is 4 per worker, less fan-out, larger scans. The revenue query went from
86.5 ms to 54.8 ms.

A one-page numbers cheat sheet is at the end of `DEFENSE-QA.pdf`, next to the full
question bank.
