# Component B — Neo4j Recommendation Graph

### A complete walkthrough of `nosql/`, the incremental projection that feeds it, and the seven traversal queries

> This document teaches the *why* behind the graph model, the `BOUGHT_WITH` derivation, the seven queries and the `PROFILE` optimisation. Every number comes from `nosql/results.txt` and `nosql/metrics.txt`.
>
> Companion: [`SQL-WALKTHROUGH.md`](SQL-WALKTHROUGH.md) for the relational core.

---

## Contents

1. [The mental model](#1-the-mental-model)
2. [Why a graph at all?](#2-why-a-graph-at-all)
3. [The data flow](#3-the-data-flow)
4. [The graph model](#4-the-graph-model)
5. [The projection, line by line](#5-the-projection-line-by-line)
6. [The seven queries](#6-the-seven-queries)
7. [The optimisation that mattered](#7-the-optimisation-that-mattered)
8. [Indexes and constraints](#8-indexes-and-constraints)
9. [Graph vs SQL: the honest comparison](#9-graph-vs-sql-the-honest-comparison)
10. [How to run and prove it](#10-how-to-run-and-prove-it)
11. [Ten sentences to remember](#11-ten-sentences-to-remember)
12. [Likely defense questions](#12-likely-defense-questions)
13. [Numbers check and caveats](#13-numbers-check-and-caveats)

---

## 1. The mental model

**PostgreSQL is the system of record. Neo4j is a derived, rebuildable projection that starts from the first 20,000 orders and then follows the change log.**

The graph is not a second source of truth. It exists for one job: **traversal**. The recommendation query — "products bought with the products bought with this one" — is a two-hop path with propagated weights. In a graph it is a pattern; in SQL it is a self-join over three million order lines plus a recursive CTE, a depth limit and a cycle guard.

The graph holds:

- **130,109 nodes** — 100,000 products, 20,000 orders, 10,000 customers, 108 categories, one `SyncState` marker.
- **216,597 relationships** — 100,000 `IN_CATEGORY`, 58,203 `CONTAINS`, 20,000 `PLACED`, 20,000 `REVIEWED`, 18,298 `BOUGHT_WITH`, 96 `CHILD_OF`.

That is small enough to rebuild in seconds, large enough for real multi-hop traversals. It is a **recommendation slice**, not a copy of the 1M-row warehouse. Orders placed after the bootstrap are appended by the relay, so the slice grows without a re-export.

---

## 2. Why a graph at all?

### 2.1 The query that justifies it

Q2 is the reason the graph exists:

> "Starting from the product with the strongest co-purchase signal, find products two hops away, excluding direct neighbours, scored by the product of the edge weights, with a count of how many paths reach each one."

In Cypher:

```cypher
MATCH (p)-[b1:BOUGHT_WITH]->(mid:Product)-[b2:BOUGHT_WITH]->(rec:Product)
WHERE rec <> p
  AND NOT (p)-[:BOUGHT_WITH]->(rec)
WITH p, rec, sum(b1.count * b2.count) AS score, count(*) AS paths
ORDER BY score DESC
LIMIT 10
```

In SQL it would be a self-join over `order_item` to find co-occurrences, a recursive CTE to extend the path, a `NOT EXISTS` to exclude direct neighbours, a cycle guard, and a grouping to propagate the weights. The query grows with every hop, and the planner has no native notion of "follow this edge".

The graph makes the **edge the unit of storage and the traversal the unit of query**. That is the whole argument.

### 2.2 What the graph is not

- It is not the system of record. Postgres owns customers, orders, payments, stock and reviews.
- It is not synchronous. The bootstrap covers the first 20,000 orders; later changes arrive through the relay, typically one to two seconds behind. A failed relay delays the graph, never the checkout.
- It is not a full mirror. It does not store addresses, payments or inventory.
- It is not a replacement for SQL joins. Q5 (revenue by category) and Q7 (customer spend) are perfectly good SQL queries; they are included to show aggregation over graph edges, not because the graph is faster at them.

The honest architecture is **polyglot persistence**: each store does the job it is best at, and the graph is a derived read model.

---

## 3. The data flow

```
PostgreSQL (system of record)
        │
        │  sync/src/bootstrap.ts  (one-time, driver-side snapshot)
        │  SELECT categories, products, customers, orders <= 20k, reviews <= 20k
        ▼
Neo4j: 130,109 nodes / 216,597 relationships
        ▲
        │  sync/src/relay.ts  (steady state)
        │  SELECT seq > last_seq FROM sync.change_log
        │  UNWIND + MERGE in one transaction, advance :SyncState.last_seq
        │
PostgreSQL: sync.change_log  ← triggers write one event per change
```

The bootstrap and the relay share the same `sync/src/cypher.ts` queries, so the
initial load and the steady state cannot drift apart in semantics.

### 3.1 Why a driver-side bootstrap?

There is no CSV, no `docker compose cp`, and no `LOAD CSV`. The Bun process
reads with `pg` and writes through the official Neo4j driver. That removes the
intermediate files, the ownership problem Neo4j's import directory used to
create, and the two code paths (one Cypher dialect for the CSV load, another
for the relay).

The bootstrap still batches: `RESET_GRAPH` deletes in 10,000-node chunks, and
every load is a keyset-paginated `UNWIND`. A 100k-product graph does not fit in
one Neo4j transaction's memory budget; a 10k-row batch does.

### 3.2 What is projected

| Source | Filter | Graph |
|---|---|---|
| `shop.category` | all 108 | `Category`, then `CHILD_OF` in a second pass |
| `shop.product` | all 100,000 | `Product`, `IN_CATEGORY` |
| `shop.customer` | all 10,000 | `Customer` (no email/phone: the event projection omits them) |
| `shop.orders` + `order_item` | `order_id <= 20000` | `Order`, `PLACED`, `CONTAINS {qty, unit_price}` |
| `shop.review` | `review_id <= 20000` | `REVIEWED {rating, review_id}` |
| `shop.order_item` self-join | pairs seen ≥ 2 times, non-cancelled | `BOUGHT_WITH {count}`, both directions |

`BOOTSTRAP_ORDER_CUTOFF` and `BOOTSTRAP_REVIEW_CUTOFF` change the two windows.
All products and customers are loaded even though only 20k orders are in the
slice, so a later order can always link to its customer and products.

Timestamps are converted to ISO-8601 UTC in SQL
(`to_char(ordered_at AT TIME ZONE 'UTC', ...)`) so `datetime(row.ordered_at)`
parses them without ambiguity.

### 3.3 No dual writes

There is no trigger that writes to Neo4j when an order is placed. The trigger
writes a row to `sync.change_log` **in the same Postgres transaction** as the
order. The relay applies that row to Neo4j later, and advances the watermark in
the same Neo4j transaction. If the graph is lost, the bootstrap rebuilds it; if
it is stale, the relay catches up. The price is a small, bounded lag; the
benefit is that there is no two-writer consistency problem and checkout never
waits on Neo4j.

---

## 4. The graph model

### 4.1 Labels and node properties

| Label | Properties | Count |
|---|---|---:|
| `Customer` | `customer_id`, `name`, `city`, `is_active` | 10,000 |
| `Order` | `order_id`, `status`, `ordered_at`, `total`, `synced_seq` | 20,000 |
| `Product` | `product_id`, `sku`, `name`, `price`, `is_active`, `strength`, `degree` | 100,000 |
| `Category` | `category_id`, `name` | 108 |
| `SyncState` | `name`, `last_seq`, `bootstrapped_at`, `updated_at` | 1 |

### 4.2 Relationship types and edge properties

| Relationship | Direction | Properties | Count |
|---|---|---|---:|
| `PLACED` | `(Customer)-[:PLACED]->(Order)` | — | 20,000 |
| `CONTAINS` | `(Order)-[:CONTAINS]->(Product)` | `qty`, `unit_price` | 58,203 |
| `IN_CATEGORY` | `(Product)-[:IN_CATEGORY]->(Category)` | — | 100,000 |
| `CHILD_OF` | `(Category)-[:CHILD_OF]->(Category)` | — | 96 |
| `REVIEWED` | `(Customer)-[:REVIEWED]->(Product)` | `rating`, `review_id` | 20,000 |
| `BOUGHT_WITH` | `(Product)-[:BOUGHT_WITH]->(Product)` | `count` | 18,298 |

### 4.3 The native-model lesson: relationships carry data

In SQL, `order_item` is a **table** because a many-to-many relationship with attributes needs a join table. In the graph, it is a **relationship with properties**:

```cypher
(o:Order)-[r:CONTAINS {qty: 2, unit_price: 19.99}]->(p:Product)
```

This is not a cosmetic difference. It means:

- The line is stored **once**, on the edge, not as a separate node that every query must join.
- The relationship is the natural unit of traversal: `(o)-[r:CONTAINS]->(p)` reads the line and the product in one hop.
- The same pattern gives `REVIEWED {rating}` and `BOUGHT_WITH {count}`.

If a line needed its own identity, its own relationships, or to be referenced by other entities, it would become a node. Here it does not, so an edge is the correct model.

### 4.4 The derived edge `BOUGHT_WITH`

`BOUGHT_WITH` is not in the source data. The bootstrap derives it from
co-occurrence in Postgres:

```sql
SELECT a.product_id AS p1, b.product_id AS p2, count(*)::int AS cnt
  FROM shop.order_item a
  JOIN shop.order_item b
    ON a.order_id = b.order_id AND a.product_id < b.product_id
  JOIN shop.orders o ON o.order_id = a.order_id
 WHERE a.order_id <= $cutoff
   AND o.status NOT IN ('cancelled', 'refunded')
 GROUP BY a.product_id, b.product_id
HAVING count(*) >= 2;
```

Four design decisions are packed into those lines:

1. **`a.product_id < b.product_id`** — each unordered pair is counted once. Without it, `(A,B)` and `(B,A)` would both be counted, doubling every weight.
2. **`count(*) >= 2`** — a pair that co-occurs once is noise. The bootstrap only creates edges at or above the threshold; the relay keeps raw counts so a pair seen once can later reach 2. The queries filter `b.count >= 2`, so the visible semantics stay the same.
3. **Both directions are stored** — a traversal can start from either product without knowing the edge orientation.
4. **The weight is `count`** — the number of non-cancelled orders in which the pair appeared together. It is the signal the recommendation queries propagate.

**Steady state.** Each order event carries `pair_delta` (+1 on placement, −1
on cancellation or refund). The relay applies it to both directions with
`MERGE ... ON CREATE / ON MATCH SET r.count = r.count + delta`. The
`Order.synced_seq` guard makes a replayed event a no-op, so the additive update
runs exactly once.

**The trade-off:** the graph doubles the edges (both directions) and stores a
derived fact that must be updated when orders change. That is acceptable
because the graph is a rebuildable read model, not a transactional store.

---

## 5. The projection, line by line

[`nosql/model.cypher`](../nosql/model.cypher) is now schema-only: constraints
and the `strength` index. The data comes from `sync/src/bootstrap.ts` (initial
load) and `sync/src/relay.ts` (steady state); both call the queries in
[`sync/src/cypher.ts`](../sync/src/cypher.ts), so there is one definition of
every upsert.

### 5.1 Reset in batches

```cypher
MATCH (n)
CALL (n) { DETACH DELETE n } IN TRANSACTIONS OF 10000 ROWS
```

`DETACH DELETE` removes relationships before nodes; a plain `DELETE` fails on a
node that still has edges. The wipe makes a forced rebuild deterministic:
without it, `MERGE` would keep stale edges from a previous run.

The batching is not cosmetic. Neo4j 2026.10 has a per-transaction memory pool;
deleting a 100k-node graph in one transaction exceeded it and failed with
`MemoryPoolOutOfMemoryError`. `IN TRANSACTIONS` must run in autocommit mode, so
the bootstrap calls `session.run()` directly rather than wrapping it in
`executeWrite`.

### 5.2 Uniqueness constraints

```cypher
CREATE CONSTRAINT customer_id IF NOT EXISTS FOR (c:Customer) REQUIRE c.customer_id IS UNIQUE;
CREATE CONSTRAINT order_id    IF NOT EXISTS FOR (o:Order)    REQUIRE o.order_id    IS UNIQUE;
CREATE CONSTRAINT product_id  IF NOT EXISTS FOR (p:Product)  REQUIRE p.product_id  IS UNIQUE;
CREATE CONSTRAINT category_id IF NOT EXISTS FOR (c:Category) REQUIRE c.category_id IS UNIQUE;
CREATE CONSTRAINT product_sku IF NOT EXISTS FOR (p:Product)  REQUIRE p.sku         IS UNIQUE;
CREATE INDEX      product_strength IF NOT EXISTS FOR (p:Product) ON (p.strength);
```

Two jobs:

- **Correctness:** no duplicate ids, and `MERGE` can identify a node reliably.
- **Performance:** `MERGE` uses the constraint's index to find the node. Without
  it, every `MERGE` scans the label — the classic reason a bulk load becomes
  O(n²). The relay applies the same argument to every batch.

`IF NOT EXISTS` makes the schema idempotent; it is applied on every relay start.

### 5.3 Categories: two passes

```cypher
// pass 1: nodes
UNWIND $rows AS row
MERGE (c:Category {category_id: row.category_id})
SET c.name = row.name;

// pass 2: hierarchy
UNWIND $rows AS row
MATCH (c:Category {category_id: row.category_id})
MATCH (parent:Category {category_id: row.parent_id})
MERGE (c)-[:CHILD_OF]->(parent);
```

**Why two passes:** a child may reference a parent that appears later in the
keyset-paginated scan. If you created the node and the edge in one pass, the
parent might not exist yet, and `MATCH` would silently drop the edge. Pass 1
creates every node; pass 2 connects them.

**Why the relay has a single upsert instead:** `CATEGORY_UPSERT` deletes the
old `CHILD_OF` edge, then creates the new one only when `parent_id IS NOT NULL`.
That handles a category that moves to a different parent or becomes top-level.
The bootstrap uses the simpler two-pass form because it starts from an empty
graph.

**Direction:** `(child)-[:CHILD_OF]->(parent)`. To walk *down* the hierarchy,
the query uses the reverse arrow: `(root)<-[:CHILD_OF*1..3]-(leaf)`.

### 5.4 Customers, products, orders

```cypher
UNWIND $rows AS row
MERGE (c:Customer {customer_id: row.customer_id})
SET c.name = row.full_name,
    c.city = coalesce(row.city, row.ship_address.city),
    c.is_active = row.is_active;
```

Email and phone are deliberately absent: the trigger projects only
`customer_id`, `full_name`, `ship_address` and `is_active`, so personal contact
data never leaves Postgres. `coalesce` lets the same query serve the bootstrap
(which selects `(ship_address).city AS city`) and the relay (which sends the
whole composite as `ship_address`).

```cypher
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

**`MATCH` before `MERGE` for relationships.** If you wrote
`MERGE (p)-[:IN_CATEGORY]->(cat)` without matching both endpoints, a missing
endpoint would be created as a bare node with only the id — a half-connected
ghost. The project matches first, so a bad row fails loudly instead of
corrupting the graph.

**Replace, do not accumulate.** A product that changes category must not keep
the old `IN_CATEGORY` edge. `OPTIONAL MATCH ... FOREACH DELETE` removes every
old edge before the new one is created. The same pattern is used for
`CHILD_OF`.

**`toFloat`:** `pg` returns `numeric` as a string. Neo4j has no `numeric`
decimal type, so money is stored as `Float`; the cast is explicit and matters
for Q5 (see §13).

```cypher
UNWIND $rows AS row
MERGE (o:Order {order_id: row.order_id})
ON CREATE SET o.synced_seq = -1
WITH o, row
WHERE row.seq > coalesce(o.synced_seq, -1)
SET o.status = row.status,
    o.ordered_at = datetime(row.ordered_at),
    o.total = toFloat(row.total),
    o.synced_seq = row.seq
MERGE (c:Customer {customer_id: row.customer_id})
MERGE (c)-[:PLACED]->(o);
```

The `synced_seq` guard is what makes the additive `BOUGHT_WITH` update safe. A
replayed order event has `row.seq <= o.synced_seq`, so the whole block — status,
edges, pair deltas — is skipped. The bootstrap passes `seq = 0`, which is
greater than the `-1` set on create, so the initial load still applies.

### 5.5 Order lines → `CONTAINS`

```cypher
WITH o, row
UNWIND row.items AS item
MATCH (p:Product {product_id: item.product_id})
MERGE (o)-[r:CONTAINS]->(p)
SET r.qty = item.qty, r.unit_price = toFloat(item.unit_price);
```

This is the graph equivalent of `order_item`. The composite primary key
`(order_id, product_id)` becomes the uniqueness of the `(o)-[:CONTAINS]->(p)`
pattern, enforced by `MERGE`.

The order event carries the whole basket. That is the reason the Postgres
trigger is a **deferred constraint trigger**: it fires at commit, after
`sp_place_order` has inserted every line, and the event still commits atomically
with the order.

### 5.6 Reviews → `REVIEWED`

```cypher
UNWIND $rows AS row
MATCH (c:Customer {customer_id: row.customer_id})
MATCH (p:Product {product_id: row.product_id})
MERGE (c)-[r:REVIEWED]->(p)
SET r.rating = row.rating, r.review_id = row.review_id;
```

The bootstrap loads reviews with `review_id <= 20,000`, so the initial graph has
20,000 review edges, not the full 300k. Later reviews arrive through the relay.
The rating lives on the edge because it describes the customer–product
relationship, not either endpoint.

### 5.7 Precompute `strength` and `degree`

```cypher
MATCH (p:Product) SET p.strength = null, p.degree = null;

MATCH (p:Product)-[b:BOUGHT_WITH]->()
WHERE b.count >= 2
WITH p, sum(b.count) AS strength, count(*) AS degree
SET p.strength = strength, p.degree = degree;

CREATE INDEX product_strength IF NOT EXISTS FOR (p:Product) ON (p.strength);
```

- **`strength`** is the weighted degree: the sum of `count` on all outgoing
  `BOUGHT_WITH` edges at or above the threshold. It measures how strongly a
  product is connected to the rest of the co-purchase graph.
- **`degree`** is the number of distinct eligible co-purchase neighbours.

Why store them? The recommendation queries need a **seed**: the product with the
strongest signal. The naive version computed `sum(b.count)` over all edges on
**every request** — 135,047 dbHits for 10 returned rows. Storing the aggregate
off the request path turns the seed lookup into an index scan: 78 dbHits.

`sync/src/aggregates.ts` runs each statement in its own transaction. The first
`SET null` pass touches every product; combining it with the aggregation in one
transaction can exceed the memory limit. The relay refreshes after a pair change
(throttled by `AGGREGATE_MIN_MS`) and every `AGGREGATE_REFRESH_MS` when idle.

This is the graph version of a materialized aggregate: compute once, read many.

---

## 6. The seven queries

[`nosql/queries.cypher`](../nosql/queries.cypher) contains seven independent queries. Each one is chosen to show a different graph capability.

### Q1 — weighted one-hop neighbourhood

```cypher
MATCH (p:Product)
WHERE p.strength IS NOT NULL
WITH p
ORDER BY p.strength DESC
LIMIT 1
MATCH (p)-[b:BOUGHT_WITH]->(other:Product)
RETURN p.sku AS seed_sku, p.name AS seed_name,
       other.sku AS related_sku, other.name AS related_name,
       b.count AS bought_together
ORDER BY bought_together DESC
LIMIT 10;
```

**What it proves:** adjacency traversal with a stored weight. Pick the strongest product, walk its outgoing `BOUGHT_WITH` edges, return the top 10.

**Result:** seed `SKU-000002` ("Pulse Backpack Lite"), strongest neighbour `SKU-001946` ("Pulse Chair Lite") with 7 co-purchases.

**Why directed?** `BOUGHT_WITH` is stored in both directions. A directed match returns each neighbour once; an undirected match would return every neighbour twice (once per direction).

**Why `WHERE p.strength IS NOT NULL`?** Cypher sorts nulls **first** in `DESC` order. A product with no edges has `strength = null`; without the filter, the seed lookup picks it, and the subsequent `MATCH` returns zero rows. The filter also lets the `product_strength` index serve the `ORDER BY ... LIMIT 1`.

### Q2 — two-hop recommendation

```cypher
MATCH (p:Product)
WHERE p.strength IS NOT NULL
WITH p
ORDER BY p.strength DESC
LIMIT 1
MATCH (p)-[b1:BOUGHT_WITH]->(mid:Product)-[b2:BOUGHT_WITH]->(rec:Product)
WHERE rec <> p
  AND NOT (p)-[:BOUGHT_WITH]->(rec)
WITH p, rec, sum(b1.count * b2.count) AS score, count(*) AS paths
ORDER BY score DESC
LIMIT 10
RETURN p.sku AS seed_sku, rec.sku AS recommended_sku,
       rec.name AS recommended_name, score, paths;
```

**What it proves:** variable-depth traversal plus aggregation. It finds products two hops away, excludes the seed itself and direct neighbours, and scores each candidate by the **product of the two edge weights**, summed over all paths.

**Result:** `SKU-001190` score 47 via 6 paths; `SKU-000434` score 18 via 2 paths. Only two rows — because the seed's neighbourhood is dense, most two-hop candidates are already direct neighbours and are excluded. That is a real property of the graph, not a bug.

**Why `sum(b1.count * b2.count)`?** A path through a strong edge and another strong edge is stronger evidence than a path through weak edges. The product propagates the signal; `count(*)` counts how many independent paths support the recommendation.

**Why exclude direct neighbours?** Recommending what the customer already bought with the seed is less useful than discovering a second ring. It also makes the query a genuine two-hop traversal rather than a one-hop lookup.

### Q3 — variable-depth category hierarchy

```cypher
MATCH (root:Category {name: 'Electronics'})<-[:CHILD_OF*1..3]-(leaf:Category)
      <-[:IN_CATEGORY]-(p:Product)
RETURN leaf.name AS category, count(p) AS products
ORDER BY products DESC
LIMIT 10;
```

**What it proves:** a variable-length hierarchy traversal. `CHILD_OF*1..3` walks from 1 to 3 levels down from Electronics, then `IN_CATEGORY` reaches the products.

**Direction:** `CHILD_OF` points child → parent. `(root)<-[:CHILD_OF*1..3]-(leaf)` starts at the root and follows incoming edges, i.e. walks down to children, grandchildren and great-grandchildren.

**Result:** 8 subcategories, 86–101 products each. The top is "Electronics - Accessories" with 101.

**Why the graph wins:** in SQL this is a recursive CTE with a depth column and a cycle guard; in Cypher it is `*1..3`.

### Q4 — shortest path

```cypher
MATCH (a:Product)-[:BOUGHT_WITH]-(mid:Product)-[:BOUGHT_WITH]-(b:Product)
WHERE a <> b AND NOT (a)-[:BOUGHT_WITH]-(b)
WITH a, b
LIMIT 1
MATCH path = shortestPath((a)-[:BOUGHT_WITH*..6]-(b))
RETURN a.sku AS from_sku, b.sku AS to_sku, length(path) AS hops,
       [n IN nodes(path) | n.sku] AS path;
```

**What it proves:** native shortest path. The first `MATCH` finds a pair that is two hops apart but **not directly connected**; the second finds the shortest path up to 6 hops.

**Result:** `SKU-002133 → SKU-001377 → SKU-000729`, 2 hops.

**Why undirected here?** A path exists regardless of edge orientation; `shortestPath` should be free to traverse either way. This is the one query where the undirected pattern is correct.

**Caveat:** `WITH a, b LIMIT 1` has no `ORDER BY`, so the chosen pair can vary between runs. The result is valid but not reproducible. For a demo, order the pair or seed it explicitly.

### Q5 — revenue by category

```cypher
MATCH (o:Order)-[r:CONTAINS]->(p:Product)-[:IN_CATEGORY]->(c:Category)
WHERE o.ordered_at >= datetime('2025-01-01T00:00:00Z')
RETURN c.name AS category,
       count(DISTINCT o) AS orders,
       sum(r.qty * r.unit_price) AS revenue
ORDER BY revenue DESC
LIMIT 10;
```

**What it proves:** aggregation over graph edges. The edge properties `qty` and `unit_price` are exactly what the SQL `order_item` table stores.

**Why `count(DISTINCT o)`?** One order can contain several products in the same category. Without `DISTINCT`, the order would be counted once per product.

**Result:** "Automotive - Clearance" with 140 orders and 578,836.67 revenue. The trailing `.6699999999` is floating-point noise — see §13.

**Honest note:** this query is not why you choose a graph. SQL does it well. It is included because the brief asks for aggregation, and because it shows that edge properties are first-class.

### Q6 — weighted degree

```cypher
MATCH (p:Product)
WHERE p.strength IS NOT NULL
RETURN p.sku AS sku, p.name AS name,
       p.degree AS degree, p.strength AS strength
ORDER BY strength DESC
LIMIT 10;
```

**What it proves:** reading a precomputed derived property. `degree` and `strength` were computed once in `model.cypher`; the query does not expand a single edge.

**Result:** `SKU-000002` degree 17, strength 56; then `SKU-001988` and `SKU-000589` at 52.

**Why it matters:** the naive version of "who is at the centre of the graph?" would expand every `BOUGHT_WITH` edge for every product on every request. The stored property turns it into a sort over 100,000 values.

### Q7 — customer spend, repeat buyers only

```cypher
MATCH (c:Customer)-[:PLACED]->(o:Order)
WITH c, count(o) AS orders, sum(o.total) AS spend
WHERE orders >= 3
RETURN c.name AS customer, orders, spend
ORDER BY spend DESC
LIMIT 10;
```

**What it proves:** grouped traversal over a one-to-many edge. `PLACED` is the graph equivalent of `orders.customer_id`.

**Result:** "Aya Hamdi" 8 orders, 38,151.51 spend; then "Sofiane Khelifi" 8 orders, 33,799.15.

**A subtle result:** "Meriem Saadi" appears **twice** with different order counts (10 and 7). The query groups by the `Customer` node, not by name. There are multiple customers with the same name (the seed draws from 20 first names × 20 last names), so two different people share the display name. The aggregation is correct; the label is ambiguous. For a demo, return `c.customer_id` as well.

**Honest note:** like Q5, this is a query SQL handles well. The graph's advantage is Q1–Q4.

---

## 7. The optimisation that mattered

### 7.1 The problem

Q1 and Q2 need a seed: "the product with the strongest co-purchase signal." The original queries computed it on every request:

```cypher
MATCH (p:Product)-[b:BOUGHT_WITH]->()
WITH p, sum(b.count) AS strength
ORDER BY strength DESC
LIMIT 1
```

That aggregates every `BOUGHT_WITH` edge just to pick one product. `PROFILE` measured **135,047 dbHits** for 10 returned rows in Q1, and **135,732** in Q2.

### 7.2 The fix

Compute `strength` and `degree` off the request path (bootstrap + relay),
store them on `Product`, and index `strength`:

```cypher
MATCH (p:Product)-[b:BOUGHT_WITH]->()
WHERE b.count >= 2
WITH p, sum(b.count) AS strength, count(*) AS degree
SET p.strength = strength, p.degree = degree;

CREATE INDEX product_strength IF NOT EXISTS FOR (p:Product) ON (p.strength);
```

Now the seed lookup is an index scan: `ORDER BY p.strength DESC LIMIT 1` reads one index entry.

| Query | Before (dbHits / rows) | After (dbHits / rows) | Improvement |
|---|---:|---:|---:|
| Q1 | 135,047 / 10 | **78 / 10** | **1,731× fewer** |
| Q2 | 135,732 / 2 | **5,831 / 2** | **23× fewer** |
| Q4 | 113 / 1 | 140 / 1 | still cheap |

### 7.3 The subtle bug

Cypher sorts **nulls first** in `DESC` order. The first version of Q1 picked a product with no `BOUGHT_WITH` edges (`strength = null`), then the traversal returned **zero rows**. Adding:

```cypher
WHERE p.strength IS NOT NULL
```

fixed the result **and** let the `product_strength` index serve the lookup. This is a good example of a performance fix and a correctness fix being the same line.

### 7.4 Why dbHits, not time

`PROFILE`'s `Time` includes planning (77–107 ms on these queries), and the server caches plans, so the first run is not the steady-state cost. `dbHits` — page-cache accesses — is stable across runs and is the graph analogue of the relational `BUFFERS` metric. The comparison is `dbHits / rows`: does the traversal do work proportional to the answer, or scan the graph?

Q1 at 78 dbHits for 10 rows is proportional. The old 135,047 was an O(E) scan disguised as a lookup. Q2 pays more than the old build (5,831 vs 754) because the recommendation query now filters `b.count >= 2` on both hops and runs a `NOT EXISTS` anti-join; that is the cost of keeping one-off pairs out of the recommendations, and it is still 23× below the unindexed seed scan.

---

## 8. Indexes and constraints

`SHOW INDEXES` on the built graph:

| Name | Type | Label | Property | State |
|---|---|---|---|---|
| `customer_id` | RANGE | Customer | customer_id | ONLINE |
| `order_id` | RANGE | Order | order_id | ONLINE |
| `product_id` | RANGE | Product | product_id | ONLINE |
| `category_id` | RANGE | Category | category_id | ONLINE |
| `product_sku` | RANGE | Product | sku | ONLINE |
| `product_strength` | RANGE | Product | strength | ONLINE |
| `index_...` (2) | LOOKUP | — | — | ONLINE |

- **RANGE** indexes serve equality, range and `ORDER BY`. The five uniqueness constraints are RANGE indexes; `product_strength` is the performance index.
- **LOOKUP** indexes are Neo4j's default token indexes for labels and relationship types. They are created automatically.
- **All ONLINE** means the indexes are built and usable.

Why constraints matter beyond correctness: `MERGE` is only fast when the property has a uniqueness constraint. Without it, every row in a bootstrap batch or a relay batch scans the label to decide whether the node exists. That is the difference between a seconds-long build and an O(n²) one.

---

## 9. Graph vs SQL: the honest comparison

| Task | SQL shape | Cypher shape | Who wins |
|---|---|---|---|
| One-hop co-purchase (Q1) | self-join `order_item` + group + rank | `(p)-[:BOUGHT_WITH]->(other)` | Graph: adjacency is the storage model |
| Two-hop recommendation (Q2) | recursive CTE + cycle guard + `NOT EXISTS` | `(p)-[:BOUGHT_WITH]->()-[:BOUGHT_WITH]->(rec)` | Graph: the pattern is the query |
| Variable-depth hierarchy (Q3) | recursive CTE with depth | `CHILD_OF*1..3` | Graph: native variable-length path |
| Shortest path (Q4) | recursive CTE + visited set + depth limit | `shortestPath(...*..6)` | Graph: native algorithm |
| Revenue by category (Q5) | join + group by | edge aggregation | SQL is at least as good |
| Customer spend (Q7) | join + group by | edge aggregation | SQL is at least as good |

The project does **not** claim the graph is faster at Q5/Q7. It claims the graph is the right tool for Q1–Q4, and it includes Q5/Q7 to show that the same model can also aggregate.

### 9.1 Why not put everything in Neo4j?

- No multi-table ACID transactions with the same maturity as PostgreSQL.
- No `CHECK` constraints, no foreign keys, no row-level security.
- Money as `Float`, not `numeric` — Q5 already shows the precision noise.
- The system of record needs relational integrity, not just traversal.

### 9.2 Why not put everything in PostgreSQL?

Recursive CTEs can express Q2–Q4, but they grow with every hop and need explicit cycle guards. The graph makes the traversal a first-class operation. The argument is **expressiveness and access-path shape**, not a measured SQL-vs-Cypher benchmark. Be honest about that distinction.

### 9.3 The consistency model

There are no dual writes to the two databases. The order trigger writes a row to
`sync.change_log` **inside the Postgres transaction**; the relay applies that
row to Neo4j and advances `:SyncState.last_seq` in the **same Neo4j
transaction**. A crash before the Neo4j commit replays the batch; `MERGE` and
`Order.synced_seq` make the replay a no-op, including the additive pair counts.

If the graph is lost, `sync/src/bootstrap.ts` rebuilds it. If it is stale, the
relay catches up. The price is a one-to-two-second lag and a small outbox table;
the benefit is that there is no two-writer consistency problem and checkout
never waits on Neo4j.

---

## 10. How to run and prove it

```bash
# 1. start Neo4j + the sync service, wait for the first projection,
#    then run the seven queries and PROFILE
powershell -File scripts/neo4j.ps1

# 2. inspect the result
docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/queries.cypher
docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/metrics.cypher

# 3. watch the relay catch up
docker compose logs -f sync
```

The script:

1. Starts `postgres`, `neo4j` and `sync`.
2. Waits for Neo4j to accept `RETURN 1`.
3. Waits for `:SyncState.bootstrapped_at` (the one-time projection).
4. Runs `queries.cypher` → `nosql/results.txt`.
5. Runs `metrics.cypher` → `nosql/metrics.txt`.

A forced rebuild, for when Postgres was reloaded or the graph is suspect:

```bash
docker compose stop sync
docker compose run --rm -e BOOTSTRAP_ONLY=1 -e FORCE_BOOTSTRAP=1 sync
docker compose up -d sync
```

### Proof table

| Claim | Artifact | Command |
|---|---|---|
| Native graph model | `model.cypher` | `CALL db.labels(); CALL db.relationshipTypes();` |
| Node/edge counts | `metrics.txt` | `MATCH (n) RETURN labels(n), count(*);` |
| Uniqueness constraints | `model.cypher` | `SHOW INDEXES;` |
| Seven queries return rows | `results.txt` | run `queries.cypher` |
| Q1/Q2 optimisation | `metrics.txt` | `PROFILE` Q1/Q2, compare dbHits |
| Derived `BOUGHT_WITH` | `sync/src/bootstrap.ts` | `MATCH ()-[b:BOUGHT_WITH]->() RETURN count(b);` |
| Initial projection from Postgres | `sync/src/bootstrap.ts` | run `scripts/neo4j.ps1`, then `MATCH (s:SyncState) RETURN s.*;` |
| Incremental sync | `sync/src/relay.ts` | place an order, watch `docker compose logs -f sync` |

---

## 11. Ten sentences to remember

1. **PostgreSQL is the system of record; Neo4j is a derived, rebuildable projection** that starts from the first 20,000 orders and then follows the change log.
2. **The graph exists for traversal**, not for storage of truth: Q2 is a pattern in Cypher and a recursive CTE in SQL.
3. **Relationships carry data** — `CONTAINS {qty, unit_price}`, `REVIEWED {rating}`, `BOUGHT_WITH {count}` — which is why `order_item` becomes an edge, not a node.
4. **`BOUGHT_WITH` is derived from co-occurrence**, counted once per unordered pair, stored in both directions; the bootstrap applies ≥ 2, the relay keeps raw counts and the queries filter ≥ 2.
5. **Both directions make traversal orientation-agnostic**; directed matches avoid double counting, undirected `shortestPath` does not care.
6. **`MERGE` needs a uniqueness constraint to be fast and idempotent**; without it, every bootstrap or relay batch scans the label per row.
7. **`MATCH` before `MERGE` for relationships** prevents half-connected ghost nodes.
8. **Two passes for the category hierarchy** because a child may reference a parent loaded later.
9. **`strength` and `degree` are computed off the request path** to avoid aggregating all edges per request: 135,047 → 78 dbHits.
10. **`WHERE p.strength IS NOT NULL` fixes the nulls-first seed bug** and lets the index serve the lookup.

---

## 12. Likely defense questions

**"Why Neo4j instead of SQL joins?"**
Because Q2–Q4 are traversals, not joins. In SQL they need recursive CTEs, depth limits and cycle guards; in Cypher they are patterns (`BOUGHT_WITH*`, `CHILD_OF*1..3`, `shortestPath`). The graph makes the edge the unit of storage and traversal the unit of query.

**"Why only 20,000 orders?"**
The brief asks for a few thousand order nodes with real relationships, not a copy of the warehouse. 20k orders are enough for multi-hop traversals and fast rebuilds. The graph does not stop there: every later order is applied incrementally, so the demo slice grows without a re-export. The cutoff only bounds the one-time bootstrap.

**"Why threshold ≥ 2 for `BOUGHT_WITH`?"**
A pair that co-occurs once is noise. The threshold removes one-off coincidences and keeps the recommendation signal meaningful.

**"Why store both directions?"**
So a traversal can start from either product without knowing the edge orientation. The cost is doubled edges; the benefit is simpler queries. Directed matches are used to avoid double counting.

**"Why precompute `strength`?"**
The seed lookup originally aggregated every edge on every request: 135,047 dbHits for 10 rows. Computing `sum(count)` off the request path and indexing it reduces the lookup to 78 dbHits — a 1,731× reduction.

**"Why `WHERE p.strength IS NOT NULL`?"**
Cypher sorts nulls first in `DESC` order. A product with no edges has `strength = null` and was picked as the seed, so the traversal returned zero rows. The filter excludes it and lets the index serve the lookup.

**"Why dbHits instead of time?"**
`PROFILE` time includes planning and depends on cache state; dbHits is stable across runs. dbHits per returned row is the graph analogue of the relational scan-to-return ratio.

**"Is the graph consistent with PostgreSQL?"**
It is eventually consistent, not synchronously replicated. The business write commits an outbox row in Postgres; the relay applies it to Neo4j and moves the watermark in the same Neo4j transaction. A crash replays rather than loses. The trade-off is a one-to-two-second lag instead of two-writer coordination.

**"Why not put everything in Neo4j?"**
No mature multi-table ACID transactions, no CHECK/FK/RLS, and money as Float instead of numeric. Neo4j is the right tool for traversal; PostgreSQL is the right tool for the system of record.

**"What would you change at 1M orders?"**
The steady state is already incremental. The next steps are scale-out, not a rewrite: Postgres logical decoding instead of a polled table if several consumers appear, partitioning by `customer_id` or `product_id`, and pruning `BOUGHT_WITH` to top-K per product instead of materialising every pair. The sink contract — batch of `{seq, entity, op, payload}` → idempotent Cypher — does not change.

---

## 13. Numbers check and caveats

These are the honest details an examiner may probe.

1. **Q4's dbHits differ between captures.** `nosql/metrics.txt` shows **140**; earlier runs showed 103 and 113. All are cheap; the exact value depends on the chosen pair because `LIMIT 1` has no `ORDER BY`.
2. **Q4 is not deterministic.** The pair `(a, b)` is whatever the first `MATCH` finds. The path is valid, but a rerun may pick a different pair. For a reproducible demo, add an `ORDER BY` or hard-code the endpoints.
3. **Q5's revenue has floating-point noise.** `578836.6699999999` is the result of summing `Float` values. PostgreSQL uses `numeric(14,2)` and would return `578836.67`. For real money in Neo4j, store integer cents or a decimal string.
4. **Q7 shows duplicate names.** "Meriem Saadi" appears twice because the query groups by the `Customer` node, and the seed generates duplicate names. The aggregation is correct; return `customer_id` to disambiguate.
5. **Q2 returns only two rows.** The seed's neighbourhood is dense, so most two-hop candidates are direct neighbours and are excluded by `NOT (p)-[:BOUGHT_WITH]->(rec)`. That is the query working as designed, not a bug.
6. **`REVIEWED` has 20,000 edges.** The bootstrap filters `review_id <= 20,000`, not all 300k reviews. The graph is a slice; later reviews arrive through the relay.
7. **The graph is not a full mirror.** It has no addresses, payments or inventory. It is a recommendation slice, not a replica.
8. **A forced bootstrap is a full rebuild, in batches.** `RESET_GRAPH` deletes in 10,000-node chunks; the load uses keyset-paginated `UNWIND` batches. The steady state is incremental, so a normal refresh does not wipe the graph.
9. **Neo4j Community is a single instance.** No clustering, 1 GB heap + 1 GB page cache. The graph fits entirely in the page cache.
10. **The graph argument is expressiveness, not a measured SQL A/B.** The project measures the graph's own improvement (135k → 78 dbHits), not a head-to-head Cypher-vs-SQL runtime. Say that honestly.
11. **The counts are a bootstrap snapshot.** The table in §1 is the graph at `last_seq = 0`: 20k orders, 20k reviews, 9,149 pairs. Orders placed after the bootstrap add nodes and edges, so a later count is larger.
12. **A hard-deleted order is handled by a `BEFORE DELETE` trigger.** The FK cascade removes `order_item` before a deferred trigger could read it, so `sync.log_order_delete()` snapshots the basket into the delete event. The relay decrements both directions of every pair, then `DETACH DELETE`s the order. The order's existence is the idempotency guard: a replay finds no node and cannot decrement twice. A soft delete (`status='cancelled'`) is still the normal path and emits `pair_delta = -1`.
13. **A corrected review moves its edge.** `review_id` is the identity of the review, but `REVIEWED` is keyed by `(customer, product)`. The upsert deletes the old edge by `review_id` before `MERGE`ing the new one, so changing a review's product or author does not leave a stale relationship. The same replace-the-edge pattern handles a product changing category, a category changing parent, and an order being reassigned to another customer.

---

## Appendix — the one-screen summary

```
PostgreSQL (truth) ──bootstrap snapshot──> Neo4j (traversal)
        │                                   ▲
        └──change_log──> relay ──UNWIND──────┘
                          │
                          └── :SyncState.last_seq (same transaction)

  4 labels + SyncState: Customer, Order, Product, Category
  6 edges:  PLACED, CONTAINS, IN_CATEGORY, CHILD_OF, REVIEWED,
            BOUGHT_WITH (derived, weighted, bidirectional)

  Q1 one-hop        Q2 two-hop        Q3 hierarchy*1..3
  Q4 shortestPath   Q5 revenue        Q6 degree/strength
  Q7 customer spend

  130,109 nodes / 216,597 edges       Q1 78 dbHits (was 135,047)
```
