#!/usr/bin/env bash
#
# cstate_control.sh - limit the CPU idle states (C-states) for a measurement
# run, and put them back. Built like clock_control.sh.
#
# Works through cpuidle's per-CPU switches,
#   /sys/devices/system/cpu/cpu<N>/cpuidle/state<K>/disable
# which any cpuidle driver has (intel_idle on Intel, acpi_idle on most AMD
# EPYC, ...). They are runtime switches: a reboot clears them, and nothing
# here touches the boot line (intel_idle.max_cstate). Only the CORE states the
# OS requests are limited; the package cannot go deeper than its cores, so
# package C-states follow indirectly. query_runner's query_cstate_<db>.csv
# shows what was actually reached (OS view and, on Intel, the package MSRs).
#
# POLICY (env CSTATE, or the second argument of apply):
#   none        leave everything as it is (the default; nothing is saved)
#   all         every state enabled
#   max=<name>  states up to and including <name> enabled, deeper ones disabled,
#               e.g. max=C6, max=C1E, max=C1. The name is the driver's
#               (`bash run/cstate_control.sh list`); case does not matter.
#   poll        everything but POLL disabled: the cores never sleep (hot!)
#
#   bash cstate_control.sh list                     # states of cpu0 (name, latency, residency)
#   bash cstate_control.sh status                   # driver, governor, what is disabled
#   bash cstate_control.sh apply   [policy] [statefile]
#   bash cstate_control.sh restore [statefile]
#   bash cstate_control.sh resolve [policy]         # the states the policy disables (no change)
#   bash cstate_control.sh policies                 # one policy per idle state, deepest first:
#                                                   # all max=<..> ... poll (for the tests)
#   bash cstate_control.sh with <policy> <command...>   # apply, run, restore (also on Ctrl-C)
#
# apply/restore need root. On a machine without cpuidle (some VMs) apply
# prints that it skipped and exits 0, like clock_control.sh.
#
set -uo pipefail

MODE="${1:-status}"
CPU_DIR=/sys/devices/system/cpu
CPU0="$CPU_DIR/cpu0/cpuidle"

state_dirs() { ls -d "$CPU0"/state[0-9]* 2>/dev/null | sort -V; }

list() {
    [ -d "$CPU0" ] || { echo "cstate_control: no cpuidle on this machine"; return 0; }
    printf '%-7s %-8s %10s %12s  %s\n' state name latency_us residency_us desc
    for d in $(state_dirs); do
        printf '%-7s %-8s %10s %12s  %s\n' "${d##*/}" "$(cat "$d/name")" "$(cat "$d/latency")" \
               "$(cat "$d/residency")" "$(cat "$d/desc" 2>/dev/null)"
    done
}

# The names of the states a policy disables, one line, space-separated
# ("" for none/all). Exit 1 for an unknown policy or state name.
resolve() {
    local pol="${1:-none}" names=() d keep=-1 i
    [ -d "$CPU0" ] || { echo ""; return 0; }
    for d in $(state_dirs); do names+=("$(cat "$d/name")"); done
    case "$pol" in
        none|all|"") echo ""; return 0 ;;
        poll|POLL) keep=0 ;;
        max=*)
            local want="${pol#max=}"
            for i in "${!names[@]}"; do
                [ "${names[$i],,}" = "${want,,}" ] && keep=$i
            done
            if [ "$keep" -lt 0 ]; then
                echo "cstate_control: no state named \"$want\" (have: ${names[*]})" >&2; return 1
            fi ;;
        *) echo "cstate_control: unknown policy \"$pol\" (none, all, max=<state>, poll)" >&2; return 1 ;;
    esac
    local out=()
    for i in "${!names[@]}"; do [ "$i" -gt "$keep" ] && out+=("${names[$i]}"); done
    echo "${out[*]}"
}

policies() {
    local names=() d i out="all"
    [ -d "$CPU0" ] || { echo none; return 0; }
    for d in $(state_dirs); do names+=("$(cat "$d/name")"); done
    for ((i = ${#names[@]} - 2; i >= 0; i--)); do
        if [ "${names[$i]}" = POLL ]; then out="$out poll"; else out="$out max=${names[$i]}"; fi
    done
    echo "$out"
}

status() {
    if [ ! -d "$CPU0" ]; then echo "cstate_driver: none"; return 0; fi
    local drv gov names="" dis="" d n mixed=0
    drv="$(cat "$CPU_DIR/cpuidle/current_driver" 2>/dev/null || echo '?')"
    gov="$(cat "$CPU_DIR/cpuidle/current_governor" 2>/dev/null || cat "$CPU_DIR/cpuidle/current_governor_ro" 2>/dev/null || echo '?')"
    for d in $(state_dirs); do
        n="$(cat "$d/name")"; names="$names $n"
        local k="${d##*/}" v0 f
        v0="$(cat "$d/disable")"
        [ "$v0" = 1 ] && dis="$dis $n"
        for f in "$CPU_DIR"/cpu[0-9]*/cpuidle/"$k"/disable; do
            [ "$(cat "$f" 2>/dev/null)" = "$v0" ] || mixed=1
        done
    done
    echo "cstate_driver: $drv"
    echo "cstate_governor: $gov"
    echo "cstate_states:${names}"
    echo "cstate_disabled:${dis:- (none)}$([ "$mixed" = 1 ] && echo '  (NOT the same on every CPU)')"
}

apply() {
    local pol="${1:-${CSTATE:-none}}" state="${2:-/tmp/greensql_cstate_state}" dis
    dis="$(resolve "$pol")" || return 1
    case "$pol" in none|"") echo "cstate_control: policy none, C-states left as they are"; return 0 ;; esac
    [ -d "$CPU0" ] || { echo "cstate_control: no cpuidle here; policy $pol NOT applied"; return 0; }
    [ "$(id -u)" = 0 ] || { echo "cstate_control: apply needs root; policy $pol NOT applied" >&2; return 1; }
    : > "$state"
    local f n wrote=0 bad=0
    for f in "$CPU_DIR"/cpu[0-9]*/cpuidle/state[0-9]*/disable; do
        echo "$f=$(cat "$f")" >> "$state"
        n="$(cat "${f%/disable}/name")"
        if printf ' %s ' "$dis" | grep -q " $n "; then v=1; else v=0; fi
        if echo "$v" > "$f" 2>/dev/null; then wrote=$((wrote + 1)); else bad=$((bad + 1)); fi
    done
    echo "cstate_control: policy $pol -> disabled: ${dis:-(none)}  ($wrote switches set${bad:+, $bad not writable})"
    [ "$bad" = 0 ] || return 1
}

restore() {
    local state="${1:-/tmp/greensql_cstate_state}" k v n=0
    [ -f "$state" ] || { echo "cstate_control: no saved state ($state); nothing to restore"; return 0; }
    [ "$(id -u)" = 0 ] || { echo "cstate_control: restore needs root" >&2; return 1; }
    while IFS='=' read -r k v; do
        [ -n "$k" ] && echo "$v" > "$k" 2>/dev/null && n=$((n + 1))
    done < "$state"
    rm -f "$state"
    echo "cstate_control: restored $n switches"
}

case "$MODE" in
    list)    list ;;
    status)  status ;;
    policies) policies ;;
    resolve) resolve "${2:-${CSTATE:-none}}" ;;
    apply)   apply "${2:-${CSTATE:-none}}" "${3:-/tmp/greensql_cstate_state}" ;;
    restore) restore "${2:-/tmp/greensql_cstate_state}" ;;
    with)
        pol="${2:?policy}"; shift 2
        st="/tmp/greensql_cstate_state.$$"
        trap 'restore "$st"' EXIT INT TERM
        apply "$pol" "$st" || exit 1
        "$@"
        ;;
    *) echo "usage: $0 list|status|policies|resolve|apply|restore|with" >&2; exit 2 ;;
esac
