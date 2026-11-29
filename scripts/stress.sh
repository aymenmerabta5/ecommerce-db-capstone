#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p perf/results
log=perf/results/stress.txt

echo "== restocking every product to 1,000,000 units"
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /perf/restock_all.sql >/dev/null

echo "== settling (waiting for autovacuum, then vacuum + checkpoint)"
while [ "$(docker compose exec -T postgres psql -U postgres -d ecommerce -tAc \
        "SELECT count(*) FROM pg_stat_activity WHERE backend_type='autovacuum worker';" | tr -d '[:space:]')" != "0" ]; do
  sleep 2
done
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 \
  -c "VACUUM (ANALYZE) shop.orders, shop.order_item, shop.inventory, shop.stock_movement;" \
  -c "CHECKPOINT;" >/dev/null

{
  echo "=== sustained checkout throughput: 50 clients, 60 s, synchronous_commit=on ==="
  echo "50 clients, 8 threads, one 60 s run; progress every 10 s"
  echo
} > "$log"

docker compose exec -T postgres pgbench -n -U postgres -d ecommerce \
  -c 50 -j 8 -T 60 -P 10 -f /perf/checkout_pgbench.sql 2>&1 | tee -a "$log"

echo "Saved to $log"
