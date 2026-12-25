/* a53restore CPU...: how fast can the Cortex-A53 restore the 64 key positions a 2.3 hash changed? (Astra round 5,
 * 2026-12-25). Not part of the miner. tools/phone-perf.sh mode "jump" with sels COMMIT:a53restore builds and runs it
 * as root on each listed cpu.
 *
 * The miner's A53 restore (verus_fixkey_pristine_b4, or the dropped j32 aid) copies 64 16-byte key positions from the
 * pristine key back into the working key: 128 16-byte accesses at scattered positions, ~290 cycles per hash in perf
 * record (s8-e22501 0222). Here the same work runs alone, with hot buffers (8 KB key + 8 KB pristine, 64-byte aligned)
 * and the same scattered positions for every variant: 16 journals of 32 rounds x two 32-bit positions (0..511,
 * uniform), cycled through, so the journals stay in L1 as the hash's own journal does (4 KB; a first version with 1 MB of
 * journals streamed them from memory, ~250 cycles per restore for the journal reads alone). Every variant reads its positions from the journal with LDP W (32 per restore):
 *   idx      the 32 journal LDPs only
 *   load     + 64 LDR Q [pristine, idx, lsl #4] into 16 rotating registers (independent destinations, no stores)
 *   store    + 64 STR Q [key, idx, lsl #4] from 16 registers that are ready (no loads)
 *   bN       the complete restore, N positions per batch: N/2 LDP, N LDR Q, then N STR Q (b8 = the j32 aid's order);
 *            b12 = five batches of 12 and one of 4
 *   empty    the loop alone (subtracted from every other line)
 * Output per variant: cycles, instructions and L1 data refills per restore. Astra's stop rule: if the fastest complete
 * restore needs more than 235 cycles, close the restore line. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#if !defined(__aarch64__)
int main(void) { puts("a53restore: AArch64 only"); return 1; }
#else
/* every function: x0 = journals, x1 = number of restores, x2 = key, x3 = pristine; journal j = x0 + 256 * (i & 15) */
#define RS_DECL(n) uint64_t rs_##n(const uint32_t *j, uint64_t n, void *key, const void *pristine);
RS_DECL(empty) RS_DECL(idx) RS_DECL(load) RS_DECL(store) RS_DECL(b1) RS_DECL(b2) RS_DECL(b4) RS_DECL(b8) RS_DECL(b12) RS_DECL(b16)

__asm__(
"	.text\n"
/* loop frame: x4 = restore count, x5 = journal pointer, x6 = end of the journals */
"	.macro RS_HEAD name\n"
"	.p2align 6\n"
"	.global rs_\\name\n"
"	.type rs_\\name, %function\n"
"rs_\\name:\n"
"	stp d8, d9, [sp, #-112]!\n"
"	stp d10, d11, [sp, #16]\n"
"	stp d12, d13, [sp, #32]\n"
"	stp d14, d15, [sp, #48]\n"
"	stp x19, x20, [sp, #64]\n"
"	stp x21, x22, [sp, #80]\n"
"	str x23, [sp, #96]\n"
"	mov x4, x1\n"
"	mov x5, x0\n"
"	add x6, x0, #(16 * 256)\n"
"	.p2align 6\n"
"1:\n"
"	.endm\n"
"	.macro RS_TAIL\n"
"	add x5, x5, #256\n"
"	cmp x5, x6\n"
"	csel x5, x0, x5, eq\n"
"	subs x4, x4, #1\n"
"	b.ne 1b\n"
"	ldr x23, [sp, #96]\n"
"	ldp x21, x22, [sp, #80]\n"
"	ldp x19, x20, [sp, #64]\n"
"	ldp d14, d15, [sp, #48]\n"
"	ldp d12, d13, [sp, #32]\n"
"	ldp d10, d11, [sp, #16]\n"
"	ldp d8, d9, [sp], #112\n"
"	mov x0, x1\n"
"	ret\n"
"	.endm\n"
/* index registers w7-w17 and w19-w23 (16), 32-bit positions are zero-extended by the LDP W */
"	RS_HEAD empty\n"
"	RS_TAIL\n"
"	RS_HEAD idx\n"
"	.irp o, 0,8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160,168,176,184,192,200,208,216,224,232,240,248\n"
"	ldp w7, w8, [x5, #\\o]\n"
"	.endr\n"
"	RS_TAIL\n"
/* load: per 16 positions 8 LDPs then 16 loads into q0-q15 (destinations never read) */
"	RS_HEAD load\n"
"	.irp o, 0,64,128,192\n"
"	ldp w7, w8, [x5, #(\\o)]\n"
"	ldp w9, w10, [x5, #(\\o + 8)]\n"
"	ldp w11, w12, [x5, #(\\o + 16)]\n"
"	ldp w13, w14, [x5, #(\\o + 24)]\n"
"	ldp w15, w16, [x5, #(\\o + 32)]\n"
"	ldp w17, w19, [x5, #(\\o + 40)]\n"
"	ldp w20, w21, [x5, #(\\o + 48)]\n"
"	ldp w22, w23, [x5, #(\\o + 56)]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	ldr q2, [x3, x9, lsl #4]\n"
"	ldr q3, [x3, x10, lsl #4]\n"
"	ldr q4, [x3, x11, lsl #4]\n"
"	ldr q5, [x3, x12, lsl #4]\n"
"	ldr q6, [x3, x13, lsl #4]\n"
"	ldr q7, [x3, x14, lsl #4]\n"
"	ldr q8, [x3, x15, lsl #4]\n"
"	ldr q9, [x3, x16, lsl #4]\n"
"	ldr q10, [x3, x17, lsl #4]\n"
"	ldr q11, [x3, x19, lsl #4]\n"
"	ldr q12, [x3, x20, lsl #4]\n"
"	ldr q13, [x3, x21, lsl #4]\n"
"	ldr q14, [x3, x22, lsl #4]\n"
"	ldr q15, [x3, x23, lsl #4]\n"
"	.endr\n"
"	RS_TAIL\n"
/* store: the same, stores from q16-q31 (set once, before the loop) */
"	RS_HEAD store\n"
"	.irp o, 0,64,128,192\n"
"	ldp w7, w8, [x5, #(\\o)]\n"
"	ldp w9, w10, [x5, #(\\o + 8)]\n"
"	ldp w11, w12, [x5, #(\\o + 16)]\n"
"	ldp w13, w14, [x5, #(\\o + 24)]\n"
"	ldp w15, w16, [x5, #(\\o + 32)]\n"
"	ldp w17, w19, [x5, #(\\o + 40)]\n"
"	ldp w20, w21, [x5, #(\\o + 48)]\n"
"	ldp w22, w23, [x5, #(\\o + 56)]\n"
"	str q16, [x2, x7, lsl #4]\n"
"	str q17, [x2, x8, lsl #4]\n"
"	str q18, [x2, x9, lsl #4]\n"
"	str q19, [x2, x10, lsl #4]\n"
"	str q20, [x2, x11, lsl #4]\n"
"	str q21, [x2, x12, lsl #4]\n"
"	str q22, [x2, x13, lsl #4]\n"
"	str q23, [x2, x14, lsl #4]\n"
"	str q24, [x2, x15, lsl #4]\n"
"	str q25, [x2, x16, lsl #4]\n"
"	str q26, [x2, x17, lsl #4]\n"
"	str q27, [x2, x19, lsl #4]\n"
"	str q28, [x2, x20, lsl #4]\n"
"	str q29, [x2, x21, lsl #4]\n"
"	str q30, [x2, x22, lsl #4]\n"
"	str q31, [x2, x23, lsl #4]\n"
"	.endr\n"
"	RS_TAIL\n"
/* complete restores: batch of 2 positions (one LDP): load both, store both */
"	.macro B2 off\n"
"	ldp w7, w8, [x5, #\\off]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	str q0, [x2, x7, lsl #4]\n"
"	str q1, [x2, x8, lsl #4]\n"
"	.endm\n"
"	.macro B4 off\n"
"	ldp w7, w8, [x5, #\\off]\n"
"	ldp w9, w10, [x5, #(\\off + 8)]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	ldr q2, [x3, x9, lsl #4]\n"
"	ldr q3, [x3, x10, lsl #4]\n"
"	str q0, [x2, x7, lsl #4]\n"
"	str q1, [x2, x8, lsl #4]\n"
"	str q2, [x2, x9, lsl #4]\n"
"	str q3, [x2, x10, lsl #4]\n"
"	.endm\n"
"	.macro B8 off\n"
"	ldp w7, w8, [x5, #\\off]\n"
"	ldp w9, w10, [x5, #(\\off + 8)]\n"
"	ldp w11, w12, [x5, #(\\off + 16)]\n"
"	ldp w13, w14, [x5, #(\\off + 24)]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	ldr q2, [x3, x9, lsl #4]\n"
"	ldr q3, [x3, x10, lsl #4]\n"
"	ldr q4, [x3, x11, lsl #4]\n"
"	ldr q5, [x3, x12, lsl #4]\n"
"	ldr q6, [x3, x13, lsl #4]\n"
"	ldr q7, [x3, x14, lsl #4]\n"
"	str q0, [x2, x7, lsl #4]\n"
"	str q1, [x2, x8, lsl #4]\n"
"	str q2, [x2, x9, lsl #4]\n"
"	str q3, [x2, x10, lsl #4]\n"
"	str q4, [x2, x11, lsl #4]\n"
"	str q5, [x2, x12, lsl #4]\n"
"	str q6, [x2, x13, lsl #4]\n"
"	str q7, [x2, x14, lsl #4]\n"
"	.endm\n"
"	.macro B12 off\n"
"	ldp w7, w8, [x5, #\\off]\n"
"	ldp w9, w10, [x5, #(\\off + 8)]\n"
"	ldp w11, w12, [x5, #(\\off + 16)]\n"
"	ldp w13, w14, [x5, #(\\off + 24)]\n"
"	ldp w15, w16, [x5, #(\\off + 32)]\n"
"	ldp w17, w19, [x5, #(\\off + 40)]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	ldr q2, [x3, x9, lsl #4]\n"
"	ldr q3, [x3, x10, lsl #4]\n"
"	ldr q4, [x3, x11, lsl #4]\n"
"	ldr q5, [x3, x12, lsl #4]\n"
"	ldr q6, [x3, x13, lsl #4]\n"
"	ldr q7, [x3, x14, lsl #4]\n"
"	ldr q8, [x3, x15, lsl #4]\n"
"	ldr q9, [x3, x16, lsl #4]\n"
"	ldr q10, [x3, x17, lsl #4]\n"
"	ldr q11, [x3, x19, lsl #4]\n"
"	str q0, [x2, x7, lsl #4]\n"
"	str q1, [x2, x8, lsl #4]\n"
"	str q2, [x2, x9, lsl #4]\n"
"	str q3, [x2, x10, lsl #4]\n"
"	str q4, [x2, x11, lsl #4]\n"
"	str q5, [x2, x12, lsl #4]\n"
"	str q6, [x2, x13, lsl #4]\n"
"	str q7, [x2, x14, lsl #4]\n"
"	str q8, [x2, x15, lsl #4]\n"
"	str q9, [x2, x16, lsl #4]\n"
"	str q10, [x2, x17, lsl #4]\n"
"	str q11, [x2, x19, lsl #4]\n"
"	.endm\n"
"	.macro B16 off\n"
"	ldp w7, w8, [x5, #\\off]\n"
"	ldp w9, w10, [x5, #(\\off + 8)]\n"
"	ldp w11, w12, [x5, #(\\off + 16)]\n"
"	ldp w13, w14, [x5, #(\\off + 24)]\n"
"	ldp w15, w16, [x5, #(\\off + 32)]\n"
"	ldp w17, w19, [x5, #(\\off + 40)]\n"
"	ldp w20, w21, [x5, #(\\off + 48)]\n"
"	ldp w22, w23, [x5, #(\\off + 56)]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	ldr q2, [x3, x9, lsl #4]\n"
"	ldr q3, [x3, x10, lsl #4]\n"
"	ldr q4, [x3, x11, lsl #4]\n"
"	ldr q5, [x3, x12, lsl #4]\n"
"	ldr q6, [x3, x13, lsl #4]\n"
"	ldr q7, [x3, x14, lsl #4]\n"
"	ldr q8, [x3, x15, lsl #4]\n"
"	ldr q9, [x3, x16, lsl #4]\n"
"	ldr q10, [x3, x17, lsl #4]\n"
"	ldr q11, [x3, x19, lsl #4]\n"
"	ldr q12, [x3, x20, lsl #4]\n"
"	ldr q13, [x3, x21, lsl #4]\n"
"	ldr q14, [x3, x22, lsl #4]\n"
"	ldr q15, [x3, x23, lsl #4]\n"
"	str q0, [x2, x7, lsl #4]\n"
"	str q1, [x2, x8, lsl #4]\n"
"	str q2, [x2, x9, lsl #4]\n"
"	str q3, [x2, x10, lsl #4]\n"
"	str q4, [x2, x11, lsl #4]\n"
"	str q5, [x2, x12, lsl #4]\n"
"	str q6, [x2, x13, lsl #4]\n"
"	str q7, [x2, x14, lsl #4]\n"
"	str q8, [x2, x15, lsl #4]\n"
"	str q9, [x2, x16, lsl #4]\n"
"	str q10, [x2, x17, lsl #4]\n"
"	str q11, [x2, x19, lsl #4]\n"
"	str q12, [x2, x20, lsl #4]\n"
"	str q13, [x2, x21, lsl #4]\n"
"	str q14, [x2, x22, lsl #4]\n"
"	str q15, [x2, x23, lsl #4]\n"
"	.endm\n"
/* b1: one position at a time (load, store), two per LDP */
"	RS_HEAD b1\n"
"	.irp o, 0,8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160,168,176,184,192,200,208,216,224,232,240,248\n"
"	ldp w7, w8, [x5, #\\o]\n"
"	ldr q0, [x3, x7, lsl #4]\n"
"	str q0, [x2, x7, lsl #4]\n"
"	ldr q1, [x3, x8, lsl #4]\n"
"	str q1, [x2, x8, lsl #4]\n"
"	.endr\n"
"	RS_TAIL\n"
"	RS_HEAD b2\n"
"	.irp o, 0,8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160,168,176,184,192,200,208,216,224,232,240,248\n"
"	B2 \\o\n"
"	.endr\n"
"	RS_TAIL\n"
"	RS_HEAD b4\n"
"	.irp o, 0,16,32,48,64,80,96,112,128,144,160,176,192,208,224,240\n"
"	B4 \\o\n"
"	.endr\n"
"	RS_TAIL\n"
"	RS_HEAD b8\n"
"	.irp o, 0,32,64,96,128,160,192,224\n"
"	B8 \\o\n"
"	.endr\n"
"	RS_TAIL\n"
"	RS_HEAD b12\n"
"	.irp o, 0,48,96,144,192\n"
"	B12 \\o\n"
"	.endr\n"
"	B4 240\n"
"	RS_TAIL\n"
"	RS_HEAD b16\n"
"	.irp o, 0,64,128,192\n"
"	B16 \\o\n"
"	.endr\n"
"	RS_TAIL\n"
"	.purgem RS_HEAD\n"
"	.purgem RS_TAIL\n"
"	.purgem B2\n"
"	.purgem B4\n"
"	.purgem B8\n"
"	.purgem B12\n"
"	.purgem B16\n"
);

#ifndef RS_N
#define RS_N 1000000
#define RS_ROUNDS 6
#endif
enum { N = RS_N, ROUNDS = RS_ROUNDS, NJ = 16 };
typedef uint64_t (*rsf)(const uint32_t *, uint64_t, void *, const void *);
static const rsf F[] = { rs_empty, rs_idx, rs_load, rs_store, rs_b1, rs_b2, rs_b4, rs_b8, rs_b12, rs_b16 };
static const char *const FN[] = { "empty", "idx", "load", "store", "b1", "b2", "b4", "b8", "b12", "b16" };
#define NF ((int)(sizeof(F) / sizeof(F[0])))
static int fd[4] = { -1, -1, -1, -1 };

static int counter(uint32_t type, uint64_t config)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }

int main(int argc, char **argv)
{
	uint32_t *jr; uint8_t *key, *pri;
	if (posix_memalign((void **)&jr, 64, NJ * 256) || posix_memalign((void **)&key, 64, 8192) || posix_memalign((void **)&pri, 64, 8192)) return 1;
	uint64_t s = 0x9e3779b97f4a7c15ull;
	for (int i = 0; i < NJ * 64; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; jr[i] = (uint32_t)(s >> 40) & 511; }
	for (int i = 0; i < 8192; i++) { pri[i] = (uint8_t)(i * 131 + 7); key[i] = 0; }
	/* check: every complete restore must leave the key equal to the pristine copy at the positions of the journals it ran */
	for (int f = 4; f < NF; f++) {
		memset(key, 0, 8192); F[f](jr, NJ, key, pri);   /* one pass over the 16 journals */
		int bad = 0; for (int i = 0; i < NJ * 64; i++) if (memcmp(key + 16 * jr[i], pri + 16 * jr[i], 16)) bad++;
		if (bad) { printf("a53restore: %s restored %d positions wrong\n", FN[f], bad); return 1; }
	}
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 4; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS);
		fd[2] = counter(PERF_TYPE_HW_CACHE, PERF_COUNT_HW_CACHE_L1D | (PERF_COUNT_HW_CACHE_OP_READ << 8) | (PERF_COUNT_HW_CACHE_RESULT_MISS << 16));
		fd[3] = counter(PERF_TYPE_HW_CACHE, PERF_COUNT_HW_CACHE_L1D | (PERF_COUNT_HW_CACHE_OP_WRITE << 8) | (PERF_COUNT_HW_CACHE_RESULT_MISS << 16));
		printf("a53restore cpu%d: counters %s; %d restores of 64 positions per measurement, %d rounds, alternating order\n", cpu, fd[0] >= 0 ? "on" : "OFF", N, ROUNDS);
		double cyc[NF][ROUNDS], ins[NF][ROUNDS], l1r[NF][ROUNDS], l1w[NF][ROUNDS];
		for (int f = 0; f < NF; f++) F[f](jr, N / 4, key, pri);   /* warm up */
		for (int r = 0; r < ROUNDS; r++)
			for (int ff = 0; ff < NF; ff++) {
				const int f = (r & 1) ? NF - 1 - ff : ff;
				const uint64_t c0 = rd(fd[0]), i0 = rd(fd[1]), m0 = rd(fd[2]), w0 = rd(fd[3]);
				F[f](jr, N, key, pri);
				const uint64_t c1 = rd(fd[0]), i1 = rd(fd[1]), m1 = rd(fd[2]), w1 = rd(fd[3]);
				cyc[f][r] = (double)(c1 - c0) / N; ins[f][r] = (double)(i1 - i0) / N; l1r[f][r] = (double)(m1 - m0) / N; l1w[f][r] = (double)(w1 - w0) / N;
			}
		double e = 0, ei = 0; for (int r = 0; r < ROUNDS; r++) { e += cyc[0][r] / ROUNDS; ei += ins[0][r] / ROUNDS; }
		double best = 1e30; const char *bn = "";
		for (int f = 0; f < NF; f++) {
			double mc = 0, mi = 0, mr = 0, mw = 0, lo = 1e30, hi = 0;
			for (int r = 0; r < ROUNDS; r++) { mc += cyc[f][r] / ROUNDS; mi += ins[f][r] / ROUNDS; mr += l1r[f][r] / ROUNDS; mw += l1w[f][r] / ROUNDS;
				if (cyc[f][r] < lo) lo = cyc[f][r]; if (cyc[f][r] > hi) hi = cyc[f][r]; }
			if (f) mc -= e, lo -= e, hi -= e, mi -= ei;
			printf("a53restore cpu%d %-5s: %7.1f cycles per restore (%.1f-%.1f)%s, %6.1f instructions, L1d read refills %.2f, write refills %.2f\n",
				cpu, FN[f], mc, lo, hi, f ? " net of the loop" : " (the loop itself)", mi, mr, mw);
			if (f >= 4 && mc < best) { best = mc; bn = FN[f]; }
		}
		printf("a53restore cpu%d FASTEST COMPLETE RESTORE: %s, %.1f cycles (Astra's stop rule: close above 235)\n", cpu, bn, best);
		if (argc <= 1) break;
	}
	return 0;
}
#endif
