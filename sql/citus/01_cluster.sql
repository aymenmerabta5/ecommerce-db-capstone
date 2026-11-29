-- ===========================================================================
-- Citus cluster bootstrap (run on the coordinator)
-- ===========================================================================
\set ON_ERROR_STOP on

CREATE EXTENSION IF NOT EXISTS citus;

-- Workers must be able to reach the coordinator by its compose service name.
SELECT citus_set_coordinator_host('citus-coordinator', 5432);

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_dist_node WHERE nodename = 'citus-worker-1') THEN
        PERFORM citus_add_node('citus-worker-1', 5432);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_dist_node WHERE nodename = 'citus-worker-2') THEN
        PERFORM citus_add_node('citus-worker-2', 5432);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_dist_node WHERE nodename = 'citus-worker-3') THEN
        PERFORM citus_add_node('citus-worker-3', 5432);
    END IF;
END $$;

SELECT * FROM citus_get_active_worker_nodes();
