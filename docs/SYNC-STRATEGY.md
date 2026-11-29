# Postgres → Neo4j: incremental projection, not CSV sync

**TL;DR.** The graph is projected from Postgres, not exported from it. One
compact **change event** is written per business fact (one order = one event
with its lines), and a relay replays those events into Neo4j in batches with
`UNWIND` + `MERGE`, keeping the replay watermark inside Neo4j. The initial load
is a one-time snapshot; after that the pipeline moves kilobytes per change
instead of the whole database.

This is the implemented design for the current project (≈1M rows).
`sync/sql/01_change_log.sql` and `sync/src/` are the working code. §8 sketches
the scale-out path if the data ever outgrows one box; the pipeline contract
does not change.

---

## 1. Why the old export was the bottleneck

The removed `sql/07_export_neo4j.sql` was a **snapshot**:

- It was `O(N)` in the database size, not in what changed. Re-running it to pick
  up one new order re-read every customer, product and order in the slice.
- It had no deletes, no ordering and no replay. A cancelled order, a renamed
  product or a changed price was invisible unless the whole graph was rebuilt.
- The export, the `docker compose cp`, and the `LOAD CSV` + `MERGE` were three
  manual steps. At 1M rows the CSV is already hundreds of MB and the import
  takes minutes; at 10M it is a chore nobody wants to run on every change.
- `model.cypher` started with `MATCH (n) DETACH DELETE n`. Every refresh threw
  the graph away and rebuilt it, so the page cache and indexes were cold again.

CSV is fine for the **first** load. It was the wrong mechanism for the **steady
state**, because the steady state is a stream of small deltas.

## 2. The reframe

Neo4j is not a second database that must mirror Postgres. It is a **derived
read model** — a materialised view of the relationships the recommendation
queries traverse.

- **Postgres is the source of truth.** All writes go there, in one transaction.
- **Neo4j is one-way, asynchronous and rebuildable.** Nothing writes to Neo4j
  except the projection.
- **Sync the delta, not the table.** An order with 5 lines is one event and
  ~10 edge updates, not 6 row images or a 1M-row export.
- **Project only what the queries need.** At 1M, keep the full graph. If it
  ever outgrows one box, project active customers only and keep the catalog
  graph separate (see §8).

The question "how do I keep them in sync?" becomes "how do I apply a small,
ordered, idempotent stream of graph deltas?" That is a much smaller problem.

## 3. Why not the obvious alternatives

| Option | Why it fails here |
|---|---|
| Dual write from the application (write PG, then Neo4j) | No atomicity across engines. One side succeeds, the other fails, and there is no retry or ordering. Drift is guaranteed. |
| Trigger → HTTP call to Neo4j | Checkout now waits on Neo4j. A slow graph or a network blip aborts orders. No backpressure, no replay. |
| `LISTEN/NOTIFY` | Payload is small, notifications are lost when no one is listening, and there is no replay after a restart. Fine for cache invalidation, not for sync. |
| Poll `updated_at > last` | Misses hard deletes, needs an index on every table, and races with long transactions. |
| Kafka + Debezium + Neo4j sink | The correct answer at a much larger scale, but three extra services and a connector to defend for a 1M-row capstone. It is the scale-out path in §8, not the starting point. |
| `neo4j-admin import` on every refresh | Fast, but offline and full-rebuild. Same `O(N)` problem. Use it once for the bootstrap. |

## 4. The design for this project

```mermaid
flowchart LR
    subgraph PG["PostgreSQL — source of truth"]
        T["shop.customer / product / category / orders / order_item / review"]
        L[("sync.change_log")]
        T -- "trigger at commit" --> L
    end
    L -- "seq > watermark, batch" --> R["relay (small script)"]
    R -- "UNWIND + MERGE, one transaction" --> N[("Neo4j — derived graph")]
    N -- "last_seq" --> R
```

Three pieces:

1. **`sync.change_log`** — an append-only table in Postgres. One row per
   business change, with a minimal JSON payload.
2. **Triggers** — write the log row in the same transaction as the business
   write. The order trigger is **deferred to commit**, so it can see the order
   lines that `sp_place_order` inserts after the order row.
3. **A relay** — reads `seq > watermark` in batches, applies the batch to Neo4j
   in one transaction, and advances the watermark in that same transaction.
   Crash before commit → replay. Crash after commit → watermark already moved.

No Kafka, no connector, no extra server. The relay is ~100 lines and can be a
Node script, a Python script or a PowerShell loop around `psql`/`cypher-shell`.

### 4.1 Change log

```sql
CREATE SCHEMA IF NOT EXISTS sync;

CREATE TABLE sync.change_log (
    seq        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity     text        NOT NULL,          -- customer, product, category, order, review
    op         char(1)     NOT NULL CHECK (op IN ('I','U','D')),
    entity_key text        NOT NULL,          -- e.g. 'order:123'
    payload    jsonb       NOT NULL,          -- minimal projection, not the whole row
    created_at timestamptz NOT NULL DEFAULT now()
);
-- The primary key already indexes seq; no second index is needed.
```

The log is pruned after the watermark advances:

```sql
DELETE FROM sync.change_log WHERE seq <= $last_applied_seq;
```

At 1M rows the whole log is a few hundred MB if never pruned; pruning keeps it
at the size of the in-flight window (typically a few MB).

### 4.2 Generic trigger for the simple tables

One function, one trigger per table, explicit column list so email/phone never
leave Postgres:

```sql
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

    -- TG_ARGV[0] is the key column; the rest are the columns to project.
    FOR i IN 1 .. coalesce(array_length(TG_ARGV, 1), 1) - 1 LOOP
        v_payload := v_payload || jsonb_build_object(TG_ARGV[i], v_row -> TG_ARGV[i]);
    END LOOP;

    INSERT INTO sync.change_log (entity, op, entity_key, payload)
    VALUES (TG_TABLE_NAME, left(TG_OP, 1), TG_TABLE_NAME || ':' || v_key, v_payload);

    RETURN NULL;
END;
$$;

CREATE TRIGGER customer_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.customer
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'customer_id', 'full_name', 'ship_address', 'is_active');

CREATE TRIGGER product_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.product
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'product_id', 'sku', 'name', 'category_id', 'price', 'is_active');

CREATE TRIGGER category_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.category
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'category_id', 'name', 'parent_id');

CREATE TRIGGER review_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.review
FOR EACH ROW EXECUTE FUNCTION sync.log_row(
    'review_id', 'product_id', 'customer_id', 'rating');
```

`to_jsonb(NEW)` turns the composite `ship_address` into
`{"street": "...", "city": "..."}`, so the consumer can read
`row.ship_address.city` directly.

### 4.3 The order trigger: one event with the basket

The order row is inserted **before** its lines, so a normal row trigger would
see an empty basket. A `CONSTRAINT TRIGGER ... DEFERRABLE INITIALLY DEFERRED`
fires at commit, after `sp_place_order` has inserted `order_item` — still
inside the same transaction, so the event and the order commit atomically.

```sql
CREATE OR REPLACE FUNCTION sync.log_order() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_items jsonb;
    v_delta int := 0;
BEGIN
    IF TG_OP = 'DELETE' THEN
        INSERT INTO sync.change_log (entity, op, entity_key, payload)
        VALUES ('order', 'D', 'order:' || OLD.order_id,
                jsonb_build_object('order_id', OLD.order_id));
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

CREATE CONSTRAINT TRIGGER orders_sync
AFTER INSERT OR UPDATE OR DELETE ON shop.orders
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION sync.log_order();
```

**Why this is the clever bit.** The event carries the **basket**, so the
consumer can maintain `BOUGHT_WITH` incrementally. For an order with *k* lines
the event is one row and the graph work is `k(k-1)/2` pair increments — not a
recomputation over all orders. This is what makes the sync `O(changes)` instead
of `O(database)`.

### 4.4 Event shape

```json
{
  "order_id": 1042,
  "customer_id": 42,
  "status": "paid",
  "ordered_at": "2026-11-29T10:15:00+00:00",
  "total": 129.90,
  "items": [
    {"product_id": 7, "qty": 1, "unit_price": 49.95},
    {"product_id": 9, "qty": 2, "unit_price": 39.975}
  ],
  "pair_delta": 1
}
```

One row, about 300 bytes. The old export for the same fact re-reads the whole
customer/product/order slice.

### 4.5 Relay loop

The watermark is a `:SyncState` node in Neo4j, updated in the **same
transaction** as the graph writes. That is the crash-safety trick: there is no
window where the graph is updated but the watermark is not, or vice versa. No
2PC, no distributed transaction.

```js
// sync/src/relay.ts — illustrative; the real file adds backoff and aggregates
const BATCH = 2000;

async function tick() {
  const from = await readWatermark();               // :SyncState.last_seq, 0 if absent
  const { rows } = await pg.query(
    `SELECT seq, entity, op, payload
       FROM sync.change_log
      WHERE seq > $1
      ORDER BY seq
      LIMIT $2`, [from, BATCH]);

  if (rows.length === 0) return;

  // Flatten the payload; pg returns bigint seq as a string, Cypher needs a number.
  const events = rows.map(r => ({
    ...r.payload, entity: r.entity, op: r.op, seq: Number(r.seq)
  }));

  await neo4j.executeWrite(async tx => {
    // Fixed dependency order: category -> product -> customer -> order -> review.
    for (const entity of ['category', 'product', 'customer', 'order', 'review']) {
      const group = events.filter(r => r.entity === entity);
      if (group.length) await tx.run(CYPHER[entity], { rows: group });
    }
    await tx.run(
      `MERGE (s:SyncState {name:'ecommerce'})
       SET s.last_seq = $seq, s.updated_at = datetime()`,
      { seq: events.at(-1).seq });
  });

  // Only after the Neo4j commit; replay is idempotent if this is missed.
  await pg.query(`DELETE FROM sync.change_log WHERE seq <= $1`, [events.at(-1).seq]);
}
```

`Number(...)` because `pg` returns `bigint` as a string. The seq fits in a JS
number at this scale.

### 4.6 Cypher: idempotent apply

Every node write is `MERGE` on the constrained id, so replaying a batch does
not duplicate nodes or edges. The additive `BOUGHT_WITH` counts need one extra
guard: the order node stores `synced_seq`, and the whole order event (order,
`PLACED`, `CONTAINS`, pair deltas) is skipped if that event was already applied.

```cypher
// order
UNWIND $rows AS row
MERGE (o:Order {order_id: row.order_id})
ON CREATE SET o.synced_seq = -1
WITH o, row
WHERE row.seq > coalesce(o.synced_seq, -1)
SET o.status = row.status,
    o.ordered_at = datetime(row.ordered_at),
    o.total = toFloat(row.total),
    o.synced_seq = row.seq
// if the order was reassigned, drop the old PLACED edge
WITH o, row
OPTIONAL MATCH (old:Customer)-[oldPlaced:PLACED]->(o)
WHERE old.customer_id <> row.customer_id
WITH o, row, collect(oldPlaced) AS stale
FOREACH (edge IN stale | DELETE edge)
WITH o, row
MERGE (c:Customer {customer_id: row.customer_id})
MERGE (c)-[:PLACED]->(o)
WITH o, row
UNWIND row.items AS item
MATCH (p:Product {product_id: item.product_id})
MERGE (o)-[r:CONTAINS]->(p)
SET r.qty = item.qty, r.unit_price = toFloat(item.unit_price)
WITH o, row, collect(item) AS items
WHERE row.pair_delta <> 0 AND size(items) >= 2
UNWIND range(0, size(items) - 2) AS i
UNWIND range(i + 1, size(items) - 1) AS j
WITH row, items[i] AS a, items[j] AS b
MATCH (pa:Product {product_id: a.product_id})
MATCH (pb:Product {product_id: b.product_id})
MERGE (pa)-[r:BOUGHT_WITH]->(pb)
ON CREATE SET r.count = row.pair_delta
ON MATCH SET r.count = r.count + row.pair_delta
MERGE (pb)-[r2:BOUGHT_WITH]->(pa)
ON CREATE SET r2.count = row.pair_delta
ON MATCH SET r2.count = r2.count + row.pair_delta;
```

```cypher
// product — replace the category edge, do not accumulate stale ones
UNWIND $rows AS row
MERGE (p:Product {product_id: row.product_id})
SET p.sku = row.sku, p.name = row.name,
    p.price = toFloat(row.price), p.is_active = row.is_active
WITH p, row
OPTIONAL MATCH (p)-[old:IN_CATEGORY]->()
WITH p, row, collect(old) AS olds
FOREACH (o IN olds | DELETE o)
WITH p, row
MATCH (c:Category {category_id: row.category_id})
MERGE (p)-[:IN_CATEGORY]->(c);
```

```cypher
// category — same replace-the-parent pattern
UNWIND $rows AS row
MERGE (c:Category {category_id: row.category_id})
SET c.name = row.name
WITH c, row
OPTIONAL MATCH (c)-[old:CHILD_OF]->()
WITH c, row, collect(old) AS olds
FOREACH (o IN olds | DELETE o)
WITH c, row
WHERE row.parent_id IS NOT NULL
MATCH (parent:Category {category_id: row.parent_id})
MERGE (c)-[:CHILD_OF]->(parent);
```

```cypher
// customer
UNWIND $rows AS row
MERGE (c:Customer {customer_id: row.customer_id})
SET c.name = row.full_name,
    c.city = coalesce(row.city, row.ship_address.city),
    c.is_active = row.is_active;

// review — review_id is the identity; the edge is keyed by (customer, product).
// Remove the old edge first so a corrected review does not leave a stale one.
UNWIND $rows AS row
OPTIONAL MATCH ()-[old:REVIEWED {review_id: row.review_id}]->()
WITH row, collect(old) AS stale
FOREACH (edge IN stale | DELETE edge)
WITH row
MATCH (c:Customer {customer_id: row.customer_id})
MATCH (p:Product {product_id: row.product_id})
MERGE (c)-[r:REVIEWED]->(p)
SET r.rating = row.rating, r.review_id = row.review_id;
```

Deletes are separate queries: `DETACH DELETE` the node for `product`,
`customer`, `category` and `order`; `DELETE` the `REVIEWED` edge for a review.
For an order, a `BEFORE DELETE` trigger captures the basket before the FK
cascade removes `order_item`, so the delete event carries its items and the
relay decrements both directions of every pair before removing the order. A
soft delete (`status='cancelled'`) is still the normal path and emits
`pair_delta = -1`; a hard delete emits `-1` only when the order was still
contributing pairs.

## 5. The initial load (a driver-side snapshot, no CSV)

The implementation does **not** write CSVs at all. `sync/src/bootstrap.ts`
reads Postgres with `pg` and writes through the Neo4j driver:

1. Wait until `shop.orders` is non-empty. The 1M-order seed commits in one
   transaction and `COPY` fires no triggers, so bootstrapping before that
   commit would capture a partial database.
2. `ALTER TABLE ... DISABLE TRIGGER USER` on the five source tables, then
   `TRUNCATE sync.change_log RESTART IDENTITY`. Otherwise the snapshot's reads
   are fine, but a concurrent write would be logged twice.
3. Load categories, products, customers, orders + lines, reviews, then the
   `BOUGHT_WITH` pairs, in batched `UNWIND` queries. `RESET_GRAPH` clears the
   previous projection in 10,000-node batches so a 100k-node graph does not
   exceed Neo4j's transaction memory limit.
4. Re-enable the triggers, set `:SyncState.last_seq = 0`, and start the relay.

The order/review window is controlled by `BOOTSTRAP_ORDER_CUTOFF` and
`BOOTSTRAP_REVIEW_CUTOFF` (default 20,000); all products, customers and
categories are loaded so later orders can always link. For a production
bootstrap without downtime, create the logical slot before the snapshot,
record the snapshot's LSN, import, then start the consumer at that LSN — that
is the standard snapshot + CDC pattern.

## 6. Correctness notes

- **Ordering.** The log is ordered by `seq`. Within an entity, events apply in
  order. Across entities, the FK graph guarantees category → product and
  customer → order, so the relay's fixed group order is safe.
- **Idempotency.** Node writes are `MERGE` + `SET`, naturally idempotent. The
  additive pair counts are guarded by `Order.synced_seq`. A replayed batch
  changes nothing.
- **Commit-order caveat.** `seq` is assigned at insert, not at commit. A long
  transaction can get a low `seq` and commit after a higher one. At 1M with
  short transactions this is negligible; for strict correctness, store
  `pg_current_xact_id()` and only advance the watermark below
  `pg_snapshot_xmin(pg_current_snapshot())`. Logical decoding solves this for
  free in §8.
- **Deletes.** Triggers log `op='D'` with the old row. Neo4j has no cascading
  foreign keys; the consumer must delete the node and its edges explicitly.
- **Aggregates.** `Product.strength` / `degree` are derived from the
  `BOUGHT_WITH` edges. `sync/src/aggregates.ts` recomputes them after a pair
  change (throttled) and every five minutes when idle, never on the request
  path:
  ```cypher
  MATCH (p:Product)-[b:BOUGHT_WITH]->()
  WHERE b.count >= 2
  WITH p, sum(b.count) AS strength, count(*) AS degree
  SET p.strength = strength, p.degree = degree;
  ```
- **The `>= 2` rule.** The bootstrap only creates pairs seen at least twice.
  The incremental stream also sees pairs once, so `count = 1` edges are kept:
  they are the accumulator that lets a second co-purchase reach 2. Queries
  filter `WHERE b.count >= 2`; only non-positive edges (fully cancelled
  orders) are pruned. Do not delete count-1 edges, or a pair seen once now and
  once later never reaches the threshold.

## 7. Reconciliation

Drift is inevitable; detect it cheaply instead of assuming it away.

```sql
-- Postgres: distinct pairs with frequency >= 2
SELECT count(*) FROM (
  SELECT a.product_id AS p1, b.product_id AS p2
    FROM shop.order_item a
    JOIN shop.order_item b
      ON a.order_id = b.order_id AND a.product_id < b.product_id
   GROUP BY 1, 2
  HAVING count(*) >= 2
) t;
```

```cypher
// Neo4j: the same number, counting one direction per pair
MATCH ()-[b:BOUGHT_WITH]->()
WHERE b.count >= 2
RETURN count(b) / 2 AS pairs;
```

Also compare `count(*)` per label and `sum(b.count)` per product. A mismatch
triggers a targeted repair (replay the affected orders) or a full rebuild. At
1M a full rebuild is still allowed; at a much larger size it is the last resort.

Hard-deleting an order is handled: a `BEFORE DELETE` trigger snapshots the
basket before the cascade, and the delete event carries `items` plus
`pair_delta` (`-1` if the order was contributing pairs, `0` if it was already
cancelled/refunded). The relay decrements both directions and then removes the
order. The order's existence is the idempotency guard: a replay finds no
`Order` and cannot decrement twice. A soft delete (`status='cancelled'`) is
still preferred in normal operation because it preserves history.

## 8. If it ever outgrows one box

The sink contract — batch of `{seq, entity, op, payload}` → idempotent Cypher —
does not change. Only the source does.

| At 1M (this project) | At 1B+ (if ever needed) |
|---|---|
| `sync.change_log` + triggers | Postgres logical decoding (`wal_level=logical`, publication, slot) |
| Relay polls the table every second | Debezium → Kafka → Neo4j sink, or a custom pgoutput consumer |
| One relay, one Neo4j | Partition by `customer_id` / `product_id`; one writer per key |
| Keep all customers and orders | Project active customers only; keep the catalog graph separate |
| All `BOUGHT_WITH` pairs | Top-K per product + count threshold; prune the tail |
| `MERGE` per batch | Same, plus `CALL {} IN TRANSACTIONS` for large backfills |

Two scale levers worth stating explicitly:

1. **Project, don't mirror.** Even at a billion users, you do not need a
   billion `Customer` nodes. Only users with graph-relevant activity (orders,
   reviews) need to be in the graph; the rest stay in Postgres. The
   recommendation queries mostly traverse `Product`/`Category`/`BOUGHT_WITH`,
   which is a catalog-sized graph, not a customer-sized one.
2. **Prune the derived edges.** Co-purchase edges grow as `k²` per order. Keep
   the top-K strongest neighbours per product and a recency window; do not
   materialise every pair ever seen.

## 9. What to measure

| Metric | Why |
|---|---|
| `max(seq) - last_seq` | Backlog in events, not bytes |
| `now() - max(created_at)` of applied events | End-to-end lag (p50/p99) |
| Batch duration / events per second | Relay throughput |
| Replay count | Idempotency actually exercised |
| Graph count vs. Postgres count | Drift |
| Checkout latency before/after the deferred trigger | The trigger's cost |

At 1M rows, a one-second poll gives a lag of ~1–2 seconds. That is more than
enough for recommendations and far better than a manual CSV rebuild.

The implemented relay logs `applied N events, watermark=S` per batch and
`product strength/degree refreshed` per aggregate pass, so the watermark and
the refresh cadence are visible in `docker compose logs -f sync`.

## 10. Defense answers

**"Why not just export CSV faster?"**
Because the cost is `O(N)` per refresh. The graph changes by a few rows per
second; shipping 1M rows to apply 10 changes is the bottleneck, not the CSV
parser.

**"Why not write to both databases from the application?"**
No atomic commit across Postgres and Neo4j. The outbox/log makes the database
transaction the atomic unit; the graph catches up asynchronously.

**"Why a table instead of Kafka?"**
At 1M rows a table plus a one-second poll is one moving part and is fully
transactional with the business write. Kafka buys partitioned replay and
backpressure at a much larger scale; the consumer contract is the same, so it
is an upgrade, not a rewrite.

**"How do you know the graph is correct?"**
The watermark is committed with the graph writes, so a crash replays rather
than loses. `MERGE` + `Order.synced_seq` make replay idempotent. The nightly
count reconciliation catches drift.

**"What happens when Neo4j is down?"**
Checkout keeps working; the log grows. The relay resumes from the watermark
when Neo4j returns. That is the backpressure the synchronous trigger → HTTP
design does not have.

---

*This document describes the shipped pipeline. `07_export_neo4j.sql` and the
CSV import directory are gone; `nosql/model.cypher` is schema-only; the
bootstrap and the relay live in `sync/` and are wired into `docker-compose.yml`
as the `sync` service.*
