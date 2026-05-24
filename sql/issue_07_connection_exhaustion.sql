-- ============================================================
-- ISSUE #7: Connection Pool Exhaustion
-- ============================================================
-- WHY IT HAPPENS:
--   Each PostgreSQL connection is a separate OS process (~5–10 MB RAM).
--   Default max_connections = 100. Under load, if each app server thread
--   opens its own connection and holds it (ORM default behaviour), you
--   hit the limit fast:
--     10 app servers × 20 threads = 200 connections > 100 limit
--   New connections get: "FATAL: sorry, too many clients already"
--   Existing connections slow down because the OS is context-switching
--   between 100 heavyweight processes.
-- ============================================================

\c prod_issues_demo

-- ── Current connection usage ─────────────────────────────────
SELECT
    max_conn,
    used_conn,
    reserved_for_super,
    max_conn - used_conn - reserved_for_super AS available
FROM (
    SELECT
        (SELECT setting::INT FROM pg_settings WHERE name='max_connections')       AS max_conn,
        COUNT(*)                                                                   AS used_conn,
        (SELECT setting::INT FROM pg_settings WHERE name='superuser_reserved_connections') AS reserved_for_super
    FROM pg_stat_activity
) t;

-- ── Breakdown by state ───────────────────────────────────────
SELECT
    state,
    wait_event_type,
    wait_event,
    COUNT(*) AS connections
FROM pg_stat_activity
GROUP BY state, wait_event_type, wait_event
ORDER BY connections DESC;

-- ── Breakdown by application / user ─────────────────────────
SELECT
    usename,
    application_name,
    client_addr,
    state,
    COUNT(*) AS conn_count,
    MAX(NOW() - state_change) AS longest_idle
FROM pg_stat_activity
WHERE pid != pg_backend_pid()
GROUP BY usename, application_name, client_addr, state
ORDER BY conn_count DESC
LIMIT 20;

-- ── Dangerous idle-in-transaction connections ─────────────────
SELECT
    pid,
    usename,
    application_name,
    NOW() - xact_start   AS txn_age,
    NOW() - query_start  AS since_last_query,
    LEFT(query, 80)      AS last_query
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY txn_age DESC;

-- ── FIX 1: Set connection limits per role ────────────────────
-- Prevent any single app from monopolising connections:
-- CREATE ROLE app_user CONNECTION LIMIT 80;

-- ── FIX 2: Tune pg_settings for connection overhead ──────────
SELECT name, setting, unit
FROM pg_settings
WHERE name IN (
    'max_connections',
    'superuser_reserved_connections',
    'shared_buffers',
    'work_mem'
);
-- Reducing max_connections + adding PgBouncer in transaction mode is
-- the recommended architecture for >50 app threads.

-- ── FIX 3: Timeout idle connections (add to postgresql.conf) ──
--   tcp_keepalives_idle     = 60
--   tcp_keepalives_interval = 10
--   tcp_keepalives_count    = 6
--   idle_in_transaction_session_timeout = '30s'

-- Demonstrate the setting (read-only here):
SHOW tcp_keepalives_idle;
SHOW idle_in_transaction_session_timeout;

-- ── FIX 4: PgBouncer architecture note ───────────────────────
-- PgBouncer in transaction-pooling mode multiplexes N app connections
-- onto M DB connections (N >> M). Typical ratio: 1000 app : 25 DB.
-- Config snippet (pgbouncer.ini):
--   pool_mode = transaction
--   max_client_conn = 1000
--   default_pool_size = 25
--   reserve_pool_size = 5

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • PostgreSQL connections are heavyweight (1 process per conn).
-- • max_connections=100 is the default — it's fine WITH a pooler.
-- • Use PgBouncer in transaction mode for all production workloads.
-- • Kill idle-in-transaction sessions with idle_in_transaction_session_timeout.
-- • Monitor: (used_conn / max_conn) should stay below 70% at steady state.
