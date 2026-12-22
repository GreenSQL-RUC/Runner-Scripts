#!/usr/bin/env bash
#
# run_breakdown.sh [experiment] - the energy breakdown experiment: how much of
# the energy is idle draw, running time, rows, extra workers and cold cache.
#
# PG18, JIT off, 2.5 GHz, 60 C gate, 5 s idle before each query, batches 1 and 4,
# on compare_extended (compare/build_extended_set.py). Two passes over the worker
# limits 0 1 2 3 4, the second in reverse, so drift cancels; each block is one
# run_compare.sh session. The first warm-up of an entry is its cold run (restart
# + dropped page cache).
#
#   SMOKE=1 bash compare/run_breakdown.sh smoke      # 12 queries, one pass, ~15 min
#   setsid nohup bash run/detach.sh logs/compare/console_breakdown_b1.log \
#       bash compare/run_breakdown.sh b1 > /dev/null 2>&1 < /dev/null &
#
# Writes logs/compare/breakdown/<experiment>/: runs.tsv (pass, limit, run dir),
# plan_shapes.csv and the analysis (compare/energy_breakdown.py). Started again
# with the same name it skips the blocks that passed, so it can be resumed.
# The worker limit and JIT are put back at the end (make set-parameters), and
# automatic upgrades (apt timers) are paused from start to end.
#
# ENV: LEVELS ("0 1 2 3 4"), PASSES ("1 2"), STATEMENT_TIMEOUT (180: long enough
#      that a slow query does not drop out only at limit 0), SUDO_PASSWORD (a).
#      What run_compare.sh takes (CLOCK_KHZ, T_LO, T_HI, ...) passes through.
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
EXP="${1:-b1}"
[[ "$EXP" =~ ^[A-Za-z0-9_]+$ ]] || { echo "!! experiment name: letters, digits and _ only" >&2; exit 1; }
export PGVER=18 JIT=off STATEMENT_TIMEOUT="${STATEMENT_TIMEOUT:-180}" BATCH_SIZES="1 4" IDLE_BASELINE_S=5
LEVELS="${LEVELS:-0 1 2 3 4}"; PASSES="${PASSES:-1 2}"; PW="${SUDO_PASSWORD:-a}"
[ "${SMOKE:-0}" = 1 ] && PASSES=1
OUT="logs/compare/breakdown/$EXP"; RUNS="$OUT/runs.tsv"
order_of(){ if [ "${SMOKE:-0}" = 1 ]; then echo compare/set_extended/order_smoke.txt; else echo "compare/set_extended/order_p$1.txt"; fi; }
prime(){ printf '%s\n' "$PW" | sudo -S -v -p '' 2>/dev/null || { echo "!! sudo failed (SUDO_PASSWORD)" >&2; exit 1; }; }

busy=$(ps -eo comm= | grep -xE 'query_runner|cold_runner|output_runner|plan_builder' | sort -u)
[ -z "$busy" ] || { echo "!! another runner is active: $busy" >&2; exit 1; }
PORT=$(pg_lsclusters -h | awk '$1 == 18 && $2 == "main" {print $3}')
[ -n "$PORT" ] || { echo "!! no PG18 main cluster" >&2; exit 1; }
mkdir -p "$OUT"; touch "$RUNS"

# Automatic upgrades stay paused for the whole experiment, not per block:
# run_compare.sh pauses them itself but starts them again at its end, and in b1
# they fired at the start of the next block (2026-12-16 19:51Z, 12-17 08:03Z).
# A timer this script stopped is inactive inside each block, so run_compare.sh
# leaves it alone; it is started again here, once, at the very end.
UNITS="apt-daily.timer apt-daily-upgrade.timer"; stopped=""
restore(){ echo "==> testing parameters back to their defaults"
    env -u JIT SUDO_PASSWORD="$PW" make --no-print-directory set-parameters PGVER=18 2>&1 | grep -E "per_gather=|jit=|!!"
    for u in $stopped; do printf '%s\n' "$PW" | sudo -S -p '' systemctl start "$u" && echo "==> resumed $u"; done; }
trap restore EXIT
trap 'exit 130' INT TERM

prime
for u in $UNITS; do
    if systemctl is-active --quiet "$u"; then
        sudo -n systemctl stop "$u" && stopped="$stopped $u" && echo "==> paused $u until the end"
    fi
done
apt_busy(){ pgrep -x 'apt|apt-get|dpkg' >/dev/null || pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade' >/dev/null; }
for _ in $(seq 1 60); do apt_busy || break; echo "    waiting for a running apt/dpkg to finish..."; sleep 10; done
apt_busy && { echo "!! apt/dpkg still running after 10 min" >&2; exit 1; }
prime
SUDO_PASSWORD="$PW" make --no-print-directory set-parameters PGVER=18 JIT=off | grep -E "jit=|!!"
prime
if [ "$(sudo -n -u postgres psql -p "$PORT" -d stackoverflow_1gb -XAtc "SELECT count(*) FROM pg_tables WHERE schemaname = 'rowtest'")" != 8 ]; then
    echo "==> building the row-count test tables (schema rowtest)"
    sudo -n -u postgres psql -p "$PORT" -d stackoverflow_1gb -Xq < compare/rowtest/build_row_tables.sql || exit 1
fi
[ -s "$OUT/plan_shapes.csv" ] || { echo "==> plans per worker limit"
    python3 compare/plan_shapes.py "$(order_of 1)" "$OUT/plan_shapes.csv" --port "$PORT" --levels "${LEVELS// /,}" || exit 1; }

bad=0
for pass in $PASSES; do
    lv="$LEVELS"; [ "$pass" = 2 ] && lv="$(echo "$LEVELS" | tr ' ' '\n' | tac | tr '\n' ' ')"
    for w in $lv; do
        if awk -v p="$pass" -v w="$w" '$1 == p && $2 == w {f = 1} END {exit !f}' "$RUNS"; then
            echo "==> pass $pass, limit $w: already done"; continue
        fi
        echo "######## pass $pass, worker limit $w, $(date -u +%FT%TZ)"
        log="$OUT/console_p${pass}_w$w.log"
        WORKERS="$w" ORDER_FILE="$(order_of "$pass")" bash compare/run_compare.sh "${EXP}_p$pass" 2>&1 | tee "$log"
        rc=${PIPESTATUS[0]}
        dir="$(sed -n 's/^==> checking //p' "$log" | tail -1)"
        if [ "$rc" = 0 ] && grep -q '^CHECK OK' "$log"; then printf '%s\t%s\t%s\n' "$pass" "$w" "$dir" >> "$RUNS"
        else echo "!! pass $pass, limit $w FAILED (rc $rc)"; bad=$((bad + 1)); fi
    done
done
echo "######## blocks done: $(wc -l < "$RUNS"), failed: $bad"
[ -s "$RUNS" ] && python3 compare/energy_breakdown.py "$OUT"
[ "$bad" = 0 ]
