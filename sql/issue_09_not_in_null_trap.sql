-- ============================================================
-- ISSUE #9: NOT IN with NULLs — Silent Empty Result Set
-- ============================================================
-- RESET: drop demo table

\c prod_issues_demo
DROP TABLE IF EXISTS referrals;

-- ============================================================
-- WHY IT HAPPENS:
--   SQL's three-valued logic: comparing anything to NULL yields NULL
--   (not TRUE or FALSE). NOT IN uses = under the hood, so if the
--   subquery returns even one NULL, EVERY row evaluates to NULL
--   (not FALSE, not TRUE) — which means no row passes the WHERE clause.
--   The query silently returns 0 rows. No error. No warning.
-- ============================================================

\c prod_issues_demo

-- ── Demonstrate the NULL trap ────────────────────────────────

-- Setup: users with some having NULL parent references
CREATE TABLE IF NOT EXISTS referrals (
    referrer_id BIGINT,    -- intentionally nullable
    referred_id BIGINT NOT NULL
);
INSERT INTO referrals VALUES
    (1, 2), (1, 3), (NULL, 4), (2, 5)  -- one NULL referrer
ON CONFLICT DO NOTHING;

-- QUESTION: find users who were NOT referred by anyone in our user list
-- BAD: returns 0 rows because NULL is in the subquery
SELECT COUNT(*) AS result_bad
FROM users
WHERE id NOT IN (SELECT referrer_id FROM referrals);
-- Result: 0  ← WRONG! The NULL makes every comparison NULL, so no row passes.

-- GOOD option 1: filter NULLs from subquery
SELECT COUNT(*) AS result_good_1
FROM users
WHERE id NOT IN (SELECT referrer_id FROM referrals WHERE referrer_id IS NOT NULL);

-- GOOD option 2: NOT EXISTS (preferred — handles NULLs naturally, often faster)
SELECT COUNT(*) AS result_good_2
FROM users u
WHERE NOT EXISTS (
    SELECT 1 FROM referrals r WHERE r.referrer_id = u.id
);

-- GOOD option 3: LEFT JOIN ... WHERE NULL (most explicit, shows intent)
SELECT COUNT(*) AS result_good_3
FROM users u
LEFT JOIN referrals r ON r.referrer_id = u.id
WHERE r.referrer_id IS NULL;

-- ── Performance: NOT IN vs NOT EXISTS ────────────────────────
-- NOT IN: subquery evaluates once, result materialised, then compared row-by-row.
-- NOT EXISTS: correlated subquery but can short-circuit on first match.
-- With an index on referrals.referrer_id, NOT EXISTS is often fastest.

CREATE INDEX IF NOT EXISTS idx_referrals_referrer ON referrals(referrer_id);

EXPLAIN (ANALYZE, BUFFERS)
SELECT COUNT(*) FROM users u
WHERE NOT EXISTS (
    SELECT 1 FROM referrals r WHERE r.referrer_id = u.id
);

-- ── BONUS: IN vs = ANY ───────────────────────────────────────
-- IN and = ANY are logically equivalent but = ANY(ARRAY[...]) can be
-- slightly faster for large static lists (single plan node):
EXPLAIN SELECT id FROM orders WHERE status = ANY(ARRAY['pending','paid']);
EXPLAIN SELECT id FROM orders WHERE status IN ('pending','paid');
-- Usually the same plan; prefer whichever reads more clearly.

-- ── KEY TAKEAWAYS ────────────────────────────────────────────
-- • NEVER use NOT IN when the subquery column can be NULL.
-- • Prefer NOT EXISTS — it's NULL-safe and often has a better plan.
-- • Add IS NOT NULL constraints where semantically correct to prevent
--   this class of bug at the schema level.
-- • Test with actual NULLs in QA data; many bugs hide because test data is clean.
