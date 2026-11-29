#!/bin/sh
# Sample what 100 concurrent checkouts are waiting on.
pgbench -n -U postgres -d ecommerce -c 100 -j 8 -T 24 \
        -f /perf/checkout_pgbench.sql > /tmp/wait_run.txt 2>&1 &
sleep 8
i=1
while [ "$i" -le 3 ]; do
  echo "--- sample $i ---"
  psql -U postgres -d ecommerce -c "
    SELECT wait_event_type, wait_event, count(*) AS backends
    FROM pg_stat_activity
    WHERE state = 'active'
      AND pid <> pg_backend_pid()
      AND backend_type = 'client backend'
    GROUP BY 1, 2
    ORDER BY backends DESC
    LIMIT 8;"
  sleep 4
  i=$((i + 1))
done
wait
echo '--- result ---'
grep -E 'tps =|latency average|failed' /tmp/wait_run.txt
