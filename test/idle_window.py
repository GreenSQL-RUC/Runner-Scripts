#!/usr/bin/env python3
"""idle_window.py <trace.csv> <run folder> - how short can an idle window be?

Cuts windows of different start and length out of every long idle window the
run recorded (query_idle_<db>.csv gives their times), using bin/power_trace's
samples. "Settled" is the median power from 3 s into the windows on. For each
start/length: bias = how far the median sits from settled (a tail left by the
query), spread = the middle 90% of the individual windows around their median,
cost = extra hours per full 3-repeat run (35,382 entries, settle included).
Standard library only."""
import bisect, csv, glob, gzip, statistics as st, sys

ENTRIES = 35382
op = lambda f: gzip.open(f, "rt") if f.endswith(".gz") else open(f)
tr = list(csv.DictReader(op(sys.argv[1])))
T = [float(r["epoch"]) for r in tr]
cols = [c for c in tr[0] if c.startswith("pkg")]
E = {c: [0.0] for c in cols}                        # cumulative joules at T[i]
for c in cols:
    for r in tr:
        E[c].append(E[c][-1] + float(r[c]) * float(r["dt_s"]))
    E[c] = E[c][1:]


def watts(c, a, b):
    i, j = bisect.bisect_left(T, a), bisect.bisect_right(T, b) - 1
    return (E[c][j] - E[c][i]) / (T[j] - T[i]) if j > i else None


idle = list(csv.DictReader(op(glob.glob(sys.argv[2] + "/query_idle_*.csv*")[0])))
W = {"before": [], "after": []}
for r in idle:
    a, b = float(r["start_epoch"]), float(r["end_epoch"])
    if T[0] <= a and b <= T[-1]:
        W[r["position"]].append((a, b, float(r["idle_pkg_w"])))
long_s = min(b - a for v in W.values() for a, b, _ in v)
settled = st.median(watts("pkg_w", a + min(3, long_s / 2), b) for v in W.values() for a, b, _ in v)
runner = st.median(w for v in W.values() for *_, w in v)
print(f"{sum(map(len, W.values()))} idle windows of {long_s:.1f} s; settled idle {settled:.2f} W"
      f" (the runner's own whole windows: {runner:.2f} W)")
for c in cols:
    if c != "pkg_w":
        print(f"  {c[:-2]}: {st.median(watts(c, a + min(3, long_s / 2), b) for v in W.values() for a, b, _ in v):.2f} W")
for pos, v in W.items():
    if not v: continue
    print(f"\n{pos.upper()} the measured batches ({len(v)} windows)\n  median W by time into the window: " + "  ".join(
        f"{lo:g}s {st.median(watts('pkg_w', a + lo, a + lo + w) for a, b, _ in v):.1f}"
        for lo, w in ((0, .05), (.05, .05), (.1, .1), (.2, .3), (.5, .5), (1, 1), (2, 1), (3, 1)) if lo + w <= long_s))
    print(f"  {'settle s':>9}{'window s':>9}{'median W':>10}{'bias %':>8}{'spread ±%':>11}{'cost h':>8}")
    for s in (0, .25, .5, 1):
        for n in (.1, .25, .5, 1, 2):
            if s + n > long_s: continue
            x = sorted(watts("pkg_w", a + s, a + s + n) for a, b, _ in v)
            m = st.median(x); k = max(0, round(len(x) * .05))
            print(f"  {s:>9g}{n:>9g}{m:>10.2f}{(m / settled - 1) * 100:>8.1f}{(x[-1 - k] - x[k]) / 2 / m * 100:>11.1f}{(s + n) * ENTRIES / 3600:>8.1f}")
