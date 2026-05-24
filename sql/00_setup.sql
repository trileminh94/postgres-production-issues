-- ============================================================
-- Setup: create the demo database and shared config
-- Run: docker exec -i realtime-db-1 psql -U postgres < sql/00_setup.sql
-- ============================================================

DROP DATABASE IF EXISTS prod_issues_demo;
CREATE DATABASE prod_issues_demo;

\c prod_issues_demo

-- Extensions we'll use
CREATE EXTENSION IF NOT EXISTS pg_trgm;       -- for trigram full-text search
CREATE EXTENSION IF NOT EXISTS pgstattuple;   -- for bloat inspection
CREATE EXTENSION IF NOT EXISTS pg_stat_statements; -- for query stats (may already be loaded)
