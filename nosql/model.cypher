// ===========================================================================
// model.cypher - graph schema for the e-commerce domain
//
// Nodes:         Customer, Order, Product, Category
// Relationships: PLACED, CONTAINS, IN_CATEGORY, CHILD_OF, REVIEWED, BOUGHT_WITH
//
// The data is projected from Postgres by sync/ (one-time bootstrap + the
// sync.change_log relay). This file is idempotent and never deletes data:
// it only creates the constraints and the index the projection relies on.
//
// Full rebuild:  bun run rebuild   (inside sync/, or docker compose run)
// ===========================================================================

CREATE CONSTRAINT customer_id IF NOT EXISTS FOR (c:Customer) REQUIRE c.customer_id IS UNIQUE;
CREATE CONSTRAINT order_id    IF NOT EXISTS FOR (o:Order)    REQUIRE o.order_id    IS UNIQUE;
CREATE CONSTRAINT product_id  IF NOT EXISTS FOR (p:Product)  REQUIRE p.product_id  IS UNIQUE;
CREATE CONSTRAINT category_id IF NOT EXISTS FOR (c:Category) REQUIRE c.category_id IS UNIQUE;
CREATE CONSTRAINT product_sku IF NOT EXISTS FOR (p:Product)  REQUIRE p.sku         IS UNIQUE;

// The recommendation queries always start from the product with the largest
// total co-purchase weight. The sync service stores that aggregate on the node
// (off the request path) and this index makes the seed lookup O(1).
CREATE INDEX product_strength IF NOT EXISTS FOR (p:Product) ON (p.strength);

// A review edge is keyed by (customer, product), but the review itself is
// identified by review_id. The relay uses this index to remove the old edge
// before creating the new one when a review is corrected.
CREATE INDEX review_id IF NOT EXISTS FOR ()-[r:REVIEWED]-() ON (r.review_id);
