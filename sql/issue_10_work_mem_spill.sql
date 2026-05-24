-- ============================================================
-- ISSUE #10: work_mem Too Low → Disk Spills on Sort / Hash Join
-- ============================================================
-- RESET: nothing persistent to undo (SET is session-local)

\c prod_issues_demo
-- Ensure the reset of any leftover temp files is clean
DISCARD TEMP;

-- ============================================================
-- WHY IT HAPPENS:
--   work_mem controls the RAM budget for a single sort or hash-table
--   operation inside a query. The default is 4 MB. If the operation
--   needs more, PostgreSQL spills to disk temp files — silently.
--   One complex query can use work_mem MULTIPLE TIMES (once per sort
--   node, once per hash join, etc.), and each concurrent session gets
--   its own budget. So: 100 connections × 5 ops × 64 MB = 32 GB RAM
--   consumed if you set it too high. The knob cuts both ways.
--
-- DETECTABLE VIA:
--   EXPLAIN ANALYZE: "Sort Method: external merge  Disk: NkB"
--                    "Batches: N" (>1 means hash join spilled to disk)
--   pg_stat_statements: temp_blks_read / temp_blks_written > 0
-- ============================================================

-- ── Show current setting ─────────────────────────────────────
SHOW work_mem;

-- ── BAD: force a disk spill by setting work_mem absurdly low ─
SET work_mem = '64kB';

-- A sort over 500k orders — will spill to disk
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT user_id, COUNT(*) AS order_count, SUM(total) AS revenue
FROM orders
GROUP BY user_id
ORDER BY revenue DESC
LIMIT 100;
-- Look for: "Sort Method: external merge  Disk: NkB"
-- or:       "Batches: N" where N > 1 (hash agg/join spilled)

-- A hash join that also spills
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT o.user_id, p.category, SUM(oi.quantity) AS units_sold
FROM orders o
JOIN order_items oi ON oi.order_id = o.id
JOIN products p    ON p.id = oi.product_id
GROUP BY o.user_id, p.category
ORDER BY units_sold DESC
LIMIT 50;

-- ── GOOD: give it enough RAM ─────────────────────────────────
SET work_mem = '32MB';

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT user_id, COUNT(*) AS order_count, SUM(total) AS revenue
FROM orders
GROUP BY user_id
ORDER BY revenue DESC
LIMIT 100;
-- Look for: "Sort Method: quicksort  Memory: NkB"  (in-memory)
-- or:       "Batches: 1"  (hash join fits in RAM)

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT o.user_id, p.category, SUM(oi.quantity) AS units_sold
FROM orders o
JOIN order_items oi ON oi.order_id = o.id
JOIN products p    ON p.id = oi.product_id
GROUP BY o.user_id, p.category
ORDER BY units_sold DESC
LIMIT 50;

-- ── Detect spills from pg_stat_statements ────────────────────
-- temp_blks_written > 0 means the query spilled to disk at least once
SELECT
    LEFT(query, 80)                         AS query_snippet,
    calls,
    ROUND(mean_exec_time::NUMERIC, 1)       AS mean_ms,
    temp_blks_written,
    temp_blks_read
FROM pg_stat_statements
WHERE temp_blks_written > 0
ORDER BY temp_blks_written DESC
LIMIT 10;

-- ── FIX: recommended approach ────────────────────────────────
-- 1. Set a safe global default (4–16 MB for OLTP):
--      ALTER SYSTEM SET work_mem = '16MB';
--      SELECT pg_reload_conf();
--
-- 2. Override per session for known heavy queries (analytics, reports):
--      SET LOCAL work_mem = '256MB';   -- applies only to current transaction
--      <run expensive query>
--
-- 3. Override per role for analytics users:
--      ALTER ROLE analyst SET work_mem = '128MB';
--
-- The rule of thumb: safe_work_mem = (RAM × 0.25) / (max_connections × 3)

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • Default 4 MB is almost always too low for aggregations on large tables.
-- • Disk spills are silent — you won't see errors, just slow queries.
-- • Don't raise work_mem globally on a busy OLTP server; raise it per-role.
-- • Monitor temp_blks_written in pg_stat_statements to catch spills early.
