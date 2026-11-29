#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p perf/results
log=perf/results/scale.txt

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
  echo "=== checkout scaling: 60 s per point, 1M order table ==="
  echo "clients  tps        latency_ms  failed"
} > "$log"

for c in 10 25 50 100; do
  # Drain the previous point's dirty pages so each measurement starts from
  # the same place; otherwise the disk backlog is charged to the next run.
  docker compose exec -T postgres psql -U postgres -d ecommerce -c "CHECKPOINT;" >/dev/null
  sleep 3
  j=$(( c < 8 ? c : 8 ))
  r=$(docker compose exec -T postgres pgbench -n -U postgres -d ecommerce \
        -c "$c" -j "$j" -T 60 -f /perf/checkout_pgbench.sql 2>&1 || true)
  tps=$(sed -n 's/^tps = \([0-9.]*\).*/\1/p' <<<"$r" | tail -1)
  lat=$(sed -n 's/^latency average = \([0-9.]*\).*/\1/p' <<<"$r" | tail -1)
  fail=$(sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p' <<<"$r" | tail -1)
  printf '%-8s %-10s %-11s %s\n' "$c" "$tps" "$lat" "$fail" | tee -a "$log"
done

echo "Saved to $log"

