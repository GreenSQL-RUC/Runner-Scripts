-- row-count test: sort, 100% of the rows (compare/build_extended_set.py)
EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)
SELECT sum(rn) FROM (SELECT row_number() OVER (ORDER BY postid, creationdate, id) AS rn FROM rowtest.small_100) s;
