#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== starting neo4j + incremental sync"
docker compose up -d --build neo4j sync

echo "== waiting for neo4j"
until docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 'RETURN 1' >/dev/null 2>&1; do
  sleep 3
done

echo "== applying graph constraints and indexes"
docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/model.cypher

echo "== waiting for the initial projection (first run only)"
deadline=$((SECONDS + 900))
while true; do
  out=$(docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 --format plain \
    "MATCH (s:SyncState {name:'ecommerce'}) WHERE s.bootstrapped_at IS NOT NULL RETURN count(s) AS ready;" \
    2>&1 || true)
  if grep -Eq '^1[[:space:]]*$' <<<"$out"; then
    break
  fi
  if (( SECONDS > deadline )); then
    docker compose logs --tail 50 sync
    echo "sync bootstrap did not finish; see the log above" >&2
    exit 1
  fi
  sleep 3
done

echo "== running graph queries"
docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/queries.cypher \
  2>&1 | tee nosql/results.txt

echo "== profiling graph queries (dbHits and rows per traversal)"
docker compose exec -T neo4j cypher-shell -u neo4j -p capstone123 -f /nosql/metrics.cypher \
  2>&1 | tee nosql/metrics.txt

echo "Saved to nosql/results.txt and nosql/metrics.txt"
