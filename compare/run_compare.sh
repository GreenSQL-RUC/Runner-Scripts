#!/usr/bin/env bash
#
# run_compare.sh [session] - one session of the cross-laptop comparison test.
#
# The fixed set in compare/set/order.txt (50 SQLStorm StackOverflow queries,
# 10 per warm 1-copy time band 0.1-6 s, + 4 synthetic probes, x 6 rounds, each
# round a fresh shuffle) as a (1,16) warm step-up: per entry a cold start
# (drop caches + restart), the 40-60 C thermal gate, 2 warm-ups, a 5 s idle
# baseline, then N=1 and N=16; 15 s statement timeout, and a failed warm-up skips
# the measured batches. ~3.3 h on a Latitude 7490. Every machine replays the SAME
# order file, so sessions differ only by machine and time. Rebuild the set with
# compare/build_compare_set.py (never per machine).
#
# What it does:
#   1. pre-flight: PostgreSQL $PGVER at $PG_MINOR, stackoverflow_1gb present,
#      every query in the set present, no other runner active;
#   2. applies the testing parameters (make set-parameters);
#   3. pauses automatic upgrades (stops apt-daily.timer / apt-daily-upgrade.timer
#      if active, waits for any apt/dpkg in progress); the timers it stopped are
#      started again on exit, so a box with them disabled stays disabled;
#   4. make warm-stepup with the gate (T_LO, T_HI; default 40-60 C) and the clock pinned at
#      CLOCK_KHZ, default 2.5 GHz (FIX_CLOCK=1, performance governor; restored
#      afterwards);
#   5. checks from the run's own CSVs that every entry ran at CLOCK_KHZ with the
#      performance governor on PG $PG_MINOR, and how many entries the gate let
#      start outside 40-60 C; prints CHECK OK / CHECK FAILED.
#
# Results: logs/compare/warm_stepup/compare_<host>_<session>_<stamp>/ (timing,
# samples, idle, runinfo CSVs, run order, console.log, summary.txt). The round of
# an entry is its position in the order: entries 1-54 are round 1, and so on.
#
# Run as user01 (sudo is primed from SUDO_PASSWORD, default a). Detached:
#   setsid nohup bash run/detach.sh logs/compare/console_s1.log \
#       bash compare/run_compare.sh s1 > /dev/null 2>&1 < /dev/null &
# Stop it: sudo kill -TERM -- -<pgid> (the process group is printed at the start).
#
# ENV: ENTRIES=N   run only the first N entries (smoke test; RUNID gets "smoke_")
#      PGVER       PostgreSQL major to test (default 18; a CloudLab node from
#                  cloudlab/profile.py sets it in login shells). The laptop
#                  sessions are PG18; another major gets "pg<N>_" in its RUNID.
#      PG_MINOR    required minor (default: build/bootstrap_ubuntu.sh's pin for
#                  PGVER, e.g. 18.6 or 16.15)
#      CLOCK_KHZ   clock ceiling in kHz (default 2500000, the laptop sessions),
#                  or "base" (the CPU's base frequency, turbo off) or "max" (its
#                  highest turbo bin, i.e. not capped), or "none": no frequency
#                  driver on the machine (no cpu0/cpufreq: the BIOS/firmware
#                  sets the clock, e.g. a Dell server in a firmware-managed
#                  power profile), so the clock is left alone and the check
#                  only reports it. Above the base frequency
#                  it needs turbo, which then wanders with load; a server is
#                  steadier at its base with turbo off (CloudLab m510: 2000000).
#      SHARED_BUFFERS, EFFECTIVE_CACHE_SIZE, MAX_PARALLEL_WORKERS_PER_GATHER,
#      MAX_PARALLEL_WORKERS, MIN_PARALLEL_TABLE_SCAN_SIZE, MIN_PARALLEL_INDEX_SCAN_SIZE
#                  the testing GUCs for this session (defaults 4GB, 12GB, 4,
#                  PostgreSQL's 8, 8MB and 512kB; see run/set_test_parameters.sh for
#                  which of them actually limits the workers a query gets). The
#                  console log lists the values applied ("PG16 now: ...").
#                  Name such a session after them, e.g. s1_g8_scan1mb.
#      JIT         on or off: jit for the session (default: unset = the
#                  version's own default, on up to PG18 and off from PG19);
#                  on/off adds "jit_<on|off>_" to the RUNID and the CHECK
#                  demands the server still shows it after the run
#      WORKERS     0-N: max_parallel_workers_per_gather for the session (default:
#                  unset = the testing value, 4); adds "w<N>_" to the RUNID and
#                  the CHECK demands the server shows it (and no workers at 0)
#      ORDER_FILE, BATCH_SIZES, STATEMENT_TIMEOUT
#                  another query order, batch sizes or timeout (defaults
#                  compare/set/order.txt, "1 16", 15): not like-for-like with the
#                  standard sessions, so name the session so (run_breakdown.sh does)
#      RAPL_BACKEND
#                  auto (default: the MSRs, else powercap), msr or powercap;
#                  the run's RAPL description says which was used
#      SIZE_ORDER, SIZE_SEED, IDLE_AFTER_S, IDLE_SETTLE_S
#                  passed to make warm-stepup (defaults fixed, none, 0: the
#                  protocol as before); a session that changes them is no
#                  longer like-for-like with the earlier ones, so name it so
#      CSTATE      CPU idle-state policy for the session (run/cstate_control.sh):
#                  none (default: left alone, the protocol as before), all,
#                  max=<state> (e.g. max=C6, max=C1E) or poll. Anything but none
#                  adds "cst_<policy>_" to the RUNID, and the CHECK step
#                  demands that every window ran under it.
#      SMT         keep (default), on or off: hyperthreading for the session
#                  (run/smt_control.sh); on/off adds "smt_<on|off>_" to the RUNID
#      RAPL_SAMPLE_MS
#                  > 0: RAPL power trace every N ms inside every window
#                  (query_trace_<db>.csv); default 0 = off
#      IDLE_BASELINE_S
#                  the idle window before the measured batches (default 5)
#      RAPL_OPTIONAL=1
#                  run on a machine without RAPL (a VM such as WSL2): timing
#                  only, energy columns blank (with CLOCK_KHZ=none there; the
#                  gate skips itself without a temperature sensor)
#      T_LO, T_HI  the thermal gate, default 40 and 60 C (the laptops). A
#                  server that idles below T_LO pays up to 60 s of preheating
#                  per entry: check preheat_s in a smoke test and lower T_LO
#                  if it is large (the run's summary records the gate used).
# The testing parameters a major lacks (io_* before PG18) are skipped by
# make set-parameters, so a PG16 session runs without them.
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

SESSION="${1:-s1}"
ORDER="${ORDER_FILE:-compare/set/order.txt}"
ORDER_SRC="$ORDER"
BATCH_SIZES="${BATCH_SIZES:-1 16}"; STATEMENT_TIMEOUT="${STATEMENT_TIMEOUT:-15}"; WORKERS="${WORKERS:-}"
PGVER="${PGVER:-18}"
PG_MINOR="${PG_MINOR:-$(sed -n "s/^ *\[$PGVER\]=\([0-9.]*\)$/\1/p" build/bootstrap_ubuntu.sh)}"
CLOCK_KHZ="${CLOCK_KHZ:-2500000}"
# "max" goes to clock_control as the word (turbo/boost on): on AMD's
# acpi-cpufreq the hardware maximum is the same number as the base.
CLOCK_ARG="$CLOCK_KHZ"
FIX=1
NO_CPUFREQ="no CPU frequency driver on this machine (no /sys/devices/system/cpu/cpu0/cpufreq): the firmware sets the clock; run with CLOCK_KHZ=none"
case "$CLOCK_KHZ" in
    none) FIX=0; CLOCK_ARG="" ;;
    base|max) CLOCK_KHZ="$(bash run/clock_control.sh "$CLOCK_KHZ")"
              [ -n "$CLOCK_KHZ" ] || { echo "!! CLOCK_KHZ=$CLOCK_ARG: $NO_CPUFREQ" >&2; exit 1; }
              [ "$CLOCK_ARG" = base ] && CLOCK_ARG="$CLOCK_KHZ" ;;
    *) [ -e /sys/devices/system/cpu/cpu0/cpufreq ] || { echo "!! $NO_CPUFREQ" >&2; exit 1; } ;;
esac
[[ "$CLOCK_KHZ" = none || "$CLOCK_KHZ" =~ ^[0-9]+$ ]] || { echo "!! CLOCK_KHZ must be in kHz (e.g. 2000000), base, max or none; got '$CLOCK_KHZ'" >&2; exit 1; }
T_LO="${T_LO:-40}"; T_HI="${T_HI:-60}"
[[ "$T_LO" =~ ^[0-9]+$ && "$T_HI" =~ ^[0-9]+$ && "$T_LO" -lt "$T_HI" ]] \
    || { echo "!! T_LO and T_HI must be whole degrees C with T_LO < T_HI; got $T_LO and $T_HI" >&2; exit 1; }
DB=stackoverflow_1gb
PW="${SUDO_PASSWORD:-a}"
ENTRIES="${ENTRIES:-}"
UNITS="apt-daily.timer apt-daily-upgrade.timer"

[ -n "$PG_MINOR" ] || { echo "!! no pinned minor for PG$PGVER in build/bootstrap_ubuntu.sh; set PG_MINOR" >&2; exit 1; }

as_root(){ printf '%s\n' "$PW" | sudo -S -p '' "$@"; }
die(){ echo "!! $*" >&2; exit 1; }

# --- 1. pre-flight -------------------------------------------------------------
[ -f "$ORDER" ] || die "missing $ORDER (python3 compare/build_compare_set.py)"
mapfile -t ENTRY < <(grep -vE '^\s*(#|$)' "$ORDER")
for q in $(printf '%s\n' "${ENTRY[@]}" | sort -u); do
    [ -f "$q" ] || die "query file missing: $q (make fetch-sqlstorm SQLSTORM_DATASET=stackoverflow)"
done
as_root true || die "sudo failed: not the default password? export SUDO_PASSWORD first"
PORT=$(pg_lsclusters -h | awk -v v="$PGVER" '$1==v && $2=="main"{print $3}')
[ -n "$PORT" ] || die "no PG$PGVER main cluster"
psqlv(){ as_root -u postgres psql -p "$PORT" -d "$1" -Atc "$2"; }
ver=$(psqlv postgres "SHOW server_version" | awk '{print $1}')
[ "$ver" = "$PG_MINOR" ] || die "PG$PGVER is $ver, the test needs $PG_MINOR (sudo FORCE_MINOR=1 bash build/bootstrap_ubuntu.sh $PGVER)"
[ "$(psqlv postgres "SELECT 1 FROM pg_database WHERE datname='$DB'")" = 1 ] \
    || die "database $DB missing on PG$PGVER (make build-stackoverflow PGVER=$PGVER)"
busy=$(ps -eo pid=,stat=,comm= | awk '$2 !~ /^T/ && $3 ~ /^(query_runner|cold_runner|output_runner)$/')
[ -z "$busy" ] || die "another runner is active:
$busy"

stamp=$(date -u +%Y%m%dT%H%M%SZ)
pgtag=""; [ "$PGVER" = 18 ] || pgtag="pg${PGVER}_"
CSTATE="${CSTATE:-none}"
bash run/cstate_control.sh resolve "$CSTATE" > /dev/null || die "CSTATE=$CSTATE"
csttag=""; [ "$CSTATE" = none ] || csttag="cst_$(printf '%s' "$CSTATE" | tr -c 'A-Za-z0-9' '_' | sed 's/_*$//')_"
SMT="${SMT:-keep}"
case "$SMT" in keep) ;; on|off) csttag="${csttag}smt_${SMT}_" ;; *) die "SMT=$SMT: keep, on or off" ;; esac
JIT="${JIT:-}"
case "$JIT" in "") ;; on|off) csttag="${csttag}jit_${JIT}_" ;; *) die "JIT=$JIT: on, off or unset" ;; esac
[[ -z "$WORKERS" || "$WORKERS" =~ ^[0-9]+$ ]] || die "WORKERS=$WORKERS: a whole number or unset"
[ -z "$WORKERS" ] || csttag="${csttag}w${WORKERS}_"
RUNID="compare_$(hostname -s)_${pgtag}${csttag}${SESSION}_$stamp"
if [ -n "$ENTRIES" ]; then
    RUNID="smoke_$RUNID"
    mkdir -p logs/compare
    sub="logs/compare/order_$RUNID.txt"
    { echo "# first $ENTRIES entries of $ORDER (smoke test)"; printf '%s\n' "${ENTRY[@]:0:$ENTRIES}"; } > "$sub"
    ORDER="$sub"
fi
RUN_DIR="logs/compare/warm_stepup/$RUNID"
clock_note="clock $([ "$FIX" = 1 ] && echo "$((CLOCK_KHZ / 1000)) MHz" || echo "firmware-controlled (not pinned)")"
echo "==> compare session $SESSION on $(hostname -s), PostgreSQL $ver, $clock_note, gate $T_LO-$T_HI C: $RUNID"
echo "    workers per gather: ${WORKERS:-testing value}   batches: $BATCH_SIZES   timeout: ${STATEMENT_TIMEOUT}s"
echo "    jit: ${JIT:-default}   c-states: $CSTATE   smt: $SMT   idle before/after: ${IDLE_BASELINE_S:-5}s / ${IDLE_AFTER_S:-0}s   rapl trace: ${RAPL_SAMPLE_MS:-0} ms"
echo "    $(grep -vcE '^\s*(#|$)' "$ORDER") entries from $ORDER; $(sed -n 's/^# estimate: //p' "$ORDER_SRC")"
echo "    process group $(ps -o pgid= $$ | tr -d ' ')"

# --- 2. testing parameters -----------------------------------------------------
echo "==> testing parameters"
SUDO_PASSWORD="$PW" make --no-print-directory set-parameters PGVER="$PGVER" JIT="$JIT" \
    ${WORKERS:+MAX_PARALLEL_WORKERS_PER_GATHER="$WORKERS"} | grep -E "^(==>|  !!)|=" | sed 's/^/    /'

# --- 3. pause automatic upgrades ----------------------------------------------
stopped=""
resume_upgrades(){
    for u in $stopped; do as_root systemctl start "$u" && echo "==> resumed $u"; done
    stopped=""
}
trap resume_upgrades EXIT
trap 'exit 130' INT TERM
for u in $UNITS; do
    if systemctl is-active --quiet "$u"; then
        as_root systemctl stop "$u" && stopped="$stopped $u" && echo "==> paused $u"
    fi
done
# An upgrade in progress is apt/dpkg or /usr/bin/unattended-upgrade itself (not
# the always-running unattended-upgrade-shutdown helper).
apt_busy(){ pgrep -x 'apt|apt-get|dpkg' >/dev/null || pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade' >/dev/null; }
for _ in $(seq 1 60); do
    apt_busy || break
    echo "    waiting for a running apt/dpkg to finish..."; sleep 10
done
apt_busy && die "apt/dpkg still running after 10 min"

# --- 4. the run ---------------------------------------------------------------
SUDO_PASSWORD="$PW" make --no-print-directory warm-stepup \
    PGVER="$PGVER" DB_NAME="$DB" DIR=queries/stackoverflow/SQLStorm ORDER_FILE="$ORDER" \
    "BATCH_SIZES=$BATCH_SIZES" WARMUP=2 RUNS=1 STATEMENT_TIMEOUT="$STATEMENT_TIMEOUT" WORKERS="$WORKERS" WARMUP_FAIL_SKIP=1 \
    THERMAL_EQUALISE=1 T_LO="$T_LO" T_HI="$T_HI" FIX_CLOCK="$FIX" CLOCK_MAX_KHZ="$CLOCK_ARG" \
    IDLE_BASELINE_S="${IDLE_BASELINE_S:-5}" LOGS_DIR=logs/compare RUNID="$RUNID" RAPL_OPTIONAL="${RAPL_OPTIONAL:-}" \
    RAPL_BACKEND="${RAPL_BACKEND:-}" SIZE_ORDER="${SIZE_ORDER:-fixed}" SIZE_SEED="${SIZE_SEED:-}" \
    IDLE_AFTER_S="${IDLE_AFTER_S:-0}" IDLE_SETTLE_S="${IDLE_SETTLE_S:-0}" CSTATE="$CSTATE" RAPL_SAMPLE_MS="${RAPL_SAMPLE_MS:-0}" SMT="$SMT"
rc=$?
resume_upgrades

# --- 5. check the run against the protocol -------------------------------------
echo "==> checking $RUN_DIR"
JIT_NOW="$(psqlv postgres "SHOW jit")" JIT_WANT="$JIT" \
W_NOW="$(psqlv postgres "SHOW max_parallel_workers_per_gather")" W_WANT="$WORKERS" \
python3 - "$RUN_DIR" "$DB" "$CLOCK_KHZ" "$PG_MINOR" "$T_LO" "$T_HI" "$CSTATE" "$(bash run/cstate_control.sh resolve "$CSTATE")" <<'EOF'
import csv, gzip, os, sys
d, db, khz, pg, t_lo, t_hi, cst, cst_off = sys.argv[1:]
t_lo, t_hi = float(t_lo), float(t_hi)
bad = []
def opencsv(p):                                    # the run gzips its CSVs when it finishes
    return gzip.open(p + ".gz", "rt", newline="") if os.path.exists(p + ".gz") else open(p, newline="")
info = list(csv.DictReader(opencsv(os.path.join(d, f"query_runinfo_{db}.csv"))))
rows = list(csv.DictReader(opencsv(os.path.join(d, f"query_timing_{db}.csv"))))
checks = (("scaling_max_khz", khz), ("governor", "performance"), ("pg_version", pg))
if khz == "none":                                  # firmware clock: report, do not demand
    checks = (("scaling_max_khz", None), ("governor", None), ("pg_version", pg))
for k, want in checks:
    got = sorted({r[k] for r in info})
    print(f"    {k:16s} {', '.join(x or '(none)' for x in got)}{'   (not pinned: CLOCK_KHZ=none)' if want is None else ''}")
    if want is not None and got != [want]:
        bad.append(f"{k} not always {want}")
mhz = sorted(float(r["mhz_mean"]) for r in rows if r["phase"] == "measured" and r["mhz_mean"])
if mhz:
    print(f"    mhz_mean         median {mhz[len(mhz) // 2]:.0f}, range {mhz[0]:.0f}-{mhz[-1]:.0f} MHz over {len(mhz)} measured batches")
gate = [r for r in rows if r["phase"] == "warmup" and r["batch_index"] == "1"]
outside = [r for r in gate if r["pkg_temp_start_c"] and not t_lo <= float(r["pkg_temp_start_c"]) <= t_hi]
waits = sorted(float(r["preheat_s"] or 0) + float(r["cooldown_wait_s"] or 0) for r in gate)
print(f"    gate             {len(gate)} entries gated, {len(outside)} started outside {t_lo:g}-{t_hi:g} C; "
      f"waits {sum(waits) / 60:.1f} min in total, longest {waits[-1] if waits else 0:.0f} s")
skipped = sum(1 for r in gate if r["failed"] == "1")
meas = [r for r in rows if r["phase"] == "measured"]
print(f"    entries          {len(info)} run, {skipped} warm-up failures, "
      f"{sum(r['failed'] == '1' for r in meas)} failed measured batches")
cpath = os.path.join(d, f"query_cstate_{db}.csv")
if os.path.exists(cpath) or os.path.exists(cpath + ".gz"):
    cr = list(csv.DictReader(opencsv(cpath)))
    pols = sorted({r["cstate_policy"] for r in cr})
    print(f"    cstate_policy    {', '.join(pols)} over {len(cr)} windows")
    if cst != "none" and pols != [cst]:
        bad.append(f"cstate_policy not always {cst}")
    leak = [n for n in cst_off.split() if any(float(r.get(f"cst_{n}_pct") or 0) > 0.5 for r in cr)]
    if leak:
        bad.append("disabled states were still used: " + " ".join(leak))
    for ph in ("idle", "idle_after", "measured"):
        w = [r for r in cr if r["phase"] == ph]
        if w:
            cols = [k for k in w[0] if k.startswith(("cst_", "pkg_c"))]
            top = sorted(((sum(float(r[k] or 0) for r in w) / len(w), k) for k in cols), reverse=True)[:3]
            print(f"    {ph:16s} " + ", ".join(f"{k[:-4]} {v:.1f}%" for v, k in top))
elif cst != "none":
    bad.append("no query_cstate CSV")
jit_now, jit_want = os.environ.get("JIT_NOW", ""), os.environ.get("JIT_WANT", "")
print(f"    jit              {jit_now or '?'} after the run{'' if jit_want else ' (version default)'}")
if jit_want and jit_now != jit_want:
    bad.append(f"jit is {jit_now or '?'}, not {jit_want}")
w_now, w_want = os.environ.get("W_NOW", ""), os.environ.get("W_WANT", "")
if w_want:
    launched = [int(r["workers_launched"] or 0) for r in csv.DictReader(opencsv(os.path.join(d, f"query_samples_{db}.csv")))]
    print(f"    workers          limit {w_now or '?'}; most launched by one query {max(launched, default=0)}")
    if w_now != w_want:
        bad.append(f"max_parallel_workers_per_gather is {w_now or '?'}, not {w_want}")
    if w_want == "0" and any(launched):
        bad.append("workers were launched with the limit at 0")
if not gate:
    bad.append("no entries ran")
print("CHECK " + ("OK" if not bad else "FAILED: " + "; ".join(bad)))
EOF
exit $rc
