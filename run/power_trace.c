/*
 * power_trace.c - package power per socket every few milliseconds, written
 * after the fact so the trace itself costs as little as possible.
 *
 *   sudo bin/power_trace log   <out.csv> <seconds> [sample_ms=10]
 *   sudo bin/power_trace spike <out.csv> <label> <cpu list> [sample_ms=10]
 *        [idle_s=3] [burst_s=1] [repeats=5]
 *
 * log    samples until <seconds> pass or SIGINT/SIGTERM: run it next to a
 *        benchmark and cut its idle windows out afterwards (test/idle_window.py).
 * spike  repeats <idle> <burst> times and ends with one more idle: the burst is
 *        a spin loop pinned to every CPU in the list ("0", "0-23", "0,48").
 *        Shows how fast the package reaches load power and falls back to idle
 *        under the C-state policy in force (test/cstate_spikes.sh sets it).
 *
 * Only the package counters are read (one MSR per socket); query_runner's own
 * RAPL_SAMPLE_MS trace also reads every core's counter on AMD, which wakes all
 * the cores on each tick and would spoil an idle measurement. Each tick still
 * wakes the sampler's CPU (the last one, TRACE_CPU overrides) and one CPU per
 * socket: compare against test/cstate_check.sh's unsampled windows.
 *
 * log takes its label column from TRACE_LABEL. CSV: label,epoch,t_s,dt_s,phase,repeat,pkg<id>_w...,pkg_w   (phase: idle,
 * burst, log). RAPL counters update about every 1 ms, so a single 10 ms tick
 * carries up to ~10% jitter; average over ticks.
 */
#define _GNU_SOURCE
#include "rapl.h"
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <time.h>

#define MAX_P 16
typedef struct { double t, j[MAX_P]; short rep; char phase; } tick;

static volatile sig_atomic_t quit = 0;
static volatile int phase = 0, rep = 0, done = 0;       /* phase: 0 idle, 1 burst, 2 log */
static tick *buf; static long n_ticks = 0, cap; static int np; static double period;

static double now(clockid_t c) { struct timespec t; clock_gettime(c, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void nap(double s) { struct timespec t = { (time_t)s, (long)((s - (double)(time_t)s) * 1e9) }; nanosleep(&t, NULL); }
static void on_sig(int s) { (void)s; quit = 1; }
static void pin(int cpu) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(cpu, &s); pthread_setaffinity_np(pthread_self(), sizeof(s), &s); }

static void *sampler(void *a) {
    pin((int)(long)a);
    double next = now(CLOCK_MONOTONIC);
    while (!done && n_ticks < cap) {
        tick *k = &buf[n_ticks];
        rapl_pkg_read(k->j);
        k->t = now(CLOCK_MONOTONIC); k->phase = (char)phase; k->rep = (short)rep;
        n_ticks++;
        next += period;
        double w = next - now(CLOCK_MONOTONIC);
        if (w > 0) nap(w); else next = now(CLOCK_MONOTONIC);
    }
    return NULL;
}

static double burst_end;
static void *spin(void *a) {
    pin((int)(long)a);
    double x[16]; volatile double sink;              /* wide enough to keep the FP units busy */
    for (int k = 0; k < 16; k++) x[k] = 1.0 + k;
    while (now(CLOCK_MONOTONIC) < burst_end)
        for (int i = 0; i < 5000; i++) for (int k = 0; k < 16; k++) x[k] = x[k] * 0.999999 + 0.5;
    sink = x[0] + x[7] + x[15]; (void)sink;
    return NULL;
}

static int cpu_list(const char *s, int *out, int max) {
    int n = 0;
    while (*s) {
        char *e; long a = strtol(s, &e, 10), b = a;
        if (e == s || a < 0) return -1;
        if (*e == '-') { s = e + 1; b = strtol(s, &e, 10); if (e == s || b < a) return -1; }
        for (; a <= b && n < max; a++) out[n++] = (int)a;
        if (*e == ',') e++; else if (*e) return -1;
        s = e;
    }
    return n;
}

int main(int argc, char **argv) {
    int spike = argc > 4 && !strcmp(argv[1], "spike");
    if (!spike && !(argc > 3 && !strcmp(argv[1], "log"))) {
        fprintf(stderr, "usage: %s log <out.csv> <seconds> [sample_ms]\n"
                        "       %s spike <out.csv> <label> <cpu list> [sample_ms] [idle_s] [burst_s] [repeats]\n", argv[0], argv[0]);
        return 2;
    }
    const char *label = spike ? argv[3] : getenv("TRACE_LABEL") ? getenv("TRACE_LABEL") : "log";
    int mi = spike ? 5 : 4;
    period = (argc > mi ? atof(argv[mi]) : 10) / 1000;
    if (!(period >= 0.001)) { fprintf(stderr, "sample_ms must be at least 1\n"); return 2; }
    double idle = argc > 6 ? atof(argv[6]) : 3, burst = argc > 7 ? atof(argv[7]) : 1;
    int reps = argc > 8 ? atoi(argv[8]) : 5, cpus[1024], nc = 0;
    if (spike && (nc = cpu_list(argv[4], cpus, 1024)) <= 0) { fprintf(stderr, "bad cpu list \"%s\"\n", argv[4]); return 2; }
    double secs = spike ? reps * (idle + burst) + idle : atof(argv[3]);

    if (rapl_init(0) != 0) return 1;
    np = rapl_pkg_count();
    if (np > MAX_P) np = MAX_P;
    cap = (long)(secs / period * 1.2) + 1000;
    if (!(buf = malloc((size_t)cap * sizeof(tick)))) { perror("malloc"); return 1; }
    memset(buf, 0, (size_t)cap * sizeof(tick));          /* touch it now, not while sampling */
    FILE *f = fopen(argv[2], "a");
    if (!f) { perror(argv[2]); return 1; }
    signal(SIGINT, on_sig); signal(SIGTERM, on_sig);

    const char *tc = getenv("TRACE_CPU");
    long cpu = tc && *tc ? atol(tc) : sysconf(_SC_NPROCESSORS_ONLN) - 1;
    double skew = now(CLOCK_REALTIME) - now(CLOCK_MONOTONIC);
    phase = spike ? 0 : 2; rep = spike ? 1 : 0;
    pthread_t th;
    if (pthread_create(&th, NULL, sampler, (void *)cpu) != 0) { perror("pthread_create"); return 1; }

    if (!spike) {
        double end = now(CLOCK_MONOTONIC) + secs;
        while (!quit && now(CLOCK_MONOTONIC) < end) nap(0.2 < secs ? 0.2 : secs);
    }
    for (int r = 1; spike && r <= reps && !quit; r++) {
        nap(idle);
        pthread_t w[1024]; int ok = 0;
        rep = r; phase = 1; burst_end = now(CLOCK_MONOTONIC) + burst;
        for (int i = 0; i < nc; i++) if (pthread_create(&w[ok], NULL, spin, (void *)(long)cpus[i]) == 0) ok++;
        for (int i = 0; i < ok; i++) pthread_join(w[i], NULL);
        rep = r + 1; phase = 0;
    }
    if (spike && !quit) nap(idle);
    done = 1; pthread_join(th, NULL);

    if (ftell(f) == 0) {
        fprintf(f, "label,epoch,t_s,dt_s,phase,repeat");
        for (int p = 0; p < np; p++) fprintf(f, ",pkg%d_w", rapl_pkg_id(p));
        fprintf(f, ",pkg_w\n");
    }
    static const char *names[] = { "idle", "burst", "log" };
    for (long i = 1; i < n_ticks; i++) {
        double dt = buf[i].t - buf[i - 1].t, sum = 0;
        if (!(dt > 0)) continue;
        /* a tick belongs to the phase in force when it started */
        fprintf(f, "%s,%.4f,%.4f,%.5f,%s,%d", label, buf[i].t + skew, buf[i].t - buf[0].t, dt,
                names[(int)buf[i - 1].phase], buf[i - 1].rep);
        for (int p = 0; p < np; p++) {
            double w = rapl_pkg_delta(p, buf[i - 1].j[p], buf[i].j[p]) / dt;
            sum += w; fprintf(f, ",%.3f", w);
        }
        fprintf(f, ",%.3f\n", sum);
    }
    fclose(f);
    fprintf(stderr, "power_trace: %ld ticks, %d package%s -> %s\n", n_ticks, np, np == 1 ? "" : "s", argv[2]);
    return 0;
}
