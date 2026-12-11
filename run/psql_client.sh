#!/usr/bin/env bash
#
# psql_client.sh [PSQL_VER] - print the psql binary a run should use.
#
# Debian's /usr/bin/psql wrapper always runs the NEWEST installed client,
# whatever server it connects to. Every run before PG19 therefore used psql 18
# (laptops) or the only installed version (CloudLab). Installing PG19 would
# silently move all of them to psql 19 (and libpq 19), so runs name the client:
#
#   auto (default)  the newest installed client up to 18 - the client the runs
#                   so far used; installing PG19 changes nothing. Falls back to
#                   the newest one when none <= 18 exists.
#   newest          the newest installed client (the wrapper's choice)
#   <N>             /usr/lib/postgresql/<N>/bin/psql (must exist)
#
# libpq5 itself is shared by every client and follows the newest major apt
# installed (PG19's client needs libpq5 >= 19); it is backwards compatible.
set -uo pipefail
want="${1:-${PSQL_VER:-auto}}"
base=/usr/lib/postgresql
have=$(ls -d "$base"/*/bin/psql 2>/dev/null | sed "s#^$base/\([0-9][0-9]*\)/bin/psql#\1#" | sort -n)
[ -n "$have" ] || { echo "psql_client: no postgresql-client-<N> installed under $base" >&2; exit 1; }
case "$want" in
    auto)   v=$(printf '%s\n' $have | awk '$1 <= 18' | tail -1); [ -n "$v" ] || v=$(printf '%s\n' $have | tail -1) ;;
    newest) v=$(printf '%s\n' $have | tail -1) ;;
    *[!0-9]*|"") echo "psql_client: PSQL_VER must be auto, newest or a major number; got \"$want\"" >&2; exit 1 ;;
    *)      v="$want" ;;
esac
[ -x "$base/$v/bin/psql" ] || { echo "psql_client: no psql $v (installed: $(echo $have))" >&2; exit 1; }
echo "$base/$v/bin/psql"
