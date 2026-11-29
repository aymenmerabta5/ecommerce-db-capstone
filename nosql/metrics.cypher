// ===========================================================================
// metrics.cypher - graph size, index state, and PROFILE plans
//
// PROFILE executes the query and reports, per operator, the rows produced and
// the dbHits (page-cache accesses). That is the graph equivalent of the
// relational scan-to-return ratio: dbHits / rows tells you whether a traversal
// is doing proportional work or scanning the whole graph.
// ===========================================================================

// --- graph size -------------------------------------------------------------
MATCH (n)
RETURN labels(n) AS label, count(*) AS nodes
ORDER BY nodes DESC;

MATCH ()-[r]->()
RETURN type(r) AS type, count(*) AS edges
ORDER BY edges DESC;

// --- indexes and constraints ------------------------------------------------
SHOW INDEXES
YIELD name, type, labelsOrTypes, properties, state
RETURN name, type, labelsOrTypes, properties, state
ORDER BY type, name;

// --- Q1: weighted one-hop neighbourhood (profile) ---------------------------
PROFILE
MATCH (p:Product)
WHERE p.strength IS NOT NULL
WITH p
ORDER BY p.strength DESC
LIMIT 1
MATCH (p)-[b:BOUGHT_WITH]->(other:Product)
WHERE b.count >= 2
RETURN p.sku AS seed_sku, other.sku AS related_sku, b.count AS bought_together
ORDER BY bought_together DESC
LIMIT 10;

// --- Q2: two-hop recommendation (profile) ----------------------------------
PROFILE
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
RETURN p.sku AS seed_sku, rec.sku AS recommended_sku, score, paths;

// --- Q4: shortest path (profile) -------------------------------------------
PROFILE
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
RETURN a.sku AS from_sku, b.sku AS to_sku, length(path) AS hops;
