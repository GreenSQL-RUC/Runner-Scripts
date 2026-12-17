#!/usr/bin/env python3
"""compare_runs.py <run A> <run B> - B against A, query by query, for two runs
of the same queries that differ in one setting (PostgreSQL pinned to one socket
or not, boost on or off, ...). Measured batches only. Ratios are B / A: the
total, the median query, and the middle 90% of queries; "repeat noise" is how
far repeats of one query in one run sit from their mean (needs >1 round). On a
multi-socket machine also each socket's share. Standard library only."""
import collections, csv, glob, gzip, statistics as st, sys


def rd(d, n):
    f = glob.glob(f"{d}/{n}_*.csv*")
    return list(csv.DictReader(gzip.open(f[0], "rt") if f[0].endswith(".gz") else open(f[0]))) if f else []


def load(d):
    v = collections.defaultdict(list)
    for r in rd(d, "query_timing"):
        if r["phase"] == "measured" and r["failed"] == "0":
            v[(r["query"], r["batchnum"])].append((float(r["rapl_pkg_j"]), float(r["elapsed_sec"])))
    return v


A, B = (load(d) for d in sys.argv[1:3])
keys = sorted(set(A) & set(B))
if not keys: sys.exit("no queries in common")
print(f"{len(keys)} query x batch pairs in both runs")
for i, name in enumerate(("energy", "time")):
    a = {k: st.mean(x[i] for x in A[k]) for k in keys}; b = {k: st.mean(x[i] for x in B[k]) for k in keys}
    r = sorted(b[k] / a[k] for k in keys); c = round(len(r) * .05)
    noise = [st.median(abs(x[i] / st.mean(y[i] for y in R[k]) - 1) for k in keys for x in R[k]) * 100
             if any(len(R[k]) > 1 for k in keys) else float("nan") for R in (A, B)]
    print(f"  {name:<7} total x{sum(b.values()) / sum(a.values()):.3f}   median query x{st.median(r):.3f}"
          f"   90% of queries x{r[c]:.3f}-x{r[-1 - c]:.3f}"
          + ("" if noise[0] != noise[0] else f"   repeat noise A {noise[0]:.1f}%  B {noise[1]:.1f}%"))
for n, d in zip("AB", sys.argv[1:3]):
    p = rd(d, "query_percore")
    pk = [c for c in (p[0] if p else {}) if c.startswith("pkg")]
    for ph in ("idle", "measured"):
        x = [r for r in p if r["phase"] == ph]
        if pk and x:
            t = sum(float(r["elapsed_sec"]) for r in x)
            print(f"  {n} {ph:<9}" + "  ".join(f"socket {c[3:-2]} {sum(float(r[c]) for r in x) / t:.1f} W" for c in pk))
