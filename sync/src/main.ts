import { config } from './config.ts';
import { close, acquireLeaderLock } from './db.ts';
import { waitForShopSchema, waitForData, ensureChangeLog } from './schema.ts';
import { ensureNeo4jSchema } from './neo4j-schema.ts';
import { getSyncState } from './state.ts';
import { bootstrap } from './bootstrap.ts';
import { startRelay, stopRelay } from './relay.ts';

const log = (...args: unknown[]): void =>
  console.log(new Date().toISOString(), '[sync]', ...args);

async function main(): Promise<void> {
  await waitForShopSchema();
  await waitForData();
  await acquireLeaderLock();
  await ensureChangeLog();
  await ensureNeo4jSchema();

  const state = await getSyncState();

  if (config.bootstrapOnly) {
    if (state && !config.forceBootstrap) {
      log(`already bootstrapped at seq ${state.lastSeq}; nothing to do`);
    } else {
      await bootstrap();
    }
    return;
  }

  if (config.skipBootstrap) {
    log('bootstrap skipped by SKIP_BOOTSTRAP=1');
  } else if (!state || config.forceBootstrap) {
    await bootstrap();
  } else {
    log(`already bootstrapped at seq ${state.lastSeq}`);
  }

  relay = startRelay();
  await relay;
}

// Assigned once the relay loop starts. The signal handler waits for it so an
// in-flight batch commits (or rolls back) before the driver is closed, instead
// of exiting on a fixed timer in the middle of a Neo4j transaction.
let relay: Promise<void> | null = null;
let shuttingDown = false;

async function shutdown(signal: string): Promise<void> {
  if (shuttingDown) return;
  shuttingDown = true;
  log(`${signal}: stopping`);
  stopRelay();

  const force = setTimeout(() => {
    log('relay did not stop in 10s; exiting');
    process.exit(1);
  }, 10000);

  try {
    if (relay) await relay;
    await close();
    clearTimeout(force);
    process.exit(0);
  } catch (err) {
    console.error(err);
    process.exit(1);
  }
}

for (const signal of ['SIGINT', 'SIGTERM'] as const) {
  process.on(signal, () => {
    shutdown(signal).catch((err) => {
      console.error(err);
      process.exit(1);
    });
  });
}

main()
  .then(async () => {
    await close();
  })
  .catch(async (err) => {
    console.error(err);
    await close().catch(() => {});
    process.exit(1);
  });
