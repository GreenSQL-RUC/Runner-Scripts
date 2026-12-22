#!/usr/bin/env python3
"""
energy_breakdown.py <logs/compare/breakdown/<experiment>> [--ref 4]

What share of the CPU package energy each of these is "responsible" for, from
the runs of compare/run_breakdown.sh. The parts of a query add up to its
measured joules at the reference worker limit (--ref, default 4):

  idle draw      idle watts (median of the idle windows) x running time
  cold cache     cold run - warm run, above idle (cold bars only)
  extra workers  energy above idle at the reference limit - at limit 0. Below 0
                 for a query that the workers save energy
  rows           rows handled by the plan at limit 0 x joules per row, the median
                 slope of the four row-count tests; never more than what is left
  start-up       the fixed joules of a query, the median intercept of the same
                 row-count fits (not below 0); never more than what is left
  unexplained    the rest of the energy above idle of one process: what neither
                 the rows nor the fixed cost account for (wider rows, harder
                 expressions, joins the row tests do not have). The parts add up
                 to 100% because this one is the remainder: its size is how much
                 the model leaves open.

Idle, cold and workers are measured differences. The rows / start-up /
unexplained split rests on the row tests; its range over the four tests is
printed (each test with its own slope and intercept).

Time or power: every part is also split into what it costs through running
time and through power (breakdown_timepower.csv). Energy = power x time, so a
change from state 0 to 1 splits exactly on the log scale, ln(E1/E0) =
ln(t1/t0) + ln(P1/P0); a part's joules are shared in that proportion
(logarithmic-mean, LMDI, from the totals over all queries):
  idle draw      all time (the idle watts do not change, only how long they last)
  extra workers  energy above idle, limit 0 -> the reference limit, warm
  cold cache     energy above idle, warm -> cold, at the reference limit
  rows           the row-count tests, 10% -> 100% of the rows, one process
  start-up, unexplained  not split: the fixed work of one process has no
                 "before" to compare with. Only queries that
passed in every block count. "by joules" weighs a query by its energy (share of
all energy), "per query" counts every query the same. 95% intervals: bootstrap
over the queries; for rows and running widened to the range of the four row tests.

Writes breakdown_shares.csv, breakdown_levels.csv, breakdown_changes.csv,
breakdown_timepower.csv, breakdown_queries.csv and breakdown.svg / changes.svg. Standard library only.
"""
import argparse
import collections
import csv
import glob
import gzip
import math
import os
import random
import statistics as st

csv.field_size_limit(10 ** 9)
PARTS = ["idle draw", "start-up", "unexplained", "rows", "extra workers", "cold cache"]
IR = (1, 2, 3)                                          # the parts that rest on the row tests
KINDS = ("scan", "agg", "join", "sort")


def rd(run, kind):
    p = glob.glob(f"{run}/query_{kind}_*.csv*")
    if not p:
        raise SystemExit(f"{run}: no query_{kind} CSV")
    p = sorted(p)[-1]
    with (gzip.open(p, "rt", newline="") if p.endswith(".gz") else open(p, newline="")) as f:
        yield from csv.DictReader(f)


def num(x):
    return float(x or 0)


def load(exp):
    """obs[query][limit][cold|one|warm] = list of dicts per copy; idle watts per limit."""
    obs = collections.defaultdict(lambda: collections.defaultdict(lambda: collections.defaultdict(list)))
    idle, blocks, failed = collections.defaultdict(list), collections.Counter(), set()
    for line in open(f"{exp}/runs.tsv"):
        _, limit, run = line.rstrip("\n").split("\t")
        limit = int(limit)
        blocks[limit] += 1
        idle[limit] += [num(r["idle_pkg_w"]) for r in rd(run, "idle") if r["position"] == "before"]
        smp = collections.defaultdict(list)
        for r in rd(run, "samples"):
            smp[r["run_id"], r["phase"], r["batch_index"], r["batchnum"]].append(r)
        for r in rd(run, "timing"):
            if r["failed"] == "1":
                failed.add(r["query"])
                continue
            n = int(r["batchnum"])
            if r["phase"] == "warmup" and r["batch_index"] == "1":
                key = "cold"
            elif r["phase"] == "measured":
                key = "one" if n == 1 else "warm"
            else:
                continue
            s = smp[r["run_id"], r["phase"], r["batch_index"], r["batchnum"]]
            avg = lambda c: st.fmean(num(x[c]) for x in s) if s else 0.0
            obs[r["query"]][limit][key].append(dict(
                j=num(r["rapl_pkg_j"]) / n, s=num(r["elapsed_sec"]) / n, psys=num(r["rapl_psys_j"]) / n,
                w=avg("workers_launched"), rows=avg("rows_processed") / 1e6, read=avg("shared_read_blks")))
    return obs, idle, blocks, failed


def mean(obs):
    return {k: st.fmean(o[k] for o in obs) for k in obs[0]}


def slope(points):
    mx, my = st.fmean(x for x, _ in points), st.fmean(y for _, y in points)
    b = sum((x - mx) * (y - my) for x, y in points) / sum((x - mx) ** 2 for x, _ in points)
    a = my - b * mx
    ss = sum((y - my) ** 2 for _, y in points)
    return a, b, 1 - sum((y - a - b * x) ** 2 for x, y in points) / ss if ss else 1.0


def bars(path, title, sub, labels, series, unit="%"):
    """Vertical grouped bars; series = [(name, colour, values, intervals or None)]."""
    W, H, L, B, T = 860, 470, 62, 70, 84
    top = max([v for _, _, vs, _ in series for v in vs] + [h for *_, ci in series for _, h in ci or []] + [1])
    low = min([v for _, _, vs, _ in series for v in vs] + [l for *_, ci in series for l, _ in ci or []] + [0])
    step = next(s for s in (1, 2, 5, 10, 20, 25, 50, 100, 200, 500, 10 ** 9) if (top - low) / s <= 8)
    hi, lo = math.ceil(top / step) * step, math.floor(low / step) * step
    y = lambda v: T + (H - B - T) * (hi - v) / (hi - lo)
    o = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" font-family="sans-serif" font-size="13" fill="#222">',
         f'<rect width="{W}" height="{H}" fill="#fff"/><text x="{L}" y="26" font-size="18" font-weight="600">{title}</text>',
         f'<text x="{L}" y="46" fill="#555">{sub}</text>']
    for v in range(lo, hi + 1, step):
        o.append(f'<line x1="{L}" x2="{W - 16}" y1="{y(v):.1f}" y2="{y(v):.1f}" stroke="{"#888" if v == 0 else "#e3e6ea"}"/>'
                 f'<text x="{L - 8}" y="{y(v) + 4:.1f}" text-anchor="end" fill="#555">{v}{unit}</text>')
    x = L
    for name, col, _, _ in series:
        o.append(f'<rect x="{x}" y="58" width="12" height="12" fill="{col}"/><text x="{x + 18}" y="69">{name}</text>')
        x += 40 + 8 * len(name)
    gw = (W - 16 - L) / len(labels)
    bw = gw * .72 / len(series)
    for i, lab in enumerate(labels):
        o.append(f'<text x="{L + gw * (i + .5):.1f}" y="{H - B + 24}" text-anchor="middle">{lab}</text>')
        for k, (_, col, vs, ci) in enumerate(series):
            x0 = L + gw * (i + .14) + k * bw
            edge = min(y(vs[i]), y(ci[i][1]) if ci else 1e9)
            o.append(f'<rect x="{x0 + 1:.1f}" y="{min(y(vs[i]), y(0)):.1f}" width="{bw - 2:.1f}" height="{abs(y(vs[i]) - y(0)):.1f}" fill="{col}"/>'
                     f'<text x="{x0 + bw / 2:.1f}" y="{edge - 6:.1f}" text-anchor="middle">{vs[i]:.0f}{unit}</text>')
            if ci:
                o.append(f'<line x1="{x0 + bw / 2:.1f}" x2="{x0 + bw / 2:.1f}" y1="{y(ci[i][0]):.1f}" y2="{y(ci[i][1]):.1f}" stroke="#222"/>')
    open(path, "w").write("\n".join(o) + "\n</svg>\n")


def table(path, head, rows):
    with open(path, "w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(head)
        w.writerows(rows)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("exp")
    ap.add_argument("--ref", type=int, default=4)
    ap.add_argument("--boot", type=int, default=1000)
    a = ap.parse_args()
    obs, idle, blocks, failed = load(a.exp)
    levels = sorted(blocks)
    if 0 not in levels or a.ref not in levels:
        raise SystemExit(f"needs the worker limits 0 and {a.ref}; have {levels}")
    pidle = {w: st.median(idle[w]) for w in levels}
    full = {q for q in obs if q not in failed and all(len(obs[q][w][k]) >= blocks[w] for w in levels for k in ("cold", "one", "warm"))}
    storm = sorted(q for q in full if "/rowtest/" not in q)
    print(f"{len(storm)} queries passed in all {sum(blocks.values())} blocks ({sum('/rowtest/' not in q for q in obs) - len(storm)} dropped); "
          "idle " + ", ".join(f"{pidle[w]:.2f} W at {w}" for w in levels))
    M = {q: {w: {k: mean(obs[q][w][k]) for k in ("cold", "one", "warm")} for w in levels} for q in full}
    act = lambda q, w, k: M[q][w][k]["j"] - pidle[w] * M[q][w][k]["s"]

    print("\nrow-count tests, one process, warm: active joules against rows handled")
    per_row = {}
    for kind in KINDS:
        qs = sorted(q for q in full if f"/rowtest/{kind}_" in q)
        if len(qs) >= 2:
            c0, b, r2 = slope([(M[q][0]["warm"]["rows"], act(q, 0, "warm")) for q in qs])
            per_row[kind] = (b, c0)
            print(f"  {kind:5s} {b:6.3f} J per million rows + {c0:6.3f} J fixed   (R2 {r2:.4f}, {len(qs)} sizes)")
    if not per_row:
        raise SystemExit("no row-count tests in this experiment")
    jrow = st.median(b for b, _ in per_row.values())
    jfix = max(st.median(c for _, c in per_row.values()), 0.0)
    tests = list(per_row.values())
    print(f"  used: {jrow:.3f} J per million rows (range {min(b for b, _ in tests):.3f}-{max(b for b, _ in tests):.3f}), "
          f"{jfix:.3f} J fixed per query (range {max(min(c for _, c in tests), 0):.3f}-{max(max(c for _, c in tests), 0):.3f})")

    def split(q, state, jr, jf):
        """Parts of one query in joules; they add up to the measured energy."""
        e = M[q][a.ref]["warm" if state == "warm" else "cold"]
        base = act(q, 0, "warm")                                     # one process above idle
        rows = min(max(base, 0), jr * M[q][0]["warm"]["rows"])
        fixed = min(max(base - rows, 0), max(jf, 0))
        workers = act(q, a.ref, "warm") - base
        cold = 0.0 if state == "warm" else e["j"] - pidle[a.ref] * e["s"] - base - workers
        return [pidle[a.ref] * e["s"], fixed, base - rows - fixed, rows, workers, cold]

    def shares(parts, per_query):
        if per_query:
            v = [[100 * x / sum(p) for x in p] for p in parts]
            return [st.fmean(c) for c in zip(*v)]
        tot = [math.fsum(c) for c in zip(*parts)]
        return [100 * t / math.fsum(tot) for t in tot]

    rnd = random.Random(1)
    P = {s: [split(q, s, jrow, jfix) for q in storm] for s in ("cold", "warm")}
    res, rows_out = {}, []
    for per_query in (False, True):
        for state in ("cold", "warm"):
            v = shares(P[state], per_query)
            sorted_cols = [sorted(c) for c in zip(*(shares(rnd.choices(P[state], k=len(storm)), per_query) for _ in range(a.boot)))]
            ci = [(c[int(.025 * a.boot)], c[min(a.boot - 1, int(.975 * a.boot))]) for c in sorted_cols]
            alt = [shares([split(q, state, b, c) for q in storm], per_query) for b, c in tests]
            rng = sorted(x[3] for x in alt)
            for i in IR:                                         # also the spread over the four row tests
                ci[i] = (min([ci[i][0]] + [x[i] for x in alt]), max([ci[i][1]] + [x[i] for x in alt]))
            res[per_query, state] = (v, ci)
            name = "per query" if per_query else "by joules"
            print(f"\n{state} run, {name}: " + ", ".join(f"{n} {x:.1f}% [{l:.1f}, {h:.1f}]" for n, x, (l, h) in zip(PARTS, v, ci)
                                                           if not (state == "warm" and n == "cold cache")))
            print(f"  rows with the cheapest / dearest row test: {rng[0]:.1f}% / {rng[-1]:.1f}% (the difference moves to unexplained)")
            rows_out += [[state, name, n, f"{x:.2f}", f"{l:.2f}", f"{h:.2f}"] for n, x, (l, h) in zip(PARTS, v, ci)]
    table(f"{a.exp}/breakdown_shares.csv", "state,weighting,part,share_pct,ci_low,ci_high".split(","), rows_out)
    sub = f"{len(storm)} queries, PG18, JIT off, worker limit {a.ref}, share of all joules, bars sum to 100%, lines = uncertainty"
    bars(f"{a.exp}/breakdown.svg", "What the CPU package energy goes to", sub, [p.capitalize() for p in PARTS],
         [("Cold run", "#2b63d9", *res[False, "cold"]), ("Warm run", "#e08a2e", *res[False, "warm"])])

    print("\nworker limit: totals per warm copy of every query")
    tot = lambda w, k, c: math.fsum(M[q][w][k][c] for q in storm)
    out = []
    for w in levels:
        j, s = tot(w, "warm", "j"), tot(w, "warm", "s")
        n = st.fmean(M[q][w]["warm"]["w"] for q in storm)
        cj, cs = tot(w, "cold", "j"), tot(w, "cold", "s")
        py = tot(w, "warm", "psys"), tot(w, "cold", "psys")
        out.append([w, f"{n:.2f}", f"{s:.2f}", f"{j:.1f}", f"{j / s:.2f}", f"{cs:.2f}", f"{cj:.1f}", f"{cj / cs:.2f}", f"{py[0]:.1f}", f"{py[1]:.1f}"])
        print(f"  limit {w}: {n:.2f} launched, warm {s:8.1f} s {j:8.1f} J {j / s:5.2f} W | cold {cs:8.1f} s {cj:8.1f} J {cj / cs:5.2f} W"
              f" | platform (psys) warm {py[0]:.0f} J cold {py[1]:.0f} J")
    table(f"{a.exp}/breakdown_levels.csv", "worker_limit,workers_launched,warm_s,warm_j,warm_w,cold_s,cold_j,cold_w,warm_psys_j,cold_psys_j".split(","), out)

    # A change in energy = change in time x change in power, exact on the log scale.
    changes = [(f"{0} to {w} workers", (tot(0, "warm", "j"), tot(0, "warm", "s")), (tot(w, "warm", "j"), tot(w, "warm", "s"))) for w in levels if w]
    changes.append(("warm to cold", (tot(a.ref, "one", "j"), tot(a.ref, "one", "s")), (tot(a.ref, "cold", "j"), tot(a.ref, "cold", "s"))))
    r = {p: [M[q][a.ref]["warm"] for q in sorted(full) if f"/rowtest/" in q and q.endswith(f"_{p:03d}.sql")] for p in (10, 100)}
    if r[10] and len(r[10]) == len(r[100]):
        changes.append(("10% to 100% rows",) + tuple((sum(x["j"] for x in r[p]), sum(x["s"] for x in r[p])) for p in (10, 100)))
    print("\nchange in energy, split into time and power")
    out = []
    for name, (j0, s0), (j1, s1) in changes:
        e, t, p = j1 / j0, s1 / s0, (j1 / s1) / (j0 / s0)
        out.append([name] + [f"{100 * (x - 1):.1f}" for x in (e, t, p)])
        print(f"  {name:17s} energy {100 * (e - 1):+7.1f}%   time {100 * (t - 1):+7.1f}%   power {100 * (p - 1):+7.1f}%")
    table(f"{a.exp}/breakdown_changes.csv", "change,energy_pct,time_pct,power_pct".split(","), out)
    few = [o for o in out if not o[0].startswith("10%")]
    bars(f"{a.exp}/changes.svg", "Why the energy changes: time or power", "(1 + time) x (1 + power) = 1 + energy; totals over all queries",
         [o[0] for o in few], [(n, c, [float(o[i]) for o in few], None) for i, n, c in ((1, "Energy", "#2b63d9"), (2, "Time", "#8a93a3"), (3, "Power", "#e08a2e"))])

    # Each part through time or through power (see the top of the file).
    def lmdi(a0, t0, a1, t1):
        """Share of a change a0 -> a1 (joules over t0 -> t1 seconds) that comes through time."""
        if min(a0, a1, t0, t1) <= 0 or a0 == a1:
            return None
        return math.log(t1 / t0) / math.log(a1 / a0)
    atot = lambda w, k: math.fsum(act(q, w, k) for q in storm)
    via_time = {"idle draw": 1.0,
                "extra workers": lmdi(atot(0, "warm"), tot(0, "warm", "s"), atot(a.ref, "warm"), tot(a.ref, "warm", "s")),
                "cold cache": lmdi(atot(a.ref, "warm"), tot(a.ref, "warm", "s"), atot(a.ref, "cold"), tot(a.ref, "cold", "s"))}
    if r[10] and len(r[10]) == len(r[100]):
        rq = {p: [q for q in sorted(full) if "/rowtest/" in q and q.endswith(f"_{p:03d}.sql")] for p in (10, 100)}
        ra = {p: (math.fsum(act(q, 0, "warm") for q in rq[p]), math.fsum(M[q][0]["warm"]["s"] for q in rq[p])) for p in (10, 100)}
        via_time["rows"] = lmdi(*ra[10], *ra[100])
    print("\neach part through time or through power (share of all joules; LMDI on the totals)")
    out = []
    for state in ("cold", "warm"):
        v = res[False, state][0]
        for n, x in zip(PARTS, v):
            if state == "warm" and n == "cold cache":
                continue
            f = via_time.get(n)
            tm, pw = (None, None) if f is None else (x * f, x * (1 - f))
            out.append([state, n, f"{x:.2f}"] + ["" if y is None else f"{y:.2f}" for y in (tm, pw)])
            print(f"  {state} {n:13s} {x:6.1f}%  " + ("not split (no before state)" if f is None
                                                        else f"time {tm:6.1f}%  power {pw:6.1f}%"))
        tt = sum(x * via_time[n] for n, x in zip(PARTS, v) if via_time.get(n) is not None)
        tp = sum(x * (1 - via_time[n]) for n, x in zip(PARTS, v) if via_time.get(n) is not None)
        print(f"  {state} total: {tt:.1f}% through time, {tp:.1f}% through power, {100 - tt - tp:.1f}% not split")
    table(f"{a.exp}/breakdown_timepower.csv", "state,part,share_pct,via_time_pct,via_power_pct".split(","), out)

    plans = collections.defaultdict(set)
    if os.path.exists(f"{a.exp}/plan_shapes.csv"):
        for x in csv.DictReader(open(f"{a.exp}/plan_shapes.csv")):
            if int(x["workers"]) in (0, a.ref):
                plans[x["query"]].add(x["shape"])
        same = [q for q in storm if len(plans[q]) == 1]
        print(f"\nplan: {len(storm) - len(same)} of {len(storm)} queries use other joins or scans at limit 0 than at {a.ref}")
        if same and len(same) < len(storm):
            for state in ("cold", "warm"):
                print(f"  {state} by joules, same-plan queries only: " + ", ".join(
                    f"{n} {x:.1f}%" for n, x in zip(PARTS, shares([split(q, state, jrow, jfix) for q in same], False))))
    table(f"{a.exp}/breakdown_queries.csv", ["query", "plan_changes", "warm_j", "warm_s", "workers", "rows_m"] + [f"{s}_{p.replace(' ', '_')}_j" for s in P for p in PARTS],
          [[q, int(len(plans[q]) > 1)] + [f"{M[q][a.ref]['warm'][k]:.4f}" for k in ("j", "s", "w", "rows")] + [f"{x:.4f}" for s in P for x in P[s][i]] for i, q in enumerate(storm)])
    print(f"\nwritten to {a.exp}/: breakdown.svg changes.svg breakdown_*.csv (incl. breakdown_timepower.csv)")


if __name__ == "__main__":
    main()
