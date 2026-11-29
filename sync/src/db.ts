import pg from 'pg';
import type { PoolClient } from 'pg';
import neo4j from 'neo4j-driver';
import { config } from './config.ts';

// seq and count(*) are int8; at this scale they fit in a JS number.
pg.types.setTypeParser(20, (value: string) => Number(value));

export const pool = new pg.Pool({
  connectionString: config.pgUrl,
  max: 5,
});

export const driver = neo4j.driver(
  config.neo4jUrl,
  neo4j.auth.basic(config.neo4jUser, config.neo4jPassword),
  { disableLosslessIntegers: true }
);

export type Neo4jSession = ReturnType<typeof driver.session>;

export async function withSession<T>(
  fn: (session: Neo4jSession) => Promise<T>
): Promise<T> {
  const session = driver.session();
  try {
    return await fn(session);
  } finally {
    await session.close();
  }
}

export function toNumber(value: unknown): number | null {
  if (value == null) return null;
  if (typeof value === 'number') return value;
  if (
    typeof value === 'object' &&
    value !== null &&
    'toNumber' in value &&
    typeof (value as { toNumber: () => number }).toNumber === 'function'
  ) {
    return (value as { toNumber: () => number }).toNumber();
  }
  const n = Number(value);
  return Number.isFinite(n) ? n : null;
}

// ---------------------------------------------------------------------------
// Single-writer guard. Two relays applying different batches would interleave
// the additive BOUGHT_WITH updates and corrupt the pair counts. The lock is a
// session-level advisory lock, held on one dedicated connection for the life
// of the process.
// ---------------------------------------------------------------------------

const LEADER_LOCK_KEY = 727201;
const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

let leaderClient: PoolClient | null = null;
let closed = false;

export async function acquireLeaderLock(): Promise<void> {
  if (leaderClient) return;
  for (;;) {
    const client = await pool.connect();
    const { rows } = await client.query<{ locked: boolean }>(
      'SELECT pg_try_advisory_lock($1) AS locked',
      [LEADER_LOCK_KEY]
    );
    if (rows[0]?.locked) {
      leaderClient = client;
      return;
    }
    client.release();
    console.log(
      '[sync] another sync process holds the leader lock; waiting 5s'
    );
    await sleep(5000);
  }
}

async function releaseLeaderLock(): Promise<void> {
  if (!leaderClient) return;
  const client = leaderClient;
  leaderClient = null;
  try {
    await client.query('SELECT pg_advisory_unlock($1)', [LEADER_LOCK_KEY]);
  } catch {
    // The connection may already be gone; the lock dies with the session.
  } finally {
    client.release();
  }
}

export async function close(): Promise<void> {
  if (closed) return;
  closed = true;
  await releaseLeaderLock().catch(() => {});
  await pool.end().catch(() => {});
  await driver.close().catch(() => {});
}
