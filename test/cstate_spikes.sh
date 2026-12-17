#!/usr/bin/env bash
#
# cstate_spikes.sh - package power over time while load switches on and off,
# under each C-state policy: how high it idles, how fast it rises, how long it
# takes to come back down, per socket.
#
# Default: a query workload. For every policy, ROUNDS passes over a few real
# StackOverflow queries of different length and parallelism (warm, one psql
# each, as the benchmark runs them) with GAP_S of idle between them, while
# bin/power_trace reads the RAPL package counters every SAMPLE_MS. Then
# test/spike_report.py writes timeline.svg (power over time, one panel per
# policy), spikes.svg (each query's spike, repeats lined up) and
# spikes_summary.csv.
#
#   sudo bash test/cstate_spikes.sh               # every idle state this CPU has, ~5 min on AMD
#   sudo CSTATE_POLICIES="all max=C1" PGVER=18 bash test/cstate_spikes.sh
#   sudo MODE=spin bash test/cstate_spikes.sh     # spin loops instead of queries
#
# ENV: CSTATE_POLICIES (default: all, then one per shallower state, then poll)
#      QUERIES (numbers in queries/stackoverflow/SQLStorm, or .sql paths)
#      ROUNDS (5) GAP_S (3) SAMPLE_MS (10) PGVER (19) DB_NAME (stackoverflow_1gb)
#      CLOCK_KHZ (none = leave the clock alone; base, max or kHz)
#      OUT (default logs/cstate_spikes/<host>_<stamp>/)
#      MODE=spin only: LOADS (one core, socket 0, all cores: "one socket all"),
#      BURST_S (1)
# C-states and clock are restored on exit, Ctrl-C included.
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
[ "$(id -u)" = 0 ] || { echo "needs root: sudo bash $0" >&2; exit 1; }
[ -x bin/power_trace ] || { echo "bin/power_trace missing: make" >&2; exit 1; }
modprobe msr 2>/dev/null || true

busy=$(pgrep -x 'query_runner|cold_runner|output_runner')
[ -z "$busy" ] || { echo "!! a benchmark is running (pid $busy); not disturbing it" >&2; exit 1; }

# One CPU per physical core: those of socket 0, and all of them.
s0=""; alls=""; first=""
for d in $(ls -d /sys/devices/system/cpu/cpu[0-9]* | sort -V); do
    c="${d##*/cpu}"
    [ -r "$d/topology/thread_siblings_list" ] || continue
    [ "$(sed 's/[,-].*//' "$d/topology/thread_siblings_list")" = "$c" ] || continue
    [ -n "$first" ] || first="$c"
    alls="$alls,$c"
    [ "$(cat "$d/topology/physical_package_id")" = "$(cat "/sys/devices/system/cpu/cpu$first/topology/physical_package_id")" ] && s0="$s0,$c"
done
s0="${s0#,}"; alls="${alls#,}"

POLICIES="${CSTATE_POLICIES:-$(bash run/cstate_control.sh policies)}"
if [ -n "${LOADS:-}" ]; then :; elif [ "$s0" = "$alls" ]; then LOADS="one all"; else LOADS="one socket all"; fi
MODE="${MODE:-query}"; GAP_S="${GAP_S:-3}"; BURST_S="${BURST_S:-1}"; ROUNDS="${ROUNDS:-5}"; SAMPLE_MS="${SAMPLE_MS:-10}"
CLOCK_KHZ="${CLOCK_KHZ:-none}"; PGVER="${PGVER:-19}"; DB_NAME="${DB_NAME:-stackoverflow_1gb}"
# 14978 ~0.1 s 4 workers; 16378 ~0.5 s none; 7612 ~1 s 4; 12477 ~2.4 s none; 14510 ~3.7 s 2 (laptop 1)
QUERIES="${QUERIES:-14978 16378 7612 12477 14510}"
case "$MODE" in query|spin) ;; *) echo "!! MODE: query or spin" >&2; exit 1 ;; esac
if [ "$MODE" = query ]; then
    port="$(pg_lsclusters -h | awk -v v="$PGVER" '$1 == v && $2 == "main" { print $3 }')"
    [ -n "$port" ] || { echo "!! no PG$PGVER main cluster (PGVER=...)" >&2; exit 1; }
    psql="$(bash run/psql_client.sh)" || exit 1
    files=()
    for q in $QUERIES; do
        case "$q" in *.sql) f="$q" ;; *) f="queries/stackoverflow/SQLStorm/$q.sql" ;; esac
        [ -f "$f" ] || { echo "!! no $f" >&2; exit 1; }
        files+=("$f")
    done
    run_query() { (cd / && sudo -u postgres "$psql" -p "$port" -d "$DB_NAME" -v ON_ERROR_STOP=1 -o /dev/null -q) < "$1"; }
fi
OUT="${OUT:-logs/cstate_spikes/$(hostname -s)_$(date -u +%Y%m%dT%H%M%SZ)}"
for p in $POLICIES; do [ "$p" = none ] || bash run/cstate_control.sh resolve "$p" > /dev/null || exit 1; done
mkdir -p "$OUT"
[ ! -e "$OUT/spikes.csv" ] || { echo "!! $OUT already has results" >&2; exit 1; }
[ "$MODE" = spin ] || echo "policy,round,query,start_epoch,end_epoch" > "$OUT/marks.csv"

cst="$(mktemp -u /tmp/greensql_spikes_cst.XXXXXX)"; clk="$(mktemp -u /tmp/greensql_spikes_clk.XXXXXX)"
tr=""
cleanup() {
    [ -n "$tr" ] && kill -INT "$tr" 2>/dev/null
    [ -f "$cst" ] && bash run/cstate_control.sh restore "$cst"
    [ -f "$clk" ] && bash run/clock_control.sh restore "$clk"
    [ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": "$OUT" "$(dirname "$OUT")"
}
trap cleanup EXIT
trap 'echo; echo "!! interrupted"; exit 130' INT TERM

case "$CLOCK_KHZ" in none) ;; base) CLOCK_MAX_KHZ="" bash run/clock_control.sh apply "$clk" ;;
                     *) CLOCK_MAX_KHZ="$CLOCK_KHZ" bash run/clock_control.sh apply "$clk" ;; esac
{ bash run/node_info.sh; bash run/clock_control.sh status; bash run/cstate_control.sh list
  echo "policies: $POLICIES"; echo "loads: $LOADS (socket=$s0 all=$alls)"
  echo "mode: $MODE  gap_s: $GAP_S  rounds: $ROUNDS  sample_ms: $SAMPLE_MS  burst_s: $BURST_S"
  echo "queries: $QUERIES  (PG$PGVER, $DB_NAME)"; } | tee "$OUT/setup.txt"

for p in $POLICIES; do
    if [ "$p" != none ]; then bash run/cstate_control.sh apply "$p" "$cst" || exit 1; fi
    if [ "$MODE" = query ]; then
        for f in "${files[@]}"; do run_query "$f" || { echo "!! $f failed" >&2; exit 1; }; done     # into the cache
        TRACE_LABEL="$p" bin/power_trace log "$OUT/spikes.csv" 7200 "$SAMPLE_MS" & tr=$!
        for r in $(seq 1 "$ROUNDS"); do
            for f in "${files[@]}"; do
                sleep "$GAP_S"
                a=$(date +%s.%N); run_query "$f"; b=$(date +%s.%N)
                n="${f##*/}"; echo "$p,$r,${n%.sql},$a,$b" >> "$OUT/marks.csv"
            done
        done
        sleep "$GAP_S"
        kill -INT "$tr"; wait "$tr" || exit 1
    else
        for l in $LOADS; do
            case "$l" in one) cpus="$first" ;; socket) cpus="$s0" ;; all) cpus="$alls" ;;
                         *) echo "!! LOADS: one, socket or all; got $l" >&2; exit 1 ;; esac
            sleep 2
            bin/power_trace spike "$OUT/spikes.csv" "$p|$l" "$cpus" "$SAMPLE_MS" "$GAP_S" "$BURST_S" "$ROUNDS" || exit 1
        done
    fi
    [ -f "$cst" ] && bash run/cstate_control.sh restore "$cst" > /dev/null
done
python3 test/spike_report.py "$OUT"
