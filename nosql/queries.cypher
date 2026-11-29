// ===========================================================================
// queries.cypher - seven graph queries, each one awkward or impossible in SQL
// Run after the sync bootstrap. Each query is independent.
//
// BOUGHT_WITH is stored in both directions so traversal never needs to know
// the edge orientation; queries therefore use a DIRECTED match to avoid
// counting the same neighbour twice.
// ===========================================================================

// Q1 - weighted co-purchase neighbourhood of the strongest product.
//      One-hop traversal on a derived edge. In SQL this is a self-join over
//      order_item plus a grouping and a rank, recomputed on every request.
//      The seed's strength is precomputed by the sync aggregates, so this does
//      not re-aggregate the BOUGHT_WITH edges on every call.
MATCH (p:Product)
WHERE p.strength IS NOT NULL
WITH p
ORDER BY p.strength DESC
LIMIT 1
MATCH (p)-[b:BOUGHT_WITH]->(other:Product)
WHERE b.count >= 2
RETURN p.sku AS seed_sku, p.name AS seed_name,
       other.sku AS related_sku, other.name AS related_name,
       b.count AS bought_together
ORDER BY bought_together DESC
LIMIT 10;

// Q2 - two-hop recommendation. Products bought with the seed's co-purchase
//      partners, excluding direct neighbours, scored by propagated weight.
//      This is the query a relational engine cannot express without a
//      recursive CTE plus a cycle guard, and it degrades with every hop.
MATCH (p:Product)
WHERE p.strength IS NOT NULL
WITH p
ORDER BY p.strength DESC
LIMIT 1
MATCH (p)-[b1:BOUGHT_WITH]->(mid:Product)-[b2:BOUGHT_WITH]->(rec:Product)
WHERE b1.count >= 2 AND b2.count >= 2
  AND rec <> p
  AND NOT EXISTS {
      MATCH (p)-[x:BOUGHT_WITH]->(rec) WHERE x.count >= 2
  }
WITH p, rec, sum(b1.count * b2.count) AS score, count(*) AS paths
ORDER BY score DESC
LIMIT 10
RETURN p.sku AS seed_sku, rec.sku AS recommended_sku,
       rec.name AS recommended_name, score, paths;

// Q3 - variable-depth category traversal: every product under Electronics,
//      including products three levels down the hierarchy.
MATCH (root:Category {name: 'Electronics'})<-[:CHILD_OF*1..3]-(leaf:Category)
      <-[:IN_CATEGORY]-(p:Product)
RETURN leaf.name AS category, count(p) AS products
ORDER BY products DESC
LIMIT 10;

// Q4 - shortest path between two products that are not directly connected.
//      A recursive CTE can do this, but only with an explicit depth limit and
//      a visited-set guard; the graph engine does it natively.
MATCH (a:Product)-[ab:BOUGHT_WITH]-(mid:Product)-[mb:BOUGHT_WITH]-(b:Product)
WHERE a <> b
  AND ab.count >= 2 AND mb.count >= 2
  AND NOT EXISTS {
      MATCH (a)-[x:BOUGHT_WITH]-(b) WHERE x.count >= 2
  }
WITH a, b
LIMIT 1
MATCH path = shortestPath((a)-[:BOUGHT_WITH*..6]-(b))
WHERE all(r IN relationships(path) WHERE r.count >= 2)
RETURN a.sku AS from_sku, b.sku AS to_sku, length(path) AS hops,
       [n IN nodes(path) | n.sku] AS path;

// Q5 - aggregation: revenue by category since 2025-01-01.
MATCH (o:Order)-[r:CONTAINS]->(p:Product)-[:IN_CATEGORY]->(c:Category)
WHERE o.ordered_at >= datetime('2025-01-01T00:00:00Z')
RETURN c.name AS category,
       count(DISTINCT o) AS orders,
       sum(r.qty * r.unit_price) AS revenue
ORDER BY revenue DESC
LIMIT 10;

// Q6 - weighted degree: the products at the centre of the co-purchase graph.
//      Reads the degree and strength maintained by the sync aggregates instead
//      of expanding every edge for every request.
MATCH (p:Product)
WHERE p.strength IS NOT NULL
RETURN p.sku AS sku, p.name AS name,
       p.degree AS degree, p.strength AS strength
ORDER BY strength DESC
LIMIT 10;

// Q7 - customer spend, repeat buyers only (>= 3 orders).
MATCH (c:Customer)-[:PLACED]->(o:Order)
WITH c, count(o) AS orders, sum(o.total) AS spend
WHERE orders >= 3
RETURN c.name AS customer, orders, spend
ORDER BY spend DESC
LIMIT 10;
