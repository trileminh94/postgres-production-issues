-- ============================================================
-- ISSUE #8: Write Amplification — Index Overhead & Hot Updates
-- ============================================================
-- RESET: restore fillfactor and drop demo table

\c prod_issues_demo
ALTER TABLE orders RESET (fillfactor);
DROP TABLE IF EXISTS events_bad;

-- ============================================================
-- WHY IT HAPPENS:
--   Every index on a table must be updated on every INSERT/UPDATE/DELETE.
--   A table with 10 indexes has 10× the write cost of a table with 0.
--   PostgreSQL's HOT (Heap-Only Tuple) optimisation can skip index updates
--   for UPDATEs that don't change any indexed column — but only if there's
--   free space on the same heap page (controlled by fillfactor).
--   Tables with 100% fillfactor (default) never have free space for HOT.
-- ============================================================

\c prod_issues_demo

-- ── Measure current write overhead on orders ─────────────────
SELECT
    relname,
    n_tup_ins      AS inserts,
    n_tup_upd      AS updates,
    n_tup_del      AS deletes,
    n_tup_hot_upd  AS hot_updates,         -- HOT = no index update needed
    ROUND(n_tup_hot_upd::NUMERIC / NULLIF(n_tup_upd, 0) * 100, 1) AS hot_upd_pct
FROM pg_stat_user_tables
WHERE relname = 'orders';
-- A low hot_upd_pct means most updates are touching indexes unnecessarily.

-- ── Show current index sizes / count ─────────────────────────
SELECT
    indexrelname                                    AS index_name,
    pg_size_pretty(pg_relation_size(indexrelid))   AS index_size,
    idx_scan,
    idx_tup_read,
    idx_tup_fetch
FROM pg_stat_user_indexes
WHERE relname = 'orders'
ORDER BY pg_relation_size(indexrelid) DESC;

-- Identify unused indexes (costly to maintain, never read):
SELECT
    schemaname,
    relname       AS table_name,
    indexrelname  AS index_name,
    pg_size_pretty(pg_relation_size(indexrelid)) AS size,
    idx_scan      AS times_used
FROM pg_stat_user_indexes
WHERE idx_scan = 0
  AND schemaname = 'public'
ORDER BY pg_relation_size(indexrelid) DESC;

-- ── FIX 1: Set fillfactor < 100 for update-heavy tables ──────
-- Leaves free space on each heap page so HOT updates work in-place.
-- 70–80% is typical for frequently-updated tables.
ALTER TABLE orders SET (fillfactor = 80);

-- CLUSTER or VACUUM FULL needed to reclaim old pages and apply new fillfactor.
-- After that, updates to status/total (non-indexed cols) become HOT updates.
VACUUM (ANALYZE) orders;

-- ── FIX 2: Drop unused indexes ───────────────────────────────
-- Every unused index still costs a write on every INSERT/UPDATE/DELETE.
-- Safe pattern: rename first, drop after a week if nothing breaks.
-- DROP INDEX CONCURRENTLY idx_name;

-- ── FIX 3: Avoid over-indexing new tables ────────────────────
-- Bad pattern (over-indexed table):
CREATE TABLE IF NOT EXISTS events_bad (
    id         BIGSERIAL PRIMARY KEY,
    user_id    BIGINT,
    event_type TEXT,
    payload    JSONB,
    ts         TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS i1 ON events_bad(user_id);
CREATE INDEX IF NOT EXISTS i2 ON events_bad(event_type);
CREATE INDEX IF NOT EXISTS i3 ON events_bad(ts);
CREATE INDEX IF NOT EXISTS i4 ON events_bad(user_id, event_type);       -- redundant with i1
CREATE INDEX IF NOT EXISTS i5 ON events_bad((payload->>'session_id'));   -- rarely queried

-- A high-volume events table with 5 indexes = 5× write cost per insert.
-- For append-only tables, minimise indexes; query via partitioning + single index.

-- ── FIX 4: Batch inserts to amortise index overhead ──────────
-- BAD: 1000 individual INSERTs = 1000 × (indexes) index updates
-- GOOD: single INSERT ... VALUES (...), (...), (...) in one statement
--   Or COPY for bulk loads (fastest — bypasses row-level overhead).

-- ── HOW TO DETECT WRITE AMPLIFICATION ───────────────────────
-- Compare index count vs write rate:
SELECT
    relname,
    n_tup_ins + n_tup_upd + n_tup_del  AS total_writes,
    (SELECT COUNT(*) FROM pg_indexes WHERE tablename = ut.relname) AS index_count
FROM pg_stat_user_tables ut
WHERE relname IN ('orders', 'order_items', 'inventory')
ORDER BY total_writes DESC;

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • Each index = extra I/O on every write. Indexes are a read/write tradeoff.
-- • Drop unused indexes — they slow writes with zero read benefit.
-- • Set fillfactor = 70–80 on update-heavy tables to enable HOT updates.
-- • For append-only (events, logs) tables, minimise indexes; use partitioning.
-- • COPY is 10–100× faster than multi-row INSERT for bulk loads.
