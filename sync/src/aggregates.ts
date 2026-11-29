import { withSession } from './db.ts';
import { AGGREGATES } from './cypher.ts';

// Recompute Product.strength / degree from the BOUGHT_WITH edges.
// Run after the bootstrap and periodically from the relay; never per request.
// Each statement gets its own transaction: the first pass touches every
// Product, and one combined transaction can exceed Neo4j's memory limit.
export async function refreshAggregates(): Promise<void> {
  for (const query of AGGREGATES) {
    await withSession((session) =>
      session.executeWrite((tx) => tx.run(query))
    );
  }
}
