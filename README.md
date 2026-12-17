# GreenSQL — PostgreSQL energy & timing benchmark harness

A self-contained harness for measuring the **wall-clock time and CPU energy
(RAPL)** of SQL queries on PostgreSQL, across several PostgreSQL major versions,
several datasets, and a matrix of server tuning parameters. The workload is
mostly TPC-H (the 53-query variant set, plus the 17k-query SQLStorm suite, and
SQLStorm's StackOverflow set),
plus a few real-world datasets.

Everything is driven through the **`Makefile`** (the single entry point), which
fills in one shared set of knobs and invokes small C "runner" programs and Bash
drivers. Results are appended to CSV files under `logs/`.

> **New here?** Read [Mental model](#mental-model), then `make help`, then
> [The Makefile](#the-makefile-command-reference).

---

## Mental model

- **Two measurement modes, and only two.**
  - **`make warm-stepup`** — the main benchmark. Every query is run `REPEATS`
    times in one saved random order; each entry gets a clean **cold start**
    (cache drop + cluster restart), `WARMUP` warm-up runs, then a measured batch
    **step-up** at `BATCH_SIZES` (N copies of the query in one `psql` process),
    warm.
  - **`make cold`** — cold-cache runs: cache drop + restart before *every*
    execution, `RUNS` executions per query, no warm-ups or batches.
  - `make run` is one plain warm pass of the same runner with no restarts — the
    quick "does this suite work" check, not a measurement protocol.
- **Runners (C, in `run/`, compiled into `bin/`)** do the measuring: run a query
  via `psql`, time it, read RAPL, sample the thermal/clock sensors, parse the
  `EXPLAIN` output, append CSV rows. Configured entirely by environment
  variables, which the Makefile sets.
- **Drivers and sweeps (Bash)**: `run/` holds the run drivers (warm step-up,
  matrix, parameter set/reset); `test/` the one-GUC parameter sweeps and the
  plan-consistency checks; `build/` the data loaders and query generators.
- **One set of knobs.** `PGVER DB_NAME DIR LOGS_DIR WARMUP BATCH_SIZES RUNS
  REPEATS WORKERS STATEMENT_TIMEOUT PGVERS DBS DRYRUN` mean the same thing for
  every target. `make help` prints them with their current values.
- **Thermal state is always logged, never forced by default.** Every batch row
  records package temperature (start/end/mean/max), hottest core, mean MHz,
  throttle counts, idle gap and power. The two protocol knobs from
  `run/thermal_runner_brief.md` — `THERMAL_EQUALISE` (temperature-gated start)
  and `FIX_CLOCK` (turbo off + performance governor) — are **off** unless set.
- **RAPL needs root.** Energy is read straight from the RAPL MSRs
  (`/dev/cpu/N/msr`, root-only, `msr` module) and summed over every CPU
  package; where they cannot be read, from the kernel's powercap interface
  (`/sys/class/powercap/intel-rapl:*`, also root-only). `RAPL_BACKEND=msr` or
  `powercap` forces one (default `auto`: MSRs, then powercap); the run records
  which it used. The Makefile primes `sudo` (`SUDO_PASSWORD`, default `a`) and
  loads the module.
- **PostgreSQL version == port.** Each installed major (PG15/16/17/18 by default) runs its own
  `main` cluster on its own port; `PGVER` selects the version, the port is looked
  up. Every CSV row carries `pg_version`.
- **Database naming.** `tpch` = TPC-H SF1; `tpch2`/`tpch5` = SF2/SF5;
  `<db>_idx` = indexed clone of `<db>`; `estat`, `warehouse` = real-world
  datasets; `tpch_write` = disposable scratch DB for the write benchmark.
- **Queries carry their own `EXPLAIN`.** Every `.sql` is written as
  `EXPLAIN (ANALYZE, TIMING OFF, COSTS ON, SUMMARY ON, BUFFERS) <statement>` so
  the runner can parse server-side figures. A bare `SELECT` runs but leaves the
  per-copy server columns empty.

---

## Quick start

```bash
# 0. Fresh Ubuntu 24.04 only: toolchain + the PostgreSQL majors (PGDG), each as
#    its own cluster. build_all.sh runs this itself, so it is optional here.
sudo bash build/bootstrap_ubuntu.sh          # PG 15 16 17 18  (or e.g. "18")

# 1. Build the runners into bin/
make

# 2. Load data: TPC-H at every scale factor on every cluster, plus the indexed
#    clones (<db>_idx). SKIP_INDEX=1 for base DBs only; SKIP_BOOTSTRAP=1 on a
#    box you already manage.
sudo bash build/build_all.sh                 # or scope: build_all.sh "1" "18"

# 3. Apply the fixed testing GUCs, run the benchmark, restore the defaults
make set-parameters
make warm-stepup DB_NAME=tpch_idx REPEATS=3
make reset-parameters

# 4. Results: logs/warm_stepup/<RUNID>/ (CSVs, run order, summary.txt)
```

Quick check that a new query suite runs at all (one warm pass, no restarts):

```bash
make fetch-sqlstorm                                   # 17k SQLStorm queries -> queries/tpch/SQLStorm
make run DIR=queries/tpch/SQLStorm DB_NAME=tpch_idx WARMUP=1 BATCH_SIZES=1 STATEMENT_TIMEOUT=10
```

SQLStorm on the StackOverflow dataset (its own database and query set):

```bash
make build-stackoverflow                              # 1 GB set -> stackoverflow_1gb + queries/stackoverflow/SQLStorm
make build-stackoverflow SO_SIZE=12gb                 # or 222gb; SO_DB=<name> to rename, FORCE=1 to rebuild
make run DIR=queries/stackoverflow/SQLStorm DB_NAME=stackoverflow_1gb WARMUP=1 BATCH_SIZES=1 STATEMENT_TIMEOUT=15
```

`build/build_stackoverflow.sh` downloads the size's archive into `Data/stackoverflow/`
(1gb 0.4 GB, 12gb 4.5 GB, 222gb 84 GB; resumable, kept for other clusters,
`KEEP_ARCHIVE=0` deletes it), loads it with `schema/stackoverflow_schema_nofk.sql`
(no foreign keys) by streaming each CSV straight into a server-side `COPY`, re-adds
the primary keys and runs `VACUUM (FREEZE, ANALYZE)`. It checks free disk first.
The 1gb set loads in under a minute to 1.2 GB. Of the 18,251 upstream queries,
5,664 are flagged invalid by upstream (`invalid_queries.csv`) and 793 more are
valid only without PostgreSQL agreeing, so 11,794 are fetched; the per-file
decision is in `queries/stackoverflow/SQLStorm.selection.csv`
(`SQLSTORM_QUERY_SET=valid|all` to widen it).

---

## PostgreSQL versions

- **Majors:** 15, 16, 17 and 18 (`PGVERS` in the Makefile, `bootstrap_ubuntu.sh`,
  `build_all.sh`, `build_tpch_indexed.sh`). PG14 leaves community support in
  November 2026 and is no longer built. `PGVER` (the version a single run
  targets) defaults to 18.
- **Minors are pinned.** `build/bootstrap_ubuntu.sh` installs each major at the
  exact minor in its `PIN_MINOR` table (15.19, 16.15, 17.11, 18.6, the newest
  PGDG releases on 2026-09-18) and writes `/etc/apt/preferences.d/greensql-postgresql`
  with priority 1001, so `apt-get upgrade` stays on that minor even after a newer
  one is published. Every box built from this repo therefore runs the same
  binaries. To move to a newer minor, bump `PIN_MINOR` and re-run the bootstrap;
  a box already on a different minor is left alone with a warning unless
  `FORCE_MINOR=1` is set (`PIN_MINOR=0` disables pinning altogether). Bumping
  a pin is a change in the thing being measured: note it next to the results.
  The pin file always lists every major in `PIN_MINOR` (before 2026-12-03 it was
  rewritten with only the majors of that call, so `bootstrap_ubuntu.sh 19` or a
  `build-stackoverflow` that provisioned one cluster dropped the other pins).
- **PG19** (19.0, the first release, added 2026-12-03) is pinned too but not in
  the default lists: `sudo bash build/bootstrap_ubuntu.sh 19`, then
  `make build-stackoverflow PGVER=19 SKIP_QUERIES=1` and `make set-parameters
  SET_VERS=19`; `PGVER=19` works in `make warm-stepup` and
  `compare/run_compare.sh` (RUNID `..._pg19_...`), `PGVERS="... 19"` in sweeps.
  All eleven testing GUCs exist in 19. Defaults that changed from 18 and affect
  a run (checked on laptop 1): **`jit` off** (on in 18; with it matched,
  19 and 18 time the same on most queries - it accounts for most of 19's apparent
  speed-up), `default_toast_compression` lz4 (the loaded StackOverflow DB is
  1208 MB vs 1175 MB), `max_locks_per_transaction` 128, `log_lock_waits` on;
  new: `enable_eager_aggregate` on, `timing_clock_source` (auto = tsc, which
  makes EXPLAIN ANALYZE's own timing cheaper), `io_min_workers` /
  `io_max_workers` 2 / 8 replace `io_workers` 3. Installing it also moves
  `libpq5` to 19.0 (psql 19 needs it; older clients are fine with it).
- **psql client.** Debian's `/usr/bin/psql` always runs the newest installed
  client, whichever server it talks to: every run before PG19 used psql 18 on
  the laptops (the only version on a CloudLab node). So the measured queries
  run through a named client, `PSQL_VER` (`run/psql_client.sh`): `auto` (the
  default) = the newest installed client up to 18, so installing PG19 changes
  nothing for any run; `newest`; or a major. `summary.txt` records the client
  and the libpq5 version.

## Running on Windows (WSL2)

A Windows PC runs the harness inside WSL2 (a real Linux kernel in a light VM),
so it gets the same PostgreSQL build, the same `psql`-per-batch mechanics and
the same compare protocol as the laptops and CloudLab. What the VM does not
have: RAPL (no energy; `RAPL_OPTIONAL=1` runs timing only, energy columns
blank), a frequency driver (`CLOCK_KHZ=none`: the clock is Windows'), and CPU
temperature sensors (the gate skips itself). Timings carry a small VM
overhead, and Windows background work can disturb them more than on a
dedicated Linux box.

1. **Install** (PowerShell as administrator; reboot if asked, then open
   "Ubuntu 24.04" from the Start menu and create a user and password):

   ```powershell
   wsl --install -d Ubuntu-24.04
   ```

2. **Memory** (WSL gives the VM half the PC's memory by default; the test
   uses `shared_buffers` 4GB, so give it 8GB or more). In
   `%UserProfile%\.wslconfig`:

   ```ini
   [wsl2]
   memory=12GB
   ```

   then `wsl --shutdown` in PowerShell and reopen Ubuntu. Check with `free -g`.

3. **systemd** must be on (it is in new Ubuntu installs): `cat /etc/wsl.conf`
   should show `systemd=true` under `[boot]`; if not, add those two lines with
   `sudo nano /etc/wsl.conf`, then `wsl --shutdown`.

4. **The repository, PostgreSQL 16 and the database** (in Ubuntu; keep the
   clone in the Linux home, not under `/mnt/c`, which is much slower):

   ```bash
   git clone https://github.com/GreenSQL-RUC/Runner-Scripts.git ~/GreenSQL
   cd ~/GreenSQL && sudo bash build/bootstrap_ubuntu.sh 16
   make all
   make build-stackoverflow PGVER=16 SUDO_PASSWORD=<your Ubuntu password>
   ```

   The bootstrap ends with PostgreSQL 16.15 (the pinned minor); the database
   build downloads 0.4 GB and loads `stackoverflow_1gb` (~2 min).

5. **Windows during the run**: plugged in, sleep off
   (`powercfg /change standby-timeout-ac 0` in PowerShell), heavy programs
   closed, and the Ubuntu window left open (WSL may stop a distro with no
   terminal attached).

6. **Smoke test** (~3 min, must end `CHECK OK`):

   ```bash
   cd ~/GreenSQL && SUDO_PASSWORD=<pw> PGVER=16 RAPL_OPTIONAL=1 CLOCK_KHZ=none ENTRIES=6 bash compare/run_compare.sh smoke
   ```

7. **Full session** (~2-4 h depending on the PC):

   ```bash
   cd ~/GreenSQL && SUDO_PASSWORD=<pw> PGVER=16 RAPL_OPTIONAL=1 CLOCK_KHZ=none setsid nohup bash run/detach.sh logs/compare/console_pc.log bash compare/run_compare.sh pc > /dev/null 2>&1 < /dev/null &
   tail -f ~/GreenSQL/logs/compare/console_pc.log
   ```

8. **Results**: `logs/compare/warm_stepup/compare_<host>_pg16_pc_<stamp>/`,
   visible from Windows Explorer at
   `\\wsl$\Ubuntu-24.04\home\<user>\GreenSQL\logs\compare\warm_stepup\`.
   `query_timing_stackoverflow_1gb.csv` has the batch timings (and
   `start_epoch` / `end_epoch`), comparable row for row with every other
   machine's compare sessions.

## Installation debugging

Common problems bringing the harness up on a new box, and how to fix them.

### PostgreSQL is already installed in a way the scripts don't expect
The scripts assume the **Debian/Ubuntu packaged** PostgreSQL (`postgresql-common`):
clusters named `<ver> main`, discovered with `pg_lsclusters`; one `psql` that
selects a server by **port**; data under `/var/lib/postgresql/<ver>/main`. A
**from-source** install (e.g. into `/usr/local/pgsql`) provides none of that, so
every script fails at the port lookup ("No 'main' cluster …") or can't find
`pg_lsclusters` at all.
- **Tell which you have:** `command -v pg_lsclusters` — present ⇒ packaged; if it's
  missing but `psql` works, you have a non-packaged/source install.
- **Fix (data is disposable):** remove the old install and re-provision:
  ```bash
  sudo systemctl stop postgresql 2>/dev/null; sudo apt-get purge -y 'postgresql*'
  sudo rm -rf /var/lib/postgresql /etc/postgresql /etc/postgresql-common
  sudo bash build/bootstrap_ubuntu.sh 15 16 17 18
  ```
- A pre-existing packaged cluster (e.g. Ubuntu's default PG16) is fine — bootstrap
  adds the PGDG repo and the other majors alongside it.

### "No 'main' cluster for PostgreSQL `<N>`"
That major isn't installed, or `PGVER`/`PGVERS` names one that isn't. List what's
there with `make pg-info`; provision the missing major with
`sudo bash build/bootstrap_ubuntu.sh <N>`, or pass a version that exists.

### Only one cluster after installing several majors
Installing `postgresql-15/16/17/18` in one `apt` run sometimes auto-creates a `main`
cluster for only one version. `bootstrap_ubuntu.sh` creates the rest; by hand
it's `sudo pg_createcluster <ver> main --start`.

### "Permission denied" reading a schema .sql
`psql -f` opens the file as the **postgres** user, which can't traverse a `0750`
home dir. `build_tpch.sh` and `build_tpch_indexed.sh` stream the schema on stdin
to avoid this; if you still see it, `sudo chmod o+x /home/<user>`.

### A database looks too small / `lineitem` is empty
A COPY failed silently in an older build. `build_tpch.sh` now verifies row counts
and aborts on a short load. To repair, force a rebuild (existing DBs are skipped
otherwise):
```bash
sudo FORCE=1 SKIP_BOOTSTRAP=1 bash build/build_all.sh "1" "<ver>"
sudo bash build/build_tpch.sh <sf> <db> <ver>       # always drops + recreates
```

### dbgen won't build (no gcc/make/git)
`bootstrap_ubuntu.sh` and `build_tpch.sh` auto-install `build-essential` + `git`
as root; otherwise `sudo apt install -y build-essential git`.

### `make run` fails with a RAPL / `msr` error
The runners read RAPL from the MSRs with the `msr` module (`sudo modprobe msr`;
the Makefile attempts this), or failing that from `/sys/class/powercap/intel-rapl:*`
(both as root). The runner prints which it used (`RAPL: msr, 1 package,
domains: ...`, or `powercap (msr not readable), ...` after a fallback).
`sudo bin/rapl_check 10` reads both side by side; every ratio should be 1.000.
VMs usually expose neither (`RAPL_OPTIONAL=1` runs timing only) — data
loading, `make plans` and `make outputs` still work.

### `sudo` keeps prompting / "sudo authentication failed"
The Makefile primes sudo with `SUDO_PASSWORD` (default `a`):
`make warm-stepup SUDO_PASSWORD=yourpw`.

### Low-memory box
The testing GUCs (`SHARED_BUFFERS=4GB`, `EFFECTIVE_CACHE_SIZE=12GB`) are large; on
a small machine lower them on the command line (`make test-work-mem
SHARED_BUFFERS=2GB`) or in `run/set_test_parameters.sh`.

### A CSV refuses to append ("header does not match")
The column layout changed (e.g. the thermal columns added on 2026-09-18). The
runner refuses rather than mix layouts in one file. Move the old file aside or
use another `LOGS_DIR`.

---

## Repository layout

```
Makefile          the entry point (make help)
bin/              compiled runners (git-ignored; `make` builds them)
run/              runners (.c) + run drivers (.sh)
test/             parameter sweeps + plan-consistency checks (.sh)
build/            data loaders, provisioning, query generators/fetchers
queries/          ALL SQL (see below)
schema/           DDL: tpch, index suite, estat, warehouse, stackoverflow (no-FK)
logs/             results (CSV); sub-folders per sweep / per warm-stepup run
plans/ outputs/   EXPLAIN plans / result rows from plan_builder / output_runner
Data/             raw real-world data + normalisers for estat / warehouse
cloudlab/         CloudLab profile + its step-by-step README (cloudlab/README.md)
archive/ matrix_logs/ old/ tpch-dbgen/   run artifacts, prior project, upstream dbgen (ignore)
```

### `run/` — runners (C) and run drivers (Bash)

| File | What it does |
|---|---|
| **`query_runner.c`** | The **warm** runner. Per query: optional thermal equalisation, `WARMUP` single-copy warm-ups, then `RUNS` measured batches at each size in `BATCH_SIZES`. Times each batch, reads RAPL, samples package/core temperature, MHz and throttle counters in a background thread, parses each copy's `EXPLAIN`. Accepts a directory or a single `.sql`. Writes `query_timing_`, `query_samples_`, `query_catalog_<db>.csv`. |
| **`cold_runner.c`** | The **cold-cache** runner: before every execution it drops the OS page cache and restarts the cluster (`pg_ctlcluster <PGVER> main restart`). Refuses to restart a cluster a live runner is using. Writes `query_cold_<db>.csv`. **All cold runs go through `make cold`.** |
| **`plan_builder.c`** | Saves each query's `EXPLAIN ANALYZE` plan to `plans/<db>/…`. `APPEND=1` appends a dated snapshot section instead of replacing, and reports whether the plan **shape** changed vs the previous snapshot (consistency testing). |
| **`output_runner.c`** | Saves each query's result rows to `outputs/<db>/…` (strips a leading `EXPLAIN`). Correctness companion to `plan_builder`. |
| **`write_runner.c`** | The **cold write** runner for mutating SQL (`queries/write/`), only against a scratch `*_write` DB. Per execution: run the file's SETUP (above `@MEASURE`), quiesce (autovacuum off on `w_*`, `CHECKPOINT`), drop caches + restart the cluster, then time only the `@MEASURE` section (RAPL, psql `\timing`, WAL bytes). No warm-up, no batching: a write cannot be repeated warm without drifting. Writes `write_cold_<db>.csv`. |
| **`rapl.c` / `rapl.h`** | RAPL reader (package / core / gpu-uncore / dram joules): the MSRs first, the kernel's powercap zones where the MSRs are not readable (`RAPL_BACKEND=auto|msr|powercap`); every CPU package summed, per-counter wrap corrected. On the MSRs it finds the domains as the kernel does (a counter that reads and is not 0), reads each package's own unit, DRAM in the fixed 2^-16 J unit on server Xeons (right on the m510, where the kernel's powercap uses the package unit and reads 4x high; powercap DRAM is rescaled there, and noted in the RAPL description) and psys in whole joules on Sapphire/Emerald Rapids. Also a snapshot/delta API (the idle baseline), and psys (platform energy) read on its own, outside the four domains. **AMD (Zen)**: package from MSR 0xC001029B, core = the sum of every physical core's own counter (the kernel's powercap `core` zone reads only one core); no gpu/dram. `RAPL_MSR_DIR` / `RAPL_CPUINFO` replace `/dev/cpu` and `/proc/cpuinfo` for tests with fake CPUs. |
| **`rapl_check.c`** | `sudo bin/rapl_check [seconds]`: both RAPL backends over the same window, side by side in watts per domain, with both descriptions. Run once per new machine type; every ratio should be 1.000 (DRAM too: on the m510 powercap is rescaled). |
| **`cstate.c` / `cstate.h`** | C-state residency over a window, in two views: what cpuidle requested (`/sys/devices/system/cpu/cpu*/cpuidle/state*/{time,usage}`, any driver, no root) and, on Intel, what the package actually reached (package C-state residency MSRs C2/C3/C6/C7/C8/C9/C10 divided by the TSC; only the MSRs the model answers). Used by `query_runner` (`query_cstate_<db>.csv`, and the package columns of `query_trace_<db>.csv`). |
| **`cstate_control.sh`** | `list` / `status` / `resolve` / `apply` / `restore` / `with <policy> <cmd>`: limit the CPU idle states through cpuidle's per-CPU `disable` switches (runtime only; a reboot clears them) and put them back. Policies: `none` (leave them), `all`, `max=<state>` (deeper states off, e.g. `max=C1E`), `poll` (no sleep at all). Used by `CSTATE=` in warm-stepup and the compare script. |
| **`smt_control.sh`** | `status` / `apply <on\|off\|keep>` / `restore` / `with <on\|off> <cmd>`: hyperthreading (SMT) on or off through `/sys/devices/system/cpu/smt/control` (runtime only), and put it back; refuses where the switch is missing or fixed. Used by `SMT=` in warm-stepup and the compare script. |
| **`cstate_probe.c`** | `sudo bin/cstate_probe [seconds] [sample_ms] [label]`: one idle window, C-state residency (OS + package) and RAPL watts, optionally with a sampling thread at `sample_ms` to show what the trace costs. Driven by `make cstate-check`. |
| **`node_info.sh`** | The machine's identity (host, CPU, packages, microcode, BIOS, frequency driver, governor, turbo, kernel, RAPL zones) for `summary.txt`. |
| **`power_logger.py`** | Background power log for servers with a BMC (Dell iDRAC etc.): the BMC's whole-node DCMI power reading about once a second plus the raw RAPL counters (package, dram, psys; read like `rapl.c`, MSRs first, the backend in each file's header), timestamped, one CSV per UTC hour (`--check` = one reading). Started as the `greensql-power-log` service by the CloudLab profile; matched to runs with `compare/match_power.py`. |
| **`run_warm_stepup.sh`** | **The main benchmark driver** (`make warm-stepup`). Builds and saves the random order (with per-entry `run_id`s and each group's predecessor), does the per-entry cold start, invokes `query_runner` on one file at a time, writes `summary.txt` with every parameter plus clock/RAPL-limit state. Handles `FIX_CLOCK`. |
| **`run_matrix.sh`** | `warm-stepup` across `PGVERS × DBS`, unattended and resumable (`make matrix` / `make matrix-plan`). Each combination is one warm-stepup run folder under `logs/matrix/`. |
| **`run_equivalent.sh`** | One overnight sequence over `queries/equivalent/tpch`: plan snapshots, cold runs, warm matrix. |
| **`clock_control.sh`** | `apply` / `restore` / `status` / `with <cmd>`, and `base` / `max` (print the base / top turbo frequency in kHz; `CLOCK_MAX_KHZ=max` = turbo/boost on at the hardware maximum; AMD: base from `amd_pstate_nominal_freq`, or acpi-cpufreq's top P-state with boost as the turbo switch): performance governor and a clock ceiling (base frequency with turbo off, or `CLOCK_MAX_KHZ`, with turbo on only above base), and put it back. Used by `FIX_CLOCK=1`. |
| **`set_test_parameters.sh`** / **`reset_all_parameters.sh`** | Apply / undo the fixed testing GUCs (`make set-parameters` / `make reset-parameters`); `SHARED_BUFFERS` / `EFFECTIVE_CACHE_SIZE` resize those two for another machine; `MAX_PARALLEL_WORKERS_PER_GATHER` (default 4) `MAX_PARALLEL_WORKERS` (the shared worker pool, default 8, with `max_worker_processes` = it + 8) and `MIN_PARALLEL_TABLE_SCAN_SIZE` / `MIN_PARALLEL_INDEX_SCAN_SIZE` (defaults 8MB / 512kB; the size rule that caps stackoverflow_1gb at 4 workers) for parallel query, each reset to the default whenever unset. All four pass through `compare/run_compare.sh`. Reset works even when the server is down. |
| **`archive_partial.sh`** | Move a query's / a run's rows out of the live CSVs into `archive/partial/` (reversible). `make partial-archive`. |
| **`post_to_sigless.sh`** | Start/stop markers to an external power meter (optional, `SIGLESS_ADDR`). |
| **`thermal_runner_brief.md`** | The analysis brief behind the thermal columns and protocol knobs. |

### `test/` — parameter sweeps and consistency checks

`test_<param>.sh` sweeps **one** GUC (values listed in the script) with the
other testing knobs pinned (`SHARED_BUFFERS`, `EFFECTIVE_CACHE_SIZE`, `WORK_MEM`,
`MAX_PARALLEL_WORKERS_PER_GATHER`), running `make run` (warm) or `make cold`
at each value into `logs/<param>/<tag>/`, and resets everything on exit.
Invoke as `make test-<param>` (dashes for underscores):
`test-shared-buffer`, `test-work-mem`, `test-effective-cache-size`,
`test-max-parallel-workers-per-gather`, `test-hash-mem-multiplier`,
`test-parallel-leader-participation`, `test-effective-io-concurrency` (cold),
`test-io-combine-limit` (cold, PG18+), `test-io-method` (cold, PG18+).

| File | Purpose |
|---|---|
| **`cstate_check.sh`** | `make cstate-check`: for each policy in `CSTATE_POLICIES` (default `all max=C6 max=C1E poll`) apply it, then an idle window (`CSTATE_SECS`, default 20 s) without and with the RAPL trace's sampling, then restore. One CSV table (watts, wakeups/s, % per OS state and package state) on screen and in `logs/cstate_check/<host>_<stamp>.csv`. Shows whether the machine's C-states can be set and measured. |
| **`smt_cstate_check.sh`** | `make smt-cstate-check` (2-4 min): do shallow C-state limits slow queries through SMT? For SMT on and off and each policy in `SMT_POLICIES` (default `all` plus `max=` the shallowest sleep states: `max=C1E max=C1` on Intel, `max=C1` on AMD acpi_idle), a pinned C spin loop (clock only) and the CPU probe query (`compare/probes/probe_cpu.sql`, `postgres` DB) `REPS_SMT` times with `perf` IPC; prints each policy's slowdown against `all` at the same SMT setting and a VERDICT. `CLOCK_KHZ` (default none) pins the clock like the compare sessions. On the Latitude 7490: x2.8 with SMT on (IPC 2.7 -> 1.0), x1.00 with SMT off. CSV in `logs/smt_cstate_check/`. |
| **`work_mem_plans.sh`** | Plans (not timings) at each `work_mem` value → `plans/work_mem/wm_<size>/<db>/`. `make plans-work-mem`. |
| **`plan_snapshots.sh`** | `make plans APPEND=1` `REPEATS` times per `PGVERS × DBS`, then a drift summary of every query whose plan shape changed. `make plan-snapshots`. |
| **`planner_consistency.sh`** / **`run_planner_matrix.sh`** | Standalone cold/warm planner-drift runs with plan hashes and RAPL deltas, and their version × DB sweep. `make planner-consistency`. |

### `build/` — provisioning, data, queries

| File | Purpose |
|---|---|
| **`bootstrap_ubuntu.sh`** | Fresh Ubuntu 24.04: toolchain + PGDG repo + the requested majors, each as a `main` cluster. |
| **`build_all.sh`** | The whole data matrix: every scale factor on every cluster, plus the `_idx` clones. Resumable. |
| **`build_tpch.sh`** / **`build_tpch_indexed.sh`** | One TPC-H DB at a scale factor / its indexed clone (`ixtest_` suite). `SKEW=<z>` builds it from Microsoft Research's Zipfian generator (fetched into `tpch-dbgen-skew/`), e.g. `SKEW=0` + `SKEW=2` for a comparable uniform/skewed pair. |
| **`build_estat.sh`** / **`build_warehouse.sh`** | Load the Eurostat and warehouse datasets from `Data/`. |
| **`fetch_sqlstorm_queries.sh`** | Download a SQLStorm query set into `queries/<dataset>/SQLStorm/`, adding the `EXPLAIN` wrapper: TPC-H (~17k files, default) or `SQLSTORM_DATASET=stackoverflow` (valid queries only). `make fetch-sqlstorm`. |
| **`build_stackoverflow.sh`** | Download and load the SQLStorm StackOverflow database (1gb default, 12gb, 222gb) with the no-FK schema, and fetch its queries. `make build-stackoverflow`. |
| **`generate_tpch_query_set.py`** | Regenerate `queries/tpch/tpch-queries/` (the 53 variants; slow ones to `queries/slow/`). |
| **`generate_tpch_core_queries.py`** / **`generate_tpch_function_queries.py`** | Regenerate `queries/tpch/Core/` and `queries/tpch/Functions/`. |
| **`generate_tpch_write_queries.py`** | Regenerate `queries/write/tpch/`. |

### `compare/` — cross-laptop comparison test

| File | Purpose |
|---|---|
| **`run_compare.sh [session]`** | One ~3.3 h session: pre-flight (PostgreSQL `PGVER`, default 18, at its pinned minor, e.g. 18.6 or 16.15; StackOverflow 1 GB on that cluster; no other runner), testing GUCs, automatic upgrades paused for the run, then the fixed set as a (1,16) warm step-up with the thermal gate (`T_LO`/`T_HI`, default 40–60 °C), the clock at `CLOCK_KHZ` (default 2.5 GHz, or `base` / `max`; a CloudLab m510 runs at its 2.0 GHz base), a 5 s idle baseline and a 15 s timeout, into `logs/compare/warm_stepup/compare_<host>_<session>_<stamp>/` (`compare_<host>_pg16_<session>_...` for `PGVER=16`; the io_* testing GUCs do not exist before PG18 and are skipped); ends with a protocol check (`CHECK OK`, plus the total gate waits). `ENTRIES=N` runs only the first N entries (smoke test). `SMT=on|off` switches hyperthreading for the session (RUNID gets `smt_<on|off>_`). `CSTATE=<policy>` runs the session under one C-state policy (RUNID gets `cst_<policy>_`; the check demands every window ran under it and that no disabled state was used, and prints the top idle states), `RAPL_SAMPLE_MS=` adds the power trace, `IDLE_BASELINE_S` / `IDLE_AFTER_S` set the idle windows (default 5 / 0). |
| **`match_power.py <run> <power dir>`** | Lines the background power log (`run/power_logger.py`: BMC whole-node watts ~1/s plus RAPL counters) up with a run's batches and idle baselines by their `start_epoch` / `end_epoch`; writes `power_match_<db>.csv` (BMC readings and mean watts per window, `--lag` for the BMC's delay, and each RAPL zone incl. psys from the 1 Hz counters). |
| **`build_compare_set.py`** | Chooses the set once from laptop 1's StackOverflow pass: 10 queries per warm 1-copy time band (0.1–6 s, five bands) + the 4 probes, 6 rounds each in a fresh shuffle → `set/manifest.csv`, `set/order.txt` (committed; every machine replays the same order). |
| **`run_breakdown.sh [experiment]`** | The energy breakdown experiment: what share of the energy is idle draw, running time, rows, extra workers and cold cache. PG18, JIT off, 2.5 GHz, batches 1 and 4, 5 s idle, 180 s timeout, on `compare_extended`; worker limits 0–4 in two passes, the second in reverse, each block a `run_compare.sh` session (`WORKERS=`, RUNID gets `w<N>_`). Builds the row-count tables (schema `rowtest` in PG18's `stackoverflow_1gb`, about 0.8 GB; `DROP SCHEMA rowtest CASCADE` removes them) on first use. Resumable: the same name skips finished blocks. `SMOKE=1` = 12 queries, one pass, about 15 min. Results in `logs/compare/breakdown/<experiment>/`. |
| `build/setup_server.sh`, `build/install_results_push.sh` | a fresh Ubuntu server without CloudLab: PG16-19, databases, parameters; the results upload with a deploy key. Walkthrough: [build/SERVER_DAY1.md](build/SERVER_DAY1.md) |
| `run/run_versions.sh` | the full StackOverflow run on several versions in a row, resumable per version |
| `run/pg_socket.sh` | keep PostgreSQL on one socket (CPUs and memory), or undo it |
| `test/cstate_spikes.sh` | package power over time while real queries come and go, per C-state limit and socket (table + SVGs) |
| `test/idle_window.sh` | how short an idle measurement can be, before or after the batches |
| `test/compare_runs.py` | energy and time of one run against another, query by query, with each socket's power |
| **`energy_breakdown.py <dir> [--ref 4]`** | The analysis (run by the driver at the end; standard library only): `breakdown.svg` (cold and warm bars that sum to 100%), `changes.svg` (each change split into time and power) and the CSVs. Idle, cold cache and extra workers are measured differences; the rows / running split rests on the row-count tests and is shown with their spread. |
| **`build_extended_set.py`** | `compare_extended`: 300 StackOverflow queries sampled in proportion to warm time x workers, plus the row-count test (scan, aggregate, join, sort at 10/25/50/100% of the rows) → `set_extended/`, `rowtest/*.sql` (committed). |
| **`plan_shapes.py`** | Joins and scans the planner picks per worker limit (EXPLAIN only), to flag queries whose plan changes with the limit. |
| **`probes/`** | Synthetic probes: pure CPU, memory bandwidth (parallel scans), memory latency (large hash joins), in-memory sort. |

### `cloudlab/` — CloudLab nodes

| File | Purpose |
|---|---|
| **`profile.py`** | The CloudLab profile (pasted into the portal): bare-metal nodes (default 1 × m510), Ubuntu 24.04, PostgreSQL at the pinned minor (default 16), the chosen databases, the testing GUCs with `shared_buffers` / `effective_cache_size` as parameters, `PGVER` / `CLOCK_KHZ` exported for `compare/run_compare.sh`, mixed node types (e.g. `m510,m510,c6620`), the background BMC power log where the node's iDRAC answers in-band IPMI, and the node's own logs copied to the project's `/proj` share and pushed to GreenSQL-RUC/CloudLab-Results on a schedule and when a `run/detach.sh` job ends. |
| **`README.md`** | Every command: keys, creating the profile, starting an experiment, the first-time deploy key, the compare test, finishing, troubleshooting. |

### `queries/` — all SQL

| Path | Contents |
|---|---|
| `queries/tpch/tpch-queries/` | The TPC-H set: `q01`–`q22` folders (`q20` absent) with variants (`base.sql`, `v1_materialized.sql`, …) — 53 files, the default `DIR`. |
| `queries/tpch/SQLStorm/` | The SQLStorm suite (17k files), fetched on demand, git-ignored. |
| `queries/stackoverflow/SQLStorm/` | SQLStorm's StackOverflow queries (11,794 valid on PostgreSQL), fetched on demand, git-ignored. |
| `queries/tpch/Core/`, `queries/tpch/Functions/` | Generated operator / function micro-benchmarks. |
| `queries/estat/`, `queries/warehouse/` | The real-world datasets' queries. |
| `queries/equivalent/tpch/`, `queries/equivalent/estat/` | Sets of queries that return the **same result** written different ways (plan-consistency / equivalence tests). |
| `queries/slow/tpch/` | Deliberately slow queries kept out of the default sets. |
| `queries/write/tpch/` | Mutating SQL for `write_runner` (`@MEASURE` split). Never point `make run` at it. |

---

## The Makefile (command reference)

`make` builds the runners; `make help` lists everything with current values.

| Target | What it does |
|---|---|
| `make warm-stepup` | **The main benchmark.** `logs/warm_stepup/<RUNID>/`. Knobs: `DB_NAME DIR REPEATS WARMUP BATCH_SIZES SIZE_ORDER SIZE_SEED RUNS STATEMENT_TIMEOUT RUNID ORDER_FILE THERMAL_EQUALISE FIX_CLOCK BATCH_CAP_SLOW IDLE_BASELINE_S IDLE_AFTER_S CSTATE CSTATE_LOG RAPL_SAMPLE_MS`. |
| `make smt-cstate-check` | Do C-state limits slow queries via SMT? (`SMT_POLICIES`, `CLOCK_KHZ`, `PGVER`, `REPS_SMT`); see `test/smt_cstate_check.sh`. |
| `make cstate-check` | Set + measure each C-state policy in idle windows (`CSTATE_POLICIES`, `CSTATE_SECS`); see `test/cstate_check.sh`. |
| `make cold` | Cold-cache runs (`RUNS` per query). `logs/query_cold_<db>.csv`. |
| `make run` | One plain warm pass (`WARMUP`, `BATCH_SIZES`, `RUNS`); no restarts. |
| `make matrix` / `matrix-plan` | `warm-stepup` over `PGVERS × DBS` (resumable) / schedule + ETA only. |
| `make set-parameters` / `reset-parameters` | Apply / undo the fixed testing GUCs on `SET_VERS` (default `PGVER`). |
| `make test-<param>` | One-GUC sweep (see `test/`). `DRYRUN=1` prints the plan. |
| `make plans` / `outputs` | Save plans / result rows. `APPEND=1` for plan snapshots. |
| `make plan-snapshots` / `planner-consistency` | Plan-consistency checks. |
| `make write` / `write-db` | Cold write benchmark (restart before every execution) / rebuild its scratch DB. |
| `make index-build` / `index-verify` / `index-drop-db` | The `<db>_idx` clones. |
| `make partial-archive` | Pull rows out of the live CSVs (`QUERY=` / `RUNID=`). |
| `make fetch-sqlstorm` | Download a SQLStorm query set (`SQLSTORM_DATASET=tpch\|stackoverflow`). |
| `make build-stackoverflow` | Download + load the StackOverflow DB and fetch its queries (`SO_SIZE=1gb\|12gb\|222gb`, `SO_DB=`, `FORCE=1`). |
| `make pg-info` / `check-pg` | Clusters / verify `PGVER` resolves to a port. |

Shared knobs (defaults): `PGVER=18 DB_NAME=tpch DIR=queries/tpch/tpch-queries
LOGS_DIR=logs WARMUP=2 BATCH_SIZES="1 16" RUNS=1 REPEATS=1 WORKERS=
STATEMENT_TIMEOUT=900 PGVERS="15 16 17 18" DBS="tpch tpch_idx" DRYRUN=`.
Thermal (off by default): `THERMAL_EQUALISE=0|1|burn T_LO=55 T_HI=60
PREHEAT_MAX_S=60 COOLDOWN_MAX_S=120 PREHEAT_S=30 FIX_CLOCK=0
BATCH_CAP_SLOW= SLOW_COPY_SEC=1`. Idle windows (off by default):
`IDLE_BASELINE_S=0` (seconds before each query's measured batches) and
`IDLE_AFTER_S=0` (seconds after its last batch). Batch-size order (warm-stepup
only): `SIZE_ORDER=fixed|random|balanced SIZE_SEED=`.
`WARMUP_FAIL_SKIP=1` makes a query whose warm-up fails (error or timeout) skip
its remaining warm-ups and measured batches.
C-states and power trace: `CSTATE=none|all|max=<state>|poll` (warm-stepup
only; default `none` leaves them alone, restored after the run like the clock),
`CSTATE_LOG=1` (C-state residency per window, `query_cstate_<db>.csv`),
`RAPL_SAMPLE_MS=0` (> 0: RAPL power every N ms inside every window,
`query_trace_<db>.csv`), `SMT=keep|on|off` (warm-stepup only; hyperthreading
for the run, restored after), `PSQL_VER=auto` (the psql client of the measured
queries: auto = newest installed up to 18, `newest`, or a major; see
PostgreSQL versions). Note: with `CSTATE=max=C1E` or `max=C1` and SMT
on, an idle sibling thread keeps its core split and a busy PostgreSQL backend
runs at well under half its normal IPC (Latitude 7490: queries x1.6-2.8
slower); `make smt-cstate-check` tests a machine for it.

---

## Output CSVs

Written under `LOGS_DIR` (default `logs/`; warm-stepup uses its own run folder),
one set per database (`…_<db>.csv`). Every row carries `run_id` and
`pg_version`. A runner **refuses to append** to a file whose header differs
from what it writes.

- **`query_timing_<db>.csv`** — one row per **batch**:
  `timestamp_utc, run_id, pg_version, query, phase, batch_index, batchnum, runs,
  warmup, elapsed_sec, avg_copy_elapsed_sec, server_sum_ms, client_overhead_sec,
  client_user_cpu_sec, client_sys_cpu_sec, client_max_rss_kb, failed,
  rapl_pkg_j, rapl_core_j, rapl_gpu_j, rapl_dram_j,`
  `pkg_temp_start_c, pkg_temp_end_c, pkg_temp_mean_c, pkg_temp_max_c,
  core_temp_max_c, mhz_mean, throttle_core_delta, throttle_pkg_delta,
  idle_before_s, preheat_s, cooldown_wait_s, pkg_watts_mean, start_epoch,
  end_epoch, rapl_psys_j, size_pos`.
  `phase` is `warmup`/`measured`; `batchnum` is the batch size N; `size_pos`
  (from 2026-11-19) is that size's position (1-based) in the entry's size order,
  which `SIZE_ORDER` may permute (blank on warm-ups);
  `timestamp_utc` is taken at batch **end** (whole seconds); `start_epoch` /
  `end_epoch` are the measured window in Unix seconds to the millisecond, for
  matching outside time series such as the BMC power log (runs from
  2026-10-14 on; an older CSV has no such columns, and a runner refuses to
  append to it). `rapl_psys_j` (from 2026-10-15) is the platform energy the
  board reports over the batch (psys; blank where there is none): on the
  CloudLab c6620 it reads well above package + DRAM (board, regulators and
  more, as Dell wires it), on the laptops it is the laptop platform. It counts
  in whole joules there, so short batches carry ±1 J. The thermal block: package
  temperature at start (the key state variable) and end, its mean/max sampled
  every 200 ms during the batch, the hottest core, mean `scaling_cur_freq` over
  all CPUs and samples (on a machine without a cpufreq driver, the mean of
  `/proc/cpuinfo`'s `cpu MHz` instead, from the CPUs' APERF/MPERF counters), throttle-counter deltas (non-zero = hard throttling),
  wall time since the previous batch ended, the seconds the equalisation step
  took before this query's first batch (0 when off), and `rapl_pkg_j /
  elapsed_sec`.
- **`query_samples_<db>.csv`** — one row per **copy** within a batch: planning /
  execution ms, plan shape (`plan_nodes, scan_nodes, rows_out, rows_processed,
  rows_estimated, bytes_processed, rows_removed_filter, workers_launched,
  relations`), buffers, `failed`, then `pkg_temp_start_c, mhz_mean, size_pos`
  repeated from the batch. Join to the batch row on `run_id + query + phase +
  batch_index`. Populated only for queries written as `EXPLAIN (ANALYZE, …)`.
- **`query_catalog_<db>.csv`** — relation sizes, once per runner invocation
  (once per warm-stepup run).
- **`query_idle_<db>.csv`** — only with `IDLE_BASELINE_S` or `IDLE_AFTER_S`
  > 0: one row per query and window, the power drawn with nothing running
  (`idle_s, idle_pkg_w, idle_core_w, idle_gpu_w, idle_dram_w, pkg_temp_mean_c,
  mhz_mean, start_epoch, end_epoch, idle_psys_w, position`). `position=before`
  (`IDLE_BASELINE_S`): after the warm-ups and just before the measured batches;
  skipped when a failed warm-up skips them. Net energy of a batch = `rapl_*_j -
  idle_*_w x elapsed_sec`; this matters on servers, whose packages idle at tens
  of watts. `position=after` (`IDLE_AFTER_S`, from 2026-11-19): just after the
  query's last batch, warm-up-only queries included — the cool-down tail the
  batches leave (power and temperature falling back). Files from before
  2026-11-19 have no `position` column; their rows are all `before`.
- **`query_percore_<db>.csv`** — only on CPUs with per-core energy counters
  (AMD Zen; never on Intel): one row per batch (warm-ups too) and per idle
  window (`phase` = `idle`, or `idle_after` for `IDLE_AFTER_S`), `timestamp_utc, run_id, pg_version, query, phase,
  batch_index, batchnum, elapsed_sec, start_epoch, end_epoch`, then one
  `core<cpu>_j` column per physical core, named by its first CPU. Same window
  as the matching `query_timing` row (join on `query + phase + batch_index +
  batchnum + start_epoch`), whose `rapl_core_j` is the sum of these. Shows which
  cores a query and its parallel workers used, and what idle cores still draw.
- **`query_cstate_<db>.csv`** — C-state residency (from 2026-11-30; on with
  `CSTATE_LOG=1`, the default, wherever cpuidle exists): one row per batch
  (warm-ups too) and per idle window, `timestamp_utc, run_id, pg_version,
  query, phase, batch_index, batchnum, window_s, start_epoch, end_epoch,
  cstate_policy` (the `CSTATE` the run applied; blank outside warm-stepup),
  `wakeups_per_s` (idle-state entries of all CPUs per second), one
  `cst_<state>_pct` per cpuidle state (share of CPU time in it, all CPUs) and,
  on Intel, one `pkg_c<N>_pct` per package C-state MSR the model has (share of
  the window the package spent there). The snapshots sit just outside the RAPL
  window, so `window_s` is a few ms longer than `elapsed_sec`. Columns follow the
  machine's states, so they differ between machine types (AMD acpi_idle:
  `POLL C1 C2`, no package columns).
- **`query_trace_<db>.csv`** — only with `RAPL_SAMPLE_MS > 0`: power over time
  inside every window (warm-ups, measured batches, `idle`, `idle_after`), one
  row per tick: `epoch` (tick end), `run_id, pg_version, query, phase,
  batch_index, batchnum, dt_s, pkg_w, core_w, gpu_w, dram_w, psys_w,
  pkg_temp_c, mhz_mean` and the package C-state shares over the tick. Read by
  the same sampler thread as the temperatures (no extra wakeups). Between
  windows (restart, thermal gate) nothing is traced. The last tick of a window
  runs up to one interval past its end, so a window's trace energy is a little
  above its `rapl_pkg_j` (0.1-0.3 J at 100 ms). On the Latitude 7490 a 100 ms
  trace costs about 0.02 W at idle (`make cstate-check`).
- **`query_runinfo_<db>.csv`** — one row per runner invocation (so per entry in
  a warm-stepup run): host, CPU model, packages, microcode, BIOS, product,
  frequency driver, governor, turbo, max frequency, kernel and the RAPL backend
  as the run saw them. Join on `run_id` to tell nodes apart.
- **`query_cold_<db>.csv`** — cold-runner rows (`make cold`).
- **`write_cold_<db>.csv`** — `make write` (one row per cold execution: `setup_sec`, `elapsed_sec`, `stmt_ms`, `wal_bytes`, `failed_stage`, RAPL).

---

## The warm step-up run in detail

```bash
make set-parameters                       # shared_buffers=4GB, work_mem=64MB, effective_cache_size=12GB,
                                          # effective_io_concurrency=64, max_parallel_workers_per_gather=4,
                                          # io_combine_limit=1MB (+io_max_combine_limit) on PG18
make warm-stepup DB_NAME=tpch_idx REPEATS=3
make warm-stepup DRYRUN=1                 # just generate + save the order
make warm-stepup ORDER_FILE=logs/warm_stepup/<RUNID>/run_order_<RUNID>.txt   # replay
make reset-parameters
```

An `ORDER_FILE` is run as written: one query path per line (`#` and blank lines
skipped, a repeated line is a repeat, `REPEATS` ignored). A line may end in its
own comma-separated batch sizes, which replace `BATCH_SIZES` for that entry only
(`BATCH_CAP_SLOW` still applies on top), e.g. to give expensive queries fewer
copies in one shuffled run:

```
queries/stackoverflow/SQLStorm/100.sql
queries/stackoverflow/SQLStorm/34585.sql 1,8
queries/stackoverflow/SQLStorm/22783.sql 1,4
```

Here `100.sql` runs `BATCH_SIZES`. Comments must be on their own line. The saved `run_order_<RUNID>.txt` keeps the sizes, so a replay runs the same
batches. A malformed line aborts the run before anything starts. Sizes run in
the order written, so `16,1` runs N=16 first.

**Batch-size order** (`SIZE_ORDER`, default `fixed`): the order of the sizes
within each entry.
- `fixed` — `BATCH_SIZES` as written (1 then 16), as every run before 2026-11-19.
- `random` — each entry its own random permutation.
- `balanced` — counterbalanced (Williams design): k sizes give k orders (2k
  when k is odd: `1 16` → 2, `1 4 16` → 6, `1 2 4 8 16` → 10) in which every
  size sits in every position equally often and directly follows every other
  size equally often, so what one batch carries into the next (heat above all)
  falls evenly on every size. Each query starts at a random one of the orders
  and its repeats take the next ones in turn, so the run uses every order
  equally often; per query it is exact when `REPEATS` is a multiple of the
  number of orders (`1 16` with `REPEATS=3` gives each query one order twice).

The chosen sizes are written into each line of the saved order (with a
`# size_order:` header line), so a replay runs the same orders; `SIZE_SEED`
reproduces them (drawn and recorded when unset; the entry order itself is
`shuf`'s). Order-file lines that give their own sizes keep them. The console
and `make warm-stepup DRYRUN=1` print a size × position table to check the
balance, and every measured row records `size_pos`. Note that the warm-ups are
single-copy, so under `fixed` the measured N=1 always ran straight after them;
other orders remove that, and old and new N=1 figures may differ a little.

For each of the `queries × REPEATS` entries, in the saved random order:
1. drop the OS page cache and restart the cluster (clean cold start);
2. *(only if `THERMAL_EQUALISE` is set)* equalise the die temperature —
   pre-heat with an all-core burn below `T_LO`, wait above `T_HI`;
3. `WARMUP` warm-up runs (the first primes the cache);
4. `RUNS` measured batches at each `N` in `BATCH_SIZES` (default `1 16`; the
   full curve is `1 2 4 8 16` — never above 16), in the order `SIZE_ORDER`
   gives;
5. *(only if `IDLE_AFTER_S` is set)* an idle window after the last batch.

`SMT` (default `keep`) switches hyperthreading first (it decides which CPUs
are online), then the clock and `CSTATE` are applied; all three are restored
at the end. `CSTATE` (default `none`) applies one idle-state policy to the whole run after
the clock is pinned and restores it at the end (also on Ctrl-C/TERM); the
policy, the states it disabled and cpuidle's status go into `summary.txt`.

Each run lives in `logs/warm_stepup/<RUNID>/`:
- `run_order_<RUNID>.txt` — the order, plus `# order: <n> <run_id> prev=<run_id>`
  lines giving every group's `run_id` and its predecessor's;
- `query_timing_<db>.csv`, `query_samples_<db>.csv`, `query_catalog_<db>.csv`,
  `query_runinfo_<db>.csv` (and `query_idle_<db>.csv` with `IDLE_BASELINE_S`
  or `IDLE_AFTER_S`);
- `console.log` — the per-entry runner output;
- when the run finishes, every CSV above and `console.log` are **gzipped**
  (`query_timing_<db>.csv.gz`, …; `COMPRESS_LOGS=1`, the default), since a long
  run's samples CSV passes GitHub's 100 MB file limit (the 5-repeat PG16 run:
  about 400 MB → 42 MB). pandas, R and DuckDB read `.csv.gz` directly, as do
  `compare/match_power.py`, `test/thermal_check.py` and the compare check; on
  the command line use `zcat`/`zless`/`zgrep`. `run_order_<RUNID>.txt` and
  `summary.txt` stay plain. The plain files are **kept on the machine**, moved
  to `archive/uncompressed/<run folder path>/` (e.g.
  `archive/uncompressed/logs/warm_stepup/<RUNID>/`; `archive/` is git-ignored),
  unless `KEEP_UNCOMPRESSED=0`. An interrupted run is left uncompressed.
  `COMPRESS_LOGS=0` keeps everything plain in place; `make run` (which appends
  to one set of CSVs) never compresses;
- `summary.txt` — total runtime, tallies, every parameter, the thermal policy,
  and the clock state (`no_turbo`, governor, min/max freq), RAPL PL1/PL2 limits,
  a `dmesg` throttle-message count and a `-- node --` section (`node_info.sh`,
  taken with the clock settings applied).

`FIX_CLOCK=1` disables turbo and sets the performance governor for the whole
run and restores the previous values at the end (also on Ctrl-C).
`BATCH_CAP_SLOW=8` (for the 17k-query suite) skips batch sizes above 8 for any
query whose warm 1-copy run takes longer than `SLOW_COPY_SEC`.

---

## Parameter sweeps

Each `test/test_<param>.sh` isolates one server GUC: it pins the standard four
testing knobs, then steps the target GUC through its values, running the
benchmark at each into `logs/<param>/<tag>/`. Warm sweeps use `make run`
(`WARMUP`, `BATCH_SIZES`, `RUNS`); cold sweeps use `make cold` (`RUNS`).
On exit each sweep calls `run/reset_all_parameters.sh`. If one is interrupted:

```bash
make reset-parameters                                   # PGVER (default 18)
sudo bash run/reset_all_parameters.sh                   # every cluster
EXTRA_PARAMS="io_method io_workers" sudo bash run/reset_all_parameters.sh 18
```

---

## Plan consistency

```bash
make plans APPEND=1 DIR=queries/equivalent/tpch DB_NAME=tpch     # run repeatedly
make plan-snapshots PGVERS="16 18" DBS="tpch tpch_idx" REPEATS=10
```

With `APPEND=1`, `plan_builder` appends a section
`-- ==== plan_builder snapshot N <utc> pg=<ver> db=<db> query=<q> ====` plus the
plan to each `plans/<db>/<query>.txt`, and compares the new plan's *shape* (node
tree, scan/join methods, relations — cost/row/timing numbers stripped) with the
previous snapshot, printing `same shape` or `SHAPE CHANGED`. `plan-snapshots`
repeats that and summarises every query that drifted.

---

## Where to find things

| I want to… | Look at |
|---|---|
| Run the main benchmark | `make warm-stepup`; `run/run_warm_stepup.sh`; `run/query_runner.c` |
| Run cold measurements | `make cold`; `run/cold_runner.c` |
| Understand a CSV column | [Output CSVs](#output-csvs); `HDR_*` in `run/query_runner.c` |
| The thermal columns / protocol | `run/thermal_runner_brief.md`; `THERMAL_EQUALISE`, `FIX_CLOCK` in the Makefile |
| Sweep one GUC | `test/test_<param>.sh`, `make test-<param>` |
| Check the planner is stable | `make plans APPEND=1`, `make plan-snapshots` |
| Set / reset the testing GUCs | `make set-parameters` / `make reset-parameters` |
| Build or load data | `build/build_all.sh`, `build/build_tpch.sh`, `build/build_tpch_indexed.sh` |
| Regenerate or fetch queries | `build/generate_*.py`, `make fetch-sqlstorm` |
| All the commands | `make help` |
| Pull a bad measurement | `make partial-archive`, `run/archive_partial.sh` |

---

## Requirements

- **Ubuntu 24.04** (or Debian/Ubuntu with `apt`); `build/bootstrap_ubuntu.sh`
  installs everything below on a fresh box.
- PostgreSQL clusters managed via `pg_ctlcluster` / `pg_lsclusters`, one `main`
  cluster per major version, from the PGDG apt repo.
- `gcc`, `make`, `git`, TPC-H `dbgen` (fetched into `tpch-dbgen/` on demand).
- Root access (RAPL, cache drop, cluster restarts, `apt`).
- Linux with the RAPL MSRs + the `msr` module (or the kernel's RAPL powercap
  zones) for the energy columns; the
  thermal columns read `coretemp` / `cpufreq` / `thermal_throttle` from sysfs
  and are simply left empty where a sensor is missing.
