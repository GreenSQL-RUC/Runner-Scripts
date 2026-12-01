/*
 * cstate.h - CPU idle-state (C-state) residency over a window.
 *
 * Two views of the same thing:
 *   OS     what cpuidle asked for: /sys/devices/system/cpu/cpu<N>/cpuidle/
 *          state<K>/{time,usage} summed over every CPU that has them. Works on
 *          any driver (intel_idle, acpi_idle on AMD, ...) and without root; the
 *          state names come from the driver (POLL C1 C1E C3 C6 ... on Intel,
 *          POLL C1 C2 on most AMD EPYC with acpi_idle).
 *   pkg    what the package hardware actually reached: Intel's package
 *          C-state residency MSRs (C2 0x60D, C3 0x3F8, C6 0x3F9, C7 0x3FA,
 *          C8 0x630, C9 0x631, C10 0x632), counting at the TSC rate, divided by
 *          the TSC (MSR 0x10) over the same window. Only the MSRs this model
 *          answers are used (a server Xeon has C2/C3/C6 at most; client parts
 *          go to C10). Needs root + the msr module; AMD has no such MSRs, so
 *          there the pkg columns are simply absent.
 *
 * Percentages: OS state time / (window x CPUs); pkg residency / TSC delta,
 * averaged over the packages. wakeups_per_s = idle-state entries of all CPUs
 * per second (each entry ends in a wakeup).
 */
#ifndef GREENSQL_CSTATE_H
#define GREENSQL_CSTATE_H

#include <stdio.h>

#define CST_MAX_STATES 16
#define CST_MAX_PKG     8      /* package residency counters (C2..C10)      */

typedef struct {
    double t;                          /* CLOCK_MONOTONIC seconds          */
    double epoch;                      /* Unix seconds                     */
    double os_us[CST_MAX_STATES];      /* residency, us, summed over CPUs  */
    double os_usage;                   /* state entries, all states + CPUs */
    double pkg[CST_MAX_PKG];           /* residency counts, summed over packages */
    double tsc;                        /* TSC, summed over packages        */
} cst_snap;

/* Probe once. Returns how many OS states were found (0: no cpuidle here). */
int  cst_init(void);
int  cst_os_count(void);
int  cst_pkg_count(void);
int  cst_ncpus(void);
const char *cst_os_name(int i);        /* e.g. "C1E"                       */
const char *cst_pkg_name(int i);       /* e.g. "c6"                        */

/* Full snapshot (OS sysfs + package MSRs), or package MSRs only (cheap
 * enough for a 100 ms trace; the OS view reads ~2 files per CPU per state). */
void cst_snapshot(cst_snap *s);
void cst_snapshot_pkg(cst_snap *s);

/* CSV pieces, each with its leading comma:
 *   cst_header_os  ",wakeups_per_s,cst_POLL_pct,cst_C1_pct,..."
 *   cst_header_pkg ",pkg_c2_pct,pkg_c3_pct,..."
 *   cst_write_os / cst_write_pkg the matching values for the window a -> b
 *   (blank cells when unknown). */
int  cst_header_os(char *buf, size_t len);
int  cst_header_pkg(char *buf, size_t len);
void cst_write_os(FILE *f, const cst_snap *a, const cst_snap *b);
void cst_write_pkg(FILE *f, const cst_snap *a, const cst_snap *b);

#endif
