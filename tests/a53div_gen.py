#!/usr/bin/env python3
"""Writes tests/a53div.c: does the Cortex-A53 keep issuing while an integer divide runs, and what would moving case
0x18's remainder one chain step later save (S8 max-effort pass, 2026-12-26)? Run: python3 tests/a53div_gen.py"""
import os

HEAD = r'''/* a53div CPU...: does the Cortex-A53 keep issuing independent instructions while an integer divide runs, and what
 * would computing case 0x18's remainder (MSUB) one chain step later save? (S8 max-effort pass, 2026-12-26; generated
 * by tests/a53div_gen.py.) Not part of the miner. tools/phone-perf.sh mode "jump" with sels COMMIT:a53div builds and
 * runs it as root on each listed cpu.
 *
 * Part 1, loops of one 64-bit SDIV each (random 64-bit dividend, random nonzero 32-bit divisor sign-extended, as case
 * 0x18 forms them). Per iteration:
 *   div0     sdiv, then msub at once
 *   nser16   sdiv, msub at once, then 16 independent NEON EORs
 *   novl16   sdiv, the 16 NEON EORs, then msub
 *   iser16   sdiv, msub at once, then 16 independent integer ADDs
 *   iovl16   sdiv, the 16 ADDs, then msub
 * If the divider holds issue until it is done, novl16 = nser16; if not, novl16 ~ max(divide, 16 cycles).
 *
 * Part 2, case 0x18 chains of 8 steps per visit, as clang 21 compiles the miner's rows-in-registers chains (rows in
 * v20 / v21, acc in v19, TBZ on one selector bit per step: bits 32-39 here). Every step exists twice (entered after a
 * divide arm, entered after a PMULL arm), in both forms, so both have the same branches:
 *   cur18    divide arm: eor, fmov, sdiv, msub, ins, eor into acc (the miner today)
 *   def18    a divide arm only starts its divide. The next step does the msub: a divide arm before its own sdiv (the
 *            divider is busy until then anyway), a PMULL arm after its pmull2, just before the sqrdmulh that reads acc;
 *            the visit's end after the last step. Remainders wait in w13 until a PMULL arm or the end folds them in.
 *   defb18   def18 with the msub first in a PMULL arm (job 0250 showed the divider holds issue: work after an sdiv overlaps
 *            only ~2 cycles of it, so the msub's chain to acc should start as soon as the divide is done)
 *   curc18   cur18 with the dividend from an integer load of the key word (next to the step's LDR Q) ^ the row's low word
 *            in x16 / x17, instead of EOR + FMOV from the vector
 *   defc18   defb18 with that integer dividend
 * Streams: pred (bits 32-39 = 01010101: divide, PMULL, ...), rand (random), alld (every step divides), allm (none).
 * All forms must return the same value for each stream (checked). Output per step: cycles, branch misses,
 * instructions; per divide: what each form saves against cur18. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

#if !defined(__aarch64__)
int main(void) { puts("a53div: AArch64 only"); return 1; }
#else
/* part 1: x0 = values (one per iteration), x1 = iterations; returns the xor of the remainders */
uint64_t dv_div0(const uint64_t *v, uint64_t n);
uint64_t dv_nser16(const uint64_t *v, uint64_t n);
uint64_t dv_novl16(const uint64_t *v, uint64_t n);
uint64_t dv_iser16(const uint64_t *v, uint64_t n);
uint64_t dv_iovl16(const uint64_t *v, uint64_t n);
/* part 2: x0 = selectors (one per visit), x1 = visits, x2 = key data (16 KB + 1 KB), x3 = rows (32 bytes) */
#define DV2(f) uint64_t dv_##f(const uint64_t *sel, uint64_t n, const void *key, const void *buf);
DV2(cur18) DV2(def18) DV2(defb18) DV2(curc18) DV2(defc18)

__asm__(
"	.text\n"
"	.arch_extension crypto\n"
'''

TAIL = r'''
);

#ifndef DV_N
#define DV_N 16384      /* visits / iterations per stream, run DV_CALLS times per measurement */
#define DV_CALLS 100
#define DV_ROUNDS 6
#endif
enum { N = DV_N, CALLS = DV_CALLS, ROUNDS = DV_ROUNDS, STEPS = 8, NS = 4 };
typedef uint64_t (*dv1)(const uint64_t *, uint64_t);
typedef uint64_t (*dv2)(const uint64_t *, uint64_t, const void *, const void *);
static const dv1 F1[] = { dv_div0, dv_nser16, dv_novl16, dv_iser16, dv_iovl16 };
static const char *const F1N[] = { "div0", "nser16", "novl16", "iser16", "iovl16" };
static const dv2 F2[] = { dv_cur18, dv_def18, dv_defb18, dv_curc18, dv_defc18 };
static const char *const F2N[] = { "cur18", "def18", "defb18", "curc18", "defc18" };
static const char *const SN[NS] = { "pred", "rand", "alld", "allm" };
static const double DIVS[NS] = { 4, 4, 8, 0 };   /* divides per visit (rand: 4 on average) */
#define NF1 ((int)(sizeof(F1) / sizeof(F1[0])))
#define NF2 ((int)(sizeof(F2) / sizeof(F2[0])))
static int fd[3] = { -1, -1, -1 };

static int counter(uint32_t type, uint64_t config)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }
static double mean(const double *x) { double s = 0; for (int r = 0; r < ROUNDS; r++) s += x[r]; return s / ROUNDS; }
static void span(const double *x, double *lo, double *hi) { *lo = 1e30; *hi = 0; for (int r = 0; r < ROUNDS; r++) { if (x[r] < *lo) *lo = x[r]; if (x[r] > *hi) *hi = x[r]; } }

int main(int argc, char **argv)
{
	uint64_t *sel[NS], *val; uint8_t *key, *buf;
	for (int j = 0; j < NS; j++) if (posix_memalign((void **)&sel[j], 64, N * 8)) return 1;
	if (posix_memalign((void **)&val, 64, N * 8) || posix_memalign((void **)&key, 64, 17 * 1024) || posix_memalign((void **)&buf, 64, 32)) return 1;
	uint64_t s = 0x9e3779b97f4a7c15ull;
#define XS (s ^= s << 13, s ^= s >> 7, s ^= s << 17, s)
	for (int i = 0; i < 17 * 1024; i++) key[i] = (uint8_t)(XS >> 32);
	for (int i = 0; i < 32; i++) buf[i] = (uint8_t)(XS >> 32);
	for (int i = 0; i < N; i++) {
		uint64_t v = XS; if ((uint32_t)v == 0) v |= 1;   /* the divisor (low 32 bits) is never 0, as in the miner */
		sel[1][i] = v;
		sel[0][i] = (v & ~(0xffull << 32)) | (0x55ull << 32);
		sel[2][i] = v | (0xffull << 32);
		sel[3][i] = v & ~(0xffull << 32);
		val[i] = XS;
	}
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 3; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS);
		fd[2] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES);
		printf("a53div cpu%d: counters %s; %d iterations / visits of %d steps per measurement, %d rounds, alternating order\n", cpu, fd[0] >= 0 ? "on" : "OFF", N * CALLS, STEPS, ROUNDS);
		volatile uint64_t sink = 0;
		/* part 1 */
		double c1[NF1][ROUNDS], i1[NF1][ROUNDS]; uint64_t r1[NF1];
		for (int f = 0; f < NF1; f++) r1[f] = F1[f](val, N);
		for (int r = 0; r < ROUNDS; r++)
			for (int ff = 0; ff < NF1; ff++) {
				const int f = (r & 1) ? NF1 - 1 - ff : ff;
				const uint64_t a0 = rd(fd[0]), b0 = rd(fd[1]);
				for (int k = 0; k < CALLS; k++) sink ^= F1[f](val, N);
				const uint64_t a1 = rd(fd[0]), b1 = rd(fd[1]);
				c1[f][r] = (a1 - a0) / (double)(N * CALLS); i1[f][r] = (b1 - b0) / (double)(N * CALLS);
			}
		double m1[NF1];
		for (int f = 0; f < NF1; f++) {
			double lo, hi; m1[f] = mean(c1[f]); span(c1[f], &lo, &hi);
			printf("a53div cpu%d %-8s: %6.2f cycles per iteration (%.2f-%.2f), %.2f instructions%s\n", cpu, F1N[f], m1[f], lo, hi, mean(i1[f]),
				r1[f] != r1[0] ? "  RESULT DIFFERS" : "");
		}
		printf("a53div cpu%d DIVIDER: NEON work after the sdiv overlaps %.2f of 16 cycles (nser16 - novl16), integer %.2f (iser16 - iovl16); "
			"div0 %.2f cycles per divide with its msub\n", cpu, m1[1] - m1[2], m1[3] - m1[4], m1[0]);
		/* part 2 */
		double c2[NF2][NS][ROUNDS], i2[NF2][NS][ROUNDS], b2[NF2][NS][ROUNDS]; uint64_t r2[NF2][NS];
		for (int f = 0; f < NF2; f++) for (int j = 0; j < NS; j++) r2[f][j] = F2[f](sel[j], N, key, buf);
		for (int r = 0; r < ROUNDS; r++)
			for (int cc = 0; cc < NF2 * NS; cc++) {
				const int c = (r & 1) ? NF2 * NS - 1 - cc : cc, f = c % NF2, j = c / NF2;
				const uint64_t a0 = rd(fd[0]), b0 = rd(fd[1]), m0 = rd(fd[2]);
				for (int k = 0; k < CALLS; k++) sink ^= F2[f](sel[j], N, key, buf);
				const uint64_t a1 = rd(fd[0]), b1 = rd(fd[1]), mm1 = rd(fd[2]);
				const double d = (double)N * CALLS * STEPS;
				c2[f][j][r] = (a1 - a0) / d; i2[f][j][r] = (b1 - b0) / d; b2[f][j][r] = (mm1 - m0) / d;
			}
		for (int j = 0; j < NS; j++) {
			double m2[NF2];
			for (int f = 0; f < NF2; f++) {
				double lo, hi; m2[f] = mean(c2[f][j]); span(c2[f][j], &lo, &hi);
				printf("a53div cpu%d %-6s %s: %6.2f cycles per step (%.2f-%.2f), %.3f branch misses, %.2f instructions%s\n", cpu, F2N[f], SN[j],
					m2[f], lo, hi, mean(b2[f][j]), mean(i2[f][j]), r2[f][j] != r2[0][j] ? "  RESULT DIFFERS" : "");
			}
			for (int f = 1; f < NF2; f++) {
				if (DIVS[j] > 0)
					printf("a53div cpu%d %s: %s - cur18 %+.2f cycles per step = %+.2f per divide\n", cpu, SN[j], F2N[f], m2[f] - m2[0], (m2[f] - m2[0]) * STEPS / DIVS[j]);
				else
					printf("a53div cpu%d %s: %s - cur18 %+.2f cycles per step (no divides)\n", cpu, SN[j], F2N[f], m2[f] - m2[0]);
			}
		}
		if (argc <= 1) break;
	}
	return 0;
}
#endif
'''


def asm(lines):
    return ''.join('"\t%s\\n"\n' % l if not l.endswith(':') else '"%s\\n"\n' % l for l in lines)


def part1():
    out = []
    neon = ['eor v%d.16b, v%d.16b, v0.16b' % (r, r) for r in list(range(1, 8)) + list(range(16, 25))]
    ints = ['add x%d, x%d, #1' % (r, r) for r in list(range(2, 10)) * 2]
    bodies = {
        'div0': ['sdiv x14, x13, x16', 'msub x14, x14, x16, x13'],
        'nser16': ['sdiv x14, x13, x16', 'msub x14, x14, x16, x13'] + neon,
        'novl16': ['sdiv x14, x13, x16'] + neon + ['msub x14, x14, x16, x13'],
        'iser16': ['sdiv x14, x13, x16', 'msub x14, x14, x16, x13'] + ints,
        'iovl16': ['sdiv x14, x13, x16'] + ints + ['msub x14, x14, x16, x13'],
    }
    for name, body in bodies.items():
        out += ['.p2align 6', '.global dv_%s' % name, '.type dv_%s, %%function' % name, 'dv_%s:' % name,
                'mov x17, #0', 'movi v0.16b, #1']
        out += ['movi v%d.16b, #0' % r for r in list(range(1, 8)) + list(range(16, 25))]
        out += ['mov x%d, #0' % r for r in range(2, 10)]
        out += ['.p2align 6', 'dv_%s_loop:' % name,
                'ldr x13, [x0], #8', 'ror x16, x13, #17', 'sxtw x16, w16', 'orr x16, x16, #8']
        out += body
        out += ['eor x17, x17, x14', 'subs x1, x1, #1', 'b.ne dv_%s_loop' % name, 'mov x0, x17', 'ret']
    return out


FORMS2 = ('cur', 'def', 'defb', 'curc', 'defc')


def part2():
    out = []
    for form in FORMS2:
        dfr = form.startswith('def')          # remainder one step later
        early = form in ('defb', 'defc')     # ... and first in the next PMULL arm (not after its pmull2)
        gpr = form.endswith('c')             # dividend from an integer load of the key word ^ the row word in x16 / x17
        name = form + '18'
        out += ['.p2align 6', '.global dv_%s' % name, '.type dv_%s, %%function' % name, 'dv_%s:' % name,
                'movi v19.16b, #0', 'mov x12, #0', 'mov w13, #0',
                '.p2align 6', '%s_visit:' % form,
                'ldr x9, [x0], #8', 'add x12, x12, #1', 'and x10, x12, #15', 'add x4, x2, x10, lsl #10',
                'sxtw x15, w9', 'ldp q20, q21, [x3]']
        if gpr:
            out += ['ldr x16, [x3]', 'ldr x17, [x3, #16]']
        out += ['b %s_c0' % form]
        for k in range(8):
            rd, rm = ('v20', 'v21') if k & 1 else ('v21', 'v20')
            xr = 'x16' if k & 1 else 'x17'
            n = k + 1
            for st in ('c', 'p'):
                lab = '%s_%s%d' % (form, st, k)
                out += ['.p2align 4', lab + ':', 'ldr q22, [x4, #%d]' % (16 * k)]
                if gpr:
                    out += ['ldr x5, [x4, #%d]' % (16 * k)]
                out += ['tbz x9, #%d, %sm' % (32 + k, lab)]
                # divide arm
                dvd = (['eor x6, x5, %s' % xr] if gpr else ['eor v22.16b, v22.16b, %s.16b' % rd, 'fmov x6, d22'])
                if not dfr:
                    out += dvd + ['movi v23.2d, #0', 'sdiv x7, x6, x15', 'msub w6, w7, w15, w6', 'mov v23.s[0], w6',
                                  'eor v19.16b, v23.16b, v19.16b']
                elif st == 'c':
                    out += dvd + ['sdiv x7, x6, x15']
                else:
                    out += [x.replace('x6,', 'x10,', 1) for x in dvd] + ['msub w6, w7, w15, w6', 'eor w13, w13, w6',
                                                                       'mov x6, x10', 'sdiv x7, x6, x15']
                out += ['b %s_p%d' % (form, n)]
                # PMULL arm
                out += [lab + 'm:']
                if dfr and st == 'p' and early:
                    out += ['msub w6, w7, w15, w6', 'eor v22.16b, v22.16b, %s.16b' % rm, 'eor w13, w13, w6',
                            'dup v23.2d, v22.d[0]', 'movi v24.2d, #0', 'pmull2 v22.1q, v22.2d, v23.2d',
                            'mov v24.s[0], w13', 'eor v19.16b, v24.16b, v19.16b', 'mov w13, #0']
                else:
                    out += ['eor v22.16b, v22.16b, %s.16b' % rm, 'dup v23.2d, v22.d[0]', 'pmull2 v22.1q, v22.2d, v23.2d']
                    if dfr and st == 'p':
                        out += ['msub w6, w7, w15, w6', 'eor w13, w13, w6', 'movi v24.2d, #0', 'mov v24.s[0], w13',
                                'eor v19.16b, v24.16b, v19.16b', 'mov w13, #0']
                out += ['sqrdmulh v22.8h, v19.8h, v22.8h', 'eor v19.16b, v22.16b, v19.16b', 'b %s_c%d' % (form, n)]
        out += ['.p2align 4', '%s_c8:' % form, 'b %s_tail' % form, '%s_p8:' % form]
        if dfr:
            out += ['msub w6, w7, w15, w6', 'eor w13, w13, w6', 'movi v24.2d, #0', 'mov v24.s[0], w13',
                    'eor v19.16b, v24.16b, v19.16b', 'mov w13, #0']
        out += ['%s_tail:' % form, 'subs x1, x1, #1', 'b.ne %s_visit' % form, 'fmov x0, d19', 'eor x0, x0, x13', 'ret']
    return out


here = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(here, 'a53div.c'), 'w') as f:
    f.write(HEAD + asm(part1() + part2()) + TAIL)
