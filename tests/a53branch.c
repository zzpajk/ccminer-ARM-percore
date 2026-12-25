/* a53branch CPU...: what a mispredicted inner arm of cases 0x14 / 0x18 costs on the Cortex-A53, and what branch-free
 * arms would cost there instead (Astra round 5, 2026-12-25). Not part of the miner. tools/phone-perf.sh mode "jump"
 * with sels COMMIT:a53branch builds and runs it as root on each listed cpu.
 *
 * A "visit" is one case 0x14 or 0x18 round with 8 steps (the miner: 1-8, 4.5 on average; ~18 steps of each case per
 * hash). Each step loads its onekey and picks its arm with TBZ on one selector bit (bits 32-39 here; the miner: bit
 * 28 + rounds), as the A53's unrolled, round-count-specialised bodies do. Arms in the instruction mix of the source:
 *   0x14  PMULL arm: load buf, eor, ext, pmull, eor acc
 *         AES arm: load buf, key address from the visit's AES counter, 2 x LDP Q keys, 4 x (aese, aesmc, eor key),
 *         zip1 / zip2 (MIX2), 2 x eor into acc
 *   0x18  divide arm: load buf, eor, fmov, sdiv (64-bit dividend, the selector's low 32 bits sign-extended), msub, fmov,
 *         eor acc
 *         PMULL arm: load buf, eor, ext, pmull, mulhrs (smull, smull2, rshrn, rshrn2), eor acc
 * Streams, same data and divisors, each arm taken on exactly half the steps:
 *   pred  bits 32-39 = 01010101 in every visit (each TBZ always goes the same way: no mispredicts)
 *   rand  bits 32-39 random
 * Branch-free forms (bf) compute both arms every step and select with BSL (0x14: the AES counter by CINC; 0x18: the
 * remainder from one reciprocal per visit, UMULH + MSUB + one correction, as the M2's SMULH form shares its reciprocal).
 * Output per step: cycles, branch misses, instructions. The mispredict penalty is (rand - pred) / (misses rand - misses
 * pred) of the branchy form. Astra's stop rule: below 7 cycles, close the A53 inner-arm line. */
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
int main(void) { puts("a53branch: AArch64 only"); return 1; }
#else
/* x0 = selectors (one per visit), x1 = visits, x2 = key data (16 KB + 1 KB), x3 = buf (32 bytes); returns acc's low word */
#define AB_DECL(n) uint64_t ab_##n(const uint64_t *sel, uint64_t n, const void *key, const void *buf);
AB_DECL(br14) AB_DECL(bf14) AB_DECL(br18) AB_DECL(bf18) AB_DECL(empty)

__asm__(
"	.text\n"
"	.arch_extension crypto\n"
"	.macro AB_HEAD name\n"
"	.p2align 6\n"
"	.global ab_\\name\n"
"	.type ab_\\name, %function\n"
"ab_\\name:\n"
"	stp d8, d9, [sp, #-80]!\n"
"	stp d10, d11, [sp, #16]\n"
"	stp x19, x20, [sp, #32]\n"
"	stp x21, x22, [sp, #48]\n"
"	movi v31.16b, #0\n"
"	movi v0.16b, #0\n"
"	mov x12, #0\n"
"	.p2align 6\n"
"ab_\\name\\()_visit:\n"
"	ldr x9, [x0], #8\n"
"	add x12, x12, #1\n"
"	and x10, x12, #15\n"
"	add x4, x2, x10, lsl #10\n"
"	mov x11, #0\n"
"	.endm\n"
"	.macro AB_TAIL name\n"
"	subs x1, x1, #1\n"
"	b.ne ab_\\name\\()_visit\n"
"	fmov x0, d0\n"
"	ldp x21, x22, [sp, #48]\n"
"	ldp x19, x20, [sp, #32]\n"
"	ldp d10, d11, [sp, #16]\n"
"	ldp d8, d9, [sp], #80\n"
"	ret\n"
"	.endm\n"
/* case 0x14 arms; PMULL arm reads buf + 16 * (k & 1), the AES arm the other half */
"	.macro P14 k\n"
"	ldr q2, [x3, #(16 * (\\k & 1))]\n"
"	eor v2.16b, v1.16b, v2.16b\n"
"	ext v3.16b, v2.16b, v2.16b, #8\n"
"	pmull v3.1q, v2.1d, v3.1d\n"
"	.endm\n"
"	.macro A14 k\n"
"	ldr q2, [x3, #(16 - 16 * (\\k & 1))]\n"
"	add x10, x4, x11, lsl #6\n"
"	ldp q4, q5, [x10, #128]\n"
"	ldp q6, q7, [x10, #160]\n"
"	aese v1.16b, v31.16b\n"
"	aesmc v1.16b, v1.16b\n"
"	aese v2.16b, v31.16b\n"
"	aesmc v2.16b, v2.16b\n"
"	eor v1.16b, v1.16b, v4.16b\n"
"	eor v2.16b, v2.16b, v5.16b\n"
"	aese v1.16b, v31.16b\n"
"	aesmc v1.16b, v1.16b\n"
"	aese v2.16b, v31.16b\n"
"	aesmc v2.16b, v2.16b\n"
"	eor v1.16b, v1.16b, v6.16b\n"
"	eor v2.16b, v2.16b, v7.16b\n"
"	zip1 v8.4s, v1.4s, v2.4s\n"
"	zip2 v9.4s, v1.4s, v2.4s\n"
"	eor v8.16b, v8.16b, v9.16b\n"
"	.endm\n"
"	.macro BR14 k\n"
"	ldr q1, [x4, #(16 * \\k)]\n"
"	tbz x9, #(32 + \\k), 14\\k\\()0f\n"
"	P14 \\k\n"
"	eor v0.16b, v0.16b, v3.16b\n"
"	b 14\\k\\()1f\n"
"14\\k\\()0:\n"
"	A14 \\k\n"
"	add x11, x11, #1\n"
"	eor v0.16b, v0.16b, v8.16b\n"
"14\\k\\()1:\n"
"	.endm\n"
"	.macro BF14 k\n"
"	ldr q1, [x4, #(16 * \\k)]\n"
"	mov v10.16b, v1.16b\n"
"	A14 \\k\n"
"	mov v1.16b, v10.16b\n"
"	P14 \\k\n"
"	sbfx x13, x9, #(32 + \\k), #1\n"
"	tst x9, #(1 << (32 + \\k))\n"
"	cinc x11, x11, eq\n"
"	dup v10.2d, x13\n"
"	bsl v10.16b, v3.16b, v8.16b\n"
"	eor v0.16b, v0.16b, v10.16b\n"
"	.endm\n"
/* case 0x18 arms: divide arm reads buf + 16 * (k & 1), the PMULL arm the other half */
"	.macro D18 k\n"
"	ldr q2, [x3, #(16 * (\\k & 1))]\n"
"	eor v2.16b, v1.16b, v2.16b\n"
"	fmov x13, d2\n"
"	sdiv x14, x13, x15\n"
"	msub x14, x14, x15, x13\n"
"	fmov s3, w14\n"
"	.endm\n"
"	.macro M18 k\n"
"	ldr q2, [x3, #(16 - 16 * (\\k & 1))]\n"
"	eor v2.16b, v1.16b, v2.16b\n"
"	ext v4.16b, v2.16b, v2.16b, #8\n"
"	pmull v4.1q, v2.1d, v4.1d\n"
"	smull v5.4s, v0.4h, v4.4h\n"
"	smull2 v6.4s, v0.8h, v4.8h\n"
"	rshrn v5.4h, v5.4s, #15\n"
"	rshrn2 v5.8h, v6.4s, #15\n"
"	.endm\n"
"	.macro BR18 k\n"
"	ldr q1, [x4, #(16 * \\k)]\n"
"	tbz x9, #(32 + \\k), 18\\k\\()0f\n"
"	D18 \\k\n"
"	eor v0.16b, v0.16b, v3.16b\n"
"	b 18\\k\\()1f\n"
"18\\k\\()0:\n"
"	M18 \\k\n"
"	eor v0.16b, v0.16b, v5.16b\n"
"18\\k\\()1:\n"
"	.endm\n"
/* branch-free remainder: x16 = reciprocal of |divisor| (x17), once per visit */
"	.macro BF18 k\n"
"	ldr q1, [x4, #(16 * \\k)]\n"
"	ldr q2, [x3, #(16 * (\\k & 1))]\n"
"	eor v2.16b, v1.16b, v2.16b\n"
"	fmov x13, d2\n"
"	cmp x13, #0\n"
"	cneg x14, x13, lt\n"
"	umulh x20, x14, x16\n"
"	msub x21, x20, x17, x14\n"
"	sub x22, x21, x17\n"
"	cmp x21, x17\n"
"	csel x21, x22, x21, hs\n"
"	cmp x13, #0\n"
"	cneg x21, x21, lt\n"
"	fmov s3, w21\n"
"	M18 \\k\n"
"	sbfx x13, x9, #(32 + \\k), #1\n"
"	dup v10.2d, x13\n"
"	bsl v10.16b, v3.16b, v5.16b\n"
"	eor v0.16b, v0.16b, v10.16b\n"
"	.endm\n"
"	AB_HEAD empty\n"
"	AB_TAIL empty\n"
"	AB_HEAD br14\n"
"	.irp k, 0,1,2,3,4,5,6,7\n"
"	BR14 \\k\n"
"	.endr\n"
"	AB_TAIL br14\n"
"	AB_HEAD bf14\n"
"	.irp k, 0,1,2,3,4,5,6,7\n"
"	BF14 \\k\n"
"	.endr\n"
"	AB_TAIL bf14\n"
"	AB_HEAD br18\n"
"	sxtw x15, w9\n"
"	.irp k, 0,1,2,3,4,5,6,7\n"
"	BR18 \\k\n"
"	.endr\n"
"	AB_TAIL br18\n"
"	AB_HEAD bf18\n"
"	sxtw x15, w9\n"
"	cmp x15, #0\n"
"	cneg x17, x15, lt\n"
"	mov x16, #-1\n"
"	udiv x16, x16, x17\n"
"	.irp k, 0,1,2,3,4,5,6,7\n"
"	BF18 \\k\n"
"	.endr\n"
"	AB_TAIL bf18\n"
"	.purgem AB_HEAD\n"
"	.purgem AB_TAIL\n"
"	.purgem P14\n"
"	.purgem A14\n"
"	.purgem BR14\n"
"	.purgem BF14\n"
"	.purgem D18\n"
"	.purgem M18\n"
"	.purgem BR18\n"
"	.purgem BF18\n"
);

#ifndef AB_N
#define AB_N 16384      /* visits per stream (128 KB of selectors), run AB_CALLS times per measurement */
#define AB_CALLS 100
#define AB_ROUNDS 6
#endif
enum { N = AB_N, CALLS = AB_CALLS, ROUNDS = AB_ROUNDS, STEPS = 8 };
typedef uint64_t (*abf)(const uint64_t *, uint64_t, const void *, const void *);
static const abf F[] = { ab_empty, ab_br14, ab_bf14, ab_br18, ab_bf18 };
static const char *const FN[] = { "empty", "0x14 branchy", "0x14 branch-free", "0x18 branchy", "0x18 branch-free" };
#define NF ((int)(sizeof(F) / sizeof(F[0])))
static int fd[3] = { -1, -1, -1 };

static int counter(uint32_t type, uint64_t config)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }

int main(int argc, char **argv)
{
	uint64_t *sel[2]; uint8_t *key, *buf;
	if (posix_memalign((void **)&sel[0], 64, N * 8) || posix_memalign((void **)&sel[1], 64, N * 8)
		|| posix_memalign((void **)&key, 64, 17 * 1024) || posix_memalign((void **)&buf, 64, 32)) return 1;
	uint64_t s = 0x9e3779b97f4a7c15ull;
#define XS (s ^= s << 13, s ^= s >> 7, s ^= s << 17, s)
	for (int i = 0; i < 17 * 1024; i++) key[i] = (uint8_t)(XS >> 32);
	for (int i = 0; i < 32; i++) buf[i] = (uint8_t)(XS >> 32);
	for (int i = 0; i < N; i++) {
		uint64_t v = XS; if ((uint32_t)v == 0) v |= 1;   /* the divisor (low 32 bits) is never 0, as in the miner */
		sel[1][i] = v;                                            /* rand */
		sel[0][i] = (v & ~(0xffull << 32)) | (0x55ull << 32);     /* pred: same divisors, bits 32-39 fixed */
	}
	static const char *const SN[2] = { "pred", "rand" };
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 3; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS);
		fd[2] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES);
		printf("a53branch cpu%d: counters %s; %d visits of %d steps per measurement, %d rounds, alternating order\n", cpu, fd[0] >= 0 ? "on" : "OFF", N * CALLS, STEPS, ROUNDS);
		double cyc[NF][2][ROUNDS], ins[NF][2][ROUNDS], mis[NF][2][ROUNDS]; volatile uint64_t sink = 0;
		for (int f = 0; f < NF; f++) for (int j = 0; j < 2; j++) sink ^= F[f](sel[j], N, key, buf);   /* warm up */
		for (int r = 0; r < ROUNDS; r++)
			for (int cc = 0; cc < NF * 2; cc++) {
				const int c = (r & 1) ? NF * 2 - 1 - cc : cc, f = c / 2, j = c % 2;
				const uint64_t c0 = rd(fd[0]), i0 = rd(fd[1]), m0 = rd(fd[2]);
				for (int k = 0; k < CALLS; k++) sink ^= F[f](sel[j], N, key, buf);
				const uint64_t c1 = rd(fd[0]), i1 = rd(fd[1]), m1 = rd(fd[2]);
				const double d = (double)N * CALLS * STEPS;
				cyc[f][j][r] = (c1 - c0) / d; ins[f][j][r] = (i1 - i0) / d; mis[f][j][r] = (m1 - m0) / d;
			}
		double mc[NF][2], mm[NF][2];
		for (int f = 0; f < NF; f++) for (int j = 0; j < 2; j++) {
			double mi = 0, lo = 1e30, hi = 0; mc[f][j] = mm[f][j] = 0;
			for (int r = 0; r < ROUNDS; r++) { mc[f][j] += cyc[f][j][r] / ROUNDS; mm[f][j] += mis[f][j][r] / ROUNDS; mi += ins[f][j][r] / ROUNDS;
				if (cyc[f][j][r] < lo) lo = cyc[f][j][r]; if (cyc[f][j][r] > hi) hi = cyc[f][j][r]; }
			printf("a53branch cpu%d %-16s %s: %6.2f cycles per step (%.2f-%.2f), %.3f branch misses, %.2f instructions\n",
				cpu, FN[f], SN[j], mc[f][j], lo, hi, mm[f][j], mi);
		}
		for (int f = 1; f < NF; f += 2) {
			const double dm = mm[f][1] - mm[f][0], pen = dm > 0.01 ? (mc[f][1] - mc[f][0]) / dm : 0;
			printf("a53branch cpu%d %s: MISPREDICT PENALTY %.2f cycles (%.3f extra misses per step cost %.2f cycles); branch-free vs branchy (rand) %+.2f cycles per step, %+.0f per hash at 18 steps\n",
				cpu, f == 1 ? "0x14" : "0x18", pen, dm, mc[f][1] - mc[f][0], mc[f + 1][1] - mc[f][1], 18 * (mc[f + 1][1] - mc[f][1]));
		}
		if (argc <= 1) break;
	}
	return 0;
}
#endif
