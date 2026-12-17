-- row-count test: scan, 100% of the rows (compare/build_extended_set.py)
EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)
SELECT count(*) FROM rowtest.big_100;
