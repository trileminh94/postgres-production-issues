# PostgreSQL Production Issues — Reproducible Demos

> **Archived (2026-12-01).** These demos now live in [`postgres-path`](https://github.com/trileminh94/postgres-path), under `course-1/perf`, where they run on PostgreSQL 18 with `./lab perf`. Three demos that errored on every run were fixed there (issue 04: `round()` on double precision and ordering by `xid`; issue 05: the type-cast demo). This repository is read-only.

A hands-on lab of 13 common PostgreSQL problems that are invisible in development but cause slowdowns, outages, or silent data issues under production load. Each script is self-contained, includes a reset block so you can re-run it cleanly, and covers three things: **what causes the issue**, **how to detect it**, and **how to fix it**.

---

## Prerequisites

- Docker with a running PostgreSQL container (tested on Supabase Postgres 17)
- `psql` available via `docker exec`
- The scripts assume the container name `realtime-db-1` on port 5432 with user `postgres`

Adjust `CONTAINER` at the top of `run_all.sh` if yours differs.

---

## Setup

```bash
# One-time: create the database, schema, and seed 2.6M rows
./run_all.sh setup

# Run a specific issue (resets first, then demos)
./run_all.sh issue 1

# Reset a specific issue back to baseline (no demo output)
./run_all.sh reset 1

# Reset all issues
./run_all.sh reset

# Run everything
./run_all.sh all
```

The seed creates: 100k users, 1k products, 500k orders, 2M order items, 50k sessions — enough volume to make every issue measurable.

---

## Issue Index

| # | Title | Category | Key metric |
|---|-------|----------|------------|
| [01](#issue-01--missing-indexes) | Missing Indexes | Table | Seq scan vs index scan |
| [02](#issue-02--n1-query-pattern) | N+1 Query Pattern | Table | calls=N in pg_stat_statements |
| [03](#issue-03--lock-contention--deadlocks) | Lock Contention & Deadlocks | Table | pg_stat_activity waits |
| [04](#issue-04--table-bloat--mvcc-dead-tuples) | Table Bloat / Dead Tuples | Table | n_dead_tup / dead_pct |
| [05](#issue-05--inefficient-search-patterns) | Inefficient Search Patterns | Table | Seq scan despite index |
| [06](#issue-06--offset-pagination) | OFFSET Pagination | Table | Execution time by page depth |
| [07](#issue-07--connection-pool-exhaustion) | Connection Pool Exhaustion | Table | used_conn / max_conn |
| [08](#issue-08--write-amplification) | Write Amplification | Table | hot_upd_pct, unused indexes |
| [09](#issue-09--not-in-with-nulls) | NOT IN with NULLs | Table | Silent empty result set |
| [10](#issue-10--work_mem-too-low) | work_mem Too Low | Config | Disk spill in EXPLAIN |
| [11](#issue-11--shared_buffers-too-small) | shared_buffers Too Small | Config | Cache hit ratio |
| [12](#issue-12--random_page_cost-miscalibrated) | random_page_cost Miscalibrated | Config | Planner plan flip |
| [13](#issue-13--checkpoint--wal-misconfiguration) | Checkpoint / WAL Misconfiguration | Config | I/O spikes, checkpoints_forced |

---

## Issue 01 — Missing Indexes

**File:** `sql/issue_01_missing_index.sql`

### What causes it

PostgreSQL can only seek into a table via an index that exists. Without one, the planner falls back to a **Sequential Scan** — reading every row in the table from start to finish. On a 500k-row table this is slow; on a 50M-row table it can take minutes, saturate disk I/O, and block every other query that needs the same pages.

Three especially common traps:

- **Missing index on a filter column** (`WHERE status = 'pending'`) — a full scan on every request
- **Missing index on a foreign key column** — PostgreSQL does *not* create FK indexes automatically unlike MySQL; every join or cascade scan becomes a full table scan
- **Missing index on an ORDER BY column** — the planner must read all rows then sort them in memory or on disk

### How to detect it

```sql
-- EXPLAIN ANALYZE shows "Seq Scan" with high actual rows
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE status = 'pending';

-- pg_stat_user_tables shows accumulated sequential scans per table
SELECT relname, seq_scan, idx_scan,
       ROUND(seq_scan::NUMERIC / NULLIF(seq_scan + idx_scan, 0) * 100, 1) AS seq_pct
FROM pg_stat_user_tables
ORDER BY seq_scan DESC;
```

A table with `seq_pct` near 100% and high `seq_scan` counts is missing useful indexes.

### How to fix it

```sql
-- Standard B-tree index for equality and range queries
CREATE INDEX CONCURRENTLY idx_orders_status ON orders(status);

-- Partial index — only index the subset you actually query (smaller, faster)
CREATE INDEX CONCURRENTLY idx_orders_pending ON orders(created_at)
    WHERE status = 'pending';

-- Always index FK columns
CREATE INDEX CONCURRENTLY idx_orders_user_id ON orders(user_id);
CREATE INDEX CONCURRENTLY idx_order_items_order ON order_items(order_id);
```

`CONCURRENTLY` builds the index without locking writes — essential for production. The measured result in this demo: a FK lookup drops from **123 ms → 0.08 ms** after adding the FK index.

**Rules of thumb:**
- Every foreign key column needs an index — no exceptions
- Use partial indexes when only a small subset of rows is ever queried
- Check `pg_stat_user_tables.seq_scan` weekly; alert if it climbs on large tables

---

## Issue 02 — N+1 Query Pattern

**File:** `sql/issue_02_n_plus_one.sql`

### What causes it

N+1 is when code fetches N parent rows, then fetches children for each parent individually. It arises naturally in ORMs with lazy loading:

```python
orders = Order.where(status='pending').limit(200)   # 1 query
for order in orders:
    print(order.items)                               # 200 separate queries
```

The database sees 201 independent round-trips. Each individual query is fast (< 1 ms), but 200 round-trips × network latency + per-query overhead adds up to hundreds of milliseconds of wall time that no amount of index tuning can fix — the bottleneck is the number of trips, not the speed of each one.

There are **two distinct forms**:

**Form A — Application-level** (ORM lazy loading): the app literally fires N separate SQL statements. Each is an independent connection round-trip.

**Form B — SQL-level** (correlated subquery): a single SQL statement re-evaluates a subquery once per outer row. One round-trip, but the same repeated work inside the engine.

### How to detect it

**Form A** is visible in `pg_stat_statements`:
```sql
SELECT query, calls, mean_exec_time, total_exec_time
FROM pg_stat_statements
ORDER BY calls DESC
LIMIT 20;
```
The pattern: a short parameterised query (`WHERE order_id = $1`) with `calls` far exceeding the number of times the parent endpoint is called. If an endpoint runs once per user request and `calls = 50,000` for a query that should run once per request, you have N+1.

**Form B** is *invisible* to `pg_stat_statements` (always `calls=1`). Detection requires reading the execution plan:
```sql
EXPLAIN (ANALYZE, FORMAT TEXT)
SELECT o.id,
    (SELECT COUNT(*) FROM order_items WHERE order_id = o.id)
FROM orders WHERE status = 'pending' LIMIT 200;
```
Look for `SubPlan` nodes with `loops=N`:
```
SubPlan 1
  ->  Aggregate  (actual time=0.003..0.003 rows=1 loops=200)
        ->  Index Scan ...  (loops=200)
```
`loops=200` means the subplan ran 200 times. Total cost = `time_per_loop × loops`.

For production-wide detection of Form B, enable `auto_explain` in `postgresql.conf`:
```
shared_preload_libraries = 'auto_explain'
auto_explain.log_min_duration = 1000
auto_explain.log_analyze = on
auto_explain.log_nested_statements = on
```
This logs full execution plans for slow queries, making `SubPlan loops=N` visible in the log without manual EXPLAIN.

### How to fix it

**Form A — replace the loop with a JOIN:**
```sql
-- BAD: 1 + N queries
for ord_id in pending_order_ids:
    SELECT COUNT(*), SUM(quantity) FROM order_items WHERE order_id = ord_id

-- GOOD: 1 query
SELECT o.id, COUNT(oi.id), SUM(oi.quantity)
FROM orders o
LEFT JOIN order_items oi ON oi.order_id = o.id
WHERE o.status = 'pending'
GROUP BY o.id
LIMIT 200;
```

**Form B — rewrite correlated subquery as a JOIN or LATERAL:**
```sql
-- BAD: correlated subquery (SubPlan re-executes per row)
SELECT o.id, (SELECT COUNT(*) FROM order_items WHERE order_id = o.id)
FROM orders o WHERE status = 'pending';

-- GOOD: JOIN
SELECT o.id, COUNT(oi.id)
FROM orders o
LEFT JOIN order_items oi ON oi.order_id = o.id
WHERE o.status = 'pending'
GROUP BY o.id;

-- GOOD: LATERAL for top-N-per-parent
SELECT u.id, recent.id AS order_id
FROM users u
CROSS JOIN LATERAL (
    SELECT id FROM orders WHERE user_id = u.id
    ORDER BY created_at DESC LIMIT 3
) recent
WHERE u.status = 'active';
```

ORM-specific fixes: Rails `includes`/`eager_load`, Django `select_related`/`prefetch_related`, SQLAlchemy `selectinload`/`joinedload`.

---

## Issue 03 — Lock Contention & Deadlocks

**File:** `sql/issue_03_lock_contention.sql`

### What causes it

PostgreSQL uses row-level locks for `UPDATE` and `DELETE`. Three related problems:

**Deadlock**: Transaction A locks row 1 then waits for row 2. Transaction B locks row 2 then waits for row 1. Both wait forever — PostgreSQL detects the cycle after `deadlock_timeout` (default 1 s) and kills one transaction with `ERROR: deadlock detected`.

**Hot row contention**: Many concurrent transactions all try to `UPDATE` the same row (a counter, an inventory quantity). They queue up behind each other. Each holds a connection open while waiting, rapidly exhausting the connection pool.

**Long idle-in-transaction sessions**: A transaction that opens, does some work, then sits idle (e.g. waiting for user input, or a bug in the application) holds row locks and prevents `VACUUM` from advancing the xmin horizon, causing bloat across the entire database.

### How to detect it

```sql
-- Live lock waits: who is blocking whom right now
SELECT blocked.pid, blocked.query, blocking.pid, blocking.query,
       NOW() - blocked.query_start AS wait_duration
FROM pg_stat_activity blocked
JOIN pg_stat_activity blocking ON blocking.pid = ANY(pg_blocking_pids(blocked.pid))
WHERE blocked.wait_event_type = 'Lock';

-- Long-running idle-in-transaction sessions
SELECT pid, state, NOW() - xact_start AS txn_age, LEFT(query, 60)
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY txn_age DESC;
```

Deadlocks are also written to the PostgreSQL log (`ERROR: deadlock detected`). Enable `log_lock_waits = on` to log any lock wait that exceeds `deadlock_timeout`.

### How to fix it

**Deadlocks — always acquire locks in consistent order:**
```sql
-- BAD: Session A locks id=1 then id=2; Session B locks id=2 then id=1
UPDATE orders SET status = 'processing' WHERE id = 1;
UPDATE orders SET status = 'processing' WHERE id = 2;

-- GOOD: both sessions sort by id before locking — no circular wait possible
UPDATE orders SET status = 'processing'
WHERE id = ANY(ARRAY[1, 2])
ORDER BY id;
```

**Hot row contention — use SKIP LOCKED for work queues:**
```sql
-- Workers each claim their own row without waiting for others
SELECT product_id FROM inventory
WHERE quantity > 0
FOR UPDATE SKIP LOCKED
LIMIT 1;
```

**Idle-in-transaction — set timeouts:**
```sql
-- In postgresql.conf or per-role:
ALTER ROLE app_user SET idle_in_transaction_session_timeout = '30s';
ALTER ROLE app_user SET statement_timeout = '30s';
```

**Enable lock wait logging:**
```
log_lock_waits = on          -- logs waits exceeding deadlock_timeout
deadlock_timeout = 500ms     -- detect deadlocks faster on busy systems
```

---

## Issue 04 — Table Bloat / MVCC Dead Tuples

**File:** `sql/issue_04_table_bloat.sql`

### What causes it

PostgreSQL's MVCC (Multi-Version Concurrency Control) model never modifies rows in place. Every `UPDATE` writes a brand new row version and marks the old version as **dead**. Every `DELETE` marks the row dead without removing it immediately.

`VACUUM` is responsible for reclaiming dead rows. But if:
- **autovacuum triggers too late** (default threshold: 20% of rows dead before it runs — on a 10M-row table that's 2M dead rows)
- **A long-running or idle-in-transaction session holds an old snapshot** — `VACUUM` cannot reclaim any rows newer than that snapshot's xmin, even if they are logically dead
- **autovacuum is disabled or misconfigured**

...dead rows accumulate. The table file grows even though the logical data has not. This inflates sequential scan costs, wastes buffer pool space, and slows index scans.

### How to detect it

```sql
-- Quick check: ratio of dead to live rows
SELECT relname, n_live_tup, n_dead_tup,
       ROUND(n_dead_tup::NUMERIC / NULLIF(n_live_tup + n_dead_tup, 0) * 100, 1) AS dead_pct,
       last_autovacuum
FROM pg_stat_user_tables
ORDER BY n_dead_tup DESC;

-- Precise bloat measurement (takes a brief lock)
SELECT dead_tuple_count, dead_tuple_percent, free_percent
FROM pgstattuple('orders');

-- Find the session blocking vacuum progress (oldest xmin)
SELECT pid, backend_xmin, NOW() - xact_start AS age, LEFT(query, 60)
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY backend_xmin ASC;
```

Alert if `dead_pct > 10%` on any frequently-written table.

### How to fix it

```sql
-- Lower the autovacuum trigger threshold for high-churn tables
ALTER TABLE orders SET (
    autovacuum_vacuum_scale_factor  = 0.02,  -- trigger at 2% dead, not 20%
    autovacuum_analyze_scale_factor = 0.01,
    autovacuum_vacuum_cost_delay    = 2      -- ms; lower = less I/O throttling
);

-- Reclaim dead tuples immediately (non-blocking)
VACUUM (VERBOSE, ANALYZE) orders;

-- VACUUM FULL rewrites the table and reclaims disk space
-- but takes an exclusive lock — only in a maintenance window
VACUUM FULL orders;
```

Kill idle-in-transaction sessions that block vacuum:
```sql
SELECT pg_terminate_backend(pid)
FROM pg_stat_activity
WHERE state = 'idle in transaction'
  AND NOW() - xact_start > INTERVAL '5 minutes';
```

Or prevent them in the first place:
```sql
ALTER ROLE app_user SET idle_in_transaction_session_timeout = '30s';
```

---

## Issue 05 — Inefficient Search Patterns

**File:** `sql/issue_05_bad_search.sql`

### What causes it

Three distinct SQL patterns that silently disable the index even when one exists:

**5a. LIKE with a leading wildcard** (`LIKE '%keyword%'`): B-tree indexes are ordered — they can answer "starts with X" but not "contains X anywhere". A leading wildcard forces a full table scan regardless of any index on the column.

**5b. OR across multiple indexed columns**: The planner struggles to combine two separate index scans for an OR condition efficiently. It often falls back to a single sequential scan rather than doing two index scans and merging the results.

**5c. Implicit type cast on an indexed column**: If a column is `BIGINT` but the application passes a `VARCHAR` value, PostgreSQL must cast every row before comparing — it cannot use the index. Common in ORMs that don't enforce bind parameter types.

### How to detect it

```sql
-- EXPLAIN ANALYZE on the slow query — look for "Seq Scan" next to an indexed column
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM products WHERE name LIKE '%Phone%';

-- pg_stat_statements: find slow LIKE queries
SELECT LEFT(query, 80), calls, mean_exec_time
FROM pg_stat_statements
WHERE query ILIKE '%LIKE%'
ORDER BY total_exec_time DESC LIMIT 10;
```

The telltale sign: `EXPLAIN` shows `Seq Scan` on a table where you know an index exists on the filtered column.

### How to fix it

**Substring search — use a trigram GIN index:**
```sql
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE INDEX idx_products_name_trgm ON products USING GIN (name gin_trgm_ops);

-- Now ILIKE '%keyword%' uses the GIN index
SELECT * FROM products WHERE name ILIKE '%phone%';
```

**Full-text search — use a tsvector GIN index:**
```sql
ALTER TABLE products ADD COLUMN search_vector TSVECTOR
    GENERATED ALWAYS AS (
        to_tsvector('english', name || ' ' || category)
    ) STORED;

CREATE INDEX idx_products_fts ON products USING GIN (search_vector);
SELECT * FROM products WHERE search_vector @@ plainto_tsquery('english', 'phone electronics');
```

**OR across columns — rewrite as UNION ALL:**
```sql
-- BAD: optimizer may choose seq scan
SELECT id FROM orders WHERE status = 'pending' OR user_id = 100;

-- GOOD: each branch uses its own index
SELECT id FROM orders WHERE status = 'pending'
UNION ALL
SELECT id FROM orders WHERE user_id = 100 AND status != 'pending';
```

**Type cast — always match the column's type exactly:**
```sql
-- BAD: implicit cast disables the index
SELECT * FROM orders WHERE user_id = '42';   -- string vs bigint column

-- GOOD
SELECT * FROM orders WHERE user_id = 42;
```

---

## Issue 06 — OFFSET Pagination

**File:** `sql/issue_06_bad_pagination.sql`

### What causes it

`OFFSET N LIMIT M` tells PostgreSQL to scan and **discard** the first N rows before returning M. The cost scales linearly with depth:

- Page 1 (`OFFSET 0`): reads 10 rows
- Page 2500 (`OFFSET 49,990`): reads 50,000 rows, discards 49,990, returns 10

Under concurrent load, many users on deep pages simultaneously can saturate I/O and CPU. This is a common DoS vector on search and listing pages with no access controls on the `page` parameter.

### How to detect it

```sql
-- Measure the time difference between shallow and deep pages
\timing on
SELECT id FROM orders ORDER BY created_at DESC LIMIT 20 OFFSET 0;
SELECT id FROM orders ORDER BY created_at DESC LIMIT 20 OFFSET 49980;
SELECT id FROM orders ORDER BY created_at DESC LIMIT 20 OFFSET 499980;
\timing off
```

In this demo: `OFFSET 0` = 51 ms, `OFFSET 49980` = 109 ms — and it keeps growing linearly. Also visible in `EXPLAIN`: a large `Sort` or `Gather Merge` node whose cost includes the discarded rows.

### How to fix it

**Keyset (cursor) pagination** — uses an index seek instead of a scan:
```sql
-- Add a composite index for the sort key
CREATE INDEX idx_orders_created_id ON orders(created_at DESC, id DESC);

-- Page 1: no cursor needed
SELECT id, total, created_at FROM orders
ORDER BY created_at DESC, id DESC
LIMIT 20;
-- Save the last row's (created_at, id) as the cursor

-- Page 2: pass the cursor from the previous page
SELECT id, total, created_at FROM orders
WHERE (created_at, id) < ($last_created_at, $last_id)
ORDER BY created_at DESC, id DESC
LIMIT 20;
```

This is O(1) regardless of page depth — always an index seek, never a scan. The measured result: keyset at the "page 2500" equivalent position runs in **0.04 ms** vs 109 ms for OFFSET.

**Avoid `COUNT(*)` on every page request:**
```sql
-- BAD: full table scan for every page load
SELECT COUNT(*) FROM orders WHERE status = 'active';

-- GOOD: approximate count from statistics (instant)
SELECT reltuples::BIGINT FROM pg_class WHERE relname = 'orders';
```

**Design guidance:** expose cursor-based APIs from the start. Page numbers map naturally to OFFSET and are very difficult to migrate away from once users depend on them. "Load more" / infinite scroll forces cursor-based design.

---

## Issue 07 — Connection Pool Exhaustion

**File:** `sql/issue_07_connection_exhaustion.sql`

### What causes it

Every PostgreSQL connection is a separate OS process consuming ~5–10 MB of RAM. The default `max_connections = 100`. A typical deployment without a connection pooler:

```
10 app servers × 20 threads per server = 200 connections needed
```

That exceeds the limit. New connection attempts fail with:
```
FATAL: sorry, too many clients already
```

Even before hitting the hard limit, having many connections is expensive: the OS context-switches between 100 heavyweight processes for every query, memory pressure from all those process stacks, and the shared lock on the `ProcArray` becomes a bottleneck.

A secondary cause: `idle in transaction` connections — sessions that opened a transaction, did some work, and then stalled (waiting for user input, a bug, or a slow third-party API call). They hold row locks and prevent VACUUM while occupying a connection slot.

### How to detect it

```sql
-- Connection headroom
SELECT max_conn, used_conn, max_conn - used_conn - reserved AS available
FROM (
    SELECT (SELECT setting::INT FROM pg_settings WHERE name='max_connections') AS max_conn,
           COUNT(*) AS used_conn,
           (SELECT setting::INT FROM pg_settings WHERE name='superuser_reserved_connections') AS reserved
    FROM pg_stat_activity
) t;

-- Connections by state and application
SELECT usename, application_name, state, COUNT(*) AS conn_count
FROM pg_stat_activity
GROUP BY usename, application_name, state
ORDER BY conn_count DESC;

-- Dangerous idle-in-transaction sessions
SELECT pid, usename, NOW() - xact_start AS txn_age, LEFT(query, 60)
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY txn_age DESC;
```

Alert when `used_conn / max_conn > 70%` at steady state.

### How to fix it

**Use PgBouncer in transaction mode** (the standard solution):
```ini
# pgbouncer.ini
pool_mode = transaction
max_client_conn = 1000     # app-facing connections
default_pool_size = 25     # actual PG connections
reserve_pool_size = 5
```

1000 app connections multiplex onto 25 real PostgreSQL connections. This is the correct architecture for any application with more than a handful of concurrent users.

**Set timeouts to kill stale sessions:**
```sql
-- In postgresql.conf
idle_in_transaction_session_timeout = '30s'
statement_timeout = '30s'
tcp_keepalives_idle = 60

-- Or per-role
ALTER ROLE app_user SET idle_in_transaction_session_timeout = '30s';
```

**Limit connections per role:**
```sql
CREATE ROLE app_user CONNECTION LIMIT 80;
```

---

## Issue 08 — Write Amplification

**File:** `sql/issue_08_write_amplification.sql`

### What causes it

Every index on a table must be updated on every `INSERT`, `UPDATE`, and `DELETE`. A table with 10 indexes has approximately 10× the write cost of a table with 0 indexes. Indexes are a read/write tradeoff — every index you add makes reads faster and writes slower.

PostgreSQL has an optimisation called **HOT** (Heap-Only Tuple) that skips index updates when an `UPDATE` changes only non-indexed columns — but only if there is free space on the same heap page. The default `fillfactor = 100` fills every page completely, leaving no room for HOT updates.

A secondary issue: indexes that were added for a query that no longer exists, or indexes made redundant by a later composite index. They continue to consume write overhead and disk space with zero read benefit.

### How to detect it

```sql
-- HOT update ratio: low means most updates are touching all indexes
SELECT relname, n_tup_upd AS updates, n_tup_hot_upd AS hot_updates,
       ROUND(n_tup_hot_upd::NUMERIC / NULLIF(n_tup_upd, 0) * 100, 1) AS hot_pct
FROM pg_stat_user_tables WHERE relname = 'orders';

-- Unused indexes: all write cost, zero read benefit
SELECT schemaname, relname, indexrelname,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size,
       idx_scan AS times_used
FROM pg_stat_user_indexes
WHERE idx_scan = 0 AND schemaname = 'public'
ORDER BY pg_relation_size(indexrelid) DESC;
```

`hot_pct` below 50% on an update-heavy table is a signal to lower `fillfactor`. Any index with `idx_scan = 0` after a week of production traffic should be dropped.

### How to fix it

**Lower fillfactor to enable HOT updates:**
```sql
ALTER TABLE orders SET (fillfactor = 80);
VACUUM (ANALYZE) orders;   -- applies the new fillfactor to new/updated pages
```

80% fillfactor leaves 20% of each page free for in-place updates. Updates to `status`, `total`, `updated_at` (non-indexed columns) become HOT — no index update needed.

**Drop unused indexes safely:**
```sql
-- Rename first, observe for a week, then drop
ALTER INDEX idx_old_name RENAME TO idx_old_name_drop_candidate;
-- After confirming nothing broke:
DROP INDEX CONCURRENTLY idx_old_name_drop_candidate;
```

**Batch inserts instead of single-row inserts:**
```sql
-- BAD: 1000 index updates per row
INSERT INTO events VALUES ($1, $2, $3);  -- called 1000 times

-- GOOD: 1 index update per batch
INSERT INTO events VALUES ($1,$2,$3), ($4,$5,$6), ...;
-- Or use COPY for bulk loads (fastest — bypasses row-level overhead entirely)
```

---

## Issue 09 — NOT IN with NULLs

**File:** `sql/issue_09_not_in_null_trap.sql`

### What causes it

SQL uses three-valued logic: `TRUE`, `FALSE`, and `NULL`. Any comparison with `NULL` returns `NULL`, not `FALSE`. `NOT IN` is implemented as `<> ALL(subquery)` — if the subquery returns even one `NULL`, every row comparison becomes `NULL`, which does not satisfy `WHERE`. The query returns **zero rows silently**. No error, no warning, no indication anything is wrong.

```sql
-- The subquery returns: 1, 2, NULL, 5
SELECT * FROM users WHERE id NOT IN (SELECT referrer_id FROM referrals);
-- Returns 0 rows — the NULL poisons every comparison
```

This is one of the most dangerous SQL traps because it produces wrong results that look like correct empty results. It often only manifests in production where real data actually has NULLs.

### How to detect it

There is no automatic detection — the query runs without error. The only way to catch it is:
1. Test with data that includes NULLs in the subquery column (most test datasets are too clean)
2. Code review: treat every `NOT IN (SELECT ...)` as suspicious
3. Add `IS NOT NULL` constraints where the column should never be null

```sql
-- Quick check: does the subquery column have NULLs?
SELECT COUNT(*) FROM referrals WHERE referrer_id IS NULL;
-- If > 0 and you're using NOT IN, you have a bug
```

### How to fix it

```sql
-- BAD: silently returns 0 rows if any referrer_id is NULL
SELECT * FROM users WHERE id NOT IN (SELECT referrer_id FROM referrals);

-- GOOD option 1: filter NULLs from the subquery
SELECT * FROM users
WHERE id NOT IN (SELECT referrer_id FROM referrals WHERE referrer_id IS NOT NULL);

-- GOOD option 2: NOT EXISTS — NULL-safe, often has the best plan
SELECT * FROM users u
WHERE NOT EXISTS (SELECT 1 FROM referrals r WHERE r.referrer_id = u.id);

-- GOOD option 3: LEFT JOIN anti-join — most explicit
SELECT u.* FROM users u
LEFT JOIN referrals r ON r.referrer_id = u.id
WHERE r.referrer_id IS NULL;
```

**Prefer `NOT EXISTS`** — it short-circuits on the first match, handles NULLs correctly, and usually generates a better plan than `NOT IN`.

Add schema-level constraints where the column logically cannot be null:
```sql
ALTER TABLE referrals ALTER COLUMN referrer_id SET NOT NULL;
```

---

## Issue 10 — work_mem Too Low

**File:** `sql/issue_10_work_mem_spill.sql`

### What causes it

`work_mem` is the RAM budget for a single sort or hash operation inside a query. The default is **4 MB**. When an operation requires more than `work_mem`, PostgreSQL spills intermediate data to disk in temporary files — silently. There is no error, just a slow query.

What makes this dangerous at scale: `work_mem` is consumed *per operation*, not per query. A query with two sorts and a hash join can use `3 × work_mem`. And each concurrent session gets its own budget:

```
100 connections × 3 operations × 64 MB work_mem = 19 GB RAM
```

Setting `work_mem` too high globally can OOM the server. Setting it too low sends every aggregation to disk.

### How to detect it

In `EXPLAIN ANALYZE`, look for:
```
Sort Method: external merge  Disk: 23528kB    ← spilled to disk
Batches: 256  Memory Usage: 160kB              ← hash join spilled (Batches > 1)
```

Compare with a healthy plan:
```
Sort Method: quicksort  Memory: 42001kB        ← in-memory sort
Batches: 1  Memory Usage: 27534kB              ← hash join fits in RAM
```

Via `pg_stat_statements`:
```sql
SELECT LEFT(query, 80), calls, mean_exec_time,
       temp_blks_written, temp_blks_read
FROM pg_stat_statements
WHERE temp_blks_written > 0
ORDER BY temp_blks_written DESC;
```

`temp_blks_written > 0` means the query spilled to disk at least once.

### How to fix it

```sql
-- In postgresql.conf — safe default for OLTP
work_mem = '16MB'

-- Override per session for known heavy queries (e.g. nightly reports)
SET LOCAL work_mem = '256MB';

-- Override per role for analytics users
ALTER ROLE analyst SET work_mem = '128MB';
```

Safe formula for the global default:
```
work_mem = (total_RAM × 0.25) / (max_connections × avg_ops_per_query)
```

For a 16 GB server with 100 connections and typical queries doing ~3 operations:
```
(16384 MB × 0.25) / (100 × 3) ≈ 13 MB
```

Keep the global setting conservative. Raise it per-role or per-session for analytics workloads.

---

## Issue 11 — shared_buffers Too Small

**File:** `sql/issue_11_shared_buffers.sql`

### What causes it

`shared_buffers` is PostgreSQL's own in-memory buffer pool — the first cache consulted before the OS page cache or disk. The default is **128 MB**. On a 16 GB dedicated database server, this leaves 15.9 GB of RAM doing nothing useful for the buffer pool.

When `shared_buffers` is too small, hot pages get evicted. Subsequent accesses miss the buffer pool and fall through to the OS page cache (still fast but with kernel overhead) or physical disk (100–1000× slower). The planner also becomes pessimistic — seeing low cache hit rates, it underestimates how much data will be warm and may make suboptimal plan choices.

### How to detect it

**Cache hit ratio** — the primary metric:
```sql
SELECT relname,
       heap_blks_hit AS cache_hits,
       heap_blks_read AS disk_reads,
       ROUND(heap_blks_hit::NUMERIC / NULLIF(heap_blks_hit + heap_blks_read, 0) * 100, 2) AS hit_pct
FROM pg_statio_user_tables
ORDER BY heap_blks_read DESC;
```

Target: **> 99%** for a warm OLTP database. Below 95% on a long-running instance is a red flag.

**EXPLAIN BUFFERS** — per-query cache visibility:
```sql
EXPLAIN (ANALYZE, BUFFERS) SELECT ...;
-- "Buffers: shared hit=XXXX read=YYYY"
-- hit=  → served from shared_buffers (fast)
-- read= → fetched from OS or disk (slow)
```

**Buffer pool pressure signs:**
```sql
-- High evictions from client backends means the pool is too small
SELECT SUM(evictions) AS buffer_evictions, SUM(writes) AS backend_writes
FROM pg_stat_io WHERE backend_type = 'client backend';
-- backend_writes > 0 is an emergency indicator
```

### How to fix it

```
# postgresql.conf (requires restart)
shared_buffers = 4GB              # 25% of total RAM
effective_cache_size = 12GB       # 75% of RAM (planner hint — allocates nothing)
huge_pages = try                  # Linux: reduces TLB pressure on large pools
```

After restart, warm the cache immediately with `pg_prewarm`:
```sql
CREATE EXTENSION IF NOT EXISTS pg_prewarm;
SELECT pg_prewarm('orders');
SELECT pg_prewarm('order_items');
```

`effective_cache_size` is a hint to the query planner about total available cache (shared_buffers + OS page cache). It does not allocate memory — setting it correctly improves plan quality without any memory cost.

---

## Issue 12 — random_page_cost Miscalibrated

**File:** `sql/issue_12_random_page_cost.sql`

### What causes it

The query planner chooses between plans by comparing their estimated costs. `random_page_cost` is the planner's assumed cost of one random disk page read, relative to `seq_page_cost = 1.0`.

The default `random_page_cost = 4.0` was calibrated for **spinning hard drives** where random seeks are ~4× more expensive than sequential reads. On an SSD, random I/O is only 1.1–1.5× more expensive than sequential I/O. On a cloud VM with a warm buffer pool, most random reads hit RAM and cost essentially the same as sequential reads.

With the default value on an SSD, the planner **overestimates the cost of index scans** relative to sequential scans, causing it to prefer sequential scans for queries where an index scan would be significantly faster.

### How to detect it

```sql
-- Compare plan choices with different cost settings
SET random_page_cost = 4.0;
EXPLAIN SELECT * FROM orders WHERE user_id BETWEEN 1000 AND 1500;
-- May show: Seq Scan

SET random_page_cost = 1.1;
EXPLAIN SELECT * FROM orders WHERE user_id BETWEEN 1000 AND 1500;
-- Shows: Index Scan (faster)
```

If a query chooses a sequential scan despite a selective filter and a relevant index, check `random_page_cost` before suspecting the index.

### How to fix it

```
# postgresql.conf

# Local NVMe or fast SSD
random_page_cost = 1.1

# Cloud block storage (AWS EBS gp3, GCP PD SSD) — higher latency than local SSD
random_page_cost = 1.5

# Spinning HDD — keep the default
random_page_cost = 4.0
```

Also set `effective_cache_size` correctly (see Issue 11) — the planner considers both values together when deciding whether cached pages make an index scan cheaper.

Apply without restart:
```sql
ALTER SYSTEM SET random_page_cost = 1.1;
SELECT pg_reload_conf();
```

---

## Issue 13 — Checkpoint & WAL Misconfiguration

**File:** `sql/issue_13_checkpoint_wal.sql`

### What causes it

PostgreSQL writes every change to the Write-Ahead Log (WAL) before touching data pages. Periodically, a **checkpoint** flushes all dirty shared_buffer pages to disk. Two misconfigurations cause problems:

**checkpoint_completion_target = 0.5 (default)**: Instructs PostgreSQL to write all dirty pages within 50% of `checkpoint_timeout` (default 5 minutes). This concentrates writes into a 2.5-minute burst every 5 minutes, creating a thundering herd of I/O. Query latency spikes noticeably at each checkpoint.

**max_wal_size too small (default 1 GB)**: When WAL fills up, PostgreSQL is forced to checkpoint immediately — these are **requested checkpoints** (`num_requested` in `pg_stat_checkpointer`). Requested checkpoints are unscheduled, cannot be spread smoothly, and create the worst possible I/O pattern.

**wal_buffers too small (default auto ~4 MB)**: On write-heavy systems, the WAL buffer fills and flushes more often than needed, adding latency to every write transaction.

### How to detect it

```sql
-- Checkpoint frequency and cost (PostgreSQL 17+)
SELECT num_timed, num_requested,
       ROUND(write_time / NULLIF(num_timed + num_requested, 0)::NUMERIC) AS avg_write_ms,
       ROUND(sync_time  / NULLIF(num_timed + num_requested, 0)::NUMERIC) AS avg_sync_ms
FROM pg_stat_checkpointer;
-- num_requested / (num_timed + num_requested) > 10% → raise max_wal_size

-- Backend I/O pressure (PostgreSQL 16+)
SELECT SUM(writes) AS backend_writes, SUM(fsyncs) AS backend_fsyncs
FROM pg_stat_io WHERE backend_type = 'client backend';
-- backend_writes > 0 means backends are flushing their own dirty pages — bad
```

In Grafana/monitoring: look for periodic I/O spikes every `checkpoint_timeout` seconds. Regular latency spikes with no application-level cause usually point to checkpoint I/O.

### How to fix it

```
# postgresql.conf

# Spread checkpoint writes over 90% of the interval (reduces I/O spikes)
checkpoint_completion_target = 0.9

# Allow more WAL before forcing a checkpoint
max_wal_size = 4GB          # default 1GB; raise for write-heavy systems
min_wal_size = 1GB

# Larger WAL buffers reduce write transaction latency
wal_buffers = 64MB          # default auto (~4MB)

# Compress WAL — saves I/O at the cost of a little CPU
wal_compression = on
```

**synchronous_commit trade-off** — for non-critical writes (sessions, audit logs, queues):
```sql
-- Per session or per table: skip the fsync wait on COMMIT
-- Risks up to wal_writer_delay ms (default 200ms) of data on a crash
ALTER TABLE user_sessions SET (autovacuum_enabled = off);
ALTER ROLE queue_worker SET synchronous_commit = off;
```

Apply without restart:
```sql
ALTER SYSTEM SET checkpoint_completion_target = 0.9;
ALTER SYSTEM SET max_wal_size = '4GB';
ALTER SYSTEM SET wal_buffers = '64MB';
SELECT pg_reload_conf();
```

---

## Quick Reference

### Detection queries to run regularly

```sql
-- Tables with high seq scan rate
SELECT relname, seq_scan, idx_scan,
       ROUND(seq_scan::NUMERIC / NULLIF(seq_scan + idx_scan, 0) * 100, 1) AS seq_pct
FROM pg_stat_user_tables WHERE seq_scan > 100 ORDER BY seq_scan DESC;

-- Tables with dead tuple bloat
SELECT relname, n_dead_tup,
       ROUND(n_dead_tup::NUMERIC / NULLIF(n_live_tup + n_dead_tup, 0) * 100, 1) AS dead_pct
FROM pg_stat_user_tables WHERE n_dead_tup > 10000 ORDER BY dead_pct DESC;

-- Unused indexes wasting write overhead
SELECT relname, indexrelname, pg_size_pretty(pg_relation_size(indexrelid)), idx_scan
FROM pg_stat_user_indexes WHERE idx_scan = 0 AND schemaname = 'public'
ORDER BY pg_relation_size(indexrelid) DESC;

-- Live lock waits
SELECT blocked.pid, blocked.query, blocking.pid, NOW() - blocked.query_start AS wait
FROM pg_stat_activity blocked
JOIN pg_stat_activity blocking ON blocking.pid = ANY(pg_blocking_pids(blocked.pid));

-- Cache hit ratio
SELECT relname,
       ROUND(heap_blks_hit::NUMERIC / NULLIF(heap_blks_hit + heap_blks_read, 0) * 100, 1) AS hit_pct
FROM pg_statio_user_tables ORDER BY heap_blks_read DESC LIMIT 10;

-- N+1 candidates: high-call short queries
SELECT LEFT(query, 80), calls, mean_exec_time
FROM pg_stat_statements ORDER BY calls DESC LIMIT 20;

-- Queries with disk spills
SELECT LEFT(query, 80), calls, temp_blks_written
FROM pg_stat_statements WHERE temp_blks_written > 0 ORDER BY temp_blks_written DESC;
```

### postgresql.conf baseline for a production OLTP server

```
# Memory
shared_buffers = 25% of RAM
work_mem = 16MB                         # raise per-role for analytics
effective_cache_size = 75% of RAM

# Planner
random_page_cost = 1.1                  # SSD; use 4.0 for HDD

# Checkpoints
checkpoint_completion_target = 0.9
max_wal_size = 4GB
wal_buffers = 64MB
wal_compression = on

# Connections
max_connections = 100                   # pair with PgBouncer
idle_in_transaction_session_timeout = 30s
statement_timeout = 30s

# Autovacuum (tune per-table for hot tables)
autovacuum_vacuum_scale_factor = 0.05
autovacuum_analyze_scale_factor = 0.02

# Observability
shared_preload_libraries = 'pg_stat_statements,auto_explain'
pg_stat_statements.track = all
auto_explain.log_min_duration = 1000
auto_explain.log_analyze = on
log_lock_waits = on
log_min_duration_statement = 1000
```
