#!/bin/sh
# ===========================================================================
# metrics_run.sh - one controlled measurement window
#
# Resets the cumulative statistics, drives 30 s of 50-client checkouts while
# sampling wait events, then reports latency percentiles, CPU and memory.
# Run from scripts/metrics.ps1 / metrics.sh; do not run it by hand mid-load.
# ===========================================================================
set -eu
cd /tmp
rm -f pgbench_log.* /tmp/bench.out

q() { psql -U postgres -d ecommerce -qAt -c "$1" >/dev/null; }
q "SELECT pg_stat_statements_reset()"
q "SELECT pg_stat_reset()"
q "SELECT pg_stat_reset_shared('bgwriter')"
q "SELECT pg_stat_reset_shared('checkpointer')"
q "SELECT pg_stat_reset_shared('wal')"
q "SELECT pg_stat_reset_shared('io')"

cpu0=$(awk '/usage_usec/ {print $2}' /sys/fs/cgroup/cpu.stat)
t0=$(date +%s%N)

pgbench -n -U postgres -d ecommerce -c 50 -j 8 -T 30 -l \
        -f /perf/checkout_pgbench.sql > /tmp/bench.out 2>&1 &
pid=$!

i=1
while [ "$i" -le 3 ]; do
  sleep 8
  echo "--- wait sample $i ---"
  psql -U postgres -d ecommerce -c "
    SELECT wait_event_type, wait_event, count(*) AS backends
    FROM pg_stat_activity
    WHERE backend_type = 'client backend'
      AND state = 'active'
      AND pid <> pg_backend_pid()
    GROUP BY 1, 2
    ORDER BY 3 DESC
    LIMIT 8;"
  i=$((i + 1))
done

wait $pid || true

t1=$(date +%s%N)
cpu1=$(awk '/usage_usec/ {print $2}' /sys/fs/cgroup/cpu.stat)

echo '--- pgbench summary ---'
grep -E 'number of transactions|failed transactions|latency average|latency stddev|^tps =' /tmp/bench.out || true

echo '--- latency percentiles, per transaction (ms) ---'
cat /tmp/pgbench_log.* 2>/dev/null | awk '{print $3}' | sort -n | awk '
  { a[NR] = $1 }
  END {
    if (NR == 0) { print "no samples"; exit }
    printf "p50=%.3f p95=%.3f p99=%.3f p99.9=%.3f max=%.3f n=%d\n",
      a[int(NR * 0.50) + 1] / 1000,
      a[int(NR * 0.95) + 1] / 1000,
      a[int(NR * 0.99) + 1] / 1000,
      a[int(NR * 0.999) + 1] / 1000,
      a[NR] / 1000, NR
  }'

echo '--- resource utilization ---'
ncpu=$(nproc)
elapsed_us=$(( (t1 - t0) / 1000 ))
awk -v a="$cpu0" -v b="$cpu1" -v e="$elapsed_us" -v n="$ncpu" \
  'BEGIN { printf "cpu_util_pct=%.1f (%d vCPU visible)\n", (b - a) / e / n * 100, n }'
awk -v m="$(cat /sys/fs/cgroup/memory.current)" \
  'BEGIN { printf "memory_current=%.0f MiB\n", m / 1048576 }'
