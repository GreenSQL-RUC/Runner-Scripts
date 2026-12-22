#!/usr/bin/env bash
#
# setup_server.sh - a fresh Ubuntu 24.04 server to ready-to-measure, without
# CloudLab: the same steps as cloudlab/profile.py, for several PostgreSQL
# versions side by side. Safe to run again; finished steps are skipped.
#
#   git clone https://github.com/GreenSQL-RUC/Runner-Scripts.git ~/GreenSQL && cd ~/GreenSQL
#   sudo bash build/setup_server.sh
#
#   1. turns off automatic upgrades and service restarts (for good: undo with
#      systemctl unmask / enable), and suspend
#   2. installs PostgreSQL 16-19 at the pinned minors, the toolchain, numactl
#   3. builds the runners, loads msr now and at boot
#   4. builds stackoverflow_1gb on every version (one download) + its queries
#   5. applies the testing parameters, jit left at each version's default
#   6. prints what the hardware offers: RAPL per socket, sensors, clock, C-states
#
# The results upload is separate: build/install_results_push.sh.
# ENV: VERSIONS (default "16 17 18 19")  SHARED_BUFFERS (4GB)  EFFECTIVE_CACHE_SIZE (12GB)
#
set -euo pipefail
cd "$(dirname "$0")/.."
[ "$(id -u)" = 0 ] || { echo "needs root: sudo bash $0" >&2; exit 1; }
owner="${SUDO_USER:-root}"
VERSIONS="${VERSIONS:-16 17 18 19}"
export DEBIAN_FRONTEND=noninteractive
step() { echo; echo "==> $(date -u +%H:%M:%SZ) $*"; }

step "1. no automatic upgrades, restarts or suspend"
systemctl disable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl mask apt-daily.service apt-daily-upgrade.service sleep.target suspend.target hibernate.target 2>/dev/null || true
mkdir -p /etc/needrestart/conf.d
echo "\$nrconf{restart} = 'l';" > /etc/needrestart/conf.d/90-greensql.conf
while pgrep -x 'apt|apt-get|dpkg' > /dev/null || pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade' > /dev/null; do
    echo "    waiting for a running apt"; sleep 5
done

step "2. PostgreSQL $VERSIONS and tools"
bash build/bootstrap_ubuntu.sh "$VERSIONS"
apt-get install -y -qq numactl rsync ipmitool lm-sensors > /dev/null

step "3. runners, msr"
echo msr > /etc/modules-load.d/greensql-msr.conf
modprobe msr
sudo -u "$owner" make all

step "4. stackoverflow_1gb on each version"
for v in $VERSIONS; do
    bash build/build_stackoverflow.sh 1gb "" "$v"
done

step "5. testing parameters"
SHARED_BUFFERS="${SHARED_BUFFERS:-4GB}" EFFECTIVE_CACHE_SIZE="${EFFECTIVE_CACHE_SIZE:-12GB}" \
    bash run/set_test_parameters.sh $VERSIONS | grep -E "^==>|!!|shared_buffers|jit="

step "6. this machine"
bash run/node_info.sh
echo "-- energy, 5 s idle, both readers"
bin/rapl_check 5 || true
echo "-- package sensors"
grep -H . /sys/class/hwmon/hwmon*/name || true
echo "-- clock: base $(bash run/clock_control.sh base) kHz, driver $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || echo 'NONE: BIOS controls it')"
echo "-- C-states"
bash run/cstate_control.sh list
[ -d /sys/devices/system/cpu/cpu0/cpuidle ] || echo "   !! no C-states: the BIOS has them off (System Profile -> Custom, C-States Enabled)"
echo "-- threads per core: $(lscpu | awk -F: '/Thread\(s\) per core/ {gsub(/ /, "", $2); print $2}'), NUMA nodes: $(ls -d /sys/devices/system/node/node[0-9]* | wc -l)"
echo "-- whole-node power (BMC)"
# The IPMI driver's kernel thread busy-waits on the BMC by default, which puts
# CPU load (and package power) under every measurement: cap it at 100 us.
echo "options ipmi_si kipmid_max_busy_us=100" > /etc/modprobe.d/greensql-ipmi.conf
modprobe ipmi_si 2>/dev/null || true; modprobe ipmi_devintf 2>/dev/null || true
[ -w /sys/module/ipmi_si/parameters/kipmid_max_busy_us ] && echo 100 > /sys/module/ipmi_si/parameters/kipmid_max_busy_us
python3 run/power_logger.py --check || echo "   no BMC reading"
df -h / /var/lib/postgresql | sort -u
step "setup finished"
