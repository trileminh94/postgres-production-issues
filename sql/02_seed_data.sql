-- ============================================================
-- Seed: realistic volumes to make issues visible
--   100k users, 500k orders, ~2M order_items, 1k products
-- ============================================================

\c prod_issues_demo

-- Silence row-count noise
SET client_min_messages = WARNING;

-- ── Users (100k) ────────────────────────────────────────────
INSERT INTO users (email, name, status)
SELECT
    'user_' || i || '@example.com',
    'User ' || i,
    CASE (i % 20) WHEN 0 THEN 'banned' WHEN 1 THEN 'deleted' ELSE 'active' END
FROM generate_series(1, 100000) AS i;

-- ── Products (1k) ───────────────────────────────────────────
INSERT INTO products (sku, name, category, price, stock)
SELECT
    'SKU-' || LPAD(i::TEXT, 6, '0'),
    'Product ' || i,
    (ARRAY['Electronics','Clothing','Books','Home','Sports','Toys'])[1 + (i % 6)],
    (5 + random() * 995)::NUMERIC(10,2),
    (100 + random() * 900)::INT
FROM generate_series(1, 1000) AS i;

-- ── Inventory (mirrors products) ─────────────────────────────
INSERT INTO inventory (product_id, quantity, reserved)
SELECT id, stock, 0 FROM products;

-- ── Orders (500k) ─────────────────────────────────────────
-- Status distribution: ~60% paid, ~25% shipped, ~10% pending, ~5% cancelled
INSERT INTO orders (user_id, status, total, created_at, updated_at)
SELECT
    1 + (random() * 99999)::INT,
    (ARRAY['paid','paid','paid','paid','paid','paid',
           'shipped','shipped','shipped','shipped','shipped',
           'pending','pending','pending','cancelled'])[1 + (i % 15)],
    (10 + random() * 990)::NUMERIC(10,2),
    NOW() - (random() * INTERVAL '365 days'),
    NOW() - (random() * INTERVAL '30 days')
FROM generate_series(1, 500000) AS i;

-- ── Order items (2M) ──────────────────────────────────────
-- 4 items per order on average
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT
    1 + (random() * 499999)::INT,
    1 + (random() * 999)::INT,
    1 + (random() * 4)::INT,
    (5 + random() * 195)::NUMERIC(10,2)
FROM generate_series(1, 2000000) AS i;

-- ── Sessions (50k active) ───────────────────────────────────
INSERT INTO user_sessions (user_id, payload, expires_at)
SELECT
    1 + (random() * 99999)::INT,
    ('{"device": "' || (ARRAY['mobile','desktop','tablet'])[1 + (i%3)] || '", "ip": "10.0.' || (i%256) || '.1"}')::JSONB,
    NOW() + (random() * INTERVAL '30 days')
FROM generate_series(1, 50000) AS i;

-- Force stats collection so EXPLAIN plans reflect reality
ANALYZE;

SELECT 'Seed complete' AS status,
    (SELECT COUNT(*) FROM users)       AS users,
    (SELECT COUNT(*) FROM products)    AS products,
    (SELECT COUNT(*) FROM orders)      AS orders,
    (SELECT COUNT(*) FROM order_items) AS order_items;
