#!/usr/bin/env bash
#
# cstate_check.sh - can this machine's C-states be set and measured?
#
# For each policy: apply it (run/cstate_control.sh), settle, then one idle
# window with bin/cstate_probe - with no sampling thread, and again with the
# RAPL trace's sampling rate - and restore. Prints one CSV table: package /
# core / dram / psys watts, wakeups per second, the share of time in each OS
# idle state and (Intel) in each package C-state.
#
# What to look for: a disabled state's column stays at 0; deeper limits raise
# idle watts; the package states shrink as the core limit gets shallower; the
# sampled row differs from the unsampled one only a little (that difference
# is what RAPL_SAMPLE_MS costs).
#
#   sudo bash test/cstate_check.sh                 # policies "all max=C6 max=C1E poll"
#   sudo CSTATE_POLICIES="all max=C3" SECS=20 SAMPLE_MS=50 bash test/cstate_check.sh
#
# ENV: CSTATE_POLICIES (default "all max=C6 max=C1E poll"; on a machine
#      without those states, e.g. AMD's "POLL C1 C2", one policy per state), SECS
#      (window, default 20), SETTLE_S (default 3), SAMPLE_MS (default 100),
#      OUT (CSV file to also write; default logs/cstate_check/<host>_<stamp>.csv)
# The C-states are restored on exit, Ctrl-C included.
#
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
[ "$(id -u)" = 0 ] || { echo "needs root (MSRs + cpuidle switches): sudo bash $0" >&2; exit 1; }
[ -x bin/cstate_probe ] || { echo "bin/cstate_probe missing: make bin/cstate_probe" >&2; exit 1; }
modprobe msr 2>/dev/null || true

POLICIES="${CSTATE_POLICIES:-all max=C6 max=C1E poll}"
# No C6 / C1E by that name (AMD): one policy per state this machine has.
if [ -z "${CSTATE_POLICIES:-}" ]; then
    for p in $POLICIES; do
        bash run/cstate_control.sh resolve "$p" > /dev/null 2>&1 || { POLICIES="$(bash run/cstate_control.sh policies)"; break; }
    done
fi
SECS="${SECS:-20}"; SETTLE_S="${SETTLE_S:-3}"; SAMPLE_MS="${SAMPLE_MS:-100}"
OUT="${OUT:-logs/cstate_check/$(hostname -s)_$(date -u +%Y%m%dT%H%M%SZ).csv}"
mkdir -p "$(dirname "$OUT")"

for p in $POLICIES; do bash run/cstate_control.sh resolve "$p" > /dev/null || exit 1; done

state="$(mktemp /tmp/greensql_cstate_check.XXXXXX)"; rm -f "$state"
cleanup() { [ -f "$state" ] && bash run/cstate_control.sh restore "$state"; }
trap 'cleanup' EXIT
trap 'echo; echo "!! interrupted"; exit 130' INT TERM

echo "== cstate_check on $(hostname -s): $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-)"
bash run/cstate_control.sh status
echo "== policies: $POLICIES   window ${SECS}s, settle ${SETTLE_S}s, sampled at ${SAMPLE_MS} ms"
first=1
for p in $POLICIES; do
    bash run/cstate_control.sh apply "$p" "$state" >&2 || exit 1
    bash run/cstate_control.sh status | grep disabled >&2
    sleep "$SETTLE_S"
    CSTATE_PROBE_HEADER=$first bin/cstate_probe "$SECS" 0 "$p"
    first=0
    sleep 1
    bin/cstate_probe "$SECS" "$SAMPLE_MS" "$p"
    bash run/cstate_control.sh restore "$state" >&2
done | tee "$OUT"
[ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": "$(dirname "$OUT")"
echo "== written to $OUT"
bash run/cstate_control.sh status | grep disabled
