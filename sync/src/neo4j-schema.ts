import { withSession } from './db.ts';
import { NEO4J_SCHEMA } from './cypher.ts';

export async function ensureNeo4jSchema(): Promise<void> {
  await withSession(async (session) => {
    for (const query of NEO4J_SCHEMA) {
      await session.run(query);
    }
  });
  console.log('[sync] Neo4j constraints and indexes are ready');
}
