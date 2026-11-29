#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p perf/results

run_sql() {
  docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f "$1"
}

run_sql /perf/drop_indexes.sql

{
  echo "=== BEFORE (no performance indexes) ==="
  for q in /perf/q1.sql /perf/q2.sql /perf/q3.sql; do
    echo
    echo "--- $q ---"
    docker compose exec -T postgres psql -U postgres -d ecommerce -f "$q"
  done
} > perf/results/before.txt

run_sql /sql/06_indexes.sql

{
  echo "=== AFTER (B-tree + GIN) ==="
  for q in /perf/q1.sql /perf/q2.sql /perf/q3.sql; do
    echo
    echo "--- $q ---"
    docker compose exec -T postgres psql -U postgres -d ecommerce -f "$q"
  done
} > perf/results/after.txt

echo "Wrote perf/results/before.txt and perf/results/after.txt"
