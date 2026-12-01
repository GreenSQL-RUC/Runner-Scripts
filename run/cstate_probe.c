/*
 * cstate_probe.c - one idle window: C-state residency (OS + package) and RAPL
 * power, for checking that a C-state policy took effect and what it costs.
 *
 *   sudo bin/cstate_probe [seconds=10] [sample_ms=0] [label]
 *
 * sample_ms > 0 wakes a thread every sample_ms that reads the RAPL counters
 * (as query_runner's RAPL_SAMPLE_MS trace does), so the same window shows
 * what the sampling itself costs in watts and wakeups. Prints one line:
 *   label  seconds  sample_ms  temp_start_c temp_end_c  pkg_w core_w dram_w psys_w  wakeups/s  OS %...  pkg %...
 * and the header first when CSTATE_PROBE_HEADER=1.
 */
#define _GNU_SOURCE
#include "rapl.h"
#include "cstate.h"

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Package temperature (C): the x86_pkg_temp thermal zone (Intel), else the
 * first hwmon temp1 of k10temp / coretemp; NAN when none. */
static double pkg_temp_c(void) {
    char p[128], b[64];
    for (int z = 0; z < 64; z++) {
        snprintf(p, sizeof(p), "/sys/class/thermal/thermal_zone%d/type", z);
        FILE *f = fopen(p, "r"); if (!f) break;
        int hit = fgets(b, sizeof(b), f) && !strncmp(b, "x86_pkg_temp", 12); fclose(f);
        if (!hit) continue;
        snprintf(p, sizeof(p), "/sys/class/thermal/thermal_zone%d/temp", z);
        if ((f = fopen(p, "r"))) { double t = NAN; if (fscanf(f, "%lf", &t) != 1) t = NAN; fclose(f); return t / 1000; }
    }
    for (int h = 0; h < 32; h++) {
        snprintf(p, sizeof(p), "/sys/class/hwmon/hwmon%d/name", h);
        FILE *f = fopen(p, "r"); if (!f) continue;
        int hit = fgets(b, sizeof(b), f) && (!strncmp(b, "k10temp", 7) || !strncmp(b, "coretemp", 8)); fclose(f);
        if (!hit) continue;
        snprintf(p, sizeof(p), "/sys/class/hwmon/hwmon%d/temp1_input", h);
        if ((f = fopen(p, "r"))) { double t = NAN; if (fscanf(f, "%lf", &t) != 1) t = NAN; fclose(f); return t / 1000; }
    }
    return NAN;
}

static volatile int stop_flag = 0;
static int sample_ms = 0;
static long ticks = 0;

static void *sampler(void *arg) {
    (void)arg;
    struct timespec p = { sample_ms / 1000, (sample_ms % 1000) * 1000000L };
    double r[RAPL_MAX_ZONES]; double ps; cst_snap c;
    while (!stop_flag) {
        nanosleep(&p, NULL);
        rapl_snapshot(r);
        (void)rapl_psys_read(&ps);
        cst_snapshot_pkg(&c);
        ticks++;
    }
    return NULL;
}

int main(int argc, char **argv) {
    double secs = argc > 1 ? atof(argv[1]) : 10;
    sample_ms = argc > 2 ? atoi(argv[2]) : 0;
    const char *label = argc > 3 ? argv[3] : "-";
    if (rapl_init(0) != 0) { fprintf(stderr, "rapl_init failed (root + msr module?)\n"); return 1; }
    if (cst_init() == 0) { fprintf(stderr, "no cpuidle states on this machine\n"); return 1; }

    if (getenv("CSTATE_PROBE_HEADER") && atoi(getenv("CSTATE_PROBE_HEADER"))) {
        char os[1024], pk[512];
        cst_header_os(os, sizeof(os)); cst_header_pkg(pk, sizeof(pk));
        printf("label,seconds,sample_ms,ticks,temp_start_c,temp_end_c,pkg_w,core_w,gpu_w,dram_w,psys_w%s%s\n", os, pk);
    }

    pthread_t th;
    double a[RAPL_MAX_ZONES], b[RAPL_MAX_ZONES], e[4], p0 = NAN, p1 = NAN;
    int present[4];
    cst_snap c0, c1;
    double t_start = pkg_temp_c();
    cst_snapshot(&c0);
    rapl_snapshot(a);
    if (rapl_psys_read(&p0) != 0) p0 = NAN;
    if (sample_ms > 0) pthread_create(&th, NULL, sampler, NULL);
    struct timespec nap = { (time_t)secs, (long)((secs - (long)secs) * 1e9) };
    nanosleep(&nap, NULL);
    rapl_snapshot(b);
    if (rapl_psys_read(&p1) != 0) p1 = NAN;
    if (sample_ms > 0) { stop_flag = 1; pthread_join(th, NULL); }
    cst_snapshot(&c1);
    rapl_delta(a, b, e, present);
    double el = c1.t - c0.t;
    double t_end = pkg_temp_c();

    printf("%s,%.2f,%d,%ld,%.1f,%.1f", label, el, sample_ms, ticks, t_start, t_end);
    for (int d = 0; d < 4; d++) { if (present[d]) printf(",%.3f", e[d] / el); else printf(","); }
    double ps = rapl_psys_delta(p0, p1);
    if (ps == ps) printf(",%.3f", ps / el); else printf(",");
    cst_write_os(stdout, &c0, &c1);
    cst_write_pkg(stdout, &c0, &c1);
    printf("\n");
    return 0;
}
