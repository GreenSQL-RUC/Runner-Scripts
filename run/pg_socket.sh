#!/usr/bin/env bash
#
# pg_socket.sh - keep PostgreSQL on one socket of a multi-socket machine (CPUs
# and memory), or let it use all of them again.
#
#   sudo bash run/pg_socket.sh apply <socket> [versions...]   # e.g. apply 0 19
#   sudo bash run/pg_socket.sh clear [versions...]
#   bash run/pg_socket.sh status [versions...]
#
# Uses systemd's AllowedCPUs / AllowedMemoryNodes on postgresql@<V>-main, so it
# covers the postmaster, every backend and parallel worker, and survives the
# benchmark's restarts and a reboot. The cluster is restarted, since memory
# already allocated would stay on its old node. The runner and psql stay
# unpinned. Default versions: every 'main' cluster. Each run's summary.txt
# records the setting as pg_allowed_cpus.
#
set -uo pipefail
mode="${1:-status}"; shift || true
sock=""; if [ "$mode" = apply ]; then sock="${1:?apply <socket> [versions]}"; shift; fi
[ $# -gt 0 ] || set -- $(pg_lsclusters -h | awk '$2 == "main" { print $1 }')
cpus=""; nodes=""
if [ "$mode" = apply ]; then
    for d in /sys/devices/system/cpu/cpu[0-9]*; do
        [ "$(cat "$d/topology/physical_package_id" 2>/dev/null)" = "$sock" ] || continue
        cpus="$cpus ${d##*/cpu}"
        for n in "$d"/node[0-9]*; do [ -e "$n" ] && nodes="$nodes ${n##*/node}"; done
    done
    [ -n "$cpus" ] || { echo "!! no socket $sock here" >&2; exit 1; }
    nodes="$(printf '%s\n' $nodes | sort -nu | tr '\n' ' ')"
fi
case "$mode" in apply|clear) [ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 1; } ;; esac
for v in "$@"; do
    u="postgresql@$v-main.service"
    case "$mode" in
        apply|clear)
            systemctl set-property "$u" AllowedCPUs="${cpus# }" AllowedMemoryNodes="${nodes% }" \
                && pg_ctlcluster "$v" main restart || { echo "!! PG$v: not applied" >&2; exit 1; } ;;
        status) ;;
        *) echo "usage: $0 apply <socket>|clear|status [versions...]" >&2; exit 2 ;;
    esac
    a="$(systemctl show "$u" -p AllowedCPUs --value)"; m="$(systemctl show "$u" -p AllowedMemoryNodes --value)"
    pid="$(systemctl show "$u" -p MainPID --value)"
    real="$(grep -s Cpus_allowed_list "/proc/$pid/status" | cut -f2)"
    echo "PG$v: cpus ${a:-all}, memory nodes ${m:-all}; postmaster $pid may run on ${real:-?}"
done
