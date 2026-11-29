// ===========================================================================
// cypher.ts - every query the projection uses.
//
// The upserts are idempotent: MERGE on the constrained id + SET. The order
// upsert is the only additive one, so it is guarded by Order.synced_seq: a
// replayed batch is a no-op, including the BOUGHT_WITH pair increments.
// ===========================================================================

import type { Entity } from './types.ts';

export const NEO4J_SCHEMA: readonly string[] = [
  `CREATE CONSTRAINT customer_id IF NOT EXISTS
   FOR (c:Customer) REQUIRE c.customer_id IS UNIQUE`,
  `CREATE CONSTRAINT order_id IF NOT EXISTS
   FOR (o:Order) REQUIRE o.order_id IS UNIQUE`,
  `CREATE CONSTRAINT product_id IF NOT EXISTS
   FOR (p:Product) REQUIRE p.product_id IS UNIQUE`,
  `CREATE CONSTRAINT category_id IF NOT EXISTS
   FOR (c:Category) REQUIRE c.category_id IS UNIQUE`,
  `CREATE CONSTRAINT product_sku IF NOT EXISTS
   FOR (p:Product) REQUIRE p.sku IS UNIQUE`,
  `CREATE INDEX product_strength IF NOT EXISTS
   FOR (p:Product) ON (p.strength)`,
  // A review is identified by review_id. If its customer or product changes,
  // the upsert must find and remove the old edge before creating the new one.
  `CREATE INDEX review_id IF NOT EXISTS
   FOR ()-[r:REVIEWED]-() ON (r.review_id)`,
];

export const GET_STATE = `
MATCH (s:SyncState {name:'ecommerce'})
RETURN s.last_seq AS last_seq, s.bootstrapped_at AS bootstrapped_at`;

export const SET_STATE = `
MERGE (s:SyncState {name:'ecommerce'})
SET s.last_seq = $seq, s.updated_at = datetime()`;

export const SET_BOOTSTRAPPED = `
MERGE (s:SyncState {name:'ecommerce'})
SET s.last_seq = 0,
    s.bootstrapped_at = datetime(),
    s.updated_at = datetime()`;

// Batched so a 100k-node graph does not exceed Neo4j's transaction memory
// limit. IN TRANSACTIONS must run in autocommit mode, not inside executeWrite.
export const RESET_GRAPH = `
MATCH (n)
CALL (n) { DETACH DELETE n } IN TRANSACTIONS OF 10000 ROWS`;

// ---------------------------------------------------------------------------
// Upserts (insert or update)
// ---------------------------------------------------------------------------

const ORDER_UPSERT = `
UNWIND $rows AS row
MERGE (o:Order {order_id: row.order_id})
ON CREATE SET o.synced_seq = -1
WITH o, row
WHERE row.seq > coalesce(o.synced_seq, -1)
SET o.status = row.status,
    o.ordered_at = datetime(row.ordered_at),
    o.total = toFloat(row.total),
    o.synced_seq = row.seq
// If the order was reassigned, remove the old PLACED edge; MERGE alone would
// leave the previous customer linked to the order.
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
ON MATCH SET r2.count = r2.count + row.pair_delta`;

const PRODUCT_UPSERT = `
UNWIND $rows AS row
MERGE (p:Product {product_id: row.product_id})
SET p.sku = row.sku,
    p.name = row.name,
    p.price = toFloat(row.price),
    p.is_active = row.is_active
WITH p, row
OPTIONAL MATCH (p)-[old:IN_CATEGORY]->()
WITH p, row, collect(old) AS olds
FOREACH (o IN olds | DELETE o)
WITH p, row
MATCH (c:Category {category_id: row.category_id})
MERGE (p)-[:IN_CATEGORY]->(c)`;

const CATEGORY_UPSERT = `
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
MERGE (c)-[:CHILD_OF]->(parent)`;

const CUSTOMER_UPSERT = `
UNWIND $rows AS row
MERGE (c:Customer {customer_id: row.customer_id})
SET c.name = row.full_name,
    c.city = coalesce(row.city, row.ship_address.city),
    c.is_active = row.is_active`;

const REVIEW_UPSERT = `
UNWIND $rows AS row
// review_id is the identity of the review, but the edge is keyed by
// (customer, product). Remove the old edge first so a corrected review does
// not leave a stale REVIEWED relationship on the previous product.
OPTIONAL MATCH ()-[old:REVIEWED {review_id: row.review_id}]->()
WITH row, collect(old) AS stale
FOREACH (edge IN stale | DELETE edge)
WITH row
MATCH (c:Customer {customer_id: row.customer_id})
MATCH (p:Product {product_id: row.product_id})
MERGE (c)-[r:REVIEWED]->(p)
SET r.rating = row.rating, r.review_id = row.review_id`;

export const UPSERT: Record<Entity, string> = {
  order: ORDER_UPSERT,
  product: PRODUCT_UPSERT,
  category: CATEGORY_UPSERT,
  customer: CUSTOMER_UPSERT,
  review: REVIEW_UPSERT,
};

// ---------------------------------------------------------------------------
// Deletes
// ---------------------------------------------------------------------------

export const DELETE: Record<Entity, string> = {
  // A hard delete must undo the pair counts before the order disappears. The
  // basket comes from the event: the BEFORE DELETE trigger in Postgres captures
  // order_item before the FK cascade removes it. Each pair is stored in both
  // directions, so decrement both; a missing edge is a no-op because the pair
  // may never have reached the bootstrap's count >= 2 threshold.
  //
  // The order's existence is the idempotency guard: a replay after a committed
  // delete finds no Order and does nothing, so pair counts cannot go negative.
  order: `
UNWIND $rows AS row
MATCH (o:Order {order_id: row.order_id})
CALL (row) {
  WITH row, [item IN coalesce(row.items, []) | item.product_id] AS ids
  WITH row,
       CASE WHEN row.pair_delta <> 0 AND size(ids) >= 2
            THEN ids ELSE [] END AS eligible
  UNWIND range(0, size(eligible) - 2) AS i
  UNWIND range(i + 1, size(eligible) - 1) AS j
  WITH row, eligible[i] AS a_id, eligible[j] AS b_id
  MATCH (a:Product {product_id: a_id})
  MATCH (b:Product {product_id: b_id})
  OPTIONAL MATCH (a)-[ab:BOUGHT_WITH]->(b)
  OPTIONAL MATCH (b)-[ba:BOUGHT_WITH]->(a)
  FOREACH (e IN CASE WHEN ab IS NULL THEN [] ELSE [ab] END |
    SET e.count = e.count + row.pair_delta)
  FOREACH (e IN CASE WHEN ba IS NULL THEN [] ELSE [ba] END |
    SET e.count = e.count + row.pair_delta)
  RETURN count(*) AS pairs
}
DETACH DELETE o`,

  product: `
UNWIND $rows AS row
MATCH (p:Product {product_id: row.product_id})
DETACH DELETE p`,

  category: `
UNWIND $rows AS row
MATCH (c:Category {category_id: row.category_id})
DETACH DELETE c`,

  customer: `
UNWIND $rows AS row
MATCH (c:Customer {customer_id: row.customer_id})
DETACH DELETE c`,

  review: `
UNWIND $rows AS row
MATCH (c:Customer {customer_id: row.customer_id})-[r:REVIEWED]->(p:Product {product_id: row.product_id})
DELETE r`,
};

// ---------------------------------------------------------------------------
// Bootstrap-only queries
// ---------------------------------------------------------------------------

export const BOOTSTRAP = {
  categoryEdge: `
UNWIND $rows AS row
MATCH (c:Category {category_id: row.category_id})
MATCH (p:Category {category_id: row.parent_id})
MERGE (c)-[:CHILD_OF]->(p)`,

  pairUpsert: `
UNWIND $rows AS row
MATCH (a:Product {product_id: row.p1})
MATCH (b:Product {product_id: row.p2})
MERGE (a)-[r:BOUGHT_WITH]->(b)
SET r.count = row.cnt
MERGE (b)-[r2:BOUGHT_WITH]->(a)
SET r2.count = row.cnt`,
};

// ---------------------------------------------------------------------------
// Derived aggregates. Recomputed periodically, never on the request path.
//
// count = 1 edges are KEPT: they are the accumulator that lets a second
// co-purchase reach 2. Only non-positive edges (fully cancelled orders) are
// removed. Queries filter count >= 2, so the visible graph keeps the original
// "bought together at least twice" semantics.
//
// Null means "no eligible edge", so Q1/Q2's IS NOT NULL seed filter still works.
// ---------------------------------------------------------------------------

export const AGGREGATES: readonly string[] = [
  `MATCH ()-[b:BOUGHT_WITH]->() WHERE b.count <= 0 DELETE b`,
  `MATCH (p:Product) SET p.strength = null, p.degree = null`,
  `MATCH (p:Product)-[b:BOUGHT_WITH]->()
   WHERE b.count >= 2
   WITH p, sum(b.count) AS strength, count(*) AS degree
   SET p.strength = strength, p.degree = degree`,
];
