-- ============================================================
-- ISSUE #6: OFFSET Pagination — Gets Slower As You Page Deeper
-- ============================================================
-- RESET: drop objects this script creates

\c prod_issues_demo
DROP INDEX    IF EXISTS idx_orders_created_id;
DROP FUNCTION IF EXISTS approx_count(regclass);

-- ============================================================
-- WHY IT HAPPENS:
--   OFFSET N tells PostgreSQL to scan and DISCARD the first N rows before
--   returning the next page. Page 1 reads 10 rows. Page 10000 reads
--   100,010 rows and throws away 100,000 of them. At page 100k on a 10M
--   row table this dominates CPU and I/O.
--   Under load many concurrent deep-page requests can DoS the DB.
-- ============================================================

\c prod_issues_demo

-- ── BAD: classic OFFSET pagination ───────────────────────────
-- Page 1 — fast (offset = 0)
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, user_id, status, total, created_at
FROM orders
ORDER BY created_at DESC
LIMIT 20 OFFSET 0;

-- Page 2500 — slow (offset = 49980, must scan ~50k rows to discard them)
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, user_id, status, total, created_at
FROM orders
ORDER BY created_at DESC
LIMIT 20 OFFSET 49980;

-- ── Measure the cost difference ─────────────────────────────
\timing on
SELECT id FROM orders ORDER BY created_at DESC LIMIT 20 OFFSET 0;
SELECT id FROM orders ORDER BY created_at DESC LIMIT 20 OFFSET 49980;
SELECT id FROM orders ORDER BY created_at DESC LIMIT 20 OFFSET 499980;
\timing off

-- ── FIX: Keyset (cursor) pagination ──────────────────────────
-- Add a composite index to support the keyset lookup efficiently:
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_orders_created_id
    ON orders(created_at DESC, id DESC);

-- Page 1: no cursor
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, user_id, status, total, created_at
FROM orders
ORDER BY created_at DESC, id DESC
LIMIT 20;
-- Save last row's (created_at, id) as the cursor for the next page.

-- Page 2: pass last row values as the cursor
-- Replace '2024-06-01 00:00:00+00' and 250000 with actual last-row values:
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, user_id, status, total, created_at
FROM orders
WHERE (created_at, id) < ('2024-06-01 00:00:00+00', 250000)
ORDER BY created_at DESC, id DESC
LIMIT 20;
-- Cost is O(1) regardless of how deep the page is — index seek, not scan.

\timing on
-- Keyset at "page 2500" equivalent position (still O(1))
SELECT id, created_at FROM orders
WHERE (created_at, id) < ('2024-06-01 00:00:00+00', 250000)
ORDER BY created_at DESC, id DESC
LIMIT 20;
\timing off

-- ── BONUS: COUNT(*) is also expensive — avoid it on every page ──
-- BAD: SELECT COUNT(*) FROM orders WHERE status='pending'  — full scan
-- BETTER: use pg_stat_user_tables for approximate counts:

SELECT relname, n_live_tup AS approx_count
FROM pg_stat_user_tables
WHERE relname = 'orders';

-- Or use an estimated count function:
CREATE OR REPLACE FUNCTION approx_count(tbl REGCLASS)
RETURNS BIGINT LANGUAGE SQL STABLE AS $$
    SELECT reltuples::BIGINT FROM pg_class WHERE oid = tbl;
$$;

SELECT approx_count('orders');

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • OFFSET cost grows linearly with page depth — it's O(offset + limit).
-- • Keyset pagination is O(1) regardless of depth; use it for infinite scroll.
-- • Keyset requires a stable sort key; (created_at, id) is a common choice.
-- • Avoid SELECT COUNT(*) on large tables in hot paths; cache or approximate.
-- • Expose "load more" / cursor-based APIs, not page numbers, from the start.
