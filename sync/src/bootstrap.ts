import { pool, withSession } from './db.ts';
import { config } from './config.ts';
import type { OrderItem } from './types.ts';
import {
  UPSERT,
  BOOTSTRAP,
  RESET_GRAPH,
  SET_BOOTSTRAPPED,
} from './cypher.ts';
import { refreshAggregates } from './aggregates.ts';

const log = (...args: unknown[]): void => console.log('[sync]', ...args);

type CategoryRow = {
  category_id: number;
  name: string;
  parent_id: number | null;
};

type CategoryEdgeRow = {
  category_id: number;
  parent_id: number;
};

type ProductRow = {
  product_id: number;
  sku: string;
  name: string;
  category_id: number;
  price: string;
  is_active: boolean;
};

type CustomerRow = {
  customer_id: number;
  full_name: string;
  city: string | null;
  is_active: boolean;
};

type OrderRow = {
  order_id: number;
  customer_id: number;
  status: string;
  ordered_at: string;
  total: number;
  items: OrderItem[];
};

type ReviewRow = {
  review_id: number;
  product_id: number;
  customer_id: number;
  rating: number;
};

type PairRow = {
  p1: number;
  p2: number;
  cnt: number;
};

async function applyRows(
  query: string,
  rows: readonly object[]
): Promise<void> {
  await withSession((session) =>
    session.executeWrite((tx) => tx.run(query, { rows }))
  );
}

const SYNCED_TABLES = [
  'customer',
  'product',
  'category',
  'review',
  'orders',
] as const;

async function setTriggers(enabled: boolean): Promise<void> {
  const action = enabled ? 'ENABLE' : 'DISABLE';
  for (const table of SYNCED_TABLES) {
    await pool.query(`ALTER TABLE shop.${table} ${action} TRIGGER USER`);
  }
}

async function resetGraph(): Promise<void> {
  // Autocommit: IN TRANSACTIONS is rejected inside an explicit transaction.
  // Awaiting the driver Result waits for every batch to finish.
  await withSession(async (session) => {
    await session.run(RESET_GRAPH);
  });
}

// ---------------------------------------------------------------------------
// Reference data
// ---------------------------------------------------------------------------

async function loadCategories(): Promise<void> {
  let last = 0;
  for (;;) {
    const { rows } = await pool.query<CategoryRow>(
      `SELECT category_id, name, parent_id
         FROM shop.category
        WHERE category_id > $1
        ORDER BY category_id
        LIMIT $2`,
      [last, config.bootstrapBatchSize]
    );
    if (rows.length === 0) break;
    await applyRows(UPSERT.category, rows);
    last = rows.at(-1)!.category_id;
  }

  // Second pass: the hierarchy, after every category node exists.
  last = 0;
  for (;;) {
    const { rows } = await pool.query<CategoryEdgeRow>(
      `SELECT category_id, parent_id
         FROM shop.category
        WHERE parent_id IS NOT NULL AND category_id > $1
        ORDER BY category_id
        LIMIT $2`,
      [last, config.bootstrapBatchSize]
    );
    if (rows.length === 0) break;
    await applyRows(BOOTSTRAP.categoryEdge, rows);
    last = rows.at(-1)!.category_id;
  }
  log('categories loaded');
}

async function loadProducts(): Promise<void> {
  let last = 0;
  let total = 0;
  for (;;) {
    const { rows } = await pool.query<ProductRow>(
      `SELECT product_id, sku, name, category_id, price, is_active
         FROM shop.product
        WHERE product_id > $1
        ORDER BY product_id
        LIMIT $2`,
      [last, config.bootstrapBatchSize]
    );
    if (rows.length === 0) break;
    await applyRows(UPSERT.product, rows);
    last = rows.at(-1)!.product_id;
    total += rows.length;
  }
  log(`products loaded: ${total}`);
}

async function loadCustomers(): Promise<void> {
  let last = 0;
  let total = 0;
  for (;;) {
    const { rows } = await pool.query<CustomerRow>(
      `SELECT customer_id, full_name,
              (ship_address).city AS city, is_active
         FROM shop.customer
        WHERE customer_id > $1
        ORDER BY customer_id
        LIMIT $2`,
      [last, config.bootstrapBatchSize]
    );
    if (rows.length === 0) break;
    await applyRows(UPSERT.customer, rows);
    last = rows.at(-1)!.customer_id;
    total += rows.length;
  }
  log(`customers loaded: ${total}`);
}

// ---------------------------------------------------------------------------
// Orders (with their basket) and reviews
// ---------------------------------------------------------------------------

async function loadOrders(): Promise<void> {
  let last = 0;
  let total = 0;
  for (;;) {
    const { rows } = await pool.query<OrderRow>(
      `SELECT o.order_id, o.customer_id, o.status,
              to_char(o.ordered_at AT TIME ZONE 'UTC',
                      'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS ordered_at,
              o.total::float8 AS total,
              coalesce(
                jsonb_agg(jsonb_build_object(
                  'product_id', oi.product_id,
                  'qty',        oi.qty,
                  'unit_price', oi.unit_price
                ) ORDER BY oi.product_id)
                FILTER (WHERE oi.product_id IS NOT NULL),
                '[]'::jsonb) AS items
         FROM shop.orders o
         LEFT JOIN shop.order_item oi ON oi.order_id = o.order_id
        WHERE o.order_id > $1 AND o.order_id <= $2
        GROUP BY o.order_id
        ORDER BY o.order_id
        LIMIT $3`,
      [last, config.bootstrapOrderCutoff, config.bootstrapBatchSize]
    );
    if (rows.length === 0) break;

    // seq 0 / pair_delta 0: the order graph is loaded here, the pair edges
    // are built in one pass below, not per order.
    const events = rows.map((row) => ({ ...row, seq: 0, pair_delta: 0 }));
    await applyRows(UPSERT.order, events);
    last = rows.at(-1)!.order_id;
    total += rows.length;
  }
  log(`orders loaded: ${total}`);
}

async function loadReviews(): Promise<void> {
  let last = 0;
  let total = 0;
  for (;;) {
    const { rows } = await pool.query<ReviewRow>(
      `SELECT review_id, product_id, customer_id, rating
         FROM shop.review
        WHERE review_id > $1 AND review_id <= $2
        ORDER BY review_id
        LIMIT $3`,
      [last, config.bootstrapReviewCutoff, config.bootstrapBatchSize]
    );
    if (rows.length === 0) break;
    await applyRows(UPSERT.review, rows);
    last = rows.at(-1)!.review_id;
    total += rows.length;
  }
  log(`reviews loaded: ${total}`);
}

// ---------------------------------------------------------------------------
// Derived co-purchase edges. Built once, in keyset batches, from Postgres.
// Cancelled orders are excluded so the bootstrap agrees with the incremental
// pair_delta rule (a cancelled order never contributes a pair).
// ---------------------------------------------------------------------------

async function loadPairs(): Promise<void> {
  let lastP1 = 0;
  let lastP2 = 0;
  let total = 0;
  for (;;) {
    const { rows } = await pool.query<PairRow>(
      `SELECT a.product_id AS p1, b.product_id AS p2, count(*)::int AS cnt
         FROM shop.order_item a
         JOIN shop.order_item b
           ON a.order_id = b.order_id
          AND a.product_id < b.product_id
         JOIN shop.orders o ON o.order_id = a.order_id
        WHERE a.order_id <= $1
          AND o.status NOT IN ('cancelled', 'refunded')
          AND (a.product_id, b.product_id) > ($2::int, $3::int)
        GROUP BY a.product_id, b.product_id
       HAVING count(*) >= 2
        ORDER BY a.product_id, b.product_id
        LIMIT $4`,
      [
        config.bootstrapOrderCutoff,
        lastP1,
        lastP2,
        config.bootstrapBatchSize,
      ]
    );
    if (rows.length === 0) break;
    await applyRows(BOOTSTRAP.pairUpsert, rows);
    lastP1 = rows.at(-1)!.p1;
    lastP2 = rows.at(-1)!.p2;
    total += rows.length;
  }
  log(`BOUGHT_WITH pairs loaded: ${total}`);
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

export async function bootstrap(): Promise<void> {
  log(
    `bootstrap start: orders <= ${config.bootstrapOrderCutoff}, ` +
      `reviews <= ${config.bootstrapReviewCutoff}`
  );

  // Freeze the log while the graph is rebuilt. The change log is truncated at
  // the end, so a write during this window would not be replayed; run the
  // bootstrap during a quiet period (the capstone's load is a batch job).
  await setTriggers(false);
  try {
    await resetGraph();
    await loadCategories();
    await loadProducts();
    await loadCustomers();
    await loadOrders();
    await loadReviews();
    await loadPairs();
    await refreshAggregates();

    await pool.query('TRUNCATE sync.change_log RESTART IDENTITY');
    await withSession((session) =>
      session.executeWrite((tx) => tx.run(SET_BOOTSTRAPPED))
    );
  } finally {
    await setTriggers(true);
  }

  log('bootstrap complete; watermark = 0');
}
