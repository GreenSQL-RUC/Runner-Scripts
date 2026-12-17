-- row-count test: join, 25% of the rows (compare/build_extended_set.py)
EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)
SELECT count(*), sum(p.score) FROM rowtest.big_25 v JOIN posts p ON p.id = v.postid;
