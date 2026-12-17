-- row-count test: agg, 25% of the rows (compare/build_extended_set.py)
EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)
SELECT postid, count(*), max(creationdate) FROM rowtest.big_25 GROUP BY postid;
