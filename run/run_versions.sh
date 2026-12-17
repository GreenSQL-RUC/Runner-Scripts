#!/usr/bin/env bash
#
# run_versions.sh - the full StackOverflow warm step-up on several PostgreSQL
# versions, one after the other, unattended: laptop 2's protocol (2 warm-ups,
# batches of 1 and 16, 15 s timeout, failed warm-up skips the query, testing
# parameters, jit at each version's default) plus a short idle window.
#
#   DRYRUN=1 bash run/run_versions.sh                            # the plan only
#   setsid nohup bash run/detach.sh logs/so_uniform/console_versions.log \
#       bash run/run_versions.sh > /dev/null 2>&1 < /dev/null &
#
# A version that finished is noted in logs/so_uniform/versions_<TAG>.tsv and
# skipped when the same command runs again, so after an interruption only the
# version that was running starts over. Results are pushed after each version
# where build/install_results_push.sh has been run.
#
# ENV (defaults): VERSIONS ("19 18 17 16", in this order)  REPEATS (3)
#   ROUNDS (1): go through all versions this many times. ROUNDS=3 REPEATS=1 is
#     the same work, but every version has one complete repeat after a third of it
#   IDLE_BASELINE_S (1) IDLE_AFTER_S (0) IDLE_SETTLE_S (0.5)
#   CLOCK_KHZ (none: leave the clock to the machine, its mean is still recorded
#     per batch; base = boost off, max, or kHz pins it as on the laptops)
#   T_LO (30) T_HI (60): the thermal gate; servers idle below the laptops' 40 C
#   SHARED_BUFFERS (4GB) EFFECTIVE_CACHE_SIZE (12GB) STATEMENT_TIMEOUT (15)
#   ORDER_FILE: run this order instead of the full set (a trial)
#   STOP_OTHERS (1): stop the other versions' clusters during a run
#   TAG (so): names the runs and the progress file   SUDO_PASSWORD
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
VERSIONS="${VERSIONS:-19 18 17 16}"; REPEATS="${REPEATS:-3}"; ROUNDS="${ROUNDS:-1}"
IDLE_BASELINE_S="${IDLE_BASELINE_S:-1}"; IDLE_AFTER_S="${IDLE_AFTER_S:-0}"; IDLE_SETTLE_S="${IDLE_SETTLE_S:-0.5}"
CLOCK_KHZ="${CLOCK_KHZ:-none}"; T_LO="${T_LO:-30}"; T_HI="${T_HI:-60}"
STATEMENT_TIMEOUT="${STATEMENT_TIMEOUT:-15}"; ORDER_FILE="${ORDER_FILE:-}"; STOP_OTHERS="${STOP_OTHERS:-1}"
SHARED_BUFFERS="${SHARED_BUFFERS:-4GB}"; EFFECTIVE_CACHE_SIZE="${EFFECTIVE_CACHE_SIZE:-12GB}"
TAG="${TAG:-so}"; DB=stackoverflow_1gb; DIR=queries/stackoverflow/SQLStorm
export SUDO_PASSWORD="${SUDO_PASSWORD:-a}"          # make and detach.sh read it from here, not from a command line
state="logs/so_uniform/versions_$TAG.tsv"
as_root() { printf '%s\n' "$SUDO_PASSWORD" | sudo -S -p '' "$@"; }
die() { echo "!! $*" >&2; exit 1; }

case "$CLOCK_KHZ" in none) FIX=0; CK="" ;; base) FIX=1; CK="" ;; *) FIX=1; CK="$CLOCK_KHZ" ;; esac
if [ "$FIX" = 1 ] && [ ! -e /sys/devices/system/cpu/cpu0/cpufreq ]; then
    die "no CPU frequency driver: the BIOS sets the clock. Set its power profile to OS control, or use CLOCK_KHZ=none"
fi
[ "$FIX" = 0 ] || [ -n "$CK" ] || [ -n "$(bash run/clock_control.sh base)" ] || die "base frequency unknown; give CLOCK_KHZ in kHz"
[ -z "$ORDER_FILE" ] || [ -f "$ORDER_FILE" ] || die "no $ORDER_FILE"
as_root true || die "sudo failed: export SUDO_PASSWORD=<your password> first"
busy=$(pgrep -x 'query_runner|cold_runner|output_runner'); [ -z "$busy" ] || die "another runner is active (pid $busy)"
port_of() { pg_lsclusters -h | awk -v v="$1" '$1 == v && $2 == "main" { print $3 }'; }
for v in $VERSIONS; do
    p=$(port_of "$v"); [ -n "$p" ] || die "no PG$v main cluster"
    as_root pg_ctlcluster "$v" main start 2>/dev/null
    [ "$(as_root -u postgres psql -p "$p" -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname = '$DB'")" = 1 ] || die "$DB missing on PG$v"
    if systemctl is-enabled -q apt-daily-upgrade.timer 2>/dev/null; then echo "   note: automatic upgrades are still on (build/setup_server.sh turns them off)"; fi
done

if [ -n "$ORDER_FILE" ]; then n=$(grep -vcE '^\s*(#|$)' "$ORDER_FILE"); else n=$(($(find "$DIR" -name '*.sql' | wc -l) * REPEATS)); fi
echo "==> $ROUNDS round(s) of PG $VERSIONS, $n entries per version per round, idle ${IDLE_BASELINE_S}s before / ${IDLE_AFTER_S}s after (settle ${IDLE_SETTLE_S}s)"
echo "    clock $CLOCK_KHZ, gate $T_LO-$T_HI C, timeout ${STATEMENT_TIMEOUT}s, jit at each version's default, progress in $state"
[ "${DRYRUN:-0}" != 1 ] || { echo "    [dry run]"; exit 0; }
mkdir -p logs/so_uniform; touch "$state"
stopped=""
restart_all() { for x in $VERSIONS $stopped; do as_root pg_ctlcluster "$x" main start 2>/dev/null; done; }
trap restart_all EXIT

rc=0
for r in $(seq 1 "$ROUNDS"); do
    for v in $VERSIONS; do
        if awk -v r="$r" -v v="$v" '$1 == r && $2 == v { f = 1 } END { exit !f }' "$state"; then echo "==> round $r PG$v: already done"; continue; fi
        echo "######## round $r, PG$v, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        as_root pg_ctlcluster "$v" main start 2>/dev/null
        if [ "$STOP_OTHERS" = 1 ]; then
            for o in $(pg_lsclusters -h | awk -v v="$v" '$1 != v && $4 ~ /online/ { print $1 }'); do
                as_root pg_ctlcluster "$o" main stop; stopped="$stopped $o"
            done
        fi
        make --no-print-directory set-parameters PGVER="$v" JIT= SHARED_BUFFERS="$SHARED_BUFFERS" EFFECTIVE_CACHE_SIZE="$EFFECTIVE_CACHE_SIZE" | grep -E '^==>|!!|now:'
        want=on; [ "$v" -ge 19 ] && want=off
        jit=$(as_root -u postgres psql -p "$(port_of "$v")" -d postgres -Atc "SHOW jit")
        [ "$jit" = "$want" ] || { echo "!! PG$v: jit is '$jit', its default is $want; skipped"; rc=1; continue; }
        id="${TAG}_uniform_1_16_r${REPEATS}_pg${v}_$([ "$ROUNDS" -gt 1 ] && echo "round${r}_")$(hostname -s)_$(date -u +%Y%m%dT%H%M%SZ)"
        make --no-print-directory warm-stepup PGVER="$v" DB_NAME="$DB" DIR="$DIR" ORDER_FILE="$ORDER_FILE" \
            "BATCH_SIZES=1 16" WARMUP=2 RUNS=1 REPEATS="$REPEATS" STATEMENT_TIMEOUT="$STATEMENT_TIMEOUT" WARMUP_FAIL_SKIP=1 \
            THERMAL_EQUALISE=1 T_LO="$T_LO" T_HI="$T_HI" FIX_CLOCK="$FIX" CLOCK_MAX_KHZ="$CK" \
            IDLE_BASELINE_S="$IDLE_BASELINE_S" IDLE_AFTER_S="$IDLE_AFTER_S" IDLE_SETTLE_S="$IDLE_SETTLE_S" RUNID="$id"
        if [ $? = 0 ] && [ -f "logs/warm_stepup/$id/summary.txt" ]; then
            printf '%s\t%s\t%s\tjit_%s\n' "$r" "$v" "logs/warm_stepup/$id" "$jit" >> "$state"
        else
            echo "!! round $r PG$v did not finish"; rc=1
        fi
        if cmd=$(command -v greensql-push-results); then as_root "$cmd" || echo "!! push failed; the results are still here"; fi
    done
done
echo "######## $(wc -l < "$state") version runs done in total"
exit $rc
