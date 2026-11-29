#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p data perf/results

echo "== starting citus profile"
docker compose --profile citus up -d

for n in citus-coordinator citus-worker-1 citus-worker-2 citus-worker-3; do
  until docker compose exec -T "$n" pg_isready -U postgres -d ecommerce >/dev/null 2>&1; do
    sleep 3
  done
done

for w in citus-worker-1 citus-worker-2 citus-worker-3; do
  docker compose exec -T "$w" psql -U postgres -d ecommerce -c 'CREATE EXTENSION IF NOT EXISTS citus;'
done

citus_sql() {
  docker compose exec -T citus-coordinator psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f "$1"
}

echo "== registering workers"
citus_sql /sql/01_cluster.sql

echo "== creating reference + distributed tables"
citus_sql /sql/02_schema.sql

echo "== exporting 1M orders from the single node"
docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f /sql/citus/00_export.sql

echo "== loading into Citus"
citus_sql /sql/03_load.sql

echo "== single-node measurement"
docker compose exec -T postgres psql -U postgres -d ecommerce -f /perf/citus_single.sql \
  2>&1 | tee perf/results/citus_single.txt

echo "== distributed measurement"
citus_sql /sql/04_compare.sql 2>&1 | tee perf/results/citus_cluster.txt

echo "Done. Results in perf/results/citus_*.txt"
