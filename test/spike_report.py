#!/usr/bin/env python3
"""spike_report.py <dir> - table and figure from test/cstate_spikes.sh.

Per policy x query (or spin load), the repeats are lined up on their start, and
from the end of the query on, on their end:
  seconds, joules   the run's length and package energy (median repeat)
  idle_w      settled idle: the median of the last half of the gap before it
  load_w      the median of the middle half of the run; peak_w its highest sample
  rise_ms     burst start -> 90% of the way from idle to load (median curve)
  fall90_ms   burst end -> 90% of the way back to idle
  settle_ms   burst end -> the curve (50 ms mean) stays within 5% of
              idle_w (or 3 standard deviations of the idle noise, if more)
  tail_j      energy above idle in the first second after the burst: what an
              idle window straight after a query would wrongly include
Writes spikes_summary.csv, spikes.svg (line: median repeat, band: min-max) and,
for queries, timeline.svg (the first round as it ran).
Standard library only.
"""
import bisect, collections, csv, os, statistics as st, sys

d = sys.argv[1]
rows = list(csv.DictReader(open(os.path.join(d, "spikes.csv"))))
wcols = [c for c in rows[0] if c.startswith("pkg") and c != "pkg_w"]
series = ["pkg_w"] + (wcols if len(wcols) > 1 else [])
MARKS = os.path.join(d, "marks.csv")
query_mode = os.path.exists(MARKS)
med = st.median
runs = collections.OrderedDict()                  # (policy, load) -> (rows, [(start, end) row index])
trace = collections.OrderedDict()                 # policy -> its rows (query mode: the timeline)
if query_mode:
    for r in rows:
        trace.setdefault(r["label"], []).append(r)
    marks = list(csv.DictReader(open(MARKS)))
    for m in marks:
        rs = trace[m["policy"]]
        ep = runs.setdefault("ep_" + m["policy"], [float(r["epoch"]) for r in rs])
        s, e = bisect.bisect_right(ep, float(m["start_epoch"])), bisect.bisect_right(ep, float(m["end_epoch"]))
        runs.setdefault((m["policy"], m["query"]), (rs, []))[1].append((s, e))
    runs = collections.OrderedDict((k, v) for k, v in runs.items() if isinstance(k, tuple))
else:
    groups = collections.OrderedDict()
    for r in rows:
        groups.setdefault(tuple(r["label"].split("|")), []).append(r)
    for k, rs in groups.items():
        ph = [r["phase"] for r in rs]
        runs[k] = (rs, list(zip([i for i in range(1, len(rs)) if ph[i - 1] == "idle" and ph[i] == "burst"],
                                [i for i in range(1, len(rs)) if ph[i - 1] == "burst" and ph[i] == "idle"])))
policies = list(collections.OrderedDict.fromkeys(k[0] for k in runs))
loads = list(collections.OrderedDict.fromkeys(k[1] for k in runs))


def analyse(rs, se):
    """Curves on a fixed grid, plus the figures. The part up to the end of the
    shortest burst is lined up on the burst starts, the rest on the ends, so
    runs of slightly different length do not blur the fall."""
    t = [float(r["t_s"]) for r in rs]
    dt = med(float(r["dt_s"]) for r in rs)
    busy = sorted(se_all[id(rs)])                  # every burst in this trace, for the gap length
    edges = [0] + [x for p in busy for x in p] + [len(t) - 1]
    gap = min(t[b] - t[a] for a, b in zip(edges[::2], edges[1::2]))
    nb = max(1, min(e - s for s, e in se))
    n0, n1 = int(min(0.5, gap / 3) / dt), int(gap * 0.95 / dt)
    out = {"dt": dt, "burst": nb * dt, "x": [k * dt for k in range(-n0, nb + n1)]}
    for c in series:
        w = [float(r[c]) for r in rs]
        seg = [w[s - n0:s + nb] + w[e:e + n1] for s, e in se if s >= n0]
        m = min(map(len, seg)); seg = [x[:m] for x in seg]
        out[c] = ([med(x) for x in zip(*seg)], [min(x) for x in zip(*seg)], [max(x) for x in zip(*seg)])
        idle = med(v for s, _ in se for v in w[max(0, s - int(gap / 2 / dt)):s])   # the last half of the gap before
        if c == "pkg_w":
            e_tot = [sum(w[s:e]) * dt for s, e in se]
            load = med(med(w[s + (e - s) // 4:max(e - (e - s) // 4, s + 1)]) if e - s > 3 else max(w[s:e + 1]) for s, e in se)
            peak = med(max(w[s:e + 1]) for s, e in se)
            curve = out[c][0]; b1 = n0 + nb
            rise = next((k for k in range(n0, b1) if curve[k] >= idle + 0.9 * (load - idle)), None)
            fall = next((k for k in range(b1, m) if curve[k] <= load - 0.9 * (load - idle)), None)
            q = max(1, round(0.05 / dt))
            sm = [st.mean(curve[k:k + q]) for k in range(b1, m - q + 1)]
            # at a few watts the noise alone passes 5%: allow for it
            tol = max(0.05 * idle, 3 * st.pstdev(sm[len(sm) // 2:]))
            last_out = max((k for k, v in enumerate(sm) if abs(v - idle) > tol), default=-1)
            out["fig"] = dict(
                seconds=med(t[e - 1] - t[s - 1] for s, e in se), joules=med(e_tot), idle_w=idle, load_w=load, peak_w=peak,
                rise_ms=None if rise is None else (rise - n0) * dt * 1000,
                fall90_ms=None if fall is None else (fall - b1) * dt * 1000,
                settle_ms=None if last_out == len(sm) - 1 else (last_out + 1) * dt * 1000,
                tail_j=sum(v - idle for v in curve[b1:b1 + round(1 / dt)]) * dt)
        else:
            out.setdefault("idle_split", {})[c] = idle
    return out


se_all = collections.defaultdict(list)
for rs, se in runs.values():
    se_all[id(rs)] += se
res = {k: analyse(*v) for k, v in runs.items()}
cols = ["seconds", "joules", "idle_w", "load_w", "peak_w", "rise_ms", "fall90_ms", "settle_ms", "tail_j"]
split = [f"idle_{c}" for c in series[1:]]
f = lambda v, n=1: "" if v is None else f"{v:.{n}f}"
with open(os.path.join(d, "spikes_summary.csv"), "w", newline="") as fh:
    w = csv.writer(fh); w.writerow(["policy", "load"] + cols + split)
    for (p, l), a in res.items():
        w.writerow([p, l] + [f(a["fig"][c], 0 if c.endswith("_ms") else 2) for c in cols]
                   + [f(a["idle_split"][c], 2) for c in series[1:]])
print("".join(f"{h:>12}" for h in ["policy", "load"] + cols + split))
for (p, l), a in res.items():
    print(f"{p:>12}{l:>12}" + "".join(f"{f(a['fig'][c], 0 if c.endswith('_ms') else 2) or '-':>12}" for c in cols)
          + "".join(f"{a['idle_split'][c]:>12.2f}" for c in series[1:]))

# --- figure: a row per policy, a column per load, one y axis per column ------
INK, MUTED, GRID = "#191919", "#666666", "#e6e6e6"
COL = dict(zip(series, ["#257de0"] if len(series) == 1 else [MUTED, "#257de0", "#f47230", "#00b894", "#f2a600"]))
NAME = {"pkg_w": "all sockets" if len(series) > 1 else "package"}
NAME.update({c: "socket " + c[3:-2] for c in series[1:]})
LN = {"one": "one busy core", "socket": "every core of socket 0", "all": "every core"}
W, H, L, T, GX, GY = 300, 130, 96, 78, 46, 26
tw, th = L + len(loads) * (W + GX), T + len(policies) * (H + GY) + 40
o = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{tw}" height="{th}" viewBox="0 0 {tw} {th}" '
     f'font-family="system-ui,sans-serif" font-size="11" fill="{MUTED}"><rect width="100%" height="100%" fill="#ffffff"/>',
     f'<text x="{L}" y="22" font-size="15" font-weight="600" fill="{INK}">CPU package power around a {"query" if query_mode else "load burst"}, by deepest idle state allowed</text>',
     f'<text x="{L}" y="40">Line: median of the repeats. Band: lowest to highest. Dashed: settled idle.</text>']
if len(series) > 1:
    x = L + 470
    for c in series:
        o.append(f'<line x1="{x}" x2="{x + 18}" y1="36" y2="36" stroke="{COL[c]}" stroke-width="2"/><text x="{x + 23}" y="40">{NAME[c]}</text>')
        x += 95
for ci, l in enumerate(loads):
    cells = [res[(p, l)] for p in policies if (p, l) in res]
    ymax = max(sorted(a["pkg_w"][2])[int(len(a["pkg_w"][2]) * .995)] for a in cells) * 1.05
    x0, x1 = cells[0]["x"][0], max(a["x"][len(a["pkg_w"][0]) - 1] for a in cells)
    step = next(s for s in (1, 2, 5, 10, 20, 25, 50, 100, 200, 500) if ymax / s <= 4)
    ox = L + ci * (W + GX)
    o.append(f'<text x="{ox}" y="{T - 10}" font-weight="600" fill="{INK}">{LN.get(l, ("query " if query_mode else "") + l)} (W)</text>')
    for ri, p in enumerate(policies):
        if (p, l) not in res: continue
        a, oy = res[(p, l)], T + ri * (H + GY)
        X = lambda v: ox + (v - x0) / (x1 - x0) * W
        Y = lambda v: oy + H - min(v, ymax) / ymax * H
        o.append(f'<rect x="{X(0):.1f}" y="{oy}" width="{X(a["burst"]) - X(0):.1f}" height="{H}" fill="#efefef"/>')
        g = 0
        while g <= ymax:
            o.append(f'<line x1="{ox}" x2="{ox + W}" y1="{Y(g):.1f}" y2="{Y(g):.1f}" stroke="{GRID}"/><text x="{ox - 6}" y="{Y(g) + 4:.1f}" text-anchor="end">{g}</text>')
            g += step
        if ci == 0:
            o.append(f'<text x="10" y="{oy + 14}" font-weight="600" fill="{INK}">{p}</text>')
        for c in series:
            m, lo, hi = a[c]; xs = a["x"][:len(m)]
            pts = [f"{X(x):.1f},{Y(v):.1f}" for x, v in zip(xs, hi)] + [f"{X(x):.1f},{Y(v):.1f}" for x, v in reversed(list(zip(xs, lo)))]
            o.append(f'<polygon points="{" ".join(pts)}" fill="{COL[c]}" opacity="0.15"/>')
            o.append(f'<polyline points="{" ".join(f"{X(x):.1f},{Y(v):.1f}" for x, v in zip(xs, m))}" fill="none" stroke="{COL[c]}" stroke-width="1.5"><title>{p}, {LN.get(l, l)}, {NAME[c]}</title></polyline>')
        i = a["fig"]["idle_w"]
        o.append(f'<line x1="{ox}" x2="{ox + W}" y1="{Y(i):.1f}" y2="{Y(i):.1f}" stroke="{INK}" stroke-dasharray="4 3"/>'
                 f'<text x="{ox + W}" y="{oy + 12}" text-anchor="end" fill="{INK}">idle {i:.1f} W, settled after {f(a["fig"]["settle_ms"], 0) + " ms" if a["fig"]["settle_ms"] is not None else "more than the window"}</text>')
        if ri == len(policies) - 1:
            for s in range(int(x1) + 1):
                o.append(f'<text x="{X(s):.1f}" y="{oy + H + 15}" text-anchor="middle">{s} s</text>')
o.append(f'<text x="{L}" y="{th - 6}">Time from the start of the run (shaded).</text></svg>')
open(os.path.join(d, "spikes.svg"), "w").write("\n".join(o))

# --- the first round as it ran: a panel per policy, one shared scale ----------
if query_mode:
    TW, TH = 1100, 120
    first = {p: [m for m in marks if m["policy"] == p and m["round"] == "1"] for p in policies}
    span = {p: (float(v[0]["start_epoch"]) - 2, float(v[-1]["end_epoch"]) + 2.5) for p, v in first.items()}
    length = max(b - a for a, b in span.values())
    cut = {p: [r for r in trace[p] if span[p][0] <= float(r["epoch"]) <= span[p][1]] for p in policies}
    ymax = max(float(r["pkg_w"]) for v in cut.values() for r in v) * 1.05
    step = next(s for s in (1, 2, 5, 10, 20, 25, 50, 100, 200, 500) if ymax / s <= 4)
    hh = T + len(policies) * (TH + GY) + 40
    o = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{L + TW + 30}" height="{hh}" viewBox="0 0 {L + TW + 30} {hh}" '
         f'font-family="system-ui,sans-serif" font-size="11" fill="{MUTED}"><rect width="100%" height="100%" fill="#ffffff"/>',
         f'<text x="{L}" y="22" font-size="15" font-weight="600" fill="{INK}">CPU package power while queries come and go, by deepest idle state allowed (W)</text>',
         f'<text x="{L}" y="40">Shaded: a query is running. Dashed: settled idle. Samples every {med(float(r["dt_s"]) for r in rows) * 1000:.0f} ms.</text>']
    if len(series) > 1:
        x = L + 560
        for c in series:
            o.append(f'<line x1="{x}" x2="{x + 18}" y1="36" y2="36" stroke="{COL[c]}" stroke-width="2"/><text x="{x + 23}" y="40">{NAME[c]}</text>')
            x += 95
    for ri, p in enumerate(policies):
        oy, t0 = T + ri * (TH + GY), span[p][0]
        X = lambda v: L + (v - t0) / length * TW
        Y = lambda v: oy + TH - v / ymax * TH
        o.append(f'<text x="10" y="{oy + 14}" font-weight="600" fill="{INK}">{p}</text>')
        for m in first[p]:
            a, b = float(m["start_epoch"]), float(m["end_epoch"])
            o.append(f'<rect x="{X(a):.1f}" y="{oy}" width="{X(b) - X(a):.1f}" height="{TH}" fill="#efefef"/>')
            if ri == 0:
                o.append(f'<text x="{(X(a) + X(b)) / 2:.1f}" y="{oy - 6}" text-anchor="middle" fill="{INK}">{m["query"]}</text>')
        g = 0
        while g <= ymax:
            o.append(f'<line x1="{L}" x2="{L + TW}" y1="{Y(g):.1f}" y2="{Y(g):.1f}" stroke="{GRID}"/><text x="{L - 6}" y="{Y(g) + 4:.1f}" text-anchor="end">{g}</text>')
            g += step
        for c in series:
            pts = " ".join(f'{X(float(r["epoch"])):.1f},{Y(float(r[c])):.1f}' for r in cut[p])
            o.append(f'<polyline points="{pts}" fill="none" stroke="{COL[c]}" stroke-width="1.2"><title>{p}, {NAME[c]}</title></polyline>')
        i = med(res[(p, l)]["fig"]["idle_w"] for l in loads if (p, l) in res)
        o.append(f'<line x1="{L}" x2="{L + TW}" y1="{Y(i):.1f}" y2="{Y(i):.1f}" stroke="{INK}" stroke-dasharray="4 3"/>'
                 f'<text x="10" y="{oy + 30}">idle {i:.1f} W</text>')
        if ri == len(policies) - 1:
            for s in range(0, int(length) + 1, 2):
                o.append(f'<text x="{X(t0 + s):.1f}" y="{oy + TH + 15}" text-anchor="middle">{s} s</text>')
    o.append("</svg>")
    open(os.path.join(d, "timeline.svg"), "w").write("\n".join(o))
print(f"written to {d}/: spikes_summary.csv spikes.svg" + (" timeline.svg" if query_mode else ""))
