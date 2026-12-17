-- row-count test: agg, 100% of the rows (compare/build_extended_set.py)
EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)
SELECT postid, count(*), max(creationdate) FROM rowtest.big_100 GROUP BY postid;
