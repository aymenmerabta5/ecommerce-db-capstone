import { pool, withSession } from './db.ts';
import { config } from './config.ts';
import { UPSERT, DELETE, SET_STATE } from './cypher.ts';
import { getSyncState } from './state.ts';
import { refreshAggregates } from './aggregates.ts';
import type { ChangeEvent, ChangeRow, Entity } from './types.ts';

const log = (...args: unknown[]): void =>
  console.log(new Date().toISOString(), '[sync]', ...args);

const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

interface Group {
  entity: Entity;
  op: 'U' | 'D';
  rows: ChangeEvent[];
}

let running = false;

async function readLastSeq(): Promise<number> {
  const state = await getSyncState();
  if (!state || state.lastSeq == null) {
    log('no SyncState found; starting from seq 0');
    return 0;
  }
  return state.lastSeq;
}

// Collapse consecutive events of the same entity/operation into one UNWIND
// batch, but preserve the order of the log. A delete followed by an insert of
// the same key must apply in that order.
//
// Order events are never collapsed: each one carries a pair_delta that must be
// applied exactly once, and the synced_seq guard depends on seq order.
// Other entities are full-row snapshots, so the newest event for a key wins.
function runs(events: ChangeEvent[]): Group[] {
  const groups: Group[] = [];
  for (const event of events) {
    const op = event.op === 'D' ? 'D' : 'U';

    if (event.entity === 'order') {
      groups.push({ entity: event.entity, op, rows: [event] });
      continue;
    }

    const last = groups.at(-1);
    if (last && last.entity === event.entity && last.op === op) {
      const index = last.rows.findIndex(
        (row) => row.entity_key === event.entity_key
      );
      if (index >= 0) last.rows[index] = event;
      else last.rows.push(event);
    } else {
      groups.push({ entity: event.entity, op, rows: [event] });
    }
  }
  return groups;
}

async function applyBatch(events: ChangeEvent[], seq: number): Promise<void> {
  const groups = runs(events);
  await withSession((session) =>
    session.executeWrite(async (tx) => {
      for (const group of groups) {
        const query =
          group.op === 'D' ? DELETE[group.entity] : UPSERT[group.entity];
        await tx.run(query, { rows: group.rows });
      }
      await tx.run(SET_STATE, { seq });
    })
  );
}

async function pruneLog(seq: number): Promise<void> {
  try {
    await pool.query('DELETE FROM sync.change_log WHERE seq <= $1', [seq]);
  } catch (err) {
    log(`log prune failed (will retry): ${(err as Error).message}`);
  }
}

export async function startRelay(): Promise<void> {
  running = true;
  let lastSeq = await readLastSeq();
  let lastAgg = Date.now();
  let dirtyPairs = false;
  let failures = 0;

  log(`relay started at seq ${lastSeq}`);

  // Best-effort cleanup if a previous process applied a batch but failed to
  // delete the rows. Re-applying would be idempotent anyway.
  await pruneLog(lastSeq);

  while (running) {
    // Derived aggregates are refreshed off the request path: promptly after a
    // pair change (throttled) and periodically even when the log is idle.
    const pairDue =
      dirtyPairs && Date.now() - lastAgg >= config.aggregateMinMs;
    const intervalDue = Date.now() - lastAgg >= config.aggregateRefreshMs;
    if (pairDue || intervalDue) {
      try {
        await refreshAggregates();
        lastAgg = Date.now();
        dirtyPairs = false;
        log('product strength/degree refreshed');
      } catch (err) {
        log(`aggregate refresh failed: ${(err as Error).message}`);
      }
    }

    let rows: ChangeRow[];
    try {
      ({ rows } = await pool.query<ChangeRow>(
        `SELECT seq, entity, op, entity_key, payload
           FROM sync.change_log
          WHERE seq > $1
          ORDER BY seq
          LIMIT $2`,
        [lastSeq, config.batchSize]
      ));
    } catch (err) {
      log(`poll failed: ${(err as Error).message}; retrying`);
      await sleep(config.retryDelayMs);
      continue;
    }

    if (rows.length === 0) {
      await sleep(config.pollMs);
      continue;
    }

    const events: ChangeEvent[] = rows.map((row) => ({
      ...row.payload,
      entity: row.entity,
      op: row.op,
      entity_key: row.entity_key,
      seq: Number(row.seq),
    }));
    const nextSeq = events.at(-1)!.seq;
    const pairChanged = events.some(
      (event) =>
        event.entity === 'order' && Number(event.pair_delta ?? 0) !== 0
    );

    try {
      await applyBatch(events, nextSeq);
    } catch (err) {
      // The Neo4j transaction rolled back; the watermark did not move. Retry
      // the same batch after a backoff, then fail loudly if it is poison.
      failures += 1;
      const message = (err as Error).message;
      if (failures >= config.maxRetries) {
        log(
          `batch at seq ${nextSeq} failed ${failures} times: ${message}; giving up`
        );
        throw err;
      }
      const backoff = Math.min(
        config.retryDelayMs * 2 ** (failures - 1),
        30000
      );
      log(
        `batch at seq ${nextSeq} failed (${failures}/${config.maxRetries}): ` +
          `${message}; retrying in ${backoff}ms`
      );
      await sleep(backoff);
      continue;
    }

    failures = 0;
    lastSeq = nextSeq;
    if (pairChanged) dirtyPairs = true;
    log(`applied ${events.length} events, watermark=${lastSeq}`);
    await pruneLog(lastSeq);
  }

  log('relay stopped');
}

export function stopRelay(): void {
  running = false;
}
