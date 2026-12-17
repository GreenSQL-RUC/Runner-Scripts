#!/usr/bin/env python3
"""
build_extended_set.py - the larger query set (compare_extended) for the energy
breakdown experiment (compare/run_breakdown.sh). compare/set stays as it is.

A proportional stratified sample of the StackOverflow SQLStorm queries: strata
are the warm time per copy (nine deciles, the slowest decile cut at 95% and
99%) x the workers launched. Every stratum gets its share of the sample, so
plain sums and means over the set stand for the full set without weights, and
the slow queries, which use most of the energy, are kept. Source: laptop 1's
full PG16 JIT-off run with a 60 s timeout; queries that failed there are out.

Plus the row-count test: scan, aggregate, join and sort over rowtest tables
holding 10/25/50/100% of the rows (compare/rowtest/build_row_tables.sql).

Outputs (committed): compare/rowtest/*.sql, compare/set_extended/manifest.csv,
order_p1.txt / order_p2.txt (one pass each: every query once, the row queries
--row-rounds times, shuffled) and order_smoke.txt.

  python3 compare/build_extended_set.py [--n 300] [--row-rounds 3] [--seed 20261216]
"""
import argparse
import collections
import csv
import gzip
import os
import random
import statistics as st

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = "logs/warm_stepup/so_uniform_1_16_r1_pg16_jit_off_t60_20261209T123025Z"
OUT = "compare/set_extended"
CUTS = [.1, .2, .3, .4, .5, .6, .7, .8, .9, .95, .99, 1.0]
PCTS = (10, 25, 50, 100)
HEAD = "EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS)\n"
KINDS = {
    "scan": "SELECT count(*) FROM rowtest.big_{p};",
    "agg": "SELECT postid, count(*), max(creationdate) FROM rowtest.big_{p} GROUP BY postid;",
    "join": "SELECT count(*), sum(p.score) FROM rowtest.big_{p} v JOIN posts p ON p.id = v.postid;",
    "sort": "SELECT sum(rn) FROM (SELECT row_number() OVER (ORDER BY postid, creationdate, id) AS rn FROM rowtest.small_{p}) s;",
}
csv.field_size_limit(10 ** 9)


def rd(kind):
    return csv.DictReader(gzip.open(f"{SRC}/query_{kind}_stackoverflow_1gb.csv.gz", "rt", newline=""))


def load():
    """query -> seconds and joules per warm copy, workers launched, rows."""
    out = {}
    for r in rd("timing"):
        if r["phase"] == "measured" and r["batchnum"] == "16" and r["failed"] == "0" and os.path.exists(r["query"]):
            out[r["query"]] = dict(s=float(r["elapsed_sec"]) / 16, j=float(r["rapl_pkg_j"]) / 16, w=[], rows=[])
    for r in rd("samples"):
        if r["phase"] == "measured" and r["batchnum"] == "16" and r["query"] in out:
            out[r["query"]]["w"].append(int(r["workers_launched"] or 0))
            out[r["query"]]["rows"].append(int(r["rows_processed"] or 0))
    for v in out.values():
        v["w"], v["rows"] = round(st.fmean(v["w"] or [0])), st.median(v["rows"] or [0])
    return out


def sample(pop, n, rnd):
    ranked = sorted(pop, key=lambda q: (pop[q]["s"], q))
    strata = collections.defaultdict(list)
    for i, q in enumerate(ranked):
        strata[next(k for k, c in enumerate(CUTS) if (i + .5) / len(ranked) <= c), pop[q]["w"]].append(q)
    # whole shares first, then the largest remainders, so the total is exactly n
    quota = {k: n * len(v) / len(ranked) for k, v in strata.items()}
    take = {k: int(x) for k, x in quota.items()}
    for k in sorted(quota, key=lambda k: (take[k] - quota[k], k))[:n - sum(take.values())]:
        take[k] += 1
    return {q: k for k in sorted(strata) for q in rnd.sample(strata[k], take[k])}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=300)
    ap.add_argument("--row-rounds", type=int, default=3)
    ap.add_argument("--seed", type=int, default=20261216)
    a = ap.parse_args()
    os.chdir(ROOT)
    rnd = random.Random(a.seed)
    pop = load()
    pick = sample(pop, a.n, rnd)

    rowq = []
    for kind, sql in KINDS.items():
        for p in PCTS:
            path = f"compare/rowtest/{kind}_{p:03d}.sql"
            with open(path, "w") as f:
                f.write(f"-- row-count test: {kind}, {p}% of the rows (compare/build_extended_set.py)\n"
                        + HEAD + sql.format(p=p) + "\n")
            rowq.append((path, kind, p))

    os.makedirs(OUT, exist_ok=True)
    with open(f"{OUT}/manifest.csv", "w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow("kind,query,time_stratum,row_pct,src_s,src_j,src_workers,src_rows".split(","))
        for q, k in sorted(pick.items(), key=lambda x: pop[x[0]]["s"]):
            v = pop[q]
            w.writerow(["sqlstorm", q, f"<={CUTS[k[0]]:.0%}", "", f"{v['s']:.4f}", f"{v['j']:.3f}", v["w"], int(v["rows"])])
        for path, kind, p in rowq:
            w.writerow(["row_" + kind, path, "", p, "", "", "", ""])

    # one entry: restart/gate/client ~4 s, 5 s idle, cold (~2x) + warm-up + 1 + 4 copies
    hours = (sum(9 + 8 * pop[q]["s"] for q in pick) + len(rowq) * a.row_rounds * 13) / 3600
    for pas in (1, 2):
        order = list(pick) + [p for p, _, _ in rowq] * a.row_rounds
        rnd.shuffle(order)
        with open(f"{OUT}/order_p{pas}.txt", "w") as f:
            f.write(f"# compare_extended pass {pas}: {a.n} SQLStorm queries + {len(rowq)} row queries x {a.row_rounds}"
                    f" = {len(order)} entries, seed {a.seed}\n# estimate: ~{hours:.1f} h at 4 workers with batches 1 and 4"
                    " on a Latitude 7490 at 2.5 GHz\n" + "\n".join(order) + "\n")
    by_t = sorted(pick, key=lambda q: pop[q]["s"])
    smoke = [by_t[int(len(by_t) * x)] for x in (.1, .4, .6, .8)] + [p for p, _, x in rowq if x in (10, 100)]
    rnd.shuffle(smoke)
    with open(f"{OUT}/order_smoke.txt", "w") as f:
        f.write("# smoke test of run_breakdown.sh: 4 SQLStorm + 8 row queries\n" + "\n".join(smoke) + "\n")

    def line(name, qs):
        v = [pop[q] for q in qs]
        sec = sorted(x["s"] for x in v)
        mix = " ".join(f"{100 * sum(x['w'] == k for x in v) / len(v):4.0f}%" for k in (0, 2, 3, 4))
        print(f"{name:9s} {len(v):6d} {st.fmean(sec):7.2f} {st.median(sec):7.2f} {sec[int(.9 * len(sec))]:7.2f} {sec[-1]:7.1f}"
              f" {sum(x['j'] for x in v) / sum(sec):7.2f} {st.median(x['rows'] for x in v):11,.0f}   {mix}")
    print("          queries  mean s  median     p90     max  mean W median rows   workers 0 / 2 / 3 / 4")
    line("full set", pop)
    line("extended", pick)
    print(f"one pass at 4 workers: ~{hours:.1f} h")


if __name__ == "__main__":
    main()
