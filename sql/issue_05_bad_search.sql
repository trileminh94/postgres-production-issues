-- ============================================================
-- ISSUE #5: Inefficient Search Patterns
-- ============================================================
-- THREE ANTI-PATTERNS:
--   5a. LIKE '%keyword%' — leading wildcard kills B-tree index
--   5b. OR on multiple columns — optimizer can't merge indexes well
--   5c. Implicit type cast on indexed column — index silently skipped
-- ============================================================
-- RESET: drop everything this script creates

\c prod_issues_demo
DROP INDEX   IF EXISTS idx_products_name_btree;
DROP INDEX   IF EXISTS idx_products_name_trgm;
DROP INDEX   IF EXISTS idx_products_fts;
ALTER TABLE  products DROP COLUMN IF EXISTS search_vector;
DROP TABLE   IF EXISTS demo_cast;

-- ============================================================

-- ── 5a. LIKE with leading wildcard ───────────────────────────
-- BAD: B-tree index on name is useless for prefix-unknown searches
CREATE INDEX IF NOT EXISTS idx_products_name_btree ON products(name);

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, name, price FROM products
WHERE name LIKE '%Phone%';          -- seq scan; index cannot be used

-- FIX A: pg_trgm GIN index — supports arbitrary LIKE / ILIKE patterns
CREATE INDEX IF NOT EXISTS idx_products_name_trgm
    ON products USING GIN (name gin_trgm_ops);

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, name, price FROM products
WHERE name ILIKE '%phone%';         -- now uses the GIN index

-- FIX B: Full-text search for natural language queries
ALTER TABLE products ADD COLUMN IF NOT EXISTS
    search_vector TSVECTOR
    GENERATED ALWAYS AS (
        to_tsvector('english', COALESCE(name,'') || ' ' || COALESCE(category,''))
    ) STORED;

CREATE INDEX IF NOT EXISTS idx_products_fts
    ON products USING GIN (search_vector);

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, name, category
FROM products
WHERE search_vector @@ plainto_tsquery('english', 'phone electronics');

-- ── 5b. OR across columns — optimizer challenge ───────────────
-- BAD: even with separate indexes, OR forces a bitmap heap scan or seq scan
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM orders
WHERE status = 'pending'
   OR user_id = 100;                -- optimizer may choose seq scan

-- FIX: rewrite as UNION ALL (each branch uses its own index)
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM orders WHERE status = 'pending'
UNION ALL
SELECT id FROM orders WHERE user_id = 100 AND status != 'pending';

-- ── 5c. Implicit type cast disables index ────────────────────
-- Suppose the app passes user_id as a VARCHAR (common ORM / driver bug)

-- This uses the index (correct type):
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM orders WHERE user_id = 42;

-- This may NOT use the index (cast forces full scan):
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM orders WHERE user_id = '42';   -- implicit cast TEXT→BIGINT
-- PostgreSQL usually handles bigint↔text cast safely, but on VARCHAR PKs
-- the reverse (numeric literal vs varchar column) always breaks:

CREATE TABLE IF NOT EXISTS demo_cast (
    code VARCHAR(20) PRIMARY KEY,
    val  INT
);
INSERT INTO demo_cast VALUES ('00100', 1) ON CONFLICT DO NOTHING;

-- BAD: WHERE code = 100  (integer literal vs varchar column)
EXPLAIN SELECT * FROM demo_cast WHERE code = 100;    -- seq scan / cast issue

-- GOOD: always match the column type
EXPLAIN SELECT * FROM demo_cast WHERE code = '00100';  -- index scan

-- ── HOW TO DETECT ────────────────────────────────────────────
-- In pg_stat_statements find slow LIKE queries:
SELECT
    LEFT(query, 100)                      AS query_snippet,
    calls,
    ROUND(mean_exec_time::NUMERIC, 2)     AS mean_ms,
    ROUND(total_exec_time::NUMERIC, 0)    AS total_ms
FROM pg_stat_statements
WHERE query ILIKE '%LIKE%'
ORDER BY total_exec_time DESC
LIMIT 10;

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • LIKE 'prefix%' can use a B-tree index; LIKE '%suffix' cannot.
-- • Use pg_trgm GIN index for substring/ILIKE search on text columns.
-- • Use tsvector/GIN for natural language full-text queries.
-- • Always pass values in the same type as the column — check ORM bindings.
-- • UNION ALL is usually faster than OR on different indexed columns.
