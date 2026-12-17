#!/usr/bin/env bash
#
# idle_window.sh - how long must an idle measurement be, and is before or after
# the query better? Runs the first ENTRIES of the compare test with long idle
# windows on both sides while bin/power_trace samples the package counters, then
# test/idle_window.py cuts shorter windows out of the long ones and compares.
#
#   bash test/idle_window.sh          # 24 entries, ~15 min
#
# ENV: ENTRIES (24) LONG_S (6) SAMPLE_MS (10), and run_compare.sh's own
#      (PGVER, CLOCK_KHZ, T_LO, T_HI, SUDO_PASSWORD)
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PW="${SUDO_PASSWORD:-a}"; as_root() { printf '%s\n' "$PW" | sudo -S -p '' "$@"; }
LONG_S="${LONG_S:-6}"; name="idlewin_$(date -u +%H%M%S)"
OUT="logs/idle_window/$(hostname -s)_$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -p "$OUT"
as_root modprobe msr
as_root bin/power_trace log "$OUT/trace.csv" 7200 "${SAMPLE_MS:-10}" & tr=$!
trap 'as_root pkill -INT -x power_trace' INT TERM
ENTRIES="${ENTRIES:-24}" IDLE_BASELINE_S="$LONG_S" IDLE_AFTER_S="$LONG_S" IDLE_SETTLE_S=0 \
    bash compare/run_compare.sh "$name" | tee "$OUT/console.log"
as_root pkill -INT -x power_trace; wait "$tr"
run=$(ls -d logs/compare/warm_stepup/*"${name}"_* | head -1)
[ -n "$run" ] || { echo "!! no run folder; see $OUT/console.log" >&2; exit 1; }
python3 test/idle_window.py "$OUT/trace.csv" "$run" | tee "$OUT/report.txt"
as_root gzip -f "$OUT/trace.csv"; as_root chown -R "$(id -un):" "$OUT"
echo "written to $OUT/"
