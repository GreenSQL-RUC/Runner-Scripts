#!/usr/bin/env python3
"""
plan_shapes.py <order file> <out.csv> [--levels 0,1,2,3,4] [--port 5434]

Which joins and scans the planner picks for each query at each worker limit
(plain EXPLAIN, nothing is executed). A worker limit can change the plan, not
only add processes; energy_breakdown.py flags the queries where it does.
"shape" is the sorted list of join and scan nodes with "Parallel" dropped, so
Gather nodes and partial aggregates alone do not count as another plan.
psql runs as postgres through sudo (SUDO_PASSWORD, default a).
"""
import argparse
import csv
import hashlib
import os
import re
import subprocess
import sys

NODE = re.compile(r"(?:->\s+|^)((?:Parallel )?(?:[A-Z][\w-]* )*(?:Scan|Join|Loop|Append)(?: using \S+)?(?: on \S+)?)")


def shape(text):
    nodes = []
    for line in text.splitlines():
        m = NODE.search(line.strip())
        if m:
            nodes.append(m[1].replace("Parallel ", ""))
    return sorted(nodes)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("order"), ap.add_argument("out")
    ap.add_argument("--levels", default="0,1,2,3,4")
    ap.add_argument("--port", default="5434")
    ap.add_argument("--db", default="stackoverflow_1gb")
    a = ap.parse_args()
    queries = sorted({x.split()[0] for x in open(a.order) if x.strip() and x[0] != "#"})
    rows, seen = [], {}
    for lv in a.levels.split(","):
        sql = [f"SET max_parallel_workers_per_gather = {int(lv)};"]
        for i, q in enumerate(queries):
            body = re.sub(r"EXPLAIN\s*\([^)]*\)", "EXPLAIN (COSTS OFF)", open(q).read(), count=1, flags=re.I)
            sql += [f"\\echo @@{i}", body]
        # -k: always ask, so the password line is never left over for psql
        res = subprocess.run(["sudo", "-k", "-S", "-p", "", "-u", "postgres", "psql", "-p", a.port, "-d", a.db, "-XAtq"],
                             input="\n".join([os.environ.get("SUDO_PASSWORD", "a")] + sql), capture_output=True, text=True)
        if "@@" not in res.stdout:
            sys.exit(f"plan_shapes: no plans at limit {lv}: {res.stderr.strip()[:300]}")
        out = res.stdout
        parts = re.split(r"^@@(\d+)\n", out, flags=re.M)[1:]
        for i, text in zip(parts[::2], parts[1::2]):
            s = shape(text)
            seen.setdefault(queries[int(i)], {})[lv] = s
            rows.append([queries[int(i)], lv, hashlib.md5(repr(s).encode()).hexdigest()[:10],
                         len(re.findall(r"Gather", text)), " | ".join(s)])
    with open(a.out, "w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow("query,workers,shape,gathers,nodes".split(","))
        w.writerows(rows)
    changed = sum(len({repr(s) for s in v.values()}) > 1 for v in seen.values())
    missing = sum(not s for v in seen.values() for s in v.values())
    print(f"{len(seen)} of {len(queries)} queries planned; {changed} change joins or scans with the worker limit"
          f"{f'; {missing} plans without a scan' if missing else ''}")


if __name__ == "__main__":
    main()
