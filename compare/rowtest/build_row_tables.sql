-- Row-count test tables for compare/run_breakdown.sh, in their own schema
-- (the benchmark's tables are not touched; remove with DROP SCHEMA rowtest CASCADE).
--   big_<pct>    10/25/50/100% of 8 copies of votes (100% = ~7.4 M rows)
--   small_<pct>  10/25/50/100% of votes itself (100% = ~0.93 M rows: its sort
--                still fits work_mem = 64 MB, so no size spills)
-- Rows are kept by id % 100, so every size has the same value distribution.
-- parallel_workers = 4 fixes the workers planned for a parallel scan: by default
-- a smaller table gets fewer, and rows and workers would change together.
\set ON_ERROR_STOP on
BEGIN;
DROP SCHEMA IF EXISTS rowtest CASCADE;
CREATE SCHEMA rowtest;
SELECT format('CREATE TABLE rowtest.big_%s WITH (parallel_workers = 4) AS
  SELECT v.id + c * 100000000 AS id, v.postid, v.votetypeid, v.creationdate
  FROM generate_series(0, 7) c CROSS JOIN votes v WHERE v.id %% 100 < %s ORDER BY 1', p, p)
FROM unnest(ARRAY[10, 25, 50, 100]) p
UNION ALL
SELECT format('CREATE TABLE rowtest.small_%s WITH (parallel_workers = 4) AS
  SELECT v.id, v.postid, v.votetypeid, v.creationdate
  FROM votes v WHERE v.id %% 100 < %s ORDER BY 1', p, p)
FROM unnest(ARRAY[10, 25, 50, 100]) p
\gexec
COMMIT;
SELECT format('VACUUM (FREEZE, ANALYZE) rowtest.%I', tablename) FROM pg_tables WHERE schemaname = 'rowtest' ORDER BY 1
\gexec
SELECT c.relname, c.reltuples::bigint AS rows, pg_size_pretty(pg_table_size(c.oid)) AS size
FROM pg_class c WHERE c.relnamespace = 'rowtest'::regnamespace AND c.relkind = 'r' ORDER BY 1;
