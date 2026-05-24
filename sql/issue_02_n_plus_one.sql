-- ============================================================
-- ISSUE #2: N+1 Query Pattern — Two Forms, Two Detection Methods
-- ============================================================
-- RESET: clear pg_stat_statements so call counts start from zero

\c prod_issues_demo
SET pg_stat_statements.track = 'all';
DO $$ BEGIN
    PERFORM pg_stat_statements_reset();
    RAISE NOTICE 'pg_stat_statements reset OK';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'Cannot reset pg_stat_statements — call counts reflect cumulative history';
END $$;

-- ============================================================
-- TWO DISTINCT FORMS OF N+1:
--
--   FORM A — Application-level N+1 (ORM lazy loading)
--     App fires 1 query to get N parent rows, then fires N separate
--     queries for children. Each is an independent round-trip.
--     → Visible in pg_stat_statements as calls=N for the inner query.
--
--   FORM B — SQL-level N+1 (correlated subquery)
--     A single SQL statement contains a subquery that references the
--     outer row — Postgres re-executes it once per parent row.
--     → Invisible to pg_stat_statements (calls=1 always).
--     → Only detectable via EXPLAIN ANALYZE: look for SubPlan + loops=N.
--
-- This script demonstrates both forms and how to detect each.
-- ============================================================


-- ════════════════════════════════════════════════════════════
-- FORM A: Application-level N+1
-- ════════════════════════════════════════════════════════════

-- BAD: simulate what an ORM does — N separate round-trips
DO $$
DECLARE
    ord_id BIGINT;
    dummy  BIGINT;
BEGIN
    FOR ord_id IN
        SELECT id FROM orders WHERE status = 'pending' LIMIT 200
    LOOP
        SELECT COUNT(*), SUM(quantity)
        INTO dummy, dummy
        FROM order_items
        WHERE order_id = ord_id;   -- fired 200 times individually
    END LOOP;
END $$;

-- ── Detection: pg_stat_statements shows calls=200 ────────────
-- calls=200 for the inner query is the smoking gun.
-- In production: calls >> expected_endpoint_hits for a cheap parameterised query.


-- ════════════════════════════════════════════════════════════
-- FORM B: SQL-level N+1 — correlated subquery
-- ════════════════════════════════════════════════════════════
-- This is ONE query from pg_stat_statements' perspective (calls=1).
-- But Postgres executes the subquery once per outer row — identical
-- to the ORM loop, just happening inside the SQL engine.

-- BAD: two correlated subqueries, each re-executed 200 times
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT
    o.id,
    o.total,
    (SELECT COUNT(*)      FROM order_items oi WHERE oi.order_id = o.id) AS item_count,
    (SELECT SUM(quantity) FROM order_items oi WHERE oi.order_id = o.id) AS total_qty
FROM orders o
WHERE o.status = 'pending'
LIMIT 200;

-- ── Detection: read the EXPLAIN ANALYZE output ───────────────
-- Look for these patterns:
--
--   SubPlan 1
--     ->  Aggregate  (actual time=0.003..0.003 rows=1 loops=200)
--           ->  Index Scan ... (actual time=... loops=200)
--
-- "loops=200" means this node executed 200 times — one per parent row.
-- Total cost of the subplan = (actual time per loop) × loops.
-- It will NOT appear in pg_stat_statements as a separate entry.

-- Confirm pg_stat_statements is blind to it:
SELECT
    LEFT(query, 80)                        AS query_snippet,
    calls,
    ROUND(mean_exec_time::NUMERIC, 3)      AS mean_ms,
    ROUND(shared_blks_hit::NUMERIC, 0)     AS blks_hit,
    ROUND(shared_blks_read::NUMERIC, 0)    AS blks_read
FROM pg_stat_statements
WHERE query ILIKE '%SELECT COUNT%order_items%'
   OR query ILIKE '%SELECT SUM%order_items%'
ORDER BY calls DESC
LIMIT 5;
-- Result: 0 rows (or calls=1 for the outer query).
-- The 200 subquery executions are aggregated into the parent query entry.


-- ════════════════════════════════════════════════════════════
-- HOW TO DETECT FORM B IN PRODUCTION: auto_explain
-- ════════════════════════════════════════════════════════════
-- auto_explain logs full EXPLAIN ANALYZE plans for slow queries
-- automatically — no manual EXPLAIN needed.
-- It surfaces SubPlan+loops patterns in the PostgreSQL log.
--
-- Setup (requires server restart — add to postgresql.conf):
--   shared_preload_libraries = 'auto_explain'
--   auto_explain.log_min_duration = 1000   -- log plans for queries > 1s
--   auto_explain.log_analyze = on          -- include actual rows/loops
--   auto_explain.log_buffers = on
--   auto_explain.log_nested_statements = on  -- catch subplans in functions
--
-- After restart, slow queries append their full plan to the PG log:
--   docker logs realtime-db-1 2>&1 | grep -A 40 "duration:.*plan:"
-- Look for any "SubPlan" node where "Actual Loops" >> 1.

-- ── Ad-hoc: extract SubPlan loops from EXPLAIN JSON ──────────
-- Run EXPLAIN (ANALYZE, FORMAT JSON), save to a variable, then query it.
-- Here we use a DO block to capture and inspect the JSON plan:

DO $$
DECLARE
    plan_json JSONB;
    node      JSONB;
BEGIN
    -- Capture the JSON plan of the correlated-subquery query
    EXECUTE $q$
        EXPLAIN (ANALYZE, FORMAT JSON)
        SELECT o.id,
            (SELECT COUNT(*) FROM order_items oi WHERE oi.order_id = o.id)
        FROM orders o
        WHERE o.status = 'pending'
        LIMIT 200
    $q$ INTO plan_json;

    -- Walk the top-level plan nodes and report SubPlan loops
    FOR node IN
        SELECT jsonb_path_query(
            plan_json,
            '$.** ? (@."Parent Relationship" == "SubPlan")'
        )
    LOOP
        RAISE NOTICE 'Node: %, Relationship: SubPlan, Loops: %, TotalTime: % ms',
            node->>'Node Type',
            node->>'Actual Loops',
            ROUND((node->>'Actual Total Time')::NUMERIC
                  * (node->>'Actual Loops')::NUMERIC, 2);
    END LOOP;
END $$;
-- Output: "Loops: 200, TotalTime: X ms" — the SQL N+1 signature.
-- Any SubPlan node with Loops >> 1 is a hidden N+1 inside a single SQL query.


-- ════════════════════════════════════════════════════════════
-- THE FIX: rewrite correlated subqueries as JOINs
-- ════════════════════════════════════════════════════════════

-- GOOD: single pass — hash join or nested loop index scan, loops=1
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT
    o.id,
    o.total,
    COUNT(oi.id)     AS item_count,
    SUM(oi.quantity) AS total_qty
FROM orders o
LEFT JOIN order_items oi ON oi.order_id = o.id
WHERE o.status = 'pending'
GROUP BY o.id, o.total
LIMIT 200;
-- No SubPlan nodes. The join node may show loops>1 on the inner side
-- but it's driven by an index seek, not a full re-scan.

-- GOOD: LATERAL for top-N-per-parent (replaces correlated subquery in SELECT)
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT u.id, u.email, recent.id AS order_id, recent.total
FROM users u
CROSS JOIN LATERAL (
    SELECT id, total
    FROM orders
    WHERE user_id = u.id
    ORDER BY created_at DESC
    LIMIT 3
) AS recent
WHERE u.status = 'active'
LIMIT 50;
-- LATERAL is like a controlled correlated subquery: the inner query runs
-- once per outer row, but the planner knows about it and can index-seek.


-- ════════════════════════════════════════════════════════════
-- DETECTION CHEAT SHEET
-- ════════════════════════════════════════════════════════════
--
--  Form A (ORM/app loop)       │ Form B (correlated subquery)
--  ────────────────────────────┼──────────────────────────────
--  pg_stat_statements calls=N  │ pg_stat_statements calls=1
--  Many short queries          │ One query, long total time
--  Detect: high calls ratio    │ Detect: SubPlan + loops=N in EXPLAIN
--  Fix: eager load / JOIN      │ Fix: rewrite as JOIN or LATERAL
--  ────────────────────────────┼──────────────────────────────
--
-- Production setup to catch Form B automatically:
--   In postgresql.conf:
--     shared_preload_libraries = 'auto_explain'
--     auto_explain.log_min_duration = 1000   -- log plans for queries > 1s
--     auto_explain.log_analyze = on
--     auto_explain.log_nested_statements = on
--   Then grep logs for "loops=" values greater than ~10.
