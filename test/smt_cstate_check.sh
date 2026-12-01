#!/usr/bin/env bash
#
# smt_cstate_check.sh - do shallow C-state limits slow PostgreSQL down through
# SMT (hyperthreading)? About 2-4 minutes.
#
# Found on the Latitude 7490 (i5-8350U, 2026-12-01): with CSTATE=max=C1E or
# max=C1 a CPU-bound query took x2.7 as long, at the same clock and the same
# instruction count - the busy thread's IPC fell from 2.7 to 1.0 - and only
# with SMT on. With SMT off max=C1E ran exactly as fast as all. Likely reason:
# a sibling thread idling in C1/C1E keeps its core in the split two-thread
# mode, while one in C6 or deeper hands the whole core to the busy thread.
#
# For SMT on, then off; and per policy (default: all, plus max=<the shallowest
# one or two sleep states>):
#   - a C spin loop pinned to one CPU (latency-bound: shows the clock alone)
#   - the compare set's CPU probe (compare/probes/probe_cpu.sql: one backend,
#     pure CPU, no tables) via psql, REPS times after a warm-up run, timed by
#     psql and, when perf works, counted system-wide (instructions, cycles ->
#     IPC, context switches)
# then restores C-states, clock and SMT. Prints a table with each policy's
# slowdown against "all" at the same SMT setting, and a verdict line.
#
#   sudo bash test/smt_cstate_check.sh
#   make smt-cstate-check [PGVER=16] [SMT_POLICIES="all max=C1"] [CLOCK_KHZ=2500000|base|none]
#
# ENV: PGVER (default 18; the cluster must be up; only the "postgres" database
#      is used), SMT_POLICIES (default: all + max=<shallowest sleep states>; on
#      AMD acpi_idle "POLL C1 C2" that is "all max=C1"), REPS (default 3),
#      CLOCK_KHZ (default none = leave the clock alone; a kHz value, base or
#      max pins it like the compare sessions do), SETTLE_S (default 3),
#      OUT (CSV, default logs/smt_cstate_check/<host>_<stamp>.csv).
# Needs root, gcc (spin loop; skipped without it), psql; perf is optional
# (linux-tools-$(uname -r)), without it there is no IPC column.
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
R="$(pwd)"
[ "$(id -u)" = 0 ] || { echo "needs root (SMT, C-states, clock): sudo bash $0" >&2; exit 1; }

PGVER="${PGVER:-18}"; REPS="${REPS:-3}"; SETTLE_S="${SETTLE_S:-3}"; CLOCK_KHZ="${CLOCK_KHZ:-none}"
OUT="${OUT:-logs/smt_cstate_check/$(hostname -s)_$(date -u +%Y%m%dT%H%M%SZ).csv}"
PORT=$(pg_lsclusters -h 2>/dev/null | awk -v v="$PGVER" '$1==v && $2=="main" && $4=="online"{print $3}')
[ -n "$PORT" ] || { echo "no online PG$PGVER main cluster (set PGVER)" >&2; exit 1; }
Q="$(grep -v '^--' compare/probes/probe_cpu.sql)"
smt0="$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo missing)"
case "$smt0" in on|off) ;; *) echo "SMT cannot be switched here (smt/control: $smt0); nothing to compare" >&2; exit 1 ;; esac

# Default policies: all, plus max=<state> for the shallowest sleep states (not
# POLL, not the deepest), at most two: Intel -> all max=C1E max=C1; AMD
# acpi_idle (POLL C1 C2) -> all max=C1.
if [ -z "${SMT_POLICIES:-}" ]; then
    mapfile -t names < <(cat /sys/devices/system/cpu/cpu0/cpuidle/state*/name 2>/dev/null)
    [ "${#names[@]}" -gt 0 ] || { echo "no cpuidle states on this machine" >&2; exit 1; }
    SMT_POLICIES="all"
    sleepers=(); for n in "${names[@]}"; do [ "$n" = POLL ] || sleepers+=("$n"); done
    last=$(( ${#sleepers[@]} - 1 ))
    for i in 1 0; do [ "$i" -lt "$last" ] && SMT_POLICIES="$SMT_POLICIES max=${sleepers[$i]}"; done
fi
for p in $SMT_POLICIES; do bash run/cstate_control.sh resolve "$p" > /dev/null || exit 1; done

TMP="$(mktemp -d /tmp/greensql_smtcheck.XXXXXX)"
cs="$TMP/cstate_state"; ck="$TMP/clock_state"; ss="$TMP/smt_state"
smt_back() {        # to what it was before the script (smt0), once
    if [ "$(cat /sys/devices/system/cpu/smt/control)" != "$smt0" ]; then
        echo "$smt0" > /sys/devices/system/cpu/smt/control; sleep 1
    fi
    rm -f "$ss"
}
cleanup() {
    [ -f "$cs" ] && bash run/cstate_control.sh restore "$cs" > /dev/null
    [ -f "$ck" ] && bash run/clock_control.sh restore "$ck" > /dev/null
    smt_back
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'echo; echo "!! interrupted"; exit 130' INT TERM

# Spin loop: dependent sqrt chain, ~1 s at 2.5 GHz; sensitive to the clock only.
SPIN=""
if command -v gcc > /dev/null; then
    cat > "$TMP/spin.c" <<'EOF'
#include <stdio.h>
#include <math.h>
#include <time.h>
int main(void) { struct timespec a, b; volatile double s = 0;
  clock_gettime(CLOCK_MONOTONIC, &a);
  for (long i = 1; i <= 300000000L; i++) s += sqrt((double)i) * 1.0000001;
  clock_gettime(CLOCK_MONOTONIC, &b);
  printf("%.3f\n", (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9); return 0; }
EOF
    gcc -O2 -o "$TMP/spin" "$TMP/spin.c" -lm && SPIN="$TMP/spin"
fi
PERF=""; perf stat -a -e instructions,cycles -o /dev/null true > /dev/null 2>&1 && PERF=perf

clock_apply() {
    case "$CLOCK_KHZ" in
        none|"") return 0 ;;
        base|max) CLOCK_MAX_KHZ="$(bash run/clock_control.sh "$CLOCK_KHZ")" ;;
        *) CLOCK_MAX_KHZ="$CLOCK_KHZ" ;;
    esac
    [ "$CLOCK_KHZ" = max ] && CLOCK_MAX_KHZ=max
    CLOCK_MAX_KHZ="$CLOCK_MAX_KHZ" bash run/clock_control.sh apply "$ck" > /dev/null
}

psqlq() { sudo -u postgres psql -p "$PORT" -d postgres -X -At "$@"; }

echo "== smt_cstate_check on $(hostname -s): $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"
echo "   PG$PGVER (port $PORT), policies: $SMT_POLICIES, $REPS reps, clock: $CLOCK_KHZ, perf: ${PERF:-not available (no IPC)}, spin: $([ -n "$SPIN" ] && echo yes || echo "no gcc")"
mkdir -p "$(dirname "$OUT")"
echo "host,smt,online_cpus,policy,rep,query_ms,spin_s,instructions,cycles,ipc,context_switches" > "$OUT"

for smt in on off; do
    bash run/smt_control.sh apply "$smt" "$ss" > /dev/null || exit 1
    clock_apply
    ncpu=$(nproc)
    spin_cpu=1; [ -e /sys/devices/system/cpu/cpu1/online ] && [ "$(cat /sys/devices/system/cpu/cpu1/online)" = 0 ] && spin_cpu=0
    for p in $SMT_POLICIES; do
        bash run/cstate_control.sh apply "$p" "$cs" > /dev/null || exit 1
        sleep "$SETTLE_S"
        spin=""; [ -n "$SPIN" ] && spin=$(taskset -c "$spin_cpu" "$SPIN")
        psqlq -c "$Q" > /dev/null                                          # warm-up
        for r in $(seq 1 "$REPS"); do
            ins=""; cyc=""; ctx=""
            if [ -n "$PERF" ]; then
                perf stat -a -x, -e instructions,cycles,context-switches -o "$TMP/perf" \
                    sudo -u postgres psql -p "$PORT" -d postgres -X -At -c '\timing on' -c "$Q" > "$TMP/q" 2>&1
                ins=$(awk -F, '$3 ~ /^instructions/ {print $1}' "$TMP/perf")
                cyc=$(awk -F, '$3 ~ /^cycles/ {print $1}' "$TMP/perf")
                ctx=$(awk -F, '$3 ~ /^context-switches/ {print $1}' "$TMP/perf")
            else
                psqlq -c '\timing on' -c "$Q" > "$TMP/q" 2>&1
            fi
            ms=$(sed -n 's/^Time: \([0-9.]*\) ms.*/\1/p' "$TMP/q" | tail -1)
            ipc=$(awk -v i="$ins" -v c="$cyc" 'BEGIN{ if (i + 0 > 0 && c + 0 > 0) printf "%.2f", i / c }')
            echo "$(hostname -s),$smt,$ncpu,$p,$r,$ms,$spin,$ins,$cyc,$ipc,$ctx" >> "$OUT"
        done
        bash run/cstate_control.sh restore "$cs" > /dev/null
    done
    [ -f "$ck" ] && bash run/clock_control.sh restore "$ck" > /dev/null
done
smt_back
[ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": "$(dirname "$OUT")"

python3 - "$OUT" <<'EOF'
import csv, statistics as st, sys
rows = list(csv.DictReader(open(sys.argv[1])))
med = lambda xs: st.median(xs) if xs else float("nan")
num = lambda v: float(v) if v not in ("", None) else None
groups = {}
for r in rows:
    groups.setdefault((r["smt"], r["policy"]), []).append(r)
print()
print(f"{'smt':4s} {'cpus':>4s} {'policy':10s} {'query ms':>9s} {'vs all':>7s} {'spin s':>7s} {'IPC':>5s} {'instr G':>8s} {'cycles G':>9s}")
slow = {}
for (smt, pol), g in groups.items():
    q = med([num(r["query_ms"]) for r in g if num(r["query_ms"])])
    base = med([num(r["query_ms"]) for r in groups.get((smt, "all"), []) if num(r["query_ms"])])
    ratio = q / base if base else float("nan")
    slow[(smt, pol)] = ratio
    sp = med([num(r["spin_s"]) for r in g if num(r["spin_s"])])
    ipc = med([num(r["ipc"]) for r in g if num(r["ipc"])])
    ins = med([num(r["instructions"]) / 1e9 for r in g if num(r["instructions"])])
    cyc = med([num(r["cycles"]) / 1e9 for r in g if num(r["cycles"])])
    print(f"{smt:4s} {g[0]['online_cpus']:>4s} {pol:10s} {q:9.0f} {ratio:6.2f}x {sp:7.3f} {ipc:5.2f} {ins:8.2f} {cyc:9.2f}")
worst = lambda smt: max((v for (s, p), v in slow.items() if s == smt and p != "all"), default=float("nan"))
on, off = worst("on"), worst("off")
print()
if on > 1.15 and off < 1.10:
    v = f"YES: the C-state limit slows the query x{on:.2f} with SMT on and only x{off:.2f} with SMT off - an SMT effect"
elif on > 1.15 and off > 1.15:
    v = f"NO SMT effect: the C-state limit slows the query with SMT on (x{on:.2f}) and off (x{off:.2f}) alike"
else:
    v = f"NO slowdown from the C-state limits here (worst x{on:.2f} with SMT on, x{off:.2f} off)"
print("VERDICT: " + v)
EOF
echo "== written to $OUT"
bash run/smt_control.sh status | head -1; bash run/cstate_control.sh status | tail -1
