-- ============================================================
-- ISSUE #1: Missing Indexes → Sequential Scans
-- ============================================================
-- RESET: undo everything this script adds so you can re-run cleanly

\c prod_issues_demo
DROP INDEX IF EXISTS idx_orders_status;
DROP INDEX IF EXISTS idx_orders_pending;
DROP INDEX IF EXISTS idx_orders_user_id;
DROP INDEX IF EXISTS idx_order_items_order;
DROP INDEX IF EXISTS idx_order_items_product;

-- ============================================================
-- WHY IT HAPPENS:
--   PostgreSQL can only use an index if one exists for the filtered/sorted
--   column(s). Without one the planner falls back to a Sequential Scan —
--   reading every row in the table. At 500k rows this is slow; at 50M it
--   can take minutes and saturate I/O for all other queries.
--
-- COMMON TRAPS:
--   a) Filtering by a high-traffic column (status, user_id)
--   b) Sorting / GROUP BY on unindexed column
--   c) Missing index on FK column (order_items.order_id)
--   d) Low-cardinality columns where a partial index beats a full one
-- ============================================================

\c prod_issues_demo

-- ── 1a. Full table scan on status filter ────────────────────
-- BAD: scans all 500k orders to find ~10% that are 'pending'
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT id, user_id, total
FROM orders
WHERE status = 'pending';

-- ── 1b. FK lookup without index ─────────────────────────────
-- BAD: for every order we want items — full scan of order_items (2M rows)
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT o.id, oi.product_id, oi.quantity
FROM orders o
JOIN order_items oi ON oi.order_id = o.id
WHERE o.user_id = 42;

-- ── HOW TO DETECT ────────────────────────────────────────────
-- Look for "Seq Scan" with high rows in EXPLAIN output.
-- Or query pg_stat_user_tables for tables with many sequential scans:

SELECT
    relname          AS table_name,
    seq_scan,
    seq_tup_read,
    idx_scan,
    n_live_tup       AS live_rows,
    ROUND(seq_scan::NUMERIC / NULLIF(seq_scan + idx_scan, 0) * 100, 1) AS seq_scan_pct
FROM pg_stat_user_tables
WHERE relname IN ('orders', 'order_items')
ORDER BY seq_scan DESC;

-- ── FIX ──────────────────────────────────────────────────────

-- Standard index for equality + range queries on status
CREATE INDEX CONCURRENTLY idx_orders_status      ON orders(status);

-- Partial index: only index the actionable statuses (much smaller, faster)
CREATE INDEX CONCURRENTLY idx_orders_pending     ON orders(created_at)
    WHERE status = 'pending';

-- FK indexes — always add these; missing FK indexes cause nested-loop hell
CREATE INDEX CONCURRENTLY idx_orders_user_id     ON orders(user_id);
CREATE INDEX CONCURRENTLY idx_order_items_order  ON order_items(order_id);
CREATE INDEX CONCURRENTLY idx_order_items_product ON order_items(product_id);

-- ── AFTER FIX: same queries, now use Index Scan ───────────────
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT id, user_id, total
FROM orders
WHERE status = 'pending';

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT o.id, oi.product_id, oi.quantity
FROM orders o
JOIN order_items oi ON oi.order_id = o.id
WHERE o.user_id = 42;

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • Every FK column should have an index (PostgreSQL does NOT add them auto).
-- • Partial indexes beat full indexes when you only query a small subset.
-- • CONCURRENTLY lets you add indexes without locking writes (takes longer).
-- • Check pg_stat_user_tables.seq_scan regularly in production.
