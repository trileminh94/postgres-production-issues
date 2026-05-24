-- ============================================================
-- ISSUE #4: Table Bloat from Dead Tuples (MVCC overhead)
-- ============================================================
-- RESET: reclaim dead tuples and restore default autovacuum settings

\c prod_issues_demo
ALTER TABLE orders RESET (
    autovacuum_vacuum_scale_factor,
    autovacuum_analyze_scale_factor,
    autovacuum_vacuum_cost_delay
);
VACUUM (ANALYZE) orders;

-- ============================================================
-- WHY IT HAPPENS:
--   PostgreSQL's MVCC model never overwrites rows in place. Every UPDATE
--   writes a NEW version of the row and marks the old one as dead.
--   VACUUM is supposed to reclaim dead tuples, but if:
--     • autovacuum is too slow (default thresholds too high for busy tables)
--     • a long-running transaction holds an old snapshot (xmin horizon)
--     • autovacuum is disabled
--   ...dead tuples accumulate. The table grows even though logical data hasn't.
--   This inflates sequential scans, index scans, and cache pressure.
-- ============================================================

\c prod_issues_demo

-- ── Create the bloat scenario ────────────────────────────────
-- Simulate a high-churn "order status update" loop (common in prod).
-- We'll update 10k orders repeatedly so dead tuples pile up.

DO $$
DECLARE i INT;
BEGIN
    FOR i IN 1..20 LOOP
        -- Flip pending→processing→paid to generate dead tuples
        UPDATE orders SET status = 'processing', updated_at = NOW()
        WHERE status = 'pending' AND id % 50 = 0;

        UPDATE orders SET status = 'paid', updated_at = NOW()
        WHERE status = 'processing' AND id % 50 = 0;

        UPDATE orders SET status = 'pending', updated_at = NOW()
        WHERE status = 'paid' AND id % 50 = 0;
    END LOOP;
END $$;

-- ── Detect dead tuples ───────────────────────────────────────

-- Method 1: pg_stat_user_tables (lightweight, always available)
SELECT
    relname             AS table_name,
    n_live_tup          AS live_rows,
    n_dead_tup          AS dead_rows,
    ROUND(n_dead_tup::NUMERIC / NULLIF(n_live_tup + n_dead_tup, 0) * 100, 1) AS dead_pct,
    last_vacuum,
    last_autovacuum,
    last_analyze,
    last_autoanalyze
FROM pg_stat_user_tables
WHERE relname = 'orders';

-- Method 2: pgstattuple extension (accurate but takes a table lock briefly)
SELECT
    table_len,
    dead_tuple_count,
    dead_tuple_len,
    ROUND(dead_tuple_percent, 1) AS dead_pct,
    free_space,
    ROUND(free_percent, 1)       AS free_pct
FROM pgstattuple('orders');

-- Method 3: Estimate bloat from pg_class (no lock, approximate)
SELECT
    relname,
    pg_size_pretty(pg_total_relation_size(oid))  AS total_size,
    pg_size_pretty(pg_relation_size(oid))        AS table_size,
    pg_size_pretty(pg_indexes_size(oid))         AS index_size
FROM pg_class
WHERE relname = 'orders';

-- ── Check autovacuum settings ─────────────────────────────────
SELECT name, setting, unit, short_desc
FROM pg_settings
WHERE name IN (
    'autovacuum',
    'autovacuum_vacuum_threshold',
    'autovacuum_vacuum_scale_factor',
    'autovacuum_analyze_threshold',
    'autovacuum_analyze_scale_factor',
    'autovacuum_vacuum_cost_delay',
    'autovacuum_max_workers'
)
ORDER BY name;

-- Default scale_factor = 0.2 means vacuum triggers after 20% of rows are dead.
-- On a 10M-row table that's 2M dead rows before autovacuum runs! Fix below.

-- ── FIX: Tune autovacuum per-table for high-churn tables ─────
ALTER TABLE orders SET (
    autovacuum_vacuum_scale_factor   = 0.02,  -- trigger at 2% dead (not 20%)
    autovacuum_analyze_scale_factor  = 0.01,
    autovacuum_vacuum_cost_delay     = 2      -- ms; lower = less throttling
);

-- Or run VACUUM manually to reclaim dead tuples immediately:
VACUUM (VERBOSE, ANALYZE) orders;

-- VACUUM FULL rewrites the table (reclaims disk space) but locks the table:
-- VACUUM FULL orders;   -- only use during maintenance window!

-- ── FIX: Prevent xmin horizon bloat from long transactions ───
-- The biggest bloat cause is an open transaction holding an old snapshot.
-- Any row deleted/updated AFTER that snapshot can't be vacuumed.

-- Find the oldest transaction snapshot (the bloat culprit):
SELECT
    pid,
    backend_xmin,
    NOW() - xact_start AS age,
    LEFT(query, 60)    AS query
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY backend_xmin ASC
LIMIT 5;

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • Every UPDATE in PostgreSQL creates a dead row. Bloat is inevitable
--   without proper vacuuming.
-- • Lower autovacuum_vacuum_scale_factor to 0.01–0.05 for hot tables.
-- • Long-running transactions (idle-in-transaction) block vacuum — kill them.
-- • pg_stat_user_tables.n_dead_tup is your first alert metric.
-- • Never run VACUUM FULL in production unless in a maintenance window.
