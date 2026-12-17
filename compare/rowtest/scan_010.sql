-- row-count test: scan, 10% of the rows (compare/build_extended_set.py)
EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)
SELECT count(*) FROM rowtest.big_10;
