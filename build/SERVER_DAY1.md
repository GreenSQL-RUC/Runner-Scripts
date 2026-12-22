# Day 1 on the PowerEdge R6525 (2 x EPYC 7402, no CloudLab)

Run everything on the server, in this order. Times marked ~ are estimates from
the laptops or the scripts' own window lengths.

## 0. The server as it is (BIOS not changed)

Found by setup on 2026-12-18 (BIOS 2.7.3), and kept: it is reached remotely, and
every version runs on the same settings, so the comparison between them holds.

| Setting | Found | What it means for the tests |
|---|---|---|
| C-States | off (no cpuidle in Linux) | idle cores only halt; no deeper sleep, so idle power is high (115 W for both packages) and there are no C-state limits to compare |
| clock | no frequency driver | the BIOS sets it (boost included); the mean clock of every batch is still recorded |
| Logical Processor (hyperthreading) | off: 48 CPUs for 48 cores | differs from the laptops (on); no sibling-thread effects |
| L3 Cache as NUMA Domain | on: 16 NUMA nodes of 3 cores | Linux sees each 3-core group as its own memory region; pinning to a socket covers 8 of them |

Say so whenever these results are set next to the laptops'. If the BIOS is
changed later (it can be done remotely through the iDRAC), do it before the long
runs or between versions, never during one, and run setup's step 6 checks again.

## 1. Setup (~1 h, mostly downloads and four database loads)

```bash
git clone https://github.com/GreenSQL-RUC/Runner-Scripts.git ~/GreenSQL && cd ~/GreenSQL
sudo bash build/setup_server.sh 2>&1 | tee ~/setup.log
```

Check the end of the output: `2 packages` and a ratio near 1.000 from
rapl_check, and two `k10temp` sensors. `driver NONE` for the
clock is fine: it is not pinned, and the mean clock of every batch is still
recorded (from /proc/cpuinfo when there is no driver).

### Test settings

Enter these in every new shell or ssh login before starting a test:

```bash
export CLOCK_KHZ=none T_LO=30 PGVER=19
```

`CLOCK_KHZ=none` leaves the clock alone (the compare test would otherwise pin the
laptops' 2.5 GHz), `T_LO=30` lowers the temperature gate for a CPU that idles
cooler than a laptop, and `PGVER=19` picks the version the tests run on.

### If the sudo password is not `a`

The scripts type the sudo password for you, and assume the laptops' one (`a`).
With any other password, enter it once in **every new shell or ssh login**, before
starting a test or a run:

```bash
read -rsp 'sudo password: ' SUDO_PASSWORD; export SUDO_PASSWORD
```

Check it; it must print `password ok`:

```bash
sudo -k; printf '%s\n' "$SUDO_PASSWORD" | sudo -S -p '' true && echo password ok
```

- `read` keeps it out of the shell history. Do not write `make ... SUDO_PASSWORD=...`
  or `detach.sh make ... SUDO_PASSWORD=...`: that ends up in the process list and
  in the console log, which is uploaded.
- A detached run keeps the password it was started with. Do not change the
  account's password while one is going.
- Commands in this file that begin with `sudo` ask for it themselves.

## 2. Upload key (question 2)

From the machine holding the key (laptop 1: `~/.ssh/greensql_results_deploy`):

```bash
scp ~/.ssh/greensql_results_deploy <user>@<server>:/tmp/results_key
```

On the server; the last line must say `pushed r6525/...`:

```bash
sudo bash build/install_results_push.sh r6525/$(hostname -s) /tmp/results_key && rm /tmp/results_key
```

## 3. Power around queries (question 1, ~3 min)

With C-states off in the BIOS there is no C-state profile to measure, and
`make cstate-check` stops with `no cpuidle states`. What can be measured is how
power rises and falls around real queries on this setting:

```bash
sudo bash test/cstate_spikes.sh               # five queries with 3 s idle between them, 5 rounds
```

It writes `logs/cstate_spikes/<host>_<stamp>/`: `timeline.svg` (queries coming and
going, one line per socket), `spikes.svg` (each query's spike, the 5 repeats lined
up), `spikes_summary.csv` (idle, load and peak watts, rise and settle times) and
the 10 ms samples in `spikes.csv`. The panel is labelled `none` (no limit set).

## 4. Idle window (question 3, ~15 min)

```bash
bash test/idle_window.sh
```

Read the two tables (before / after). Pick the shortest settle + window with
bias within about 2% and an acceptable spread; `cost h` is what it adds to one
3-repeat version. A single window need not be perfect: idle power drifts slowly,
so the analysis can use the median of neighbouring entries.

## 5. Two sockets (~1 h)

```bash
ENTRIES=54 bash compare/run_compare.sh sockany
sudo bash run/pg_socket.sh apply 0 19
ENTRIES=54 bash compare/run_compare.sh sock0
sudo bash run/pg_socket.sh clear 19
python3 test/compare_runs.py logs/compare/warm_stepup/*_sockany_* logs/compare/warm_stepup/*_sock0_*
```

- **Where does the idle power go?** The `socket N` lines: RAPL energy is the sum of
  both sockets, so the one PostgreSQL does not use is billed to every query.
- **Does it matter where PostgreSQL lands?** Energy and time ratios, and whether
  individual queries move a lot: unpinned, backends and memory can sit on different sockets.
- **Recommended rule:** stay unpinned (as a normal install) unless the two
  differ clearly; then pin all four versions the same way.

## 6. Timing pilot, then the long runs

`time` of the 54 entries in step 5 against the laptops' ~25-27 s per entry says
how long a version takes (35,382 entries at 3 repeats). Then, with the idle
values chosen in step 4:

```bash
IDLE_BASELINE_S=1 IDLE_SETTLE_S=0 DRYRUN=1 bash run/run_versions.sh
```

```bash
IDLE_BASELINE_S=1 IDLE_SETTLE_S=0 setsid nohup bash run/detach.sh logs/so_uniform/console_versions.log bash run/run_versions.sh > /dev/null 2>&1 < /dev/null &
```

19 -> 18 -> 17 -> 16, 3 repeats each. Finished versions are
skipped if the same command is started again. Progress:

```bash
grep -E '########|!!|done' logs/so_uniform/console_versions.log; grep -E '^\[' logs/so_uniform/console_versions.log | tail -1
```

## Troubleshooting

**First look** (changes nothing, safe during a run):

```bash
pgrep -af '^bash run/|query_runner' | cut -c1-120; pg_lsclusters; df -h /; tail -3 logs/so_uniform/console_versions.log
```

While a long run is going, do not pull, run `make`, restart PostgreSQL or start
any test: each of them disturbs the measurements or breaks the run.

### Setup

| Symptom | Cause and fix |
|---|---|
| `build/setup_server.sh: No such file` | the scripts were not pushed to GitHub before cloning: push, then `git pull` |
| stops at `waiting for a running apt` | a fresh Ubuntu updates itself at first boot; it continues by itself, give it 10 min |
| `pinned minor ... is not in the apt repo` | PostgreSQL's repository dropped that minor. Bumping `PIN_MINOR` in `build/bootstrap_ubuntu.sh` works, but the version then differs from the laptops: write it down |
| `download incomplete` | run `setup_server.sh` again: it resumes, and skips what is done |
| `not enough space` | the Ubuntu installer often gives `/` only 100 GB of the disk. `sudo lvextend -r -l +100%FREE /dev/ubuntu-vg/ubuntu-lv` takes the rest (check the name with `sudo lvs`) |
| a database load failed halfway | `sudo env FORCE=1 bash build/build_stackoverflow.sh 1gb "" 19` drops and rebuilds that version's copy |

### sudo and permissions

| Symptom | Cause and fix |
|---|---|
| `sudo authentication failed`, `sudo failed`, `Sorry, try again` | the password is not the default `a`, or this is a new login: enter it again as in step 1 and run the check there |
| `is not in the sudoers file` | the account has no sudo rights: from an admin account, `sudo usermod -aG sudo <user>`, then log in again |
| `Permission denied` on files in `logs/`, or `git pull` fails | runs write as root: `sudo chown -R $USER: logs` (only when nothing is running) |

### Energy and sensors

| Symptom | Cause and fix |
|---|---|
| `No readable RAPL`, or `powercap (msr not readable)` | `sudo modprobe msr`. Setup loads it at boot too; without it the per-core and per-socket columns are missing |
| rapl_check says `1 package` | the second socket is not seen: compare `lscpu \| grep Socket`. Stop here, every energy figure would miss half the machine |
| DRAM, psys and throttle columns empty | normal on AMD |
| temperature columns empty, `thermal gate: no package sensor` | `sudo modprobe k10temp`, then check `grep . /sys/class/hwmon/hwmon*/name` shows it twice |
| every entry preheats (`preheat_s` above 0) | the CPU idles below `T_LO`: lower it (`T_LO=25`). Keep one value for all versions |
| idle power jumps between two levels | something else is running (`top`), or another cluster is busy: `sudo pg_ctlcluster <V> main stop` |
| `no BMC reading` | the iDRAC does not answer from Linux; only whole-node watts are lost, RAPL is not affected |

### C-states and clock

| Symptom | Cause and fix |
|---|---|
| `no cpuidle on this machine`, or no C2 in the list | the BIOS holds them back: System Profile Custom, C-States Enabled, reboot (step 0) |
| `no state named "C6"` | AMD names differ: use what `bash run/cstate_control.sh list` shows, e.g. `max=C1` |
| queries much slower under a shallow limit | expected with hyperthreading: an idle sibling thread that cannot sleep deeply slows the busy one. `make smt-cstate-check` shows it |
| a state is still disabled after a killed test | `sudo bash run/cstate_control.sh apply all`, or reboot |
| `no CPU frequency driver` | only matters when pinning: `export CLOCK_KHZ=none` |
| `CHECK FAILED: scaling_max_khz` or `governor` | `CLOCK_KHZ` was not exported, so the laptops' 2.5 GHz was used: `export CLOCK_KHZ=none` |

### Uploading results

| Symptom | Cause and fix |
|---|---|
| `no deploy key` | run step 2 again with the key file |
| `not a private key without a passphrase` | the `.pub` half was copied, or the key has a passphrase |
| `not pushed after 5 attempts`, `Permission denied (publickey)` | the key is not a deploy key of CloudLab-Results any more, or has no write access: GitHub -> CloudLab-Results -> Settings -> Deploy keys |
| `connect to host github.com port 22: Connection timed out` | the network blocks outgoing ssh on port 22 (the R6525's does). GitHub takes the same key on port 443: run step 2 again with `sudo env RESULTS_REPO=ssh://git@ssh.github.com:443/GreenSQL-RUC/CloudLab-Results.git bash build/install_results_push.sh r6525/green-sql` (no key file needed, the installed one is kept) |
| last upload too old | `sudo greensql-push-results` pushes now (not during a run if it can wait); the daily log is `/var/log/greensql_push.log` |

### Two sockets

| Symptom | Cause and fix |
|---|---|
| unsure whether PostgreSQL is pinned | `bash run/pg_socket.sh status`; each run's `summary.txt` has `pg_allowed_cpus` |
| pinned by mistake before the long runs | `sudo bash run/pg_socket.sh clear`. It survives reboots, so check before starting |

### The long runs

| Symptom | Cause and fix |
|---|---|
| `another runner is active` | a test or run is still going; see "First look" |
| `jit is 'on', its default is off` (or the reverse) | the script already clears `ALTER SYSTEM`, so it is set elsewhere. Find it with `sudo -u postgres psql -p <port> -c "select setting, source, sourcefile from pg_settings where name = 'jit'"`, remove it, then start again |
| some queries `FAILED` or skipped | normal: 3-4% exceed the 15 s timeout on the laptops. Many more than that is not normal: read the errors in the run's `console.log` |
| every entry says `restart failed` | the cluster does not start: `sudo tail -20 /var/log/postgresql/postgresql-19-main.log` |
| the ssh connection dropped | the run goes on: it is detached |

**Stopping a run** (first the queue, then the version that is running; it
finishes its current query and restores the settings, usually within a minute or two):

```bash
sudo pkill -f '^bash run/run_versions.sh'; sudo pkill -INT -f '^bash run/run_warm_stepup.sh'
```

Wait until "First look" shows no runner, check all clusters are `online` (if not,
`sudo pg_ctlcluster <V> main start`), then `sudo greensql-push-results`.

**After a reboot, a power cut or a stop.** The same start command skips the
finished versions but starts the interrupted one from the beginning. To continue
it instead, run only the entries it did not reach, as a second run folder
(example for PG19; `D` is the interrupted run's folder):

```bash
D=logs/warm_stepup/<run folder>; N=$(grep -c '^===== \[' $D/console.log); grep -v '^#' $D/run_order_*.txt | tail -n +$N > ~/rest_pg19.txt; wc -l ~/rest_pg19.txt
```

```bash
VERSIONS=19 TAG=so_rest ORDER_FILE=$HOME/rest_pg19.txt IDLE_BASELINE_S=1 IDLE_SETTLE_S=0.5 setsid nohup bash run/detach.sh logs/so_uniform/console_rest.log bash run/run_versions.sh > /dev/null 2>&1 < /dev/null &
```

The entry it was in runs again; drop its partial rows from the first folder. When
that has finished, start the rest with `VERSIONS="18 17 16"` and the usual command.
