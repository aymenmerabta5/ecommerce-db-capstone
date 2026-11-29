export interface Config {
  pgUrl: string;
  neo4jUrl: string;
  neo4jUser: string;
  neo4jPassword: string;
  batchSize: number;
  pollMs: number;
  bootstrapBatchSize: number;
  bootstrapOrderCutoff: number;
  bootstrapReviewCutoff: number;
  aggregateRefreshMs: number;
  aggregateMinMs: number;
  maxRetries: number;
  retryDelayMs: number;
  forceBootstrap: boolean;
  bootstrapOnly: boolean;
  skipBootstrap: boolean;
}

const num = (value: string | undefined, fallback: number): number => {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
};

export const config: Config = {
  // Host defaults (bun src/main.ts). Docker Compose overrides these with service names.
  pgUrl:
    process.env.PG_URL ??
    'postgres://postgres:postgres@localhost:5433/ecommerce',
  neo4jUrl: process.env.NEO4J_URL ?? 'bolt://localhost:7687',
  neo4jUser: process.env.NEO4J_USER ?? 'neo4j',
  neo4jPassword: process.env.NEO4J_PASSWORD ?? 'capstone123',

  batchSize: num(process.env.BATCH_SIZE, 2000),
  pollMs: num(process.env.POLL_MS, 1000),
  bootstrapBatchSize: num(process.env.BOOTSTRAP_BATCH_SIZE, 2000),

  // The capstone graph is scoped to the first 20k orders; the relay grows it
  // with every later order. Raise the cutoff to load more history.
  bootstrapOrderCutoff: num(process.env.BOOTSTRAP_ORDER_CUTOFF, 20000),
  bootstrapReviewCutoff: num(process.env.BOOTSTRAP_REVIEW_CUTOFF, 20000),

  // Full strength/degree refresh: at most once per interval when idle, and
  // soon after a batch that changed pair counts.
  aggregateRefreshMs: num(process.env.AGGREGATE_REFRESH_MS, 300000),
  aggregateMinMs: num(process.env.AGGREGATE_MIN_MS, 5000),

  maxRetries: num(process.env.MAX_RETRIES, 10),
  retryDelayMs: num(process.env.RETRY_DELAY_MS, 2000),

  forceBootstrap: process.env.FORCE_BOOTSTRAP === '1',
  bootstrapOnly: process.env.BOOTSTRAP_ONLY === '1',
  skipBootstrap: process.env.SKIP_BOOTSTRAP === '1',
};
