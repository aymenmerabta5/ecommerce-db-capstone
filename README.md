# Polyglot Persistence Capstone — E-commerce

A database-only capstone: a **PostgreSQL 17.12** object-relational core, a
**Neo4j 2026.10.2** graph for recommendation/traversal, and an optional
**Citus 14.2** distributed comparison. No API, no frontend, no ORM.

**Headline result:** 1,000,000 seeded orders and 2.9M order lines, checkout
sustained at **12,737 transactions/s for 60 s with durable commits**, zero
failed transactions, 3.89 ms average latency and **p99 = 8.87 ms** — on a
single 12-vCPU laptop whose virtual disk sustains only **24 MB/s**.

Every design choice and optimisation, with its reason and mechanism, is in
[`DECISIONS.md`](DECISIONS.md). The raw evidence for every number is in
`perf/results/` and `nosql/`.

**Written deliverables.** [`report/REPORT.pdf`](report/REPORT.pdf) (16 pages, all
six diagrams embedded), [`report/DEFENSE-QA.pdf`](report/DEFENSE-QA.pdf) (187
questions, ten traps, a numbers cheat sheet) and [`report/SLIDES.pdf`](report/SLIDES.pdf)
(14 slides, 16:9). Sources: `docs/report.md`, `docs/defense-qa.md`,
`docs/slides.html`; Mermaid `.mmd` and `.svg` files in `docs/diagrams/`.

---

## 1. Stack and ports

| Service | Image | Host port | Credentials |
|---|---|---|---|
| `postgres` | `postgres:17.12` | **5433** | `postgres` / `postgres`, db `ecommerce` |
| `neo4j` | `neo4j:2026.10.2-community` | 7474 (HTTP), 7687 (Bolt) | `neo4j` / `capstone123` |
| `sync` | `ecommerce-capstone-sync` (Bun + TypeScript) | internal | — |
| `citus-coordinator` | `citusdata/citus:14.2-pg17` | **5434** | `postgres` / `postgres` |
| `citus-worker-1..3` | `citusdata/citus:14.2-pg17` | internal | `postgres` / `postgres` |

Port 5433 is used because a local PostgreSQL owns 5432. Citus runs under the
compose profile `citus` so the core stack stays light.

```bash
# core stack
docker compose up -d postgres neo4j

# optional distributed bonus
docker compose --profile citus up -d
```

---

## 2. Rebuild from zero

```bash
docker compose down -v                 # wipe volumes: a true clean rebuild
powershell -ExecutionPolicy Bypass -File scripts/load.ps1   # Windows
./scripts/load.sh                                            # bash
```

`load.ps1` runs, in order:

| File | Purpose |
|---|---|
| `sql/01_schema.sql` | schema, composite type, array, inheritance, constraints |
| `sql/02_logic.sql` | functions, trigger, checkout procedure, views, matview |
| `sql/03_security.sql` | 3 roles, grants, row-level security |
| `sql/04_seed_reference.sql` | categories, products, customers, inventory |
| `sql/05_seed_bulk.sql` | 1M orders, 2.9M lines, payments, reviews |
| `sql/09_tuning.sql` | fillfactor + autovacuum settings for the hot path |

`load.ps1` then builds the `sync` image, forces the one-time graph bootstrap and
starts the relay. Apply the measured index layer and capture the graph results:

```bash
powershell -File scripts/perf.ps1     # measures before, applies 06_indexes.sql, measures after
powershell -File scripts/neo4j.ps1    # starts neo4j + sync, waits for the projection, runs 7 queries + PROFILE
```

Final state after the smoke test: **1,000,002 orders** (two verified
checkouts), 2,912,376 order lines, 299,954 reviews, 735 MB database.

---

## 3. Component A — the relational core

### 3.1 Schema and where each requirement lives

| Requirement | Implementation |
|---|---|
| ≥ 6 tables in 3NF | `customer`, `category`, `product`, `inventory`, `orders`, `order_item`, `review`, `payment`, `stock_movement` (9 + 2 inheritance children) |
| Composite type | `shop.address_t` embedded in `customer.ship_address` and `orders.ship_address` |
| Array column | `product.tags text[]`, GIN-indexed |
| Inheritance | `payment` → `card_payment` (150,000) / `bank_transfer` (50,000) |
| ≥ 2 functions | `fn_order_total`, `fn_available_stock`, `fn_customer_ltv` |
| Trigger | `trg_inventory_audit` writes a `stock_movement` row on every stock change |
| Procedure | `sp_place_order` (the critical operation), `sp_restock` |
| Transaction-safe operation | atomic checkout: order + lines + stock + audit commit or roll back together |
| View | `v_order_summary`, `v_product_catalog` |
| Materialized view | `mv_product_sales` (98,935 products), `fn_refresh_sales()` |
| 3 roles + RLS | `app_read`, `app_write`, `admin`; policies on `customer`, `orders`, `order_item`, keyed on `app.customer_id` |

The deliberate denormalisation is documented in the schema: `orders.total` is a
cached aggregate maintained by the procedure, so order history never
re-aggregates 3M line items.

### 3.2 The critical operation — why it cannot oversell

```sql
UPDATE shop.inventory
   SET qty_on_hand = qty_on_hand - v_item.qty
 WHERE product_id = v_item.product_id
   AND qty_on_hand >= v_item.qty;
IF NOT FOUND THEN
    RAISE EXCEPTION 'insufficient stock for product %', v_item.product_id;
END IF;
```

The row lock and the stock check are **one statement**, so there is no
read-then-write window. At `READ COMMITTED`, a second writer blocks on the row
lock and then re-evaluates the `WHERE` clause against the committed row
(EvalPlanQual); if stock is gone, the update affects zero rows and the whole
transaction rolls back. Items are processed in `product_id` order, so two
baskets that share products acquire locks in the same order and cannot
deadlock. Measured: **0 deadlocks in 1.15M checkouts**.

The procedure was also reshaped for throughput: validate and price all items
once, insert the order **once** with its final total (no `pending → paid`
update), decrement stock, then insert all lines in a single set-based
statement. That removed the order `UPDATE` and N−1 line inserts per checkout.

### 3.3 Security proof

```sql
SET ROLE app_read; SET app.customer_id = '';
SELECT count(*) FROM shop.customer;                    -- 0 (PII scoped too)
SELECT count(*) FROM shop.orders;                      -- 0
SELECT count(*) FROM shop.order_item;                  -- 0 (same boundary)
SELECT count(*) FROM shop.v_order_summary;             -- 0
SET app.customer_id = '42';
SELECT count(*) FROM shop.customer;                    -- 1
SELECT count(*) FROM shop.orders;                      -- 106
SELECT count(*) FROM shop.orders WHERE customer_id <> 42;  -- 0
SELECT count(*) FROM shop.order_item;                  -- 307 = own lines only
SELECT count(*) FROM shop.v_order_summary;             -- 106 (security_invoker)
RESET ROLE; SET ROLE admin;
SELECT count(*) FROM shop.customer;                    -- 10,000
SELECT count(*) FROM shop.orders;                      -- 1,000,002
```

RLS is enabled on `customer`, `orders` and `order_item` (the line policy uses an
`EXISTS` probe on the order's primary key); `app_write` can insert but only sees
its own rows, and `v_order_summary` is `security_invoker` so the view cannot
bypass the policies. `admin` has `BYPASSRLS`. Settlement tables (`payment`,
`card_payment`, `bank_transfer`) are not granted to `app_read`, nor is the
`stock_movement` audit trail. Full output: `perf/results/smoke.txt`; the
customer-PII and cross-customer checkout checks are in
`perf/results/security_extra.txt`.

---

## 4. Component C — performance study

### 4.1 Three EXPLAIN before/after queries

`scripts/perf.ps1` drops the index layer, measures, applies `06_indexes.sql`,
and measures again. All numbers are `EXPLAIN (ANALYZE, BUFFERS)` execution
times on the 1M-order build (`perf/results/before.txt` / `after.txt`).

| Query | Before | After | Speed-up | What fixed it |
|---|---:|---:|---:|---|
| Q1 — one customer's recent orders | 66.366 ms | **0.404 ms** | **164×** | composite B-tree `(customer_id, ordered_at DESC)` |
| Q2 — `tags @> '{collectible,kitchen}'` | 19.795 ms | **7.195 ms** | **2.75×** | GIN on the array column |
| Q3 — sales history of one product | 94.795 ms | **0.500 ms** | **190×** | B-tree on `order_item(product_id)` |

Q2 is the interesting one: GIN is the only index type that can serve `@>`, and
it cuts the scan from 100k products to the matching 2,500. It is also the most
expensive index to maintain, which is acceptable because `product` is
read-mostly in this workload.

### 4.2 Index trade-offs

* **No standalone index on `orders(ordered_at)`.** It was measured, then
  dropped: no query in the study needed it, and every index on the hot append
  table costs one more tuple write per checkout. The composite
  `(customer_id, ordered_at DESC)` already serves the "recent orders" path.
* **`order_item_pkey` is 126 MB and had 0 index scans** in the measurement
  window — but it is a primary key that guarantees one line per product per
  order. It is a constraint, not a removable index.
* **`idx_order_item_product` costs three index inserts per basket** and buys a
  190× read improvement for product sales history. It is kept because the
  read path is part of the required study.
* **GIN on `product.tags`** costs write amplification on product updates;
  products are not updated by checkout, so the cost is zero on the hot path.

### 4.3 Concurrency proof — the naive version really does oversell

`scripts/concurrency.ps1` runs two concurrent checkouts against a product with
**stock = 1**:

| Implementation | Orders created | Units sold | Stock after | Audit delta |
|---|---:|---:|---:|---:|
| naive read-then-write | 2 | 2 | 0 | **−1 (oversold)** |
| conditional `UPDATE` | 1 | 1 | 0 | −1 (correct) |

The fixed version's second client receives
`ERROR: insufficient stock for product 1` and its transaction rolls back.
Full pgbench output: `perf/results/concurrency.txt`.

---

## 5. Measured performance dashboard

`scripts/metrics.ps1` resets the cumulative counters, drives 30 s of 50-client
checkouts, and reports the window (`perf/results/metrics.txt`). This is the
four-dimension view the brief asks for.

| Dimension | Metric | Measured |
|---|---|---|
| Latency | p50 / p95 / p99 / p99.9 / max | **3.58 / 6.36 / 8.87 / 14.61 / 63.6 ms** |
| Latency | server-side mean per `CALL` | 0.896 ms |
| Throughput | 30 s controlled window | **13,035 tps**, 391,034 txns, 0 failed |
| Throughput | 60 s sustained run | **12,737 tps**, 764,605 txns, 0 failed, 3.89 ms |
| Cache | database buffer hit ratio | **100.000%** (11 reads vs 22,012,907 hits) |
| Cache | per-table heap/idx hit ratio | 100% on product, customer, inventory, stock_movement |
| Concurrency | deadlocks / rollbacks | **0 / 0** |
| Concurrency | wait events at 50 clients | `WALWrite`/`WALInsert` dominate; `BufferContent` and `ClientRead` appear (group commit) |
| Resources | CPU | 68.4% of 12 vCPU |
| Resources | memory | 3,138 MiB |
| Resources | disk ceiling (`dd` + fsync) | **24.2–24.5 MB/s** |
| Write amplification | inventory HOT updates | **100%** (391,034 / 391,034) |
| Write amplification | WAL per checkout | **~920 bytes** (343 MiB / 391,034) |
| Targeting | top statement | 391,034 calls, 0.896 ms mean, 100% cache hit |

The 0.896 ms per `CALL` is **wall time inside the procedure**, including lock and
WAL waits, not CPU time. 391,034 × 0.896 ms = 350 s of session time over 30 s
wall, i.e. ~11.7 sessions active on average; the cgroup reports 8.2 cores
actually running (68.4% of 12). The gap is wait time, consistent with `WALWrite`
dominating the wait samples. Both numbers are reported rather than conflated.

### 5.1 Scaling and saturation

| Clients | Throughput | Latency | Source |
|---:|---:|---:|---|
| 10 | 4,631 tps | 2.16 ms | continuous curve |
| 25 | 9,492 tps | 2.63 ms | continuous curve |
| 50 | **12,737 tps** | 3.89 ms | isolated 60 s run |
| 100 | 9,399 tps | 10.64 ms | continuous curve, table already ~2.2M rows |

The 10/25/50/100 curve is one continuous session (`perf/results/scale.txt`):
each point inherits the rows written by the previous ones. The curve's own
50-client point was 8,522 tps at 5.87 ms, coinciding with background
vacuum/checkpoint I/O (latency doubled while throughput fell), so the table uses
the isolated 50-client run as the headline and labels the source of every row.
The 100-client point still shows the shape: beyond the knee, more concurrency
adds queueing, not throughput. The bottleneck is not the schema: it is the
virtual disk. `dd` with `conv=fsync` sustains 24.2 MB/s, while the workload
already emits ~11 MB/s of WAL plus checkpoint writes. That is why the last 10 s
of a run can dip when a checkpoint lands, and why the 100-client point is no
faster.

### 5.2 The durability trade-off, measured

`commit_delay=500` + `commit_siblings=5` batch fsyncs across backends while
keeping `synchronous_commit=on`:

| Configuration | Throughput | Durability |
|---|---:|---|
| fsync per commit, no batching | ~3,800 tps | full |
| **`commit_delay=500` (shipped)** | **12,737 tps** | full (up to 0.5 ms added latency) |
| `synchronous_commit=off` | 17,230 / 16,599 / 14,545 tps | up to ~0.5 s of recent commits lost on OS crash |

The shipped configuration keeps durable commits. `synchronous_commit=off` is
documented as a knob, not silently enabled.

### 5.3 Physical tuning that produced these numbers

| Setting | Value | Why it matters |
|---|---|---|
| `inventory.fillfactor` | 70 | stock updates stay on the same page: **100% HOT**, no index writes |
| `inventory.autovacuum_analyze_scale_factor` | 0.5 | the earlier 0.01 re-analyzed every 1,000 changes and measurably destroyed throughput |
| `inventory.autovacuum_vacuum_cost_delay/limit` | 0 / 10000 | the table is only 8 MB; let vacuum finish at full speed |
| `wal_buffers` | 64 MB | `wal_buffers_full` fell from 3,426 to 0 in the final window |
| `commit_delay` / `commit_siblings` | 500 / 5 | amortizes fsync across concurrent commits |
| `max_wal_size` / `checkpoint_timeout` | 4 GB / 15 min | fewer, better-spread checkpoints |
| `wal_compression` | zstd | smaller WAL on a slow disk |
| `shared_buffers` | 2 GB | the whole hot working set fits: 100% hit ratio |

---

## 6. Component B — Neo4j graph

### 6.1 Native model

| Node | Count | Relationship | Count |
|---|---:|---|---:|
| Order | 20,000 | CONTAINS | 58,203 |
| Product | 100,000 | PLACED | 20,000 |
| Customer | 10,000 | BOUGHT_WITH | 18,298 |
| Category | 108 | IN_CATEGORY | 100,000 |
| SyncState | 1 | REVIEWED | 20,000 |
| | | CHILD_OF | 96 |

The totals are **130,109 nodes** and **216,597 relationships**; `SyncState` holds the
relay watermark (`name:'ecommerce'`, `last_seq`).

`BOUGHT_WITH` is derived from co-occurrence in at least two orders and stored in
both directions with a weight. That edge is the reason the graph exists: a SQL
recommendation needs a self-join over 3M order lines plus a recursive CTE per
hop; the graph walks an indexed adjacency list.

The initial projection covers the first 20,000 orders, all products and
customers, and the first 20,000 reviews. That is a recommendation demo, not a
copy of the 1M-row warehouse. Every later order is applied incrementally, so the
graph grows beyond the initial window without a re-export.

### 6.2 Seven queries and why each belongs in a graph

| Query | What it demonstrates |
|---|---|
| Q1 | weighted one-hop co-purchase neighbourhood |
| Q2 | two-hop recommendation with propagated weights and path counts |
| Q3 | variable-depth category hierarchy (`CHILD_OF*1..3`) |
| Q4 | `shortestPath` between products that are not directly connected |
| Q5 | revenue by category (aggregation over `CONTAINS`/`IN_CATEGORY`) |
| Q6 | weighted degree: the products at the centre of the graph |
| Q7 | customer spend, repeat buyers only |

All seven return rows (`nosql/results.txt`). Q2 and Q4 were empty on an earlier
basket generator; the final generator mixes 90% theme-category products with
10% cross-category bridges and 85/15 popular/long-tail, which produces a
connected, weighted graph instead of disconnected cliques.

### 6.3 Metric-driven graph optimisation

`PROFILE` reports dbHits (page-cache accesses) per query. Q1 and Q2 originally
recomputed the strongest product by aggregating all `BOUGHT_WITH` edges on
**every request**:

| Query | Before (dbHits / rows) | After (dbHits / rows) | Improvement |
|---|---:|---:|---:|
| Q1 | 135,047 / 10 | **78 / 10** | **1,731× fewer dbHits** |
| Q2 | 135,732 / 2 | **5,831 / 2** | **23× fewer dbHits** |
| Q4 | 113 / 1 | 140 / 1 | still cheap |

The fix is graph-native: the sync bootstrap and relay derive `strength` and
`degree` off the request path, store them on `Product`, and index `strength`.
The recommendation queries now start from an O(1) seed lookup instead of an
O(E) aggregation. Q2 pays a little more than the old build for the `count >= 2`
edge filter and the `NOT EXISTS` anti-join, which keep weak one-off pairs out of
the recommendations.

One subtle bug was found by the same measurement: Cypher sorts **nulls first**
in `DESC` order, so the seed lookup initially picked a product with no edges and
returned zero rows. Adding `WHERE p.strength IS NOT NULL` fixed it and let the
new index serve the lookup.

`PROFILE`'s `Time` field includes planning (77–107 ms on these queries); the
stable comparison is dbHits, because the server caches plans. Full plans:
`nosql/metrics.txt`.

### 6.4 Incremental projection — no CSV in steady state

The graph is not re-exported. `sync/` is a Bun + TypeScript service:

* `sync/sql/01_change_log.sql` creates `sync.change_log` and `AFTER` row
  triggers on `customer`, `product`, `category` and `review`. `orders` uses a
  **deferred constraint trigger**, so one event contains the order and all of
  its lines, and commits atomically with the checkout.
* `sync/src/bootstrap.ts` builds the initial graph directly from Postgres with
  the driver. No intermediate files, no `LOAD CSV`.
* `sync/src/relay.ts` polls `seq > last_seq`, groups events by entity, applies
  the Cypher in one Neo4j transaction, and advances
  `:SyncState {name:'ecommerce', last_seq}` in that same transaction. A crash
  before the commit replays the batch; `MERGE` and `Order.synced_seq` make the
  replay a no-op, including the additive `BOUGHT_WITH` counts.
* A Postgres advisory lock enforces a single relay. `strength`/`degree` are
  refreshed after a pair change (throttled) and every five minutes when idle.
* `BOUGHT_WITH` keeps raw counts. Queries filter `count >= 2`; `count = 1`
  edges are retained so a later co-purchase can accumulate to 2.

`scripts/neo4j.ps1` starts `sync` and waits for the first projection;
`docker compose logs -f sync` shows the watermark. A full rebuild is
`bun run rebuild` inside `sync/`, or:

```bash
docker compose stop sync
docker compose run --rm -e BOOTSTRAP_ONLY=1 -e FORCE_BOOTSTRAP=1 sync
docker compose up -d sync
```

The bootstrap disables the triggers, truncates the log, then re-enables them, so
run it during a quiet period. `load.ps1` does this automatically after a fresh
load.

---

## 7. Citus bonus — single node vs distributed

`scripts/citus.ps1` starts the profile, registers 3 workers, creates a
reference `customer` table, distributes `orders` by `customer_id`, and loads
the same 1M rows from the single node.

**Schema constraint:** Citus requires the distribution column in every unique
constraint, so the primary key is `(customer_id, order_id)`, not `order_id`
alone. That is a real distributed-design trade-off, not a detail.

**Shard count:** the default 32 shards puts 11 tasks on each of 3 workers for
only 1M rows, so the coordinator waits on 11 sequential scans per worker. The
final configuration uses **12 shards (4 per worker)**, which reduced the
fan-out query from 86.5 ms (32 tasks) to 54.8 ms (12 tasks).

| Query (1M orders) | Single node | Distributed (12 shards) | Speed-up |
|---|---:|---:|---:|
| Revenue by customer, Q1 2025 | 97.209 ms | **54.843 ms** | **1.77×** |
| Full-scan count + revenue | 74.010 ms | **49.504 ms** | **1.49×** |

Per-shard work: 16.799 ms (revenue) and 19.211 ms (full scan), 12 tasks each.
Shard placement: 5 per worker (4 order shards + 1 customer reference shard),
plus the coordinator's reference copy.

**Honest caveat:** all three workers share the same 12 cores and the same
24 MB/s virtual disk. Distribution adds **capacity** (more buffer pools, more
connections, and a path to real separate hosts), not free single-query
latency. The 1.5–1.8× gain is what is achievable when the bottleneck is shared
hardware; on three real machines the full-scan gain would be larger. Results:
`perf/results/citus_single.txt` and `citus_cluster.txt`.

---

## 8. Reproduce every number

| Number | Command | Output |
|---|---|---|
| seed + schema | `scripts/load.ps1` | console |
| before/after EXPLAIN | `scripts/perf.ps1` | `perf/results/before.txt`, `after.txt` |
| oversell proof | `scripts/concurrency.ps1` | `perf/results/concurrency.txt` |
| 60 s throughput | `scripts/stress.ps1` | `perf/results/stress.txt` |
| p50/p95/p99 + cache/HOT/WAL/CPU | `scripts/metrics.ps1` | `perf/results/metrics.txt` |
| scaling curve | `scripts/scale.ps1` | `perf/results/scale.txt` |
| graph build + 7 queries | `scripts/neo4j.ps1` | `nosql/results.txt` |
| graph PROFILE | `scripts/neo4j.ps1` | `nosql/metrics.txt` |
| Citus comparison | `scripts/citus.ps1` | `perf/results/citus_*.txt` |
| RLS / inheritance / views | `psql -f sql/08_smoke_test.sql` | `perf/results/smoke.txt` |

Every script has a bash twin (`*.sh`) for Linux/macOS.

> **Note:** the stress and scale scripts deliberately write hundreds of
> thousands of orders. Run `docker compose down -v && scripts/load.ps1` to
> return to the exact 1M baseline. The headline runs start from a settled
> 1M-row build and then add rows of their own; the shipped final state is a
> clean rebuild plus two smoke-test orders.

---

## 9. Repository map

```
docker-compose.yml          postgres + neo4j + sync + optional citus profile
README.md                   runbook, measured results, limits
DECISIONS.md                every design choice and optimisation: why + how
sql/01_schema.sql           tables, composite type, array, inheritance
sql/02_logic.sql            functions, trigger, checkout procedure, views, matview
sql/03_security.sql         roles, grants, RLS
sql/04_seed_reference.sql   categories, products, customers, inventory
sql/05_seed_bulk.sql        1M orders / 2.9M lines / payments / reviews
sql/06_indexes.sql          the measured index layer
sql/08_smoke_test.sql       checkout, trigger, inheritance, RLS, views
sql/09_tuning.sql           fillfactor + autovacuum for the hot path
sql/10_metrics.sql          cache, WAL, HOT, I/O, unused-index dashboard
sql/citus/                  cluster bootstrap, distributed schema, load, compare
sync/sql/01_change_log.sql  outbox table + row/deferred triggers
sync/src/bootstrap.ts       initial projection directly from Postgres (no CSV)
sync/src/relay.ts           change-log tail -> Neo4j, watermark, retries
sync/src/cypher.ts          idempotent upserts/deletes + aggregates
nosql/model.cypher          graph constraints + strength index (schema only)
nosql/queries.cypher        7 traversal queries
nosql/metrics.cypher        PROFILE plans (dbHits / rows)
perf/                       q1-q3, concurrency, pgbench, metrics runner
scripts/                    load, perf, concurrency, stress, metrics, neo4j, citus
perf/results/, nosql/       captured evidence
docs/report.md              report source, 16 pages, diagrams embedded
docs/defense-qa.md          187-question defense bank + numbers sheet
docs/SYSTEM-WALKTHROUGH.md  master system + performance walkthrough
docs/SQL-WALKTHROUGH.md     Component A teaching guide
docs/NEO4J-WALKTHROUGH.md   Component B teaching guide
docs/slides.html            14-slide 16:9 deck
docs/diagrams/              Mermaid sources (.mmd) and renders (.svg)
docs/build.mjs              Markdown -> HTML -> PDF, named pages, Chrome
report/REPORT.pdf           the written report
report/DEFENSE-QA.pdf       the full question bank
report/SLIDES.pdf           the defense deck
```

---

## 10. Limits of this environment

* **One laptop.** The 24 MB/s virtual disk and shared 12 cores are the real
  ceiling; the schema is not. This is stated wherever a number could otherwise
  be over-read.
* **No replication.** Single PostgreSQL instance, single Neo4j instance; no
  replica lag to report.
* **Neo4j Community.** Single instance, no clustering; the graph is a
  recommendation demo over 20k orders, not the full warehouse.
* **Citus is a single-host cluster.** It proves the distribution mechanics and
  the SQL changes required, not linear scale-out.
