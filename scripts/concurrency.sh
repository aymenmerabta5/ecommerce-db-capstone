#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p perf/results
log=perf/results/concurrency.txt

run_sql() {
  docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f "$1"
}

# pgbench exits non-zero when a client aborts; for the fixed checkout that is
# the expected result, so it must not abort this script.
run_pgbench() {
  docker compose exec -T postgres pgbench -n -U postgres -d ecommerce \
    -c 2 -j 2 -t 1 -f "$1" 2>&1 || true
}

run_sql /perf/naive_procedure.sql
run_sql /perf/concurrency_setup.sql

{
  echo "=== NAIVE (read-then-write): 2 concurrent checkouts, stock = 1 ==="
  run_pgbench /perf/naive_call.sql
  run_sql /perf/concurrency_check.sql
} > "$log"

run_sql /perf/concurrency_setup.sql

{
  echo
  echo "=== FIXED (conditional UPDATE): 2 concurrent checkouts, stock = 1 ==="
  run_pgbench /perf/fixed_call.sql
  run_sql /perf/concurrency_check.sql
} >> "$log"

echo "Saved to $log"
