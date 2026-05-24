-- ============================================================
-- ISSUE #3: Lock Contention and Deadlocks
-- ============================================================
-- RESET: restore any rows touched during the demo

\c prod_issues_demo
-- Restore the two orders used in the deadlock demo to a known status
UPDATE orders SET status = 'pending' WHERE id IN (1, 2);
-- Reset any orders that got stuck in 'processing' from a partial run
UPDATE orders SET status = 'pending' WHERE status = 'processing';
-- Reset timeouts to PostgreSQL defaults (no-op if already default)
ALTER ROLE postgres RESET idle_in_transaction_session_timeout;
ALTER ROLE postgres RESET statement_timeout;

-- ============================================================
-- WHY IT HAPPENS:
--   PostgreSQL uses row-level locks for UPDATE/DELETE. When two transactions
--   try to update overlapping rows in DIFFERENT orders, they can deadlock.
--   Even without a deadlock, high-concurrency UPDATE on the same hot rows
--   (e.g. a counter, an inventory field) creates a queue of waiting txns —
--   each holding a connection open, which exhausts the connection pool.
--
-- THREE SUB-ISSUES SHOWN:
--   3a. Deadlock from inconsistent lock ordering
--   3b. Hot row contention on a shared counter
--   3c. Long-running transaction blocking DDL (ALTER TABLE)
-- ============================================================

\c prod_issues_demo

-- ── 3a. Deadlock demo ────────────────────────────────────────
-- In two separate psql sessions run the TRANSACTION blocks below
-- simultaneously. One will receive ERROR: deadlock detected.

-- SESSION A: locks order 1 first, then tries order 2
-- BEGIN;
--   UPDATE orders SET status = 'processing' WHERE id = 1;
--   SELECT pg_sleep(1);   -- give session B time to lock order 2
--   UPDATE orders SET status = 'processing' WHERE id = 2;  -- blocks → deadlock
-- COMMIT;

-- SESSION B: locks order 2 first, then tries order 1
-- BEGIN;
--   UPDATE orders SET status = 'processing' WHERE id = 2;
--   SELECT pg_sleep(1);
--   UPDATE orders SET status = 'processing' WHERE id = 1;  -- blocks → deadlock
-- COMMIT;

-- ── FIX 3a: always acquire locks in a consistent order ───────
-- ORDER BY id ensures both sessions lock rows in the same sequence.
-- BEGIN;
--   UPDATE orders SET status = 'processing'
--   WHERE id = ANY(ARRAY[1,2]::BIGINT[])  -- sorted ascending by default
--   ORDER BY id;  -- <-- consistent order prevents circular wait
-- COMMIT;

-- ── 3b. Hot row counter contention ──────────────────────────
-- Simulate what happens when 10 concurrent workers all decrement inventory

-- First, inspect the inventory row we'll hammer
SELECT product_id, quantity, reserved FROM inventory WHERE product_id = 1;

-- Simulate a single order-checkout decrement (safe, serialised via lock)
BEGIN;
  SELECT quantity FROM inventory WHERE product_id = 1 FOR UPDATE;
  -- If quantity > 0 deduct:
  UPDATE inventory SET quantity = quantity - 1 WHERE product_id = 1;
COMMIT;

-- Under load: each concurrent session queues behind the FOR UPDATE lock.
-- Detection — who is waiting for locks right now?

SELECT
    blocked.pid                        AS blocked_pid,
    blocked.query                      AS blocked_query,
    blocking.pid                       AS blocking_pid,
    blocking.query                     AS blocking_query,
    NOW() - blocked.query_start        AS wait_duration
FROM pg_stat_activity AS blocked
JOIN pg_stat_activity AS blocking
    ON blocking.pid = ANY(pg_blocking_pids(blocked.pid))
WHERE blocked.wait_event_type = 'Lock';

-- ── FIX 3b: Use SKIP LOCKED for work-queue style processing ──
-- Each worker claims its own row without waiting:
-- SELECT product_id FROM inventory
-- WHERE quantity > 0
-- FOR UPDATE SKIP LOCKED
-- LIMIT 1;

-- ── 3c. Long transaction blocks DDL ─────────────────────────
-- An open transaction holds a lock that prevents ALTER TABLE.

-- Detect long-running idle transactions (they hold locks):
SELECT
    pid,
    state,
    wait_event_type,
    wait_event,
    NOW() - xact_start   AS txn_age,
    NOW() - query_start  AS query_age,
    LEFT(query, 60)      AS last_query
FROM pg_stat_activity
WHERE state != 'idle'
  AND xact_start < NOW() - INTERVAL '5 minutes'
ORDER BY txn_age DESC;

-- ── FIX 3c: set statement/idle-in-transaction timeouts ───────
-- Put these in postgresql.conf or per-role:
--   idle_in_transaction_session_timeout = '30s'
--   statement_timeout = '30s'

-- Or apply to a specific role:
-- ALTER ROLE app_user SET idle_in_transaction_session_timeout = '30s';
-- ALTER ROLE app_user SET statement_timeout = '30s';

-- Verify current settings:
SHOW idle_in_transaction_session_timeout;
SHOW statement_timeout;
SHOW deadlock_timeout;  -- default 1s; lower to 500ms on busy systems

-- ── HOW TO DETECT deadlocks after the fact ───────────────────
-- They are logged in PostgreSQL logs with:
--   ERROR: deadlock detected
--   DETAIL: Process N waits for ShareLock on transaction M
-- Enable in postgresql.conf:
--   log_lock_waits = on          -- logs any lock wait > deadlock_timeout
--   log_min_duration_statement = 1000  -- log queries > 1s

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • Deadlocks: always lock multiple rows in a consistent ORDER BY id.
-- • Counter contention: batch updates, use advisory locks, or queue writes.
-- • Always set idle_in_transaction_session_timeout (30s is a safe default).
-- • log_lock_waits = on is a must-have for production observability.
