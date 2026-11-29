#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== starting postgres + neo4j"
docker compose up -d postgres neo4j

echo "== waiting for postgres"
until docker compose exec -T postgres pg_isready -U postgres -d ecommerce >/dev/null 2>&1; do
  sleep 2
done

for f in 01_schema 02_logic 03_security 04_seed_reference 05_seed_bulk 09_tuning; do
  echo "== $f.sql"
  docker compose exec -T postgres psql -U postgres -d ecommerce -v ON_ERROR_STOP=1 -f "/sql/$f.sql"
done

echo "== building the graph projection (no CSV)"
docker compose build sync
docker compose stop sync >/dev/null 2>&1 || true
docker compose run --rm -e BOOTSTRAP_ONLY=1 -e FORCE_BOOTSTRAP=1 sync
docker compose up -d sync

echo "== done: schema, logic, security, 1M orders / 3M lines, graph projection"
