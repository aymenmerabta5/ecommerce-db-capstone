import fs from 'node:fs';
import { pool } from './db.ts';

const sleep = (ms: number): Promise<void> =>
  new Promise((resolve) => setTimeout(resolve, ms));

interface SchemaRow {
  orders: string | null;
  items: string | null;
  customer: string | null;
  product: string | null;
}

export async function waitForShopSchema(): Promise<void> {
  for (;;) {
    const { rows } = await pool.query<SchemaRow>(
      `SELECT to_regclass('shop.orders') AS orders,
              to_regclass('shop.order_item') AS items,
              to_regclass('shop.customer') AS customer,
              to_regclass('shop.product') AS product`
    );
    const row = rows[0];
    if (row?.orders && row.items && row.customer && row.product) return;
    console.log(
      '[sync] waiting for the shop schema (run sql/01_schema.sql first)'
    );
    await sleep(2000);
  }
}

// The bulk seed commits 1M orders in one transaction, so an empty orders table
// means the load is still pending. Bootstrapping before that commit would build
// a graph from an empty database and then miss the COPY, which fires no triggers.
export async function waitForData(): Promise<void> {
  for (;;) {
    const { rows } = await pool.query<{ ready: boolean }>(
      `SELECT EXISTS (SELECT 1 FROM shop.orders) AS ready`
    );
    if (rows[0]?.ready) return;
    console.log(
      '[sync] waiting for data (shop.orders is empty; run scripts/load)'
    );
    await sleep(5000);
  }
}

export async function ensureChangeLog(): Promise<void> {
  const sql = fs.readFileSync(
    new URL('../sql/01_change_log.sql', import.meta.url),
    'utf8'
  );
  await pool.query(sql);
  console.log('[sync] change-log schema and triggers are ready');
}
