#!/usr/bin/env bash
#
# install_results_push.sh <folder> [deploy key file] - let a machine that is
# not a CloudLab node push its results to GreenSQL-RUC/CloudLab-Results.
#
#   sudo bash build/install_results_push.sh r6525/$(hostname -s) /tmp/results_key
#
# Installs the same greensql-new-logs and greensql-push-results commands a
# CloudLab node gets (taken from cloudlab/profile.py, so there is one copy of
# them), the deploy key as /etc/greensql/results_key (root only), GitHub's host
# key, /etc/greensql.conf and a daily push. run/detach.sh also pushes whenever
# a detached job ends. Then pushes once, as the test.
#
# <folder> is this machine's own folder in the results repository. The key must
# be a WRITE deploy key of that repository; the file given is copied, so delete
# it afterwards. Without a key file an already installed key is kept.
#
# ENV: RESULTS_REPO (default git@github.com:GreenSQL-RUC/CloudLab-Results.git;
#                  where outgoing port 22 is blocked, through port 443:
#                  ssh://git@ssh.github.com:443/GreenSQL-RUC/CloudLab-Results.git)
#      PUSH_CRON   (default "17 4 * * *"; "off" = only when a job ends). A push
#                  costs a few seconds of one core, so it is daily, not hourly.
#      NO_PUSH=1   install only
#
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ "$(id -u)" = 0 ] || { echo "needs root: sudo bash $0 ..." >&2; exit 1; }
FOLDER="${1:?usage: $0 <folder in the results repo> [deploy key file]}"
KEY="${2:-}"
REPO="${RESULTS_REPO:-git@github.com:GreenSQL-RUC/CloudLab-Results.git}"
CRON="${PUSH_CRON:-17 4 * * *}"
[[ "$FOLDER" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*$ ]] || { echo "!! bad folder name: $FOLDER" >&2; exit 1; }
command -v rsync > /dev/null && command -v git > /dev/null || { apt-get update -qq; apt-get install -y -qq rsync git; }

# The commands, between the profile's here-document markers.
take() { awk -v m="$1" '$0 == m { on = 0 } on { print } index($0, "<<\x27" m "\x27") { on = 1 }' "$ROOT/cloudlab/profile.py"; }
for pair in NEWEOF:greensql-new-logs PUSHEOF:greensql-push-results; do
    f="/usr/local/bin/${pair#*:}"
    text="$(take "${pair%%:*}")"
    [ -n "$text" ] && bash -n <<< "$text" || { echo "!! could not take ${pair#*:} from cloudlab/profile.py" >&2; exit 1; }
    printf '%s\n' "$text" > "$f"; chmod 755 "$f"
done

host_key="$(grep -o 'github.com ssh-ed25519 [A-Za-z0-9+/=]*' "$ROOT/cloudlab/profile.py" | awk 'length($3) > 40' | head -1)"
[ -n "$host_key" ] || { echo "!! GitHub host key not found in cloudlab/profile.py" >&2; exit 1; }
grep -qF "$host_key" /etc/ssh/ssh_known_hosts 2>/dev/null || echo "$host_key" >> /etc/ssh/ssh_known_hosts
# ssh.github.com:443 (for networks that block port 22) has the same host key.
k443="[ssh.github.com]:443 ${host_key#github.com }"
grep -qF "$k443" /etc/ssh/ssh_known_hosts || echo "$k443" >> /etc/ssh/ssh_known_hosts

install -d -m 700 /etc/greensql
if [ -n "$KEY" ]; then
    install -m 600 "$KEY" /etc/greensql/results_key
    ssh-keygen -y -P '' -f /etc/greensql/results_key > /dev/null \
        || { echo "!! $KEY is not a private key without a passphrase" >&2; exit 1; }
fi

# The push script reads <GREENSQL_DATA>/GreenSQL and keeps its clone of the
# results repository in <GREENSQL_DATA>/results.
data=/var/lib/greensql
mkdir -p "$data"
ln -sfn "$ROOT" "$data/GreenSQL"
bash "$ROOT/run/node_info.sh" > "$data/node_info.txt"
{ echo "GREENSQL_NODE=$FOLDER"; echo "GREENSQL_DATA=$data"
  echo "GREENSQL_RESULTS_REPO=$REPO"; echo "GREENSQL_RESULTS_KEY=/etc/greensql/results_key"; } > /etc/greensql.conf
# A rerun with another RESULTS_REPO: the push script's clone keeps its old address otherwise.
[ -d "$data/results/.git" ] && git -C "$data/results" remote set-url origin "$REPO"
if [ "$CRON" = off ]; then
    echo "# off: results are pushed when a detached job ends" > /etc/cron.d/greensql-push-results
else
    echo "$CRON root /usr/local/bin/greensql-push-results >> /var/log/greensql_push.log 2>&1" > /etc/cron.d/greensql-push-results
fi
if [ ! -r /etc/greensql/results_key ]; then
    echo "!! no deploy key yet: rerun with the key file; nothing pushed"; exit 0
fi
[ "${NO_PUSH:-0}" = 1 ] || /usr/local/bin/greensql-push-results
