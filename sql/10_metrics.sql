\pset pager off
\echo '--- 1. database counters and cache hit ratio (this run) ---'

SELECT datname,
       xact_commit,
       xact_rollback,
       deadlocks,
       blks_read,
       blks_hit,
       round(100.0 * blks_hit / nullif(blks_hit + blks_read, 0), 3) AS cache_hit_pct,
       round(blk_read_time::numeric, 1)  AS read_ms,
       round(blk_write_time::numeric, 1) AS write_ms
FROM pg_stat_database
WHERE datname = 'ecommerce';

\echo '--- 2. per-table cache hit ratio (top 8 by I/O) ---'
SELECT relname,
       heap_blks_read,
       heap_blks_hit,
       round(100.0 * heap_blks_hit / nullif(heap_blks_hit + heap_blks_read, 0), 3) AS heap_hit_pct,
       idx_blks_read,
       idx_blks_hit,
       round(100.0 * idx_blks_hit / nullif(idx_blks_hit + idx_blks_read, 0), 3) AS idx_hit_pct
FROM pg_statio_user_tables
WHERE schemaname = 'shop'
ORDER BY heap_blks_read + idx_blks_read DESC
LIMIT 8;

\echo '--- 3. top statements by total time (query targeting) ---'
SELECT calls,
       rows,
       round(total_exec_time::numeric, 1) AS total_ms,
       round(mean_exec_time::numeric, 3)  AS mean_ms,
       round(100.0 * shared_blks_hit / nullif(shared_blks_hit + shared_blks_read, 0), 2) AS cache_hit_pct,
       round(rows::numeric / nullif(calls, 0), 1) AS rows_per_call,
       left(regexp_replace(query, '\s+', ' ', 'g'), 90) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = 'ecommerce')
ORDER BY total_exec_time DESC
LIMIT 8;

\echo '--- 4. HOT update ratio and dead tuples (write amplification) ---'
SELECT relname,
       n_tup_upd,
       n_tup_hot_upd,
       round(100.0 * n_tup_hot_upd / nullif(n_tup_upd, 0), 1) AS hot_pct,
       n_dead_tup,
       n_live_tup,
       last_autovacuum
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
  AND n_tup_upd > 0
ORDER BY n_tup_upd DESC
LIMIT 6;

\echo '--- 5. WAL and checkpoints (this run) ---'
SELECT wal_records,
       wal_fpi,
       pg_size_pretty(wal_bytes) AS wal,
       wal_buffers_full,
       round(wal_write_time::numeric, 1) AS wal_write_ms,
       round(wal_sync_time::numeric, 1)  AS wal_sync_ms
FROM pg_stat_wal;

SELECT num_timed,
       num_requested,
       buffers_written,
       round(write_time::numeric, 1) AS write_ms,
       round(sync_time::numeric, 1)  AS sync_ms
FROM pg_stat_checkpointer;

\echo '--- 6. disk I/O by backend (top 6 by write time) ---'
SELECT backend_type,
       object,
       sum(reads)  AS reads,
       sum(writes) AS writes,
       round(sum(write_time)::numeric, 1) AS write_ms,
       sum(fsyncs) AS fsyncs,
       round(sum(fsync_time)::numeric, 1) AS fsync_ms
FROM pg_stat_io
GROUP BY 1, 2
ORDER BY sum(write_time) DESC NULLS LAST
LIMIT 6;

\echo '--- 7. unused indexes (write cost with no read benefit) ---'
SELECT relname,
       indexrelname,
       idx_scan,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE schemaname = 'shop'
  AND idx_scan = 0
ORDER BY pg_relation_size(indexrelid) DESC
LIMIT 8;

\echo '--- 8. largest tables ---'
SELECT relname,
       pg_size_pretty(pg_total_relation_size(relid)) AS total
FROM pg_statio_user_tables
WHERE schemaname = 'shop'
ORDER BY pg_total_relation_size(relid) DESC
LIMIT 8;
