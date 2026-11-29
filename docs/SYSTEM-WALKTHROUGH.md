# The Complete System Walkthrough

### PostgreSQL core · Neo4j graph · Citus distribution · performance method and measured improvements

> This is the master document. It explains how the whole system fits together, how every performance number is produced, and why each optimisation was made.
>
> Deep dives:
> - [`SQL-WALKTHROUGH.md`](SQL-WALKTHROUGH.md) — Component A, the relational core.
> - [`NEO4J-WALKTHROUGH.md`](NEO4J-WALKTHROUGH.md) — Component B, the graph.
> - [`../DECISIONS.md`](../DECISIONS.md) — the full decision log.
> - [`../README.md`](../README.md) — the runbook and headline results.

---

## Contents

1. [The system in one page](#1-the-system-in-one-page)
2. [Repository map and run order](#2-repository-map-and-run-order)
3. [Component A — PostgreSQL core](#3-component-a--postgresql-core)
4. [Component B — Neo4j graph](#4-component-b--neo4j-graph)
5. [Component C — Citus distributed comparison](#5-component-c--citus-distributed-comparison)
6. [Performance engineering: the method](#6-performance-engineering-the-method)
7. [The metrics and how they are calculated](#7-the-metrics-and-how-they-are-calculated)
8. [The improvements, one by one](#8-the-improvements-one-by-one)
9. [The measured results](#9-the-measured-results)
10. [How to reproduce every number](#10-how-to-reproduce-every-number)
11. [How to read the numbers (traps)](#11-how-to-read-the-numbers-traps)
12. [Defense cheat sheet](#12-defense-cheat-sheet)
13. [Glossary](#13-glossary)

---

## 1. The system in one page

The project is a **polyglot persistence** capstone with three stores and one source of truth:

```
                         ┌──────────────────────────────┐
                         │  PostgreSQL 17.12            │
                         │  shop schema — SYSTEM OF     │
                         │  RECORD: customers, products,│
                         │  orders, lines, payments,    │
                         │  reviews, stock, audit       │
                         └──────────────┬───────────────┘
                                        │
              ┌─────────────────────────┼─────────────────────────┐
              │                         │                         │
              ▼                         ▼                         ▼
   ┌────────────────────┐   ┌────────────────────┐   ┌────────────────────┐
   │ Neo4j 2026.10      │   │ Citus 14.2         │   │ Performance study  │
   │ Recommendation     │   │ 1 coordinator +    │   │ EXPLAIN, pgbench,  │
   │ graph (20k orders) │   │ 3 workers, 12      │   │ pg_stat_*, PROFILE │
   │ derived, rebuildable│  │ shards, 1M orders  │   │ before/after       │
   └────────────────────┘   └────────────────────┘   └────────────────────┘
```

The story in one paragraph:

> **PostgreSQL** holds the truth and enforces the rules: 3NF tables, a composite address type, an array of tags, payment inheritance, functions, a trigger, an atomic checkout procedure, views, a materialized view, roles and row-level security. **Neo4j** holds a derived, rebuildable projection that starts from the first 20,000 orders and then follows an outbox relay, for traversal queries that are awkward in SQL: co-purchase recommendations, variable-depth category hierarchy, shortest path. **Citus** distributes the 1M-order table by `customer_id` to show the mechanics and the trade-offs of sharding. **The performance study** measures before/after, explains every number, and states the real bottleneck: a 24 MB/s virtual disk, not the schema.

The headline result: **12,737 checkouts/s for 60 s with durable commits, 0 failed transactions, 3.891 ms average, p99 8.871 ms** — on one 12-vCPU laptop with a 24 MB/s disk.

---

## 2. Repository map and run order

| Path | What it is |
|---|---|
| `sql/01_schema.sql` | Types, tables, constraints |
| `sql/02_logic.sql` | Functions, trigger, checkout procedure, views, matview |
| `sql/03_security.sql` | Roles, grants, RLS |
| `sql/04_seed_reference.sql` | 108 categories, 10k customers, 100k products, inventory |
| `sql/05_seed_bulk.sql` | 1M orders, ~2.9M lines, 200k payments, 300k reviews |
| `sql/06_indexes.sql` | The measured performance index layer |
| `sql/08_smoke_test.sql` | End-to-end proof: checkout, trigger, inheritance, RLS, views |
| `sql/09_tuning.sql` | fillfactor + autovacuum for the hot path |
| `sql/10_metrics.sql` | Cache, WAL, HOT, I/O, unused-index dashboard |
| `sql/citus/` | Cluster bootstrap, distributed schema, load, compare |
| `sync/sql/01_change_log.sql` | Outbox table + row/deferred triggers |
| `sync/src/bootstrap.ts` | Initial graph projection directly from Postgres |
| `sync/src/relay.ts` | Change-log tail → Neo4j, watermark, retries |
| `sync/src/cypher.ts` | Idempotent upserts/deletes + aggregates |
| `nosql/model.cypher` | Graph constraints + `strength` index (schema only) |
| `nosql/queries.cypher` | Seven graph queries |
| `nosql/metrics.cypher` | `PROFILE` plans (dbHits / rows) |
| `perf/` | q1–q3, concurrency, pgbench scripts, metrics runner |
| `perf/results/` | Every captured number |
| `scripts/` | PowerShell + bash twins for each workflow |
| `docs/` | Report source, defense bank, slides, diagrams, these walkthroughs |
| `report/` | The built PDFs |

### 2.1 Clean rebuild

```bash
docker compose down -v
powershell -ExecutionPolicy Bypass -File scripts/load.ps1
powershell -File scripts/perf.ps1        # before, apply 06, after
powershell -File scripts/neo4j.ps1       # start sync, wait for projection, 7 queries, PROFILE
```

`load.ps1` runs `01` → `02` → `03` → `04` → `05` → `09`. It deliberately **does not** run `06_indexes.sql`: the "before" EXPLAIN must run without performance indexes, otherwise the study is fake. `perf.ps1` measures before, applies `06`, measures after.

The other scripts:

| Script | What it measures | Output |
|---|---|---|
| `perf.ps1` | Q1–Q3 before/after | `before.txt`, `after.txt` |
| `concurrency.ps1` | naive vs conditional checkout | `concurrency.txt` |
| `stress.ps1` | 60 s sustained throughput | `stress.txt` |
| `metrics.ps1` | 30 s controlled window + dashboard | `metrics.txt` |
| `scale.ps1` | 10/25/50/100 clients | `scale.txt` |
| `neo4j.ps1` | start sync, wait for projection, 7 queries, PROFILE | `results.txt`, `metrics.txt` |
| `citus.ps1` | single node vs distributed | `citus_single.txt`, `citus_cluster.txt` |

---

## 3. Component A — PostgreSQL core

> Full lesson: [`SQL-WALKTHROUGH.md`](SQL-WALKTHROUGH.md).

### 3.1 Schema

Nine tables + two inheritance children + one materialized view:

- Reference: `customer`, `category`, `product`, `inventory`.
- Events: `orders`, `order_item`, `review`.
- Settlement: `payment` → `card_payment`, `bank_transfer`.
- Audit: `stock_movement`.
- Read model: `mv_product_sales`.

The design in five bullets:

- **3NF** so each fact lives once; `orders.total` is the one documented cached aggregate.
- **Snapshots** (`order_item.unit_price`, `orders.ship_address`) preserve history; they are not normalization violations.
- **Constraints are business rules**: positive prices, 1–5 ratings, non-negative stock, one review per customer per product, valid statuses, subtype consistency.
- **FK actions encode retention**: orders block customer deletion; lines cascade with orders; the audit survives with `SET NULL`.
- **Object-relational features**: `address_t` composite, `tags text[]` + GIN, `payment` inheritance.

### 3.2 The critical operation

`sp_place_order` is atomic and cannot oversell:

```sql
UPDATE shop.inventory
   SET qty_on_hand = qty_on_hand - v_item.qty
 WHERE product_id = v_item.product_id
   AND qty_on_hand >= v_item.qty;

IF NOT FOUND THEN
    RAISE EXCEPTION 'insufficient stock for product %', v_item.product_id;
END IF;
```

The check and the write are **one statement**. The row lock serialises concurrent writers; at READ COMMITTED the second writer re-evaluates the `WHERE` against the committed row (EvalPlanQual). If stock is gone, the UPDATE affects zero rows and the transaction rolls back. Items are processed in `product_id` order, so concurrent baskets acquire locks in the same order and cannot deadlock.

Measured: naive read-then-write creates **2 orders / 2 units from stock 1**; the fixed version creates **1 order / 1 unit** and the second client gets `insufficient stock`. 0 deadlocks in 1.15M checkouts.

### 3.3 The rest

- **Functions**: `fn_order_total`, `fn_available_stock`, `fn_customer_ltv`.
- **Trigger**: `trg_inventory_audit` writes `stock_movement` in the same transaction.
- **Views**: `v_order_summary` (`security_invoker`), `v_product_catalog`.
- **Matview**: `mv_product_sales`, unique index required for `REFRESH ... CONCURRENTLY`.
- **Security**: `app_read` / `app_write` / `admin`, least-privilege grants, RLS on `customer`, `orders`, `order_item`, session GUC `app.customer_id`.

---

## 4. Component B — Neo4j graph

> Full lesson: [`NEO4J-WALKTHROUGH.md`](NEO4J-WALKTHROUGH.md).

### 4.1 What it is

A **derived, rebuildable projection** that starts from the first 20,000 orders and then follows the change log:

- **130,109 nodes**: 100,000 products, 20,000 orders, 10,000 customers, 108 categories, one `SyncState`.
- **216,597 relationships**: 100,000 `IN_CATEGORY`, 58,203 `CONTAINS`, 20,000 `PLACED`, 20,000 `REVIEWED`, 18,298 `BOUGHT_WITH`, 96 `CHILD_OF`.

PostgreSQL remains the system of record. There are no dual writes to Neo4j: the trigger writes a row to `sync.change_log` in the same Postgres transaction, and the relay applies it to Neo4j. `scripts/neo4j.ps1` starts the service and waits for the first projection.

### 4.2 The model

| Relationship | Properties | Why it exists |
|---|---|---|
| `(Customer)-[:PLACED]->(Order)` | — | Customer order history |
| `(Order)-[:CONTAINS]->(Product)` | `qty`, `unit_price` | The order line as an edge |
| `(Product)-[:IN_CATEGORY]->(Category)` | — | Catalog navigation |
| `(Category)-[:CHILD_OF]->(Category)` | — | Hierarchy |
| `(Customer)-[:REVIEWED]->(Product)` | `rating` | Reviews |
| `(Product)-[:BOUGHT_WITH]->(Product)` | `count` | Derived co-purchase signal, both directions |

`BOUGHT_WITH` is derived from co-occurrence, counted once per unordered pair and stored in both directions with the weight. The bootstrap only creates pairs seen at least twice; the relay keeps raw counts (+1 placement, −1 cancellation) and the queries filter `count >= 2`, so a pair seen once can later reach the threshold.

### 4.3 The seven queries

Q1 one-hop weighted neighbourhood · Q2 two-hop recommendation · Q3 variable-depth category hierarchy · Q4 `shortestPath` · Q5 revenue by category · Q6 weighted degree · Q7 customer spend.

The graph is the right tool for Q1–Q4 (traversal, hierarchy, path). Q5 and Q7 are included to show aggregation over edges; SQL handles them at least as well. Say that honestly.

### 4.4 The optimisation

Q1/Q2 originally aggregated every `BOUGHT_WITH` edge on every request: **135,047 dbHits** for 10 rows. The bootstrap and relay now compute `strength = sum(count)` and `degree = count(*)` off the request path, store them on `Product`, and index `strength`. The seed lookup becomes an index scan: **78 dbHits** (1,731× fewer). Q2: 135,732 → **5,831** (23× fewer; the extra cost is the `count >= 2` filter and the `NOT EXISTS` anti-join).

A subtle bug: Cypher sorts nulls **first** in `DESC`, so the seed picked a product with no edges and returned zero rows. `WHERE p.strength IS NOT NULL` fixed the result and let the index serve the lookup.

---

## 5. Component C — Citus distributed comparison

### 5.1 Why Citus

Citus turns PostgreSQL into a distributed database by **sharding tables across workers** and routing queries through a coordinator. The project uses it as a bonus study: what changes when the 1M-order table is distributed, and what does it buy?

The stack: one coordinator + three workers, all `citusdata/citus:14.2-pg17`, on the same laptop. The profile is optional (`docker compose --profile citus up -d`) so the core stack stays light.

### 5.2 Cluster bootstrap

[`sql/citus/01_cluster.sql`](../sql/citus/01_cluster.sql):

```sql
CREATE EXTENSION IF NOT EXISTS citus;
SELECT citus_set_coordinator_host('citus-coordinator', 5432);
SELECT citus_add_node('citus-worker-1', 5432);
SELECT citus_add_node('citus-worker-2', 5432);
SELECT citus_add_node('citus-worker-3', 5432);
```

The workers must reach the coordinator by its compose service name; that is why `citus_set_coordinator_host` is explicit. `citus_add_node` is guarded by `IF NOT EXISTS` checks so a re-run is safe.

### 5.3 The distributed schema

[`sql/citus/02_schema.sql`](../sql/citus/02_schema.sql):

```sql
CREATE TABLE shop.customer (
    customer_id bigint PRIMARY KEY,
    full_name   text NOT NULL,
    city        text
);

CREATE TABLE shop.orders (
    order_id    bigint NOT NULL,
    customer_id bigint NOT NULL REFERENCES shop.customer(customer_id),
    status      text NOT NULL,
    ordered_at  timestamptz NOT NULL,
    total       numeric(14,2) NOT NULL,
    PRIMARY KEY (customer_id, order_id)
);

SELECT create_reference_table('shop.customer');

SET citus.shard_count = 12;
SELECT create_distributed_table('shop.orders', 'customer_id');
```

Three decisions:

**`customer` is a reference table.** It is small (10k rows) and joined by every order query. Citus replicates it to every worker, so those joins are local and no row shipping is needed.

**`orders` is distributed by `customer_id`.** This is the natural tenant key: one customer's orders co-locate on one shard, so "revenue by customer" is a shard-local aggregation. Distributing by `order_id` would scatter a customer's orders across all shards and force a gather for every customer query.

**The primary key is `(customer_id, order_id)`, not `order_id`.** Citus requires the distribution column to be part of every unique constraint; a PK on `order_id` alone cannot be enforced across shards. This is a real distributed-design trade-off, not a detail. It also changes the leading column of the PK index: on the single node it is `order_id`; on Citus it is `customer_id`.

**12 shards, not the default 32.** With 32 shards and 3 workers, each worker gets ~11 tasks for only 1M rows; the coordinator waits on 11 sequential scans per worker. With 12 shards, each worker gets 4 order shards (plus one reference shard): less fan-out, larger and cheaper scans, same total data. The fan-out revenue query went from **86.5 ms (32 tasks)** to **54.8 ms (12 tasks)**.

### 5.4 Loading exactly the same rows

Fairness is the whole game in a distributed comparison. [`sql/citus/00_export.sql`](../sql/citus/00_export.sql) exports:

```sql
COPY (
    SELECT order_id, customer_id, status,
           to_char(ordered_at AT TIME ZONE 'UTC', ...) AS ordered_at,
           total
    FROM shop.orders
    WHERE order_id <= 1000000   -- the seeded 1M; excludes stress/demo rows
) TO '/data/orders_citus.csv' WITH (FORMAT csv, HEADER true);
```

The filter matters: the stress and smoke tests add rows above 1,000,000. Exporting everything would give Citus more data than the single node and invalidate the comparison.

[`sql/citus/03_load.sql`](../sql/citus/03_load.sql) truncates, `COPY`s the CSVs into the distributed tables, and runs `ANALYZE`.

### 5.5 The two comparison queries

[`sql/citus/04_compare.sql`](../sql/citus/04_compare.sql):

```sql
-- Q1: revenue by customer, Q1 2025
SELECT customer_id, count(*) AS orders, sum(total)::numeric(16,2) AS revenue
FROM shop.orders
WHERE ordered_at >= timestamptz '2025-01-01'
  AND ordered_at <  timestamptz '2025-04-01'
GROUP BY customer_id
ORDER BY revenue DESC
LIMIT 20;

-- Q2: full-scan count + revenue
SELECT count(*) AS orders, sum(total)::numeric(18,2) AS revenue
FROM shop.orders;
```

The same two queries run on the single node via [`perf/citus_single.sql`](../perf/citus_single.sql). `EXPLAIN (ANALYZE, BUFFERS)` is used on both sides.

### 5.6 The results

| Query (1M orders) | Single node | Distributed (12 shards) | Speed-up |
|---|---:|---:|---:|
| Revenue by customer, Q1 2025 | 97.209 ms | **54.843 ms** | **1.77×** |
| Full-scan count + revenue | 74.010 ms | **49.504 ms** | **1.49×** |

Per-shard work: **16.799 ms** for the revenue query and **19.211 ms** for the full scan, 12 tasks each. Placement:

| Node | Shards |
|---|---:|
| `citus-coordinator` | 1 |
| `citus-worker-1` | 5 |
| `citus-worker-2` | 5 |
| `citus-worker-3` | 5 |

The 5 per worker = 4 order shards + 1 customer reference shard. The coordinator holds its own reference copy.

### 5.7 The honest caveat

All three workers share the same 12 cores and the same 24 MB/s virtual disk. Distribution adds **capacity** (more buffer pools, more connections, a path to real separate hosts), not free single-query latency. The 1.5–1.8× gain is what is achievable when the bottleneck is shared hardware. On three real machines, the full-scan gain would be larger. The Citus cluster is a single-host cluster; it proves the distribution mechanics, not linear scale-out.

A second caveat: the single node has the performance index layer; the Citus schema has only the PK and no standalone `ordered_at` index. The comparison queries filter `ordered_at`, not `customer_id`, so both sides seq-scan; the project deliberately omits `ordered_at` from both schemas to keep the plans comparable (D51, D99).

---

## 6. Performance engineering: the method

Performance work is a loop, not a list of tricks:

```
measure → find the bottleneck → change one thing → measure again → keep or revert
```

The project follows that loop for every change. The evidence files are the memory of the loop.

### 6.1 The measurement stack

| Tool | What it answers |
|---|---|
| `EXPLAIN (ANALYZE, BUFFERS)` | Which plan ran, how long each node took, how many buffers it touched |
| `pgbench` | Throughput, average latency, per-transaction latency log |
| `pg_stat_statements` | Per-statement calls, rows, total/mean time, cache hits |
| `pg_stat_database` | Commits, rollbacks, deadlocks, block reads/hits |
| `pg_stat_user_tables` | HOT updates, dead tuples, live tuples, autovacuum |
| `pg_stat_wal` | WAL records, bytes, full-page images, buffer-full stalls |
| `pg_stat_io` | Reads/writes/fsyncs per backend |
| `pg_stat_activity` | Wait events during the run |
| cgroup `cpu.stat` / `memory.current` | Exact CPU and memory over the window |
| `dd conv=fsync` | The disk ceiling |
| Neo4j `PROFILE` | dbHits and rows per operator |

### 6.2 The rules of honest measurement

1. **Before/after on the same data and statistics.** `perf.ps1` drops the performance indexes, measures, applies `06_indexes.sql`, measures again. The "before" is a real seq scan, not a fake.
2. **Settle before measuring.** The seed and the restock leave dead tuples and dirty pages. The scripts wait for autovacuum workers, run `VACUUM (ANALYZE)` on the hot tables, and `CHECKPOINT`. Otherwise background I/O is charged to the benchmark.
3. **Restock and activate customers.** A checkout decrements stock; after a few hundred thousand checkouts, products run out and every transaction fails. `restock_all.sql` sets every product to 1,000,000 units (trigger disabled so the bulk restock does not flood the audit), then re-enables the trigger and activates every customer. The benchmark measures the engine, not the error path.
4. **60-second runs with 10-second progress.** A 10-second run can land entirely inside a checkpoint or an autovacuum pass. 60 seconds averages over the checkpoint cycle, and the progress lines expose a dip instead of hiding it in the average.
5. **A 30-second controlled window with statistics reset.** Cumulative counters include the seed and every earlier run. `metrics_run.sh` calls `pg_stat_reset()`, `pg_stat_statements_reset()`, and the shared resets for bgwriter/checkpointer/WAL/IO, then runs 30 s of 50 clients. The window is used for ratios, not for the tps headline.
6. **Percentiles, not just the average.** An average hides the tail. `pgbench -l` writes one line per transaction; the script sorts the latency column and indexes p50/p95/p99/p99.9.
7. **CPU and memory from the cgroup, not `docker stats`.** `docker stats` samples and rounds; `/sys/fs/cgroup/cpu.stat` gives exact `usage_usec` over the window.
8. **Measure the disk ceiling before blaming the schema.** `dd if=/dev/zero of=... bs=1M count=512 conv=fsync` sustained 24.2–24.5 MB/s.
9. **Stop the other services.** The first 60 s run after the Citus load produced 4,987 tps because Citus was still flushing its post-load checkpoint to the same disk. Stopping the profile produced 12,737 tps. That is a confound, not a PostgreSQL property.
10. **Label every number with its source.** The 12,737 tps is the 60 s isolated run; the 13,035 tps is the 30 s controlled window; the 8,522 tps is the 50-client point in the continuous scaling curve. They are not interchangeable.

### 6.3 The workload

[`perf/checkout_pgbench.sql`](../perf/checkout_pgbench.sql):

```sql
\set cid random(1, 10000)
\set pid random(1, 100000)
CALL shop.sp_place_order(
    :cid::bigint,
    jsonb_build_array(jsonb_build_object('product_id', :pid, 'qty', 1)),
    NULL
);
```

- A random customer (1–10,000) and a random product (1–100,000), one line, quantity 1.
- The `NULL` is the placeholder for the procedure's `OUT` parameter (PostgreSQL 17 requires it).
- This is a **hot-path microbenchmark**: it isolates the procedure, the stock update, the order/line insert, and the audit trigger. It is not the seed's average basket (three lines), so the tps number is an **upper bound** for basket-heavy traffic.
- pgbench runs as the owner (superuser), so **RLS is bypassed**. The number measures the engine, not the policy overhead. The RLS cost is one cached PK probe per line for `app_write`, outside the measured 12.7k tps.

### 6.4 What is deliberately not measured

- RLS policy cost (benchmark runs as superuser).
- Network latency (everything is local containers).
- Replication lag (there is no replica).
- A head-to-head SQL-vs-Cypher runtime (the graph argument is expressiveness and access-path shape; the measured graph improvement is 135k → 78 dbHits).
- The full 1M-order graph (the graph is a 20k-order recommendation slice).
- `synchronous_commit=off` as the shipped configuration (it is documented as a knob, not enabled).

---

## 7. The metrics and how they are calculated

### 7.1 The formulas

| Metric | Formula | Where it comes from |
|---|---|---|
| Throughput (tps) | `transactions / duration_seconds` | pgbench summary |
| Average latency | `sum(latency) / transactions` | pgbench summary |
| p50/p95/p99/p99.9 | sort latencies, take index `int(N × p) + 1` | `pgbench -l` log + awk |
| Max latency | last sorted value | `pgbench -l` log |
| Cache hit ratio | `blks_hit / (blks_hit + blks_read)` | `pg_stat_database` |
| HOT ratio | `n_tup_hot_upd / n_tup_upd` | `pg_stat_user_tables` |
| WAL per checkout | `wal_bytes / transactions` | `pg_stat_wal` + pgbench |
| WAL rate | `wal_bytes / duration` | `pg_stat_wal` |
| CPU utilisation | `(usage_usec₁ − usage_usec₀) / elapsed_us / nproc × 100` | cgroup `cpu.stat` |
| Memory | `memory.current / 1,048,576` | cgroup `memory.current` |
| Disk ceiling | `bytes / seconds` from `dd conv=fsync` | `dd` |
| Graph scan-to-return | `dbHits / rows` | Neo4j `PROFILE` |
| Speed-up | `before / after` | two measured runs |
| Scan-to-return (SQL) | `Rows Removed by Filter` vs `rows` returned | `EXPLAIN ANALYZE` |
| Index write cost | count index entries written per transaction | schema + workload |

### 7.2 The percentile code

[`perf/metrics_run.sh`](../perf/metrics_run.sh) does:

```sh
cat /tmp/pgbench_log.* | awk '{print $3}' | sort -n | awk '
  { a[NR] = $1 }
  END {
    printf "p50=%.3f p95=%.3f p99=%.3f p99.9=%.3f max=%.3f n=%d\n",
      a[int(NR * 0.50) + 1] / 1000,
      a[int(NR * 0.95) + 1] / 1000,
      a[int(NR * 0.99) + 1] / 1000,
      a[int(NR * 0.999) + 1] / 1000,
      a[NR] / 1000, NR
  }'
```

`pgbench -l` writes one line per transaction; the third field is latency in microseconds. The script sorts them and picks the value at the percentile position. `p99 = 8.871 ms` means 99% of transactions completed in 8.871 ms or less.

### 7.3 The CPU code

```sh
cpu0=$(awk '/usage_usec/ {print $2}' /sys/fs/cgroup/cpu.stat)
# ... run the workload ...
cpu1=$(awk '/usage_usec/ {print $2}' /sys/fs/cgroup/cpu.stat)
elapsed_us=$(( (t1 - t0) / 1000 ))
awk -v a="$cpu0" -v b="$cpu1" -v e="$elapsed_us" -v n="$ncpu" \
  'BEGIN { printf "cpu_util_pct=%.1f (%d vCPU visible)\n", (b - a) / e / n * 100, n }'
```

`usage_usec` is cumulative CPU time in microseconds. The delta divided by elapsed microseconds is the average number of busy cores; dividing by `nproc` (12) gives the percentage. 68.4% means **8.2 cores busy**.

### 7.4 Little's Law — the sanity check

For a stable system:

```
concurrency = throughput × latency
```

Check the measurements:

| Clients | Throughput | Latency | `tps × latency` |
|---:|---:|---:|---:|
| 10 | 4,630.6 | 2.160 ms | 10.0 |
| 25 | 9,491.7 | 2.634 ms | 25.0 |
| 50 (30 s window) | 13,035.2 | 3.836 ms | 50.0 |
| 50 (60 s headline) | 12,737.3 | 3.891 ms | 49.6 |
| 100 | 9,399.2 | 10.639 ms | 100.0 |

This is a powerful check: the numbers are internally consistent. If pgbench reported 50 clients, 12,737 tps and 3.891 ms, Little's Law says 49.6 concurrent requests — exactly the client count. If the numbers did not reconcile, one of them would be wrong.

### 7.5 The bottleneck equation

At 12,737 tps:

- WAL per checkout: **~920 bytes**.
- WAL rate: `12,737 × 920 B ≈ 11.7 MB/s`.
- Disk ceiling: **24.2–24.5 MB/s**.
- Checkpoint writes add to the WAL traffic.
- CPU: **68.4%** (8.2 of 12 cores).
- Cache: **100%** hit ratio.

So the disk is the saturated resource, not the CPU, not the cache, not the schema. The wait samples confirm it: `WALWrite` and `WALInsert` dominate, with `BufferContent` and `ClientRead` appearing (group commit and buffer contention).

That is why the tuning focuses on **WAL and commit batching** (`commit_delay`, `wal_buffers`, `max_wal_size`, `wal_compression`) and **avoiding unnecessary writes** (fillfactor/HOT, no `ordered_at` index, insert-once procedure), not on adding more indexes.

### 7.6 The 0.896 ms per CALL vs the 3.891 ms latency

These are two different clocks:

- **0.896 ms** is the server-side mean time inside `sp_place_order`, from `pg_stat_statements`. It includes lock and WAL waits inside the procedure.
- **3.891 ms** is the client-observed latency from pgbench, including the round trip, queueing, and the time a client waits for a free backend.

`391,034 × 0.896 ms = 350 s` of procedure time over a 30 s window, i.e. **~11.7 sessions active inside the procedure on average**. The cgroup reports **8.2 cores actually running**. The gap is wait time — mostly WAL fsync — which is consistent with the wait samples. The 50 clients are not all inside the procedure at once; the rest are queued at the client or waiting for the commit.

This is exactly the kind of distinction a defense examiner probes: **wall time inside the statement is not CPU time, and client latency is not server execution time.**

---

## 8. The improvements, one by one

### 8.1 Query and index improvements

#### 1. Q1 — composite B-tree `(customer_id, ordered_at DESC)`

**Problem:** "one customer's orders since 2025, newest first" was a parallel seq scan of 1M rows, then a sort, then a limit. **66.366 ms**.

**Change:** `CREATE INDEX idx_orders_customer_date ON shop.orders (customer_id, ordered_at DESC);`

**Mechanism:** equality on `customer_id` positions the scan at one customer; the index is already ordered by `ordered_at DESC`, so the query reads 20 entries and stops. No sort, no other customers.

**Result:** **0.404 ms** — **164× faster**. Plan: `Index Scan using idx_orders_customer_date`, 23 buffers hit, 3 read.

**Trade-off:** 30 MB and one index entry per order. Justified because the read path is part of the study and the table is append-only.

#### 2. Q2 — GIN on `product.tags`

**Problem:** `tags @> ARRAY['collectible','kitchen']` scanned all 100,000 products: **19.795 ms**.

**Change:** `CREATE INDEX idx_product_tags ON shop.product USING gin (tags);`

**Mechanism:** GIN builds a posting list per tag element; `@>` intersects the lists and returns the matching rows. No B-tree can answer array containment.

**Result:** **7.195 ms** — **2.75× faster**. Plan: `Bitmap Index Scan on idx_product_tags` → 2,500 heap rows → top-N sort for `price DESC`.

**Why only 2.75×?** The predicate matches 2.5% of the table, so the heap fetch dominates. The index still cuts the scan from 100k to 2.5k rows.

**Trade-off:** GIN is the most expensive index to maintain. Products are read-mostly and checkout never updates them, so the cost is off the hot path.

#### 3. Q3 — B-tree on `order_item(product_id)`

**Problem:** "sales history of one product" on the 3M-row line table was a parallel seq scan: **94.795 ms**.

**Change:** `CREATE INDEX idx_order_item_product ON shop.order_item (product_id);`

**Mechanism:** the planner probes the product's lines, then joins `orders` by primary key. The `orders_pkey` lookup is 8 index scans for 8 lines.

**Result:** **0.500 ms** — **190× faster**.

**Trade-off:** three index inserts per basket (three lines) and 22 MB. The read path is part of the study, so it is kept.

#### 4. No standalone index on `orders(ordered_at)`

It was added, measured, and dropped. No query in the study needs a global time range; the composite `(customer_id, ordered_at DESC)` serves the "recent orders for a customer" path. Every index on the append table costs one more tuple write per checkout. A global "orders in the last hour" dashboard would need it; that is not a query in this system.

#### 5. Two read-side indexes with no checkout cost

`idx_product_category` (category roll-ups + FK check) and `idx_review_product_date` (recent reviews per product). Neither table is written by checkout, so the indexes are free on the hot path.

### 8.2 Procedure and concurrency improvements

#### 6. Reshape the procedure

The naive shape was: insert the order as `pending`, insert N lines, update the order to `paid` and update its total, then update stock. That is an extra order UPDATE and N−1 line INSERT statements per checkout.

The shipped shape:

1. Validate and price every item once, in `product_id` order.
2. Insert the order **once** with its final total (`paid` from birth).
3. Tag the transaction with `app.order_id`.
4. Decrement stock with one conditional UPDATE per item, still in `product_id` order.
5. Insert all lines with **one set-based statement** (`unnest` of three arrays).

This removes the order UPDATE and N−1 line inserts, and it removes the window where the order exists with a wrong total.

#### 7. Conditional UPDATE instead of read-then-write

The naive version reads `qty_on_hand`, sleeps, checks, then writes a value computed from the stale read. Two concurrent checkouts both see stock 1 and both write 0: **2 orders, 2 units, stock 0, audit −1**.

The fixed version combines the check and the write:

```sql
UPDATE inventory SET qty_on_hand = qty_on_hand - qty
 WHERE product_id = ... AND qty_on_hand >= qty;
```

The row lock serialises the writers; EvalPlanQual re-checks the `WHERE` against the committed row. The second client gets `insufficient stock` and its transaction rolls back. **1 order, 1 unit, stock 0, audit −1.**

This is a correctness fix first, but it is also a performance fix: one statement instead of a read plus a write, and no extra round trip.

#### 8. Lock ordering

Both passes sort by `product_id`, so two baskets that share products acquire locks in the same global order. A cycle is impossible. Measured: **0 deadlocks in 1.15M checkouts**.

### 8.3 Physical tuning

#### 9. `inventory.fillfactor = 70`

**Problem:** `inventory` is updated in place on every checkout. At the default 100, an update that does not fit on the page moves the tuple and writes a new index entry (non-HOT). That is extra WAL and extra index maintenance on the hottest table.

**Change:** `ALTER TABLE shop.inventory SET (fillfactor = 70);` plus `VACUUM (FULL, ANALYZE)` to rewrite existing pages.

**Mechanism:** 30% free space per page keeps the new tuple version on the same page. A HOT update skips index maintenance entirely.

**Result:** **391,034 / 391,034 HOT updates = 100%**. WAL per checkout **~920 bytes**.

**Trade-off:** the table is larger on disk (30% reserved space), which is irrelevant for an 8 MB table.

#### 10. Autovacuum tuning

- `inventory.autovacuum_vacuum_scale_factor = 0.02` — vacuum when 2% of rows are dead, not 20%. At ~13k updates/s, dead tuples accumulate within seconds.
- `autovacuum_vacuum_cost_delay = 0`, `cost_limit = 10000` — the table is tiny; let the vacuum finish at full speed instead of trickling behind the writers.
- `inventory.autovacuum_analyze_scale_factor = 0.5` — do not re-analyze constantly. The checkout query is a PK lookup and does not depend on fresh statistics. An earlier `0.01` re-analyzed every ~1,000 changes and **measurably destroyed throughput**; 0.5 fixed it.
- `orders`/`order_item`: vacuum 0.05, analyze 0.1. They are append-only during checkout, but the seed rewrites every total once.

#### 11. WAL sizing

- `max_wal_size = 4GB`, `min_wal_size = 1GB`, `checkpoint_timeout = 15min` — fewer, better-spread checkpoints. Each checkpoint flushes dirty pages and competes with commit fsyncs on a 24 MB/s disk.
- `wal_buffers = 64MB` — `wal_buffers_full` fell from **3,426 to 0**.
- `wal_compression = zstd` — smaller WAL before it hits the disk.
- The 30 s metrics window recorded **0 checkpoints**, so the throughput number is not a checkpoint artifact.

#### 12. `commit_delay = 500`, `commit_siblings = 5`

**Problem:** with `synchronous_commit=on`, every commit waits for its own WAL fsync. On a slow disk that caps throughput at ~3,800 tps.

**Change:** `commit_delay=500` makes a committing backend sleep briefly when enough siblings are committing; one fsync can cover several commits (group commit). `synchronous_commit` stays **on**.

**Result:** **12,737 tps for 60 s with durable commits**. `synchronous_commit=off` was measured at 17,230 / 16,599 / 14,545 tps (~35% faster) but can lose up to ~0.5 s of commits on an OS crash. The shipped configuration keeps durability; the faster knob is documented, not enabled.

**Trade-off:** up to 0.5 ms of added commit latency; p99 is still 8.871 ms.

#### 13. `shared_buffers = 2GB`

The hot working set (inventory, product, customer, the active slice of orders) fits; the database is 735 MB, so 2 GB covers it. Result: **100.000% buffer hit ratio** (11 reads vs 22,012,907 hits) in the controlled window.

`effective_cache_size = 6GB` is a planner hint, not an allocation: it tells the planner how much cache it can expect across PostgreSQL and the OS, making index scans look cheaper. Setting it too low pushes the planner to seq scans.

#### 14. `random_page_cost = 1.1`, `effective_io_concurrency = 200`

The data is on SSD-backed virtual storage; the default 4.0 assumes spinning disks and penalises index scans. 1.1 is the standard SSD setting; `effective_io_concurrency` lets the planner overlap reads. The after plans choose index/bitmap scans as expected; the before plans are seq scans because the indexes do not exist, not because of cost.

#### 15. `jit = off`

JIT compilation pays off on long analytical queries, not on a sub-millisecond checkout that runs millions of times. The compile time would be charged to every short transaction. A one-off large analytical query can enable JIT per session.

#### 16. `track_io_timing = on`, `log_min_duration_statement = 2000ms`

`track_io_timing` makes the read/write/fsync milliseconds visible; without it, the disk bottleneck is invisible. `log_min_duration_statement=2000ms` catches pathological cases without logging every statement and distorting the benchmark.

### 8.4 Neo4j improvements

#### 17. Precompute `strength` and `degree`

The seed lookup originally aggregated every `BOUGHT_WITH` edge on every request: **135,047 dbHits** for 10 rows. The bootstrap and relay compute `sum(count)` and `count(*)` off the request path, store them on `Product`, and index `strength`. The lookup becomes an index scan: **78 dbHits** — **1,731× fewer**. Q2: 135,732 → **5,831** (23× fewer; the `count >= 2` filter and `NOT EXISTS` anti-join cost more than the old build).

**Trade-off:** the build pays the aggregation once; the relay refreshes it after pair-changing batches and every five minutes when idle, so the values trail the edges by at most one refresh interval. Queries never aggregate the edges themselves.

#### 18. The nulls-first fix

Cypher sorts nulls first in `DESC`; the seed picked a product with no edges and returned zero rows. `WHERE p.strength IS NOT NULL` fixed the result and let the index serve the lookup. A correctness fix and a performance fix in one line.

### 8.5 Citus improvements

#### 19. 12 shards instead of 32

32 shards put ~11 tasks per worker on 3 workers for only 1M rows; the coordinator waits on 11 sequential scans per worker. 12 shards = 4 order shards per worker + 1 reference shard: less fan-out, larger scans, same data. The fan-out revenue query: **86.5 ms → 54.8 ms**.

#### 20. Reference table + distribution by `customer_id`

`customer` is replicated to every worker so joins are local. `orders` is distributed by `customer_id` so a customer's orders co-locate and "revenue by customer" is shard-local. The PK becomes `(customer_id, order_id)` because Citus requires the distribution column in every unique constraint.

### 8.6 Data-quality and measurement improvements

- **Basket generator fix.** Uniform random products produced a disconnected graph: almost every pair co-occurred once, so `BOUGHT_WITH` had no signal. The final generator mixes 90% theme-category products with 10% cross-category bridges and 85/15 popular/long-tail. Q2 and Q4 now return rows.
- **Stop Citus before the single-node benchmark.** The first 60 s run after the Citus load was 4,987 tps because Citus was checkpointing to the same disk. Stopping the profile produced 12,737 tps.
- **Clean 1M rows on both sides of the Citus comparison.** The first comparison was unfair: the single node had 1.39M rows (stress leftovers) and the Citus side had 1M. `WHERE order_id <= 1000000` fixed it.
- **RLS on `order_item` and `customer`.** The first version leaked every customer's lines and PII; the policies and `security_invoker` view fixed it, and the smoke test now proves 307 = 307.
- **UTF-8 logs.** PowerShell 5.1's UTF-16/BOM output corrupted the first logs; the scripts now write clean UTF-8.

---

## 9. The measured results

### 9.1 Headline — 60 s sustained, durable commits

| Metric | Value |
|---|---:|
| Throughput | **12,737.323 tps** |
| Transactions | **764,605** |
| Failed | **0 (0.000%)** |
| Average latency | **3.891 ms** |
| Stddev | 1.849 ms |
| Clients / threads | 50 / 8 |
| Duration | 60 s |
| `synchronous_commit` | on |

Progress: 11,783.6 → 12,846.9 → 13,766.3 → 12,621.8 → 13,752.4 → 11,684.6 tps. The dips at the start and end are checkpoint/background I/O; the 60 s average is the headline.

### 9.2 Controlled 30 s window

| Metric | Value |
|---|---:|
| Throughput | **13,035.156 tps** |
| Transactions | **391,034** |
| Failed | **0 (0.000%)** |
| Average latency | **3.836 ms** |
| p50 | **3.579 ms** |
| p95 | **6.359 ms** |
| p99 | **8.871 ms** |
| p99.9 | **14.610 ms** |
| max | **63.600 ms** |
| Cache hit | **100.000%** (11 reads / 22,012,907 hits) |
| HOT updates | **100%** (391,034 / 391,034) |
| WAL | **343 MB** (4,925,378 records, 4,281 FPI) |
| WAL per checkout | **~920 bytes** |
| `wal_buffers_full` | **0** |
| Checkpoints | **0** |
| CPU | **68.4%** of 12 vCPU (8.2 cores) |
| Memory | **3,138 MiB** |
| Deadlocks / rollbacks | **0 / 0** |

### 9.3 Scaling curve

| Clients | Throughput | Latency | Failed |
|---:|---:|---:|---:|
| 10 | 4,630.584 | 2.160 ms | 0 |
| 25 | 9,491.665 | 2.634 ms | 0 |
| 50 | 8,522.760 | 5.867 ms | 0 |
| 100 | 9,399.174 | 10.639 ms | 0 |

The 50 row is from the **continuous** curve, where that point coincided with background vacuum/checkpoint I/O; the isolated 50-client headline is 12,737 tps. The 100-client point shows the knee: beyond it, more concurrency adds queueing, not throughput. The curve is a shape, not four controlled A/B tests.

### 9.4 Citus

| Query (1M orders) | Single node | Distributed (12 shards) | Speed-up |
|---|---:|---:|---:|
| Revenue by customer, Q1 2025 | 97.209 ms | **54.843 ms** | **1.77×** |
| Full-scan count + revenue | 74.010 ms | **49.504 ms** | **1.49×** |

Per-shard: 16.799 ms and 19.211 ms, 12 tasks. Placement: 1 coordinator + 5/5/5 workers.

### 9.5 Neo4j

| Query | Before (dbHits / rows) | After (dbHits / rows) | Improvement |
|---|---:|---:|---:|
| Q1 one-hop | 135,047 / 10 | **78 / 10** | **1,731× fewer** |
| Q2 two-hop | 135,732 / 2 | **5,831 / 2** | **23× fewer** |
| Q4 shortest path | 113 / 1 | 140 / 1 | still cheap |

Graph at the bootstrap watermark: 130,109 nodes / 216,597 edges.

### 9.6 Query before/after

| Query | Before | After | Speed-up |
|---|---:|---:|---:|
| Q1 customer recent orders | 66.366 ms | **0.404 ms** | **164×** |
| Q2 tag containment | 19.795 ms | **7.195 ms** | **2.75×** |
| Q3 product sales history | 94.795 ms | **0.500 ms** | **190×** |

### 9.7 Final state

- **1,000,002 orders** (the seeded 1M + two smoke-test checkouts).
- **2,912,376 order lines**.
- **299,954 reviews** (300k attempts, duplicates removed by the unique constraint).
- **735 MB** database.
- **98,935 products** in the sales matview.
- Graph bootstrap: **130,109 nodes**; the relay appends orders placed after the 20k cutoff.

---

## 10. How to reproduce every number

| Number | Command | Evidence file |
|---|---|---|
| Schema + 1M orders | `scripts/load.ps1` | console |
| Q1/Q2/Q3 before/after | `scripts/perf.ps1` | `perf/results/before.txt`, `after.txt` |
| Naive vs fixed oversell | `scripts/concurrency.ps1` | `perf/results/concurrency.txt` |
| 60 s throughput | `scripts/stress.ps1` | `perf/results/stress.txt` |
| p50/p95/p99, cache, HOT, WAL, CPU | `scripts/metrics.ps1` | `perf/results/metrics.txt` |
| Scaling curve | `scripts/scale.ps1` | `perf/results/scale.txt` |
| Graph projection + 7 queries | `scripts/neo4j.ps1` | `nosql/results.txt` |
| Graph PROFILE | `scripts/neo4j.ps1` | `nosql/metrics.txt` |
| Citus comparison | `scripts/citus.ps1` | `perf/results/citus_*.txt` |
| RLS / inheritance / views | `psql -f sql/08_smoke_test.sql` | `perf/results/smoke.txt` |
| Disk ceiling | `dd if=/dev/zero of=... bs=1M count=512 conv=fsync` | session log / README |

Every script has a bash twin (`*.sh`) for Linux/macOS. The SQL and Cypher are shared; only the driver differs.

---

## 11. How to read the numbers (traps)

1. **Cold cache vs warm cache.** The first run after a restart reads from disk. The README numbers are warm-cache runs. If you rerun immediately after `docker compose up`, you will see higher times; that is cache state, not a regression.
2. **Planning time vs execution time.** `EXPLAIN` reports both. The 0.404 ms Q1 is execution time; planning is 0.612 ms. For a one-off query, planning can dominate; for a hot loop, the plan is cached.
3. **`loops=3` and parallel workers.** In a parallel plan, each worker's `actual time` is per loop. Do not add the worker times as if they were sequential. The `Gather`/`Gather Merge` node is the total.
4. **`Buffers: shared hit` vs `read`.** A hit is a page found in `shared_buffers`; a read is a page fetched from disk. A 100% hit ratio after warmup does not mean the first run was fast.
5. **Cumulative vs windowed counters.** `pg_stat_*` counters include the seed and every earlier run. The 30 s window resets them first. Do not quote a cumulative ratio as if it were the workload's ratio.
6. **`idx_scan = 0` ≠ useless.** `order_item_pkey`, `review_once_uk`, `product_sku_uk`, `customer_email_uk`, `category_name_uk`, `mv_product_sales_uk` all show 0 scans because they are **constraint-backed**. They enforce primary keys and uniqueness; dropping them would break correctness.
7. **The scaling curve is not four A/B tests.** It is one continuous session; each point inherits the rows written by the previous one. The 50-client point coincided with vacuum/checkpoint I/O; the isolated 50-client headline is the 12,737 tps run. Label the source of every row.
8. **Citus shares the hardware.** All workers run on the same 12 cores and the same 24 MB/s disk. The 1.5–1.8× gain is a shared-hardware result; on separate hosts, the full-scan gain would be larger.
9. **The graph is a slice.** 20,000 orders, not 1M. It is a recommendation demo, not a warehouse copy. Do not compare its node count to the database row count.
10. **Neo4j money is `Float`.** Q5 shows `578836.6699999999`; PostgreSQL `numeric` would show `578836.67`. For real money, store integer cents or a decimal string.
11. **Q4 is nondeterministic.** `WITH a, b LIMIT 1` has no `ORDER BY`, so the chosen pair can vary. The path is valid; the exact endpoints may differ between runs.
12. **Q7 shows duplicate names.** The query groups by the `Customer` node, not by name; the seed generates duplicate names. The aggregation is correct; return `customer_id` to disambiguate.
13. **Index sizes depend on table state.** The live clean baseline shows `order_item_pkey` at 114 MB and `idx_order_item_product` at 22 MB. The older `perf/results/metrics.txt` capture shows `order_item_pkey` at 126 MB, from a different table/bloat state. Quote the source with the number.
14. **One documentation inconsistency to know.** `DECISIONS.md` D53 says `idx_order_item_product` costs 126 MB; the live catalog shows **22 MB**, and 126 MB is `order_item_pkey`'s size in the metrics run. The product index's real cost is 3 index inserts per basket and ~22 MB.
15. **Q4's dbHits are not an optimisation claim.** 113 before and 140 after are both tiny; the after plan adds one index lookup for the seed. `LIMIT 1` has no `ORDER BY`, so the chosen pair — and its exact cost — can vary between runs.
16. **The 0.896 ms per CALL is not CPU time.** It is server-side wall time including lock and WAL waits. The client-observed latency is 3.891 ms. The difference is queueing and round trips. Use Little's Law to reconcile.
17. **`synchronous_commit=off` is not the shipped config.** It is ~35% faster but can lose up to ~0.5 s of commits on an OS crash. The headline keeps durable commits.
18. **The benchmark is one-line baskets.** The seed's average is three lines, so the tps is an upper bound for basket-heavy traffic. It is a hot-path microbenchmark, not a model of the average customer.
19. **RLS is outside the benchmark.** pgbench runs as the owner/superuser, which bypasses RLS. The policy cost is a cached PK probe per line for `app_write`; it is not in the 12.7k tps.
20. **The graph has no dual writes.** It is a derived read model fed by the Postgres outbox. The relay applies committed changes within a second or two; if the graph is lost, the bootstrap rebuilds it.

---

## 12. Defense cheat sheet

### 12.1 The one-line answers

| Question | Answer |
|---|---|
| Why PostgreSQL? | System of record: ACID, constraints, `numeric`, RLS, mature SQL. |
| Why Neo4j? | Traversal: co-purchase, hierarchy, shortest path. Q2 is a pattern, not a recursive CTE. |
| Why Citus? | Distribution mechanics: reference table + shard key + 12 shards. It proves the design, not linear scale-out. |
| What is the critical operation? | `sp_place_order`: atomic checkout, conditional stock update, no oversell. |
| What anomaly does it prevent? | Lost update / oversell; also partial checkout and deadlock. |
| What is the bottleneck? | The 24 MB/s virtual disk; WAL fsync dominates. CPU is 68.4%, cache is 100%. |
| What did you improve? | Indexes (164×/2.75×/190×), procedure reshape, fillfactor/HOT, WAL/commit batching, graph precompute (1,731×), 12 Citus shards. |
| How do you know? | Before/after `EXPLAIN`, pgbench, `pg_stat_*`, `PROFILE`, `dd`, cgroup. Every number has a file. |
| What is the biggest limitation? | One laptop, one 24 MB/s disk, no replication; the graph is a 20k-order slice; RLS is outside the benchmark. |

### 12.2 The ten numbers

1. **12,737 tps** — 60 s, 50 clients, durable commits, 0 failed.
2. **3.891 ms** average; **p99 8.871 ms**; p99.9 14.610 ms.
3. **100%** cache hit; **100%** HOT updates.
4. **~920 bytes** WAL per checkout; **343 MB** WAL in 30 s.
5. **68.4%** CPU (8.2 of 12 cores); **3,138 MiB** memory.
6. **24.2–24.5 MB/s** disk ceiling.
7. Q1 **164×**, Q2 **2.75×**, Q3 **190×**.
8. Neo4j **1,731×** fewer dbHits for Q1 (135,047 → 78).
9. Citus **1.77×** (97.209 → 54.843 ms) and **1.49×** (74.010 → 49.504 ms).
10. **1,000,002 orders**, **2,912,376 lines**, **735 MB** database.

### 12.3 The five traps

1. **"Why not just add more indexes?"** Every index costs a write on the hot path. `orders(ordered_at)` was measured and dropped. The constraint indexes are not removable.
2. **"Why is 50 clients not 12,737 tps in the scale curve?"** The curve is one continuous session with background I/O; the headline is an isolated run. Label the source.
3. **"Why is Citus only 1.77×?"** All workers share the same 12 cores and 24 MB/s disk. Distribution adds capacity, not free latency.
4. **"Why is the graph not the system of record?"** No multi-table ACID transactions, no CHECK/FK/RLS, money as Float. It is a derived read model.
5. **"Why is the benchmark not the average basket?"** It is a one-line hot-path microbenchmark; the seed average is three lines, so 12.7k tps is an upper bound. Say it before the examiner does.

---

## 13. Glossary

| Term | Meaning |
|---|---|
| **3NF** | Third normal form: no transitive dependency between non-key columns. |
| **ACID** | Atomicity, Consistency, Isolation, Durability. |
| **B-tree** | Balanced tree index; equality, range, and ordered scans. |
| **Bitmap heap scan** | Index produces a bitmap of matching pages, then fetches them in physical order; good for medium-selectivity predicates. |
| **Checkpoint** | Flushes dirty pages to disk and records a WAL position; frequent checkpoints compete with commit I/O. |
| **Citus** | PostgreSQL extension that shards tables across workers behind a coordinator. |
| **Composite type** | A user-defined type bundling fields; used here for `address_t`. |
| **dbHits** | Neo4j page-cache accesses; the graph analogue of `BUFFERS`. |
| **Distribution column** | The column Citus hashes to place rows on shards; here `customer_id`. |
| **EvalPlanQual** | PostgreSQL's re-check of a row after a concurrent update at READ COMMITTED. |
| **Fillfactor** | Percentage of each page filled on insert; the rest is free space for HOT updates. |
| **GIN** | Generalized Inverted Index; posting lists per element, used for arrays/JSONB/full-text. |
| **Group commit** | Batching several commits behind one fsync; `commit_delay` enables it. |
| **HOT** | Heap-Only Tuple: an update that stays on the same page and skips index maintenance. |
| **Isolation level** | How concurrent transactions see each other; PostgreSQL default is READ COMMITTED. |
| **Little's Law** | `concurrency = throughput × latency`; a sanity check for benchmark numbers. |
| **Materialized view** | A stored query result; fast reads, stale until refreshed. |
| **MVCC** | Multi-Version Concurrency Control; readers do not block writers. |
| **pgbench** | PostgreSQL's built-in benchmarking tool; can run custom scripts. |
| **`pg_stat_statements`** | Extension that aggregates per-statement calls, rows, and time. |
| **`PROFILE`** | Neo4j's execute-and-report plan operator; reports dbHits and rows. |
| **Reference table** | A Citus table replicated to every worker; used for small, frequently joined tables. |
| **RLS** | Row-Level Security: policies that filter rows by the current role/session. |
| **Shard** | A horizontal partition of a distributed table. |
| **Snapshot** | A copied value that preserves history (`unit_price`, `ship_address`). |
| **WAL** | Write-Ahead Log; every change is logged before the data page is written. |
| **Write amplification** | Extra writes caused by indexes, WAL, and non-HOT updates. |

---

## Appendix — the whole system in one screen

```
PostgreSQL (truth)
  9 tables + 2 inheritance children + 1 matview
  3NF + constraints + composite type + array + inheritance
  functions + trigger + atomic checkout + views + RLS
        │
        ├── Neo4j (traversal): bootstrap 20k orders → 130,109 nodes / 216,597 edges
        │     outbox + relay keeps it current; strength precomputed; 7 queries
        │     Q1 135,047 → 78 dbHits
        │
        ├── Citus (distribution): customer reference + orders by customer_id
        │     12 shards, 1M rows, 1.77× / 1.49× on shared hardware
        │
        └── Performance study
              before/after EXPLAIN: 164× / 2.75× / 190×
              60 s: 12,737 tps, 0 failed, 3.891 ms, p99 8.871 ms
              30 s: 100% cache, 100% HOT, 920 B WAL/txn, 68.4% CPU
              bottleneck: 24 MB/s disk, WAL fsync
```
