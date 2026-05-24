-- ============================================================
-- ISSUE #11: shared_buffers Too Small → Cache Misses & Disk Reads
-- ============================================================
-- RESET: nothing persistent to undo

\c prod_issues_demo

-- ============================================================
-- WHY IT HAPPENS:
--   shared_buffers is PostgreSQL's own in-memory page cache — the
--   first thing consulted before hitting the OS page cache or disk.
--   The default is 128 MB. On a server with 16 GB RAM dedicated to
--   Postgres, that means 127.9 GB of RAM is doing nothing useful for
--   the buffer pool. Hot pages get evicted, causing physical reads on
--   every query that could have been served from RAM.
--
--   PostgreSQL also relies on the OS page cache as a second layer, so
--   reads that miss shared_buffers may still be fast if the OS cached
--   the page. But this is invisible to the query planner — it always
--   pays the kernel call overhead — and the OS cache is unmanaged and
--   shared with other processes.
--
-- DETECTABLE VIA:
--   EXPLAIN (ANALYZE, BUFFERS): "read=N" vs "hit=N" blocks
--   pg_statio_user_tables: heap_blks_hit / (heap_blks_hit + heap_blks_read)
--   pg_stat_bgwriter: buffers_clean, maxwritten_clean
-- ============================================================

-- ── Current setting ──────────────────────────────────────────
SHOW shared_buffers;

-- ── Cache hit ratio — the headline metric ────────────────────
-- Target: > 99% for an OLTP workload running long enough to warm up.
-- Fresh restarts or tiny shared_buffers will show much lower numbers.
SELECT
    relname                                        AS table_name,
    heap_blks_hit                                  AS cache_hits,
    heap_blks_read                                 AS disk_reads,
    ROUND(
        heap_blks_hit::NUMERIC
        / NULLIF(heap_blks_hit + heap_blks_read, 0) * 100, 2
    )                                              AS hit_ratio_pct
FROM pg_statio_user_tables
WHERE relname IN ('orders', 'order_items', 'products', 'users')
ORDER BY heap_blks_read DESC;

-- ── Index cache hit ratio ─────────────────────────────────────
SELECT
    relname                                        AS table_name,
    indexrelname                                   AS index_name,
    idx_blks_hit                                   AS cache_hits,
    idx_blks_read                                  AS disk_reads,
    ROUND(
        idx_blks_hit::NUMERIC
        / NULLIF(idx_blks_hit + idx_blks_read, 0) * 100, 2
    )                                              AS hit_ratio_pct
FROM pg_statio_user_indexes
WHERE relname IN ('orders', 'order_items')
ORDER BY idx_blks_read DESC
LIMIT 10;

-- ── Database-wide cache hit ratio ────────────────────────────
SELECT
    datname,
    blks_hit,
    blks_read,
    ROUND(blks_hit::NUMERIC / NULLIF(blks_hit + blks_read, 0) * 100, 2) AS hit_pct
FROM pg_stat_database
WHERE datname = 'prod_issues_demo';

-- ── Show buffer content: what's currently in shared_buffers ──
-- (requires pg_buffercache extension)
CREATE EXTENSION IF NOT EXISTS pg_buffercache;

SELECT
    c.relname                                      AS table_name,
    COUNT(*)                                       AS buffers_cached,
    pg_size_pretty(COUNT(*) * 8192)                AS cached_size,
    ROUND(COUNT(*) * 100.0
        / (SELECT COUNT(*) FROM pg_buffercache WHERE relfilenode IS NOT NULL), 2
    )                                              AS pct_of_pool
FROM pg_buffercache b
JOIN pg_class c ON c.relfilenode = b.relfilenode
WHERE b.relfilenode IS NOT NULL
GROUP BY c.relname
ORDER BY buffers_cached DESC
LIMIT 15;

-- ── EXPLAIN BUFFERS: see read vs hit per query ───────────────
-- After a cache flush (pg_prewarm / restart) this shows real reads.
-- Here we just demonstrate what to look for:

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT u.id, u.email, COUNT(o.id) AS order_count
FROM users u
JOIN orders o ON o.user_id = u.id
WHERE u.status = 'active'
GROUP BY u.id, u.email
ORDER BY order_count DESC
LIMIT 20;
-- "Buffers: shared hit=XXXX read=YYYY"
-- hit=  → served from shared_buffers (fast, ~0.1 µs/block)
-- read= → read from OS cache or disk  (slower, 1–100 µs/block)

-- ── bgwriter/checkpointer stats: sign of buffer pressure (PG17) ─
-- PG17 split the old pg_stat_bgwriter into three views:
--   pg_stat_bgwriter    → background writer (spreading dirty page writes)
--   pg_stat_checkpointer → checkpoint activity
--   pg_stat_io          → all I/O by backend type (new in PG16)

SELECT
    buffers_clean,             -- pages bgwriter proactively flushed
    maxwritten_clean,          -- bgwriter hit lru_maxpages limit (throttled)
    buffers_alloc              -- new buffers allocated (evictions from pool)
FROM pg_stat_bgwriter;
-- maxwritten_clean > 0 regularly means bgwriter_lru_maxpages is too low.

SELECT
    num_timed         AS checkpoints_timed,
    num_requested     AS checkpoints_forced,   -- high = max_wal_size too small
    write_time        AS checkpoint_write_ms,
    sync_time         AS checkpoint_sync_ms,
    buffers_written   AS buffers_at_checkpoint
FROM pg_stat_checkpointer;
-- num_requested >> num_timed → raise max_wal_size
-- high sync_time → I/O spikes at each checkpoint

-- Backend-level I/O pressure (PG16+):
SELECT
    backend_type,
    object,
    context,
    reads,
    hits,
    writes,
    evictions,                 -- pages evicted to make room (buffer pressure)
    fsyncs
FROM pg_stat_io
WHERE backend_type = 'client backend'
  AND object = 'relation'
  AND context = 'normal'
ORDER BY reads DESC;
-- High evictions from 'client backend' = shared_buffers too small.

-- ── FIX ──────────────────────────────────────────────────────
-- In postgresql.conf (requires restart):
--   shared_buffers = '4GB'        -- 25% of total RAM, up to ~40%
--   effective_cache_size = '12GB' -- 75% of total RAM (planner hint only)
--   huge_pages = try              -- Linux: enable huge pages for less TLB pressure

-- Check what would be safe for this machine:
SELECT
    pg_size_pretty(
        (SELECT setting::BIGINT FROM pg_settings WHERE name = 'shared_buffers') * 8192
    )                          AS current_shared_buffers,
    current_setting('shared_buffers') AS raw_setting;

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • Target > 99% cache hit ratio for steady-state OLTP.
-- • shared_buffers = 25% of RAM is the standard starting point.
-- • buffers_backend > 0 is an alarm — shared_buffers is too small.
-- • effective_cache_size does NOT allocate memory; it's a planner hint.
-- • After changing shared_buffers, use pg_prewarm to warm the cache fast.
