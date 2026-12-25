/* m2jump CPU...: what the number of targets per indirect jump costs on a core, for the 2.3 case jump (Astra round 4,
 * 2026-12-25). Not part of the miner. tools/phone-perf.sh mode "jump" builds and runs it as root (own counters).
 *
 * The S8 M2 default's case jump has 22 targets: 6 plain cases (12.5% each) and 8 round counts each for cases 0x14 and
 * 0x18 (1.5625% each). Samsung's paper on the Exynos M1-M6 front ends says their indirect predictor holds at most 16
 * targets per branch. Here the same code runs every time, only the stream of jump targets changes: N targets per jump,
 * 6 of them at 12.5% and the other 25% spread as evenly as possible over N - 6 (N = 8: all 8 at 12.5%).
 *
 * Shape as in the miner's threaded dispatch: two lanes, each with 8 jump sites (one per case). Lane A's 32 bodies are
 * identical (48 instructions: a 24-step chain of dependent adds / eors and 24 independent ones), each ends with a
 * direct branch to its case's site: bodies 0-5 to sites 0-5, the others alternately to sites 6 and 7 (the round-count
 * entries of 0x14 / 0x18). A site reads the next target index only once the chain is done (its address depends on the
 * chain, as the real index depends on the round's result) and jumps through a table into lane B's bodies, whose sites
 * jump back into lane A. So every dispatch runs the same instructions; only how many targets each jump sees differs.
 * Output per N: cycles, branch misses and instructions per dispatch (counters of this thread), several rounds in
 * alternating order. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#if !defined(__aarch64__)
int main(void) { puts("m2jump: AArch64 only"); return 1; }
#else
void mj_run(const uint8_t *idx, uint64_t n, const void *const *tabA, const void *const *tabB);

__asm__(
"	.text\n"
"	.macro MJ_FILL r\n"
"	.rept 12\n"
"	add \\r, \\r, x14\n"
"	add x10, x10, #1\n"
"	eor \\r, \\r, x15\n"
"	add x11, x11, #3\n"
"	.endr\n"
"	.endm\n"
/* site: the next index once the chain is done (bic gives 0 but depends on it), then the table jump */
"	.macro MJ_SITE r, tab\n"
"	bic x7, \\r, \\r\n"
"	ldrb w3, [x0, x7]\n"
"	add x0, x0, #1\n"
"	subs x1, x1, #1\n"
"	b.eq mj_done\n"
"	ldr x4, [\\tab, x3, lsl #3]\n"
"	br x4\n"
"	.endm\n"
"	.macro MJ_BODY lane, r, k\n"
"	.global mj\\lane\\()_body_\\k\n"
"mj\\lane\\()_body_\\k:\n"
"	MJ_FILL \\r\n"
"	.if \\k < 6\n"
"	b mj\\lane\\()_site_\\k\n"
"	.elseif (\\k & 1)\n"
"	b mj\\lane\\()_site_7\n"
"	.else\n"
"	b mj\\lane\\()_site_6\n"
"	.endif\n"
"	.endm\n"
"	.p2align 6\n"
"	.global mj_run\n"
"	.type mj_run, %function\n"
"mj_run:\n"
"	stp x29, x30, [sp, #-16]!\n"
"	mov x29, sp\n"
"	mov x8, x2\n"                 /* lane A's body table (lane B's sites jump there) */
"	mov x9, x3\n"                 /* lane B's body table (lane A's sites jump there) */
"	mov x5, #1\n"
"	mov x6, #2\n"
"	mov x14, #0x9e37\n"
"	mov x15, #0x7f4a\n"
"	ldrb w3, [x0], #1\n"
"	sub x1, x1, #1\n"
"	ldr x4, [x8, x3, lsl #3]\n"
"	br x4\n"
"mj_done:\n"
"	add x0, x5, x6\n"
"	ldp x29, x30, [sp], #16\n"
"	ret\n"
"	.p2align 6\n"
"	.irp k, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31\n"
"	MJ_BODY a, x5, \\k\n"
"	.endr\n"
"	.irp s, 0,1,2,3,4,5,6,7\n"
"mja_site_\\s:\n"
"	MJ_SITE x5, x9\n"
"	.endr\n"
"	.p2align 6\n"
"	.irp k, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31\n"
"	MJ_BODY b, x6, \\k\n"
"	.endr\n"
"	.irp s, 0,1,2,3,4,5,6,7\n"
"mjb_site_\\s:\n"
"	MJ_SITE x6, x8\n"
"	.endr\n"
"	.purgem MJ_FILL\n"
"	.purgem MJ_SITE\n"
"	.purgem MJ_BODY\n"
);

#define MJ_B(l, k) extern char mj##l##_body_##k[];
#define MJ_B32(l) MJ_B(l,0) MJ_B(l,1) MJ_B(l,2) MJ_B(l,3) MJ_B(l,4) MJ_B(l,5) MJ_B(l,6) MJ_B(l,7) MJ_B(l,8) MJ_B(l,9) \
	MJ_B(l,10) MJ_B(l,11) MJ_B(l,12) MJ_B(l,13) MJ_B(l,14) MJ_B(l,15) MJ_B(l,16) MJ_B(l,17) MJ_B(l,18) MJ_B(l,19) MJ_B(l,20) \
	MJ_B(l,21) MJ_B(l,22) MJ_B(l,23) MJ_B(l,24) MJ_B(l,25) MJ_B(l,26) MJ_B(l,27) MJ_B(l,28) MJ_B(l,29) MJ_B(l,30) MJ_B(l,31)
MJ_B32(a)
MJ_B32(b)
#define MJ_T(l) { mj##l##_body_0, mj##l##_body_1, mj##l##_body_2, mj##l##_body_3, mj##l##_body_4, mj##l##_body_5, mj##l##_body_6, \
	mj##l##_body_7, mj##l##_body_8, mj##l##_body_9, mj##l##_body_10, mj##l##_body_11, mj##l##_body_12, mj##l##_body_13, \
	mj##l##_body_14, mj##l##_body_15, mj##l##_body_16, mj##l##_body_17, mj##l##_body_18, mj##l##_body_19, mj##l##_body_20, \
	mj##l##_body_21, mj##l##_body_22, mj##l##_body_23, mj##l##_body_24, mj##l##_body_25, mj##l##_body_26, mj##l##_body_27, \
	mj##l##_body_28, mj##l##_body_29, mj##l##_body_30, mj##l##_body_31 }

#ifndef MJ_LEN
#define MJ_LEN (1 << 20)
#define MJ_CALLS 12
#define MJ_ROUNDS 6
#endif
enum { LEN = MJ_LEN, CALLS = MJ_CALLS, ROUNDS = MJ_ROUNDS };
static const int NS[] = { 8, 14, 16, 17, 18, 22, 32 };
#define NN ((int)(sizeof(NS) / sizeof(NS[0])))
static int fd[3] = { -1, -1, -1 };

static int counter(uint32_t type, uint64_t config, int group)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, group, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e9 + t.tv_nsec; }

/* the stream for N targets: 256 slots, targets 0-5 get 32 each (12.5%), the other 64 slots go to targets 6..N-1 */
static void stream(uint8_t *s, int n, uint64_t seed)
{
	uint8_t map[256]; int at = 0;
	for (int t = 0; t < 6; t++) for (int i = 0; i < 32; i++) map[at++] = (uint8_t)t;
	const int r = n - 6, q = 64 / r, extra = 64 % r;
	for (int t = 0; t < r; t++) for (int i = 0; i < q + (t < extra); i++) map[at++] = (uint8_t)(6 + t);
	for (int i = 0; i < LEN; i++) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; s[i] = map[(seed >> 24) & 255]; }
}

int main(int argc, char **argv)
{
	static const void *const tabA[32] = MJ_T(a), *const tabB[32] = MJ_T(b);
	uint8_t *s[NN];
	for (int j = 0; j < NN; j++) { s[j] = (uint8_t *)malloc(LEN); if (!s[j]) return 1; stream(s[j], NS[j], 0x2545f4914f6cdd1dull + (uint64_t)j); }
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 3; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES, -1);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS, -1);
		fd[2] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES, -1);
		printf("m2jump cpu%d: counters %s; %d dispatches per measurement, %d rounds, N in alternating order\n", cpu,
			fd[0] >= 0 ? "on" : "OFF (time only)", CALLS * (LEN - 1), ROUNDS);
		double cyc[NN][ROUNDS], mis[NN][ROUNDS], ins[NN][ROUNDS], ns[NN][ROUNDS];
		for (int j = 0; j < NN; j++) mj_run(s[j], LEN, tabA, tabB);   /* warm up */
		for (int r = 0; r < ROUNDS; r++)
			for (int jj = 0; jj < NN; jj++) {
				const int j = (r & 1) ? NN - 1 - jj : jj;
				const uint64_t c0 = rd(fd[0]), i0 = rd(fd[1]), m0 = rd(fd[2]); const double t0 = now();
				for (int c = 0; c < CALLS; c++) mj_run(s[j], LEN, tabA, tabB);
				const double t1 = now(); const uint64_t c1 = rd(fd[0]), i1 = rd(fd[1]), m1 = rd(fd[2]);
				const double d = (double)CALLS * (LEN - 1);
				cyc[j][r] = (c1 - c0) / d; ins[j][r] = (i1 - i0) / d; mis[j][r] = (m1 - m0) / d; ns[j][r] = (t1 - t0) / d;
			}
		const int j22 = 5;
		double base = 0; for (int r = 0; r < ROUNDS; r++) base += cyc[j22][r] / ROUNDS;
		for (int j = 0; j < NN; j++) {
			double mc = 0, mm = 0, mi = 0, mn = 0, lo = 1e30, hi = 0;
			for (int r = 0; r < ROUNDS; r++) { mc += cyc[j][r] / ROUNDS; mm += mis[j][r] / ROUNDS; mi += ins[j][r] / ROUNDS; mn += ns[j][r] / ROUNDS; if (cyc[j][r] < lo) lo = cyc[j][r]; if (cyc[j][r] > hi) hi = cyc[j][r]; }
			printf("m2jump cpu%d N=%2d: %7.2f cycles per dispatch (%.2f-%.2f, %+.2f vs N=22), %.3f branch misses, %.2f instructions, %.2f ns\n",
				cpu, NS[j], mc, lo, hi, mc - base, mm, mi, mn);
		}
		if (argc <= 1) break;
	}
	return 0;
}
#endif
