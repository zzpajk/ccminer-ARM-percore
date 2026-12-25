/* m2jump4 CPU...: does the case jump's target load still matter when the two lanes overlap? (Astra round 5,
 * 2026-12-25). Not part of the miner. tools/phone-perf.sh mode "jump" with sels COMMIT:m2jump4 builds and runs it as
 * root on each listed cpu.
 *
 * Same shape as tests/m2jump.c (two lanes x 8 jump sites, 32 bodies per lane: a 24-step dependent chain + 24
 * independent ops, a direct branch to the body's site, then the jump into the other lane), but every body starts on a
 * 256-byte boundary in all four variants, and the site comes in four forms:
 *   A  index from the CURRENT lane's chain (the one just run), target from a table load  (= m2jump)
 *   B  index from the OTHER lane's chain (finished one body earlier), target from a table load  (= the miner: lane B's
 *      jump uses B's previous accumulator, verus_clhash_portable.cpp VERUS_TH_NEXT)
 *   C  index from the current lane's chain, target = body 0 + 256 * index (no table load)
 *   D  index from the other lane's chain, target = body 0 + 256 * index (no table load)
 * B against D is the decisive pair: what removing the target load still saves when the lanes overlap.
 * Two target streams: "22" = the S8 M2 default's case jump (6 targets at 12.5%, 16 at 1.5625%), "fixed" = always the
 * same target (no mispredicts), so (cycles 22 - cycles fixed) / (misses 22 - misses fixed) is the cost of a miss.
 * Output per variant and stream: cycles, branch misses and instructions per dispatch. */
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
int main(void) { puts("m2jump4: AArch64 only"); return 1; }
#else
void mj4_run_a(const uint8_t *idx, uint64_t n, const void *const *tabA, const void *const *tabB);
void mj4_run_b(const uint8_t *idx, uint64_t n, const void *const *tabA, const void *const *tabB);
void mj4_run_c(const uint8_t *idx, uint64_t n, const void *const *tabA, const void *const *tabB);
void mj4_run_d(const uint8_t *idx, uint64_t n, const void *const *tabA, const void *const *tabB);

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
/* the jump: x3 = next index; table (x8 / x9 = tables) or arithmetic (x8 / x9 = the lane's body 0) */
"	.macro MJ_JUMP arith, base\n"
"	.if \\arith\n"
"	add x4, \\base, x3, lsl #8\n"
"	.else\n"
"	ldr x4, [\\base, x3, lsl #3]\n"
"	.endif\n"
"	br x4\n"
"	.endm\n"
/* site: the next index once the dependency register is done (bic gives 0 but depends on it), then the jump */
"	.macro MJ_SITE v, dep, arith, base\n"
"	bic x7, \\dep, \\dep\n"
"	ldrb w3, [x0, x7]\n"
"	add x0, x0, #1\n"
"	subs x1, x1, #1\n"
"	b.eq mj4\\v\\()_done\n"
"	MJ_JUMP \\arith, \\base\n"
"	.endm\n"
"	.macro MJ_BODY v, lane, r, k\n"
"	.p2align 8\n"
"	.global mj4\\v\\()\\lane\\()_body_\\k\n"
"mj4\\v\\()\\lane\\()_body_\\k:\n"
"	MJ_FILL \\r\n"
"	.if \\k < 6\n"
"	b mj4\\v\\()\\lane\\()_site_\\k\n"
"	.elseif (\\k & 1)\n"
"	b mj4\\v\\()\\lane\\()_site_7\n"
"	.else\n"
"	b mj4\\v\\()\\lane\\()_site_6\n"
"	.endif\n"
"	.endm\n"
/* one variant: v = name, xdep = lane A sites depend on x5 (0) or x6 (1), arith = 0 table / 1 arithmetic */
"	.macro MJ_VARIANT v, xdep, arith\n"
"	.p2align 8\n"
"	.global mj4_run_\\v\n"
"	.type mj4_run_\\v, %function\n"
"mj4_run_\\v:\n"
"	stp x29, x30, [sp, #-16]!\n"
"	mov x29, sp\n"
"	.if \\arith\n"
"	adr x8, mj4\\v\\()a_body_0\n"
"	adr x9, mj4\\v\\()b_body_0\n"
"	.else\n"
"	mov x8, x2\n"
"	mov x9, x3\n"
"	.endif\n"
"	mov x5, #1\n"
"	mov x6, #2\n"
"	mov x14, #0x9e37\n"
"	mov x15, #0x7f4a\n"
"	ldrb w3, [x0], #1\n"
"	sub x1, x1, #1\n"
"	MJ_JUMP \\arith, x8\n"
"mj4\\v\\()_done:\n"
"	add x0, x5, x6\n"
"	ldp x29, x30, [sp], #16\n"
"	ret\n"
"	.irp k, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31\n"
"	MJ_BODY \\v, a, x5, \\k\n"
"	.endr\n"
"	.p2align 8\n"
"	.irp s, 0,1,2,3,4,5,6,7\n"
"mj4\\v\\()a_site_\\s:\n"
"	.if \\xdep\n"
"	MJ_SITE \\v, x6, \\arith, x9\n"
"	.else\n"
"	MJ_SITE \\v, x5, \\arith, x9\n"
"	.endif\n"
"	.endr\n"
"	.irp k, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31\n"
"	MJ_BODY \\v, b, x6, \\k\n"
"	.endr\n"
"	.p2align 8\n"
"	.irp s, 0,1,2,3,4,5,6,7\n"
"mj4\\v\\()b_site_\\s:\n"
"	.if \\xdep\n"
"	MJ_SITE \\v, x5, \\arith, x8\n"
"	.else\n"
"	MJ_SITE \\v, x6, \\arith, x8\n"
"	.endif\n"
"	.endr\n"
"	.endm\n"
"	MJ_VARIANT a, 0, 0\n"
"	MJ_VARIANT b, 1, 0\n"
"	MJ_VARIANT c, 0, 1\n"
"	MJ_VARIANT d, 1, 1\n"
"	.purgem MJ_FILL\n"
"	.purgem MJ_JUMP\n"
"	.purgem MJ_SITE\n"
"	.purgem MJ_BODY\n"
"	.purgem MJ_VARIANT\n"
);

#define MJ_B(v, l, k) extern char mj4##v##l##_body_##k[];
#define MJ_B32(v, l) MJ_B(v,l,0) MJ_B(v,l,1) MJ_B(v,l,2) MJ_B(v,l,3) MJ_B(v,l,4) MJ_B(v,l,5) MJ_B(v,l,6) MJ_B(v,l,7) \
	MJ_B(v,l,8) MJ_B(v,l,9) MJ_B(v,l,10) MJ_B(v,l,11) MJ_B(v,l,12) MJ_B(v,l,13) MJ_B(v,l,14) MJ_B(v,l,15) MJ_B(v,l,16) \
	MJ_B(v,l,17) MJ_B(v,l,18) MJ_B(v,l,19) MJ_B(v,l,20) MJ_B(v,l,21) MJ_B(v,l,22) MJ_B(v,l,23) MJ_B(v,l,24) MJ_B(v,l,25) \
	MJ_B(v,l,26) MJ_B(v,l,27) MJ_B(v,l,28) MJ_B(v,l,29) MJ_B(v,l,30) MJ_B(v,l,31)
MJ_B32(a, a) MJ_B32(a, b) MJ_B32(b, a) MJ_B32(b, b) MJ_B32(c, a) MJ_B32(c, b) MJ_B32(d, a) MJ_B32(d, b)
#define MJ_T(v, l) { mj4##v##l##_body_0, mj4##v##l##_body_1, mj4##v##l##_body_2, mj4##v##l##_body_3, mj4##v##l##_body_4, \
	mj4##v##l##_body_5, mj4##v##l##_body_6, mj4##v##l##_body_7, mj4##v##l##_body_8, mj4##v##l##_body_9, mj4##v##l##_body_10, \
	mj4##v##l##_body_11, mj4##v##l##_body_12, mj4##v##l##_body_13, mj4##v##l##_body_14, mj4##v##l##_body_15, \
	mj4##v##l##_body_16, mj4##v##l##_body_17, mj4##v##l##_body_18, mj4##v##l##_body_19, mj4##v##l##_body_20, \
	mj4##v##l##_body_21, mj4##v##l##_body_22, mj4##v##l##_body_23, mj4##v##l##_body_24, mj4##v##l##_body_25, \
	mj4##v##l##_body_26, mj4##v##l##_body_27, mj4##v##l##_body_28, mj4##v##l##_body_29, mj4##v##l##_body_30, mj4##v##l##_body_31 }

#ifndef MJ_LEN
#define MJ_LEN (1 << 20)
#define MJ_CALLS 12
#define MJ_ROUNDS 6
#endif
enum { LEN = MJ_LEN, CALLS = MJ_CALLS, ROUNDS = MJ_ROUNDS, NV = 4, NS = 2 };
typedef void (*runf)(const uint8_t *, uint64_t, const void *const *, const void *const *);
static const runf RUN[NV] = { mj4_run_a, mj4_run_b, mj4_run_c, mj4_run_d };
static const char *const VNAME[NV] = { "A current lane, table", "B other lane,   table", "C current lane, arith", "D other lane,   arith" };
static const char *const SNAME[NS] = { "22", "fixed" };
static int fd[3] = { -1, -1, -1 };

static int counter(uint32_t type, uint64_t config, int group)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, group, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e9 + t.tv_nsec; }

/* 22 targets: 256 slots, targets 0-5 get 32 each (12.5%), targets 6-21 get 4 each (1.5625%); fixed: always target 0 */
static void stream(uint8_t *s, int fixed, uint64_t seed)
{
	uint8_t map[256]; int at = 0;
	for (int t = 0; t < 6; t++) for (int i = 0; i < 32; i++) map[at++] = (uint8_t)t;
	for (int t = 6; t < 22; t++) for (int i = 0; i < 4; i++) map[at++] = (uint8_t)t;
	for (int i = 0; i < LEN; i++) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; s[i] = fixed ? 0 : map[(seed >> 24) & 255]; }
}

int main(int argc, char **argv)
{
	static const void *const tabs[NV][2][32] = { { MJ_T(a, a), MJ_T(a, b) }, { MJ_T(b, a), MJ_T(b, b) }, { MJ_T(c, a), MJ_T(c, b) }, { MJ_T(d, a), MJ_T(d, b) } };
	uint8_t *s[NS];
	for (int j = 0; j < NS; j++) { s[j] = (uint8_t *)malloc(LEN); if (!s[j]) return 1; stream(s[j], j, 0x2545f4914f6cdd1dull); }
	/* the arithmetic targets assume 256-byte body spacing: check it against the label addresses */
	for (int v = 0; v < NV; v++) for (int l = 0; l < 2; l++) for (int k = 0; k < 32; k++)
		if ((const char *)tabs[v][l][k] - (const char *)tabs[v][l][0] != 256 * k) { printf("m2jump4: body spacing is not 256 bytes (variant %d)\n", v); return 1; }
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 3; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES, -1);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS, -1);
		fd[2] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES, -1);
		printf("m2jump4 cpu%d: counters %s; %d dispatches per measurement, %d rounds, cells in alternating order\n", cpu,
			fd[0] >= 0 ? "on" : "OFF (time only)", CALLS * (LEN - 1), ROUNDS);
		double cyc[NV][NS][ROUNDS], mis[NV][NS][ROUNDS], ins[NV][NS][ROUNDS], ns[NV][NS][ROUNDS];
		for (int v = 0; v < NV; v++) for (int j = 0; j < NS; j++) RUN[v](s[j], LEN, tabs[v][0], tabs[v][1]);   /* warm up */
		for (int r = 0; r < ROUNDS; r++)
			for (int cc = 0; cc < NV * NS; cc++) {
				const int c = (r & 1) ? NV * NS - 1 - cc : cc, v = c / NS, j = c % NS;
				const uint64_t c0 = rd(fd[0]), i0 = rd(fd[1]), m0 = rd(fd[2]); const double t0 = now();
				for (int k = 0; k < CALLS; k++) RUN[v](s[j], LEN, tabs[v][0], tabs[v][1]);
				const double t1 = now(); const uint64_t c1 = rd(fd[0]), i1 = rd(fd[1]), m1 = rd(fd[2]);
				const double d = (double)CALLS * (LEN - 1);
				cyc[v][j][r] = (c1 - c0) / d; ins[v][j][r] = (i1 - i0) / d; mis[v][j][r] = (m1 - m0) / d; ns[v][j][r] = (t1 - t0) / d;
			}
		double mc[NV][NS], mm[NV][NS];
		for (int v = 0; v < NV; v++) for (int j = 0; j < NS; j++) {
			double mi = 0, mn = 0, lo = 1e30, hi = 0; mc[v][j] = mm[v][j] = 0;
			for (int r = 0; r < ROUNDS; r++) { mc[v][j] += cyc[v][j][r] / ROUNDS; mm[v][j] += mis[v][j][r] / ROUNDS; mi += ins[v][j][r] / ROUNDS; mn += ns[v][j][r] / ROUNDS;
				if (cyc[v][j][r] < lo) lo = cyc[v][j][r]; if (cyc[v][j][r] > hi) hi = cyc[v][j][r]; }
			printf("m2jump4 cpu%d %s, stream %-5s: %7.2f cycles per dispatch (%.2f-%.2f), %.3f branch misses, %.2f instructions, %.2f ns\n",
				cpu, VNAME[v], SNAME[j], mc[v][j], lo, hi, mm[v][j], mi, mn);
		}
		for (int v = 0; v < NV; v++) {
			const double dm = mm[v][0] - mm[v][1];
			printf("m2jump4 cpu%d %s: misses cost %.2f cycles per dispatch, %.2f cycles per miss\n", cpu, VNAME[v], mc[v][0] - mc[v][1], dm > 0.01 ? (mc[v][0] - mc[v][1]) / dm : 0.0);
		}
		printf("m2jump4 cpu%d SAVED BY NO TABLE LOAD (stream 22): current lane A-C %+.2f, other lane B-D %+.2f cycles per dispatch; lane overlap A-B %+.2f\n",
			cpu, mc[0][0] - mc[2][0], mc[1][0] - mc[3][0], mc[0][0] - mc[1][0]);
		if (argc <= 1) break;
	}
	return 0;
}
#endif
