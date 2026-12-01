#!/usr/bin/env bash
#
# smt_control.sh - switch simultaneous multithreading (Intel Hyper-Threading,
# AMD SMT) on or off for a measurement run, and put it back. Built like
# clock_control.sh / cstate_control.sh.
#
# Uses the kernel's runtime switch /sys/devices/system/cpu/smt/control: "off"
# takes every core's second thread offline (8 CPUs -> 4 on a Latitude 7490),
# "on" brings them back. Nothing survives a reboot. Why it matters: with the
# idle states limited to C1/C1E (CSTATE=max=C1E), a core whose second thread
# sits idle stays in its shared (split) mode, and on the Latitude 7490 the busy
# thread then runs a PostgreSQL query at IPC ~1.0 instead of ~2.7 - x2.7 the
# time. With SMT off that effect is gone (test/smt_cstate_check.sh measures it).
#
#   bash smt_control.sh status                 # smt_control: on | off | forceoff | notsupported | notimplemented
#   bash smt_control.sh apply   <on|off|keep> [statefile]
#   bash smt_control.sh restore [statefile]
#   bash smt_control.sh with <on|off> <command...>   # apply, run, restore (also on Ctrl-C)
#
# keep = leave it as it is (the default everywhere). apply/restore need root.
# Where the switch is missing or fixed (no SMT, VM, smt=forceoff on the boot
# line) apply says so and fails for on/off, so a run never silently measures
# the wrong mode.
#
set -uo pipefail

MODE="${1:-status}"
CTL=/sys/devices/system/cpu/smt/control
ACTIVE=/sys/devices/system/cpu/smt/active

status() {
    local c a
    c="$(cat "$CTL" 2>/dev/null || echo missing)"
    a="$(cat "$ACTIVE" 2>/dev/null || echo '?')"
    echo "smt_control: $c"
    echo "smt_active: $a"
    echo "smt_online_cpus: $(nproc 2>/dev/null) of $(nproc --all 2>/dev/null)"
}

apply() {
    local want="${1:-keep}" state="${2:-/tmp/greensql_smt_state}" cur
    case "$want" in
        keep|"") echo "smt_control: keep, SMT left as it is ($(cat "$CTL" 2>/dev/null || echo missing))"; return 0 ;;
        on|off) ;;
        *) echo "smt_control: SMT must be on, off or keep; got \"$want\"" >&2; return 1 ;;
    esac
    cur="$(cat "$CTL" 2>/dev/null || echo missing)"
    case "$cur" in
        on|off) ;;
        *) echo "smt_control: cannot switch SMT here (control: $cur); SMT=$want NOT applied" >&2; return 1 ;;
    esac
    [ "$(id -u)" = 0 ] || { echo "smt_control: apply needs root" >&2; return 1; }
    echo "$cur" > "$state"
    if [ "$cur" != "$want" ]; then
        echo "$want" > "$CTL" || { echo "smt_control: could not write $want to $CTL" >&2; return 1; }
        sleep 1                                   # CPUs coming back online settle
    fi
    echo "smt_control: SMT $want (was $cur), $(nproc) CPUs online"
}

restore() {
    local state="${1:-/tmp/greensql_smt_state}" v
    [ -f "$state" ] || { echo "smt_control: no saved state ($state); nothing to restore"; return 0; }
    [ "$(id -u)" = 0 ] || { echo "smt_control: restore needs root" >&2; return 1; }
    v="$(cat "$state")"
    [ "$(cat "$CTL" 2>/dev/null)" = "$v" ] || echo "$v" > "$CTL"
    rm -f "$state"
    sleep 1
    echo "smt_control: SMT restored to $v, $(nproc) CPUs online"
}

case "$MODE" in
    status)  status ;;
    apply)   apply "${2:-keep}" "${3:-/tmp/greensql_smt_state}" ;;
    restore) restore "${2:-/tmp/greensql_smt_state}" ;;
    with)
        want="${2:?on or off}"; shift 2
        st="/tmp/greensql_smt_state.$$"
        trap 'restore "$st"' EXIT INT TERM
        apply "$want" "$st" || exit 1
        "$@"
        ;;
    *) echo "usage: $0 status|apply|restore|with" >&2; exit 2 ;;
esac
