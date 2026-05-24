-- ============================================================
-- ISSUE #13: Checkpoint & WAL Misconfiguration → I/O Spikes & Slow Writes
-- ============================================================
-- RESET: nothing persistent (ALTER SYSTEM changes need manual rollback;
--        we only SET session-level values and show monitoring queries)

\c prod_issues_demo

-- ============================================================
-- WHY IT HAPPENS:
--   PostgreSQL writes every change to WAL (Write-Ahead Log) first for
--   crash safety, then flushes dirty shared_buffer pages to disk at
--   checkpoints. Two common misconfigurations:
--
--   A) checkpoint_completion_target = 0.5 (default)
--      Tells Postgres to write all dirty pages within 50% of the
--      checkpoint interval. On a write-heavy system this creates a
--      thundering herd of I/O every N minutes — query latency spikes,
--      disk throughput saturates.
--
--   B) wal_buffers too small (default = -1 → auto = 1/32 of shared_buffers,
--      min 64kB, capped at 16MB). On high-write workloads, WAL buffer
--      contention adds latency to every write transaction.
--
--   C) max_wal_size too small → forced checkpoints (checkpoints_req)
--      rather than timed ones — more frequent, more disruptive.
-- ============================================================

-- ── Current WAL/checkpoint settings ─────────────────────────
SELECT name, setting, unit, short_desc
FROM pg_settings
WHERE name IN (
    'checkpoint_timeout',
    'checkpoint_completion_target',
    'max_wal_size',
    'min_wal_size',
    'wal_buffers',
    'wal_compression',
    'wal_level',
    'synchronous_commit',
    'full_page_writes'
)
ORDER BY name;

-- ── Checkpoint statistics — the key diagnostic (PG17) ───────
-- PG17 split pg_stat_bgwriter into pg_stat_checkpointer + pg_stat_bgwriter + pg_stat_io

SELECT
    num_timed                                           AS checkpoints_timed,
    num_requested                                       AS checkpoints_forced,  -- bad if >> timed
    ROUND(write_time / NULLIF(num_timed + num_requested, 0)::NUMERIC) AS avg_write_ms,
    ROUND(sync_time  / NULLIF(num_timed + num_requested, 0)::NUMERIC) AS avg_sync_ms,
    buffers_written                                     AS pages_at_checkpoint
FROM pg_stat_checkpointer;

SELECT
    buffers_clean,             -- bgwriter proactively flushed
    maxwritten_clean,          -- hit lru_maxpages limit → raise bgwriter_lru_maxpages
    buffers_alloc              -- new buffer allocations (forced evictions)
FROM pg_stat_bgwriter;

-- Backend I/O pressure (replaces old buffers_backend):
SELECT
    SUM(writes)     AS backend_writes,   -- pages written by backends themselves (bad)
    SUM(fsyncs)     AS backend_fsyncs,   -- backends doing fsync (very bad)
    SUM(evictions)  AS buffer_evictions  -- forced evictions from pool
FROM pg_stat_io
WHERE backend_type = 'client backend';

-- Interpretation:
--   checkpoints_forced / (timed + forced) > 10% → max_wal_size too small
--   backend_writes > 0 → shared_buffers too small; backends evict own pages
--   maxwritten_clean high → bgwriter_lru_maxpages too low

-- ── WAL write latency: synchronous_commit trade-off ──────────
-- Default: synchronous_commit = on → every COMMIT waits for WAL fsync.
-- Disabling it trades a small durability window for much higher throughput.

SHOW synchronous_commit;

-- Simulate write-heavy load with synchronous_commit ON vs OFF:
\timing on

-- ON (default — durable, slower)
SET synchronous_commit = on;
DO $$
BEGIN
    FOR i IN 1..500 LOOP
        UPDATE inventory SET updated_at = NOW()
        WHERE product_id = (1 + (i % 1000));
    END LOOP;
END $$;

-- OFF (async — up to wal_writer_delay ms of data loss on crash, much faster)
SET synchronous_commit = off;
DO $$
BEGIN
    FOR i IN 1..500 LOOP
        UPDATE inventory SET updated_at = NOW()
        WHERE product_id = (1 + (i % 1000));
    END LOOP;
END $$;

\timing off
SET synchronous_commit = on;  -- restore

-- ── FIX: recommended WAL/checkpoint config ───────────────────
-- In postgresql.conf (requires pg_reload_conf() or restart):
--
--   # Spread checkpoint I/O over 90% of the interval (reduces spikes)
--   checkpoint_completion_target = 0.9
--
--   # Allow more WAL before forcing a checkpoint (reduces checkpoints_req)
--   max_wal_size = 4GB        -- default 1GB; raise for write-heavy systems
--   min_wal_size = 1GB
--
--   # WAL buffers: 64MB is a good fixed value for write-heavy workloads
--   wal_buffers = 64MB        -- default auto (~4MB); raises WAL write throughput
--
--   # Compress WAL to reduce I/O (CPU trade-off)
--   wal_compression = on
--
--   # For non-critical data (queues, sessions, caches):
--   synchronous_commit = off  -- saves fsync latency, risks ~200ms of data
--
-- Apply without restart:
-- SELECT pg_reload_conf();

-- ── Detect I/O spike pattern ─────────────────────────────────
-- Watch checkpoints over time with this query (run repeatedly):
SELECT
    NOW()                                                           AS sampled_at,
    num_timed                                                       AS checkpoints_timed,
    num_requested                                                   AS checkpoints_forced,
    ROUND(write_time / NULLIF(num_timed + num_requested, 0)::NUMERIC) AS avg_write_ms,
    ROUND(sync_time  / NULLIF(num_timed + num_requested, 0)::NUMERIC) AS avg_sync_ms
FROM pg_stat_checkpointer;

-- If checkpoint_sync_time spikes periodically (every checkpoint_timeout seconds)
-- and avg_sync_ms is high → you have I/O spikes.
-- Fix: checkpoint_completion_target=0.9 spreads the writes more evenly.

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • checkpoint_completion_target=0.9 is almost always better than 0.5.
-- • checkpoints_req >> checkpoints_timed → raise max_wal_size.
-- • backend_writes > 0 in pg_stat_io → emergency signal; raise shared_buffers.
-- • synchronous_commit=off is safe for non-critical tables (sessions, jobs).
-- • wal_buffers=64MB is a safe raise for any write-heavy production system.
