-- ============================================================
-- ISSUE #12: random_page_cost Miscalibrated → Planner Avoids Indexes
-- ============================================================
-- RESET: nothing persistent to undo (SET is session-local)

\c prod_issues_demo

-- ============================================================
-- WHY IT HAPPENS:
--   The query planner decides between a sequential scan and an index
--   scan by comparing their estimated costs. random_page_cost is the
--   planner's assumed cost of reading one random page from disk relative
--   to seq_page_cost (default 1.0).
--
--   Default random_page_cost = 4.0  (calibrated for spinning HDDs)
--   On SSDs, random I/O is only 1.1–2× slower than sequential I/O.
--
--   With random_page_cost = 4.0 on an SSD, the planner OVERESTIMATES
--   the cost of index scans → it falls back to sequential scans even
--   when an index would be much faster.
--
--   On cloud VMs with network-attached storage (EBS, GCE PD) the
--   calibration changes again and needs measurement.
-- ============================================================

-- ── Ensure the relevant index exists ─────────────────────────
CREATE INDEX IF NOT EXISTS idx_orders_status       ON orders(status);
CREATE INDEX IF NOT EXISTS idx_orders_user_id      ON orders(user_id);
CREATE INDEX IF NOT EXISTS idx_orders_created_id   ON orders(created_at DESC, id DESC);

-- ── BAD: HDD-calibrated cost model on an SSD ─────────────────
SET random_page_cost = 4.0;
SET seq_page_cost    = 1.0;

-- The planner sees index scan cost as 4× per random page.
-- For a mid-selectivity query it may choose a seq scan instead.
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT id, user_id, total, created_at
FROM orders
WHERE user_id BETWEEN 1000 AND 1500   -- ~0.5% of rows
ORDER BY created_at DESC;

-- Force a case where the planner switches to seq scan:
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT id, status, total
FROM orders
WHERE status = 'pending'              -- ~20% of rows; borderline selectivity
ORDER BY created_at DESC
LIMIT 500;

-- ── GOOD: SSD-calibrated cost model ─────────────────────────
SET random_page_cost = 1.1;
SET seq_page_cost    = 1.0;

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT id, user_id, total, created_at
FROM orders
WHERE user_id BETWEEN 1000 AND 1500
ORDER BY created_at DESC;

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT id, status, total
FROM orders
WHERE status = 'pending'
ORDER BY created_at DESC
LIMIT 500;
-- With random_page_cost=1.1 the planner now prefers the index scan.

-- ── Observe the cost numbers change ──────────────────────────
-- Same query, two cost models side by side:
SET random_page_cost = 4.0;
EXPLAIN (FORMAT TEXT)
SELECT id FROM orders WHERE user_id = 42 ORDER BY created_at DESC;

SET random_page_cost = 1.1;
EXPLAIN (FORMAT TEXT)
SELECT id FROM orders WHERE user_id = 42 ORDER BY created_at DESC;
-- Watch how the estimated cost numbers change and which plan is chosen.

-- ── effective_cache_size: related planner hint ───────────────
-- This tells the planner how much data is cached in RAM (shared_buffers
-- + OS page cache). A low value makes index scans look more expensive
-- because the planner assumes more of them will hit disk.

SHOW effective_cache_size;

-- Too low → planner pessimistic about cache → avoids index scans:
SET effective_cache_size = '128MB';   -- absurdly low
EXPLAIN (FORMAT TEXT)
SELECT id FROM orders WHERE user_id = 42 ORDER BY created_at DESC;

-- Realistic value → planner trusts that hot pages are cached:
SET effective_cache_size = '4GB';
EXPLAIN (FORMAT TEXT)
SELECT id FROM orders WHERE user_id = 42 ORDER BY created_at DESC;

-- ── FIX: set these in postgresql.conf ────────────────────────
-- For SSD (local NVMe or fast SSD):
--   random_page_cost = 1.1
--   effective_cache_size = <total_ram × 0.75>
--
-- For cloud network-attached storage (EBS gp3, GCE PD SSD):
--   random_page_cost = 1.5–2.0   (higher latency than local SSD)
--
-- For spinning HDD:
--   random_page_cost = 4.0  (keep default)

-- Verify current values:
SELECT name, setting
FROM pg_settings
WHERE name IN ('random_page_cost', 'seq_page_cost', 'effective_cache_size');

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • random_page_cost=4.0 is wrong for any SSD — it silently breaks plans.
-- • Set random_page_cost=1.1 for local SSD; 1.5–2.0 for cloud block storage.
-- • effective_cache_size is memory-free — it just shapes planner estimates.
-- • If EXPLAIN picks a seq scan on a selective query with an index, suspect
--   random_page_cost or effective_cache_size before blaming the index.
