/* cstate.c - C-state residency (see cstate.h). */
#define _GNU_SOURCE
#include "cstate.h"
#include "rapl.h"

#include <dirent.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CST_MAX_CPUS 1024
#define CPU_DIR "/sys/devices/system/cpu"

static int  n_os = -1;                         /* -1: not probed yet          */
static char os_name[CST_MAX_STATES][64];
static int  cpus[CST_MAX_CPUS], n_cpus = 0;    /* CPUs with a cpuidle dir     */

static const struct { unsigned msr; const char *name; } PKG_MSRS[] = {
    { 0x60D, "c2" }, { 0x3F8, "c3" }, { 0x3F9, "c6" }, { 0x3FA, "c7" },
    { 0x630, "c8" }, { 0x631, "c9" }, { 0x632, "c10" },
};
#define MSR_TSC 0x10
static unsigned pkg_msr[CST_MAX_PKG];
static const char *pkg_name[CST_MAX_PKG];
static int n_pkg = 0;
static int pkg_cpu[64], n_packages = 0;        /* first CPU of each package    */

static int read_line(const char *path, char *buf, size_t len) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    char *ok = fgets(buf, (int)len, f);
    fclose(f);
    if (!ok) return -1;
    buf[strcspn(buf, "\r\n")] = '\0';
    return 0;
}

static double read_num(const char *path) {
    char b[64];
    return read_line(path, b, sizeof(b)) == 0 ? strtod(b, NULL) : NAN;
}

static int cmp_int(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

static int is_intel(void) {
    FILE *f = fopen("/proc/cpuinfo", "r");
    if (!f) return 0;
    char line[256]; int intel = 0;
    while (fgets(line, sizeof(line), f))
        if (!strncmp(line, "vendor_id", 9)) { intel = strstr(line, "GenuineIntel") != NULL; break; }
    fclose(f);
    return intel;
}

int cst_init(void) {
    if (n_os >= 0) return n_os;
    n_os = 0;
    /* CPUs that have cpuidle (online ones; an offline CPU has no residency) */
    DIR *d = opendir(CPU_DIR);
    if (d) {
        struct dirent *e;
        while ((e = readdir(d)) && n_cpus < CST_MAX_CPUS) {
            int c; char tail;
            if (sscanf(e->d_name, "cpu%d%c", &c, &tail) != 1) continue;
            char p[256]; snprintf(p, sizeof(p), CPU_DIR "/cpu%d/cpuidle/state0/time", c);
            if (!isnan(read_num(p))) cpus[n_cpus++] = c;
        }
        closedir(d);
    }
    qsort(cpus, n_cpus, sizeof(int), cmp_int);
    if (n_cpus > 0) {
        for (int k = 0; k < CST_MAX_STATES; k++) {
            char p[256], b[64];
            snprintf(p, sizeof(p), CPU_DIR "/cpu%d/cpuidle/state%d/name", cpus[0], k);
            if (read_line(p, b, sizeof(b)) != 0) break;
            snprintf(os_name[k], sizeof(os_name[k]), "%s", b);
            for (char *q = os_name[k]; *q; q++)          /* safe as a CSV header */
                if (*q == ',' || *q == ' ' || *q == '-') *q = '_';
            n_os = k + 1;
        }
    }
    /* Package residency MSRs (Intel only), on the first CPU of each package. */
    if (is_intel()) {
        int seen[64]; int ns = 0;
        for (int i = 0; i < n_cpus && n_packages < 64; i++) {
            char p[256]; snprintf(p, sizeof(p), CPU_DIR "/cpu%d/topology/physical_package_id", cpus[i]);
            double id = read_num(p);
            int pid = isnan(id) ? 0 : (int)id, dup = 0;
            for (int j = 0; j < ns; j++) if (seen[j] == pid) dup = 1;
            if (!dup) { seen[ns++] = pid; pkg_cpu[n_packages++] = cpus[i]; }
        }
        uint64_t v;
        if (n_packages > 0 && rapl_msr_read(pkg_cpu[0], MSR_TSC, &v) == 0)
            for (size_t i = 0; i < sizeof(PKG_MSRS) / sizeof(PKG_MSRS[0]) && n_pkg < CST_MAX_PKG; i++)
                if (rapl_msr_read(pkg_cpu[0], PKG_MSRS[i].msr, &v) == 0) {
                    pkg_msr[n_pkg] = PKG_MSRS[i].msr; pkg_name[n_pkg] = PKG_MSRS[i].name; n_pkg++;
                }
    }
    return n_os;
}

int cst_os_count(void)  { return n_os < 0 ? 0 : n_os; }
int cst_pkg_count(void) { return n_pkg; }
int cst_ncpus(void)     { return n_cpus; }
const char *cst_os_name(int i)  { return (i >= 0 && i < n_os) ? os_name[i] : ""; }
const char *cst_pkg_name(int i) { return (i >= 0 && i < n_pkg) ? pkg_name[i] : ""; }

static void stamp(cst_snap *s) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts); s->t = ts.tv_sec + ts.tv_nsec / 1e9;
    clock_gettime(CLOCK_REALTIME, &ts);  s->epoch = ts.tv_sec + ts.tv_nsec / 1e9;
}

static void read_pkg(cst_snap *s) {
    s->tsc = 0;
    for (int k = 0; k < n_pkg; k++) s->pkg[k] = 0;
    if (n_pkg == 0) { s->tsc = NAN; return; }
    for (int p = 0; p < n_packages; p++) {
        uint64_t v;
        if (rapl_msr_read(pkg_cpu[p], MSR_TSC, &v) != 0) { s->tsc = NAN; return; }
        s->tsc += (double)v;
        for (int k = 0; k < n_pkg; k++) {
            if (rapl_msr_read(pkg_cpu[p], pkg_msr[k], &v) != 0) { s->pkg[k] = NAN; continue; }
            s->pkg[k] += (double)v;
        }
    }
}

void cst_snapshot_pkg(cst_snap *s) { stamp(s); read_pkg(s); }

void cst_snapshot(cst_snap *s) {
    memset(s, 0, sizeof(*s));
    stamp(s);
    for (int k = 0; k < n_os; k++) {
        double sum = 0, use = 0;
        for (int i = 0; i < n_cpus; i++) {
            char p[256];
            snprintf(p, sizeof(p), CPU_DIR "/cpu%d/cpuidle/state%d/time", cpus[i], k);
            double t = read_num(p); if (!isnan(t)) sum += t;
            snprintf(p, sizeof(p), CPU_DIR "/cpu%d/cpuidle/state%d/usage", cpus[i], k);
            double u = read_num(p); if (!isnan(u)) use += u;
        }
        s->os_us[k] = sum;
        s->os_usage += use;
    }
    read_pkg(s);
}

int cst_header_os(char *buf, size_t len) {
    int n = snprintf(buf, len, ",wakeups_per_s");
    for (int k = 0; k < n_os && n < (int)len; k++)
        n += snprintf(buf + n, len - n, ",cst_%s_pct", os_name[k]);
    return n;
}

int cst_header_pkg(char *buf, size_t len) {
    int n = 0; buf[0] = '\0';
    for (int k = 0; k < n_pkg && n < (int)len; k++)
        n += snprintf(buf + n, len - n, ",pkg_%s_pct", pkg_name[k]);
    return n;
}

void cst_write_os(FILE *f, const cst_snap *a, const cst_snap *b) {
    double el = b->t - a->t;
    if (!(el > 0) || n_cpus == 0) { fprintf(f, ","); for (int k = 0; k < n_os; k++) fprintf(f, ","); return; }
    fprintf(f, ",%.1f", (b->os_usage - a->os_usage) / el);
    for (int k = 0; k < n_os; k++)
        fprintf(f, ",%.3f", 100.0 * (b->os_us[k] - a->os_us[k]) / (el * 1e6 * n_cpus));
}

void cst_write_pkg(FILE *f, const cst_snap *a, const cst_snap *b) {
    double dt = b->tsc - a->tsc;
    for (int k = 0; k < n_pkg; k++) {
        double d = b->pkg[k] - a->pkg[k];
        if (dt > 0 && !isnan(d) && d >= 0) fprintf(f, ",%.3f", 100.0 * d / dt);
        else fprintf(f, ",");
    }
}
