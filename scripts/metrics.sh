#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p perf/results
log=perf/results/metrics.txt

echo "== restocking every product"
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
  echo "=== controlled 30 s checkout window: 50 clients, 8 threads, statistics reset first ==="
} > "$log"

docker compose exec -T postgres sh /perf/metrics_run.sh 2>&1 | tee -a "$log"

{
  echo "=== cumulative dashboard for the same window ==="
} >> "$log"

docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 \
  -f /sql/10_metrics.sql 2>&1 | tee -a "$log"

echo "Saved to $log"
