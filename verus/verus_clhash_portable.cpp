/*
 * This uses veriations of the clhash algorithm for Verus Coin, licensed
 * with the Apache-2.0 open source license.
 * 
 * Copyright (c) 2018 Michael Toutonghi
 * Distributed under the Apache 2.0 software license, available in the original form for clhash
 * here: https://github.com/lemire/clhash/commit/934da700a2a54d8202929a826e2763831bd43cf7#diff-9879d6db96fd29134fc802214163b95a
 * 
 * Original CLHash code and any portions herein, (C) 2017, 2018 Daniel Lemire and Owen Kaser
 * Faster 64-bit universal hashing
 * using carry-less multiplications, Journal of Cryptographic Engineering (to appear)
 *
 * Best used on recent x64 processors (Haswell or better).
 * 
 * This implements an intermediate step in the last part of a Verus block hash. The intent of this step
 * is to more effectively equalize FPGAs over GPUs and CPUs.
 *
 **/


/* VERUS_SPLIT (set by build-verus.sh): this file is compiled in pieces, because all lane-code instantiations in one
 * compiler run need more than 2 GB of memory, which the 4 GB phones do not have. verus_clhash_part1.cpp ... part7.cpp
 * include this file with VERUS_PART = 1 ... 7: such a part holds only the instantiations in its VERUS_GROUP. The file
 * itself is part 0: the last group and everything that is not a template. The parts are linked in the order of the
 * groups, this file last, so the binary is byte for byte the one a single compiler run gives (checked 2026-12-24).
 * Without VERUS_SPLIT everything is compiled here (tests, old builds). CI fails when a piece needs too much memory
 * (tools/verus-memcheck.sh): then move an instantiation to another group or behind VERUS_ALL_VARIANTS. */
#ifdef VERUS_SPLIT
#	ifndef VERUS_PART
#		define VERUS_PART 0
#	endif
#	define VERUS_GROUP(k) (VERUS_PART == (k))
#else
#	define VERUS_PART 0
#	define VERUS_GROUP(k) 1
#endif
#if VERUS_PART > 0
#	define VERUS_XF inline   /* external functions: defined once, in part 0 */
#else
#	define VERUS_XF
#endif

#include "haraka_portable.h"
#ifndef VERUS_V23
#define VERUS_V23 1048576   /* SEL bit 20, VerusHash 2.3 (as in verus_clhash.h) */
/* SEL bit 24, 2.3 testing aid: the first AES round of a buffer word, aesenc(P, k) = AESMC(AESE(P, 0)) ^ k, takes
 * AESMC(AESE(P, 0)) from the selector row (computed once per hash); rows are 128 bytes:
 *   row[pi] = { P[pi], P[pi ^ 1], <2.3 step words>, T[pi], T[pi ^ 1], -, - },  T[x] = AESMC(AESE(P[x], 0))
 * Used by case 0x10 (both chains) and the AES arm of case 0x14 (the buffer chain). */
#define VERUS_V23AT 16777216
/* SEL bits 25 / 26, 2.3 testing aids (reviewer, 2026-12-01): every divide arm of one case 0x18 visit uses the same
 * divisor, so the folded 0x18 chain takes the remainder from one reciprocal m = UINT64_MAX / |d| per visit
 * (q = umulh(|a|, m) is the quotient or one below it; one correction). Bit 25: on every visit. Bit 26: only on
 * visits with at least two divide arms (decided at the entry, where the subround count is known). */
#define VERUS_R18 33554432
#define VERUS_R18T 67108864
/* SEL bit 27, with bit 25 (reviewer, 2026-12-01): the same reciprocal on the signed dividend (SMULH, no abs / sign
 * restore). Valid for the 0x18 divisors: (d & 0x1c) == 0x18 gives |d| >= 5, so m < 2^62 is a positive int64. */
#define VERUS_R18S 134217728
/* SEL bit 28, 2.3 testing aid (reviewer, 2026-12-01): in the 2.3 step, row[3] ^ rc and acc ^ rc are formed while the
 * first PMULL runs, so only one EOR (and the lane DUP) sits between the two PMULLs instead of two */
#define VERUS_V23EM 268435456   /* also with rows in registers (S8 A53 test forms 269366920 / 269399752, 2026-12-26) */
/* SEL bit 29, 2.3 testing aid (user, 2026-12-20, "RCNEON"): the step's round constant rc = (hi -1, lo i + 1) lives in
 * a NEON register for the whole hash and advances by one vector ADD per round ({1, 0}), shared by both lanes of a
 * pair, instead of MOVI all-ones + MOV v.d[0], x per lane and round. Threaded dispatch (4096) and the plain loop. */
#define VERUS_V23RC 536870912
#define VERUS_H14 4   /* SEL bit 2 with bit 0 on the 2.3 fold path: case 0x14's first AES round of pbuf / pbsf once per visit (bit 2 elsewhere: the old x2 full14 form) */
#define VERUS_DEFER 256   /* SEL bit 8 with one lane: the other key's restore inside the clhash rounds (as in verus_clhash.h) */
#define VERUS_RREG 8   /* SEL bit 3 with one lane: the 2.3 rows in registers (as in verus_clhash.h) */
/* SEL bit 24 with rows in registers (VERUS_RRT55, S8 max-effort pass 2026-12-26): only names the forms instantiated in
 * pieces 6 and 7 (verus_clhash_part6.cpp / part7.cpp), whose functions clang schedules with its Cortex-A55 model instead of the A53 model
 * of the -mtune=cortex-a53 build (same instructions and target features). That A53 model gives every NEON instruction a
 * latency of 6 cycles (LLVM AArch64SchedA53.td), where the S8's A53 runs a dependent EOR in about 1 (the a53load chain
 * test); the A55 model (EOR 1, DUP 2, PMULL 3) is closer, and the in-order A53 runs the order it is given (the whole
 * miner with -mtune=exynos-m3 cost its A53 threads 7% on 2026-11-30). The rounds never see the bit (its AES-row meaning
 * is not used by these forms). */
#define VERUS_RRT55 16777216
#endif

#include <assert.h>
#include <string.h>

#if defined(__GNUC__) || defined(__clang__)
#	pragma push_macro("FORCE_INLINE")
#	pragma push_macro("ALIGN_STRUCT")
#	define FORCE_INLINE       static inline __attribute__((always_inline))
#	define ALIGN_STRUCT(x)    __attribute__((aligned(x)))
#else
#	error "Macro name collisions may happens with unknown compiler"
#	define FORCE_INLINE       static inline
#	define ALIGN_STRUCT(x)    __declspec(align(x))
#endif


#ifdef __APPLE__
#include <sys/types.h>
#endif// APPLE

#ifdef _WIN32
#pragma warning (disable : 4146)
#include <intrin.h>
#else
//#include <x86intrin.h>
//#include "arm_neon.h"

#   include "sse2neon.h"
//#include "softaesnc.h"
//typedef int32x4_t __m128i;

#endif //WIN32


/* Ablation switches for timing experiments ONLY (tests/verus_ablate.cpp). They make the hash wrong on
 * purpose to measure how much time one thing costs, i.e. the most that optimising it could ever win.
 * All three are inert unless the matching VERUS_ABL_* macro is defined. */
#if defined(VERUS_ABL_SWITCH_FIXED)
#  define VERUS_ABL_SWITCH(sel, i) ((((i) & 7) << 2))     /* case follows round number: perfectly predictable */
#else
#  define VERUS_ABL_SWITCH(sel, i) ((sel) & 0x1c)
#endif
#if defined(VERUS_ABL_INNER_FIXED)
#  define VERUS_ABL_INNER(sel, rounds) ((rounds) & 1)      /* alternating: predictable inner branch */
#else
#  define VERUS_ABL_INNER(sel, rounds) ((sel) & (0x10000000L << (rounds)))
#endif
#if defined(VERUS_ABL_NODIV)
#  define VERUS_ABL_MOD(a, b) ((a) ^ (b))                  /* no hardware divide */
#else
#  define VERUS_ABL_MOD(a, b) ((a) % (b))
#endif

#define AES2(s0, s1, rci) \
  s0 = _mm_aesenc_si128(s0, rc[rci]); \
  s1 = _mm_aesenc_si128(s1, rc[rci + 1]); \
  s0 = _mm_aesenc_si128(s0, rc[rci + 2]); \
  s1 = _mm_aesenc_si128(s1, rc[rci + 3]);
/* the same with its four round keys loaded first (EKEYS, 2026-12-26 audit): the empty asm takes the four keys and
 * hands s0 on, so all four loads come before the AES instructions of s0. clang 21 otherwise loads keys 2 and 3 right
 * before their use, and an in-order Cortex-A53 waits for each such 128-bit load (case 0x10 and the 0x14 AES arm in the
 * A53 forms). Not volatile and no outputs but s0: the keys stay plain loads that later code may reuse. */
#define AES2K(s0, s1, rci) { const __m128i k0_ = rc[rci], k1_ = rc[(rci) + 1], k2_ = rc[(rci) + 2], k3_ = rc[(rci) + 3]; \
  __asm__("" : "+w"(s0) : "w"(k0_), "w"(k1_), "w"(k2_), "w"(k3_)); \
  s0 = _mm_aesenc_si128(s0, k0_); s1 = _mm_aesenc_si128(s1, k1_); s0 = _mm_aesenc_si128(s0, k2_); s1 = _mm_aesenc_si128(s1, k3_); }
#define AES2K0(s0, s1, k0v) { const __m128i k0_ = (k0v), k1_ = rc[1], k2_ = rc[2], k3_ = rc[3]; \
  __asm__("" : "+w"(s0) : "w"(k0_), "w"(k1_), "w"(k2_), "w"(k3_)); \
  s0 = _mm_aesenc_si128(s0, k0_); s1 = _mm_aesenc_si128(s1, k1_); s0 = _mm_aesenc_si128(s0, k2_); s1 = _mm_aesenc_si128(s1, k3_); }

FORCE_INLINE __m128i _mm_clmulepi64_si128_emu(const __m128i a, const __m128i &b, int imm)
{
	__m128i result;
   
 // uint64x2_t aa = *(uint64x2_t*)&a;
 // uint64x2_t bb = *(uint64x2_t*)&b;
  
 result = (__m128i)vmull_p64(vgetq_lane_u64(a, 1), vgetq_lane_u64(b,0)); 

	return result;

}

FORCE_INLINE __m128i _mm_mulhrs_epi16_emu(__m128i _a, __m128i _b)
{
//	int16_t result[8];
//	int16_t *a = (int16_t*)&_a, *b = (int16_t*)&_b;
//	for (int i = 0; i < 8; i++)
//	{
//		result[i] = (int16_t)((((int32_t)(a[i]) * (int32_t)(b[i])) + 0x4000) >> 15);
//	}

#ifdef VERUS_ABL_NOMULHRS
	return veorq_s64(_a,_b);   /* timing experiment only */
#else
	return vqrdmulhq_s16(_a,_b); //*(__m128i *)result;
#endif
}

VERUS_XF __m128i _mm_set_epi64x_emu(uint64_t hi, uint64_t lo)
{
	__m128i result;
	((uint64_t *)&result)[0] = lo;
	((uint64_t *)&result)[1] = hi;
	return result;
}

VERUS_XF __m128i _mm_cvtsi64_si128_emu(uint64_t lo)
{
	__m128i result;
	((uint64_t *)&result)[0] = lo;
	((uint64_t *)&result)[1] = 0;
	return result;
}

VERUS_XF int64_t _mm_cvtsi128_si64_emu(const __m128i &a)
{
	return *(int64_t *)&a;
}

VERUS_XF int32_t _mm_cvtsi128_si32_emu(__m128i &a)
{
	return *(int32_t *)&a;
}

 FORCE_INLINE __m128i _mm_cvtsi32_si128_emu(uint32_t lo)
{
//	__m128i result;
//	((uint32_t *)&result)[0] = lo;
//	((uint32_t *)&result)[1] = 0;
//	((uint64_t *)&result)[1] = 0;
return vreinterpretq_m128i_s32(vsetq_lane_s32(lo, vdupq_n_s32(0), 0));
	/*
	const __m128i testresult = _mm_cvtsi32_si128(lo);
	if (!memcmp(&testresult, &result, 16))
	{
	printf("_mm_cvtsi32_si128_emu: Portable version passed!\n");
	}
	else
	{
	printf("_mm_cvtsi32_si128_emu: Portable version failed!\n");
	}
	*/

//	return result;
}
typedef uint8_t u_char;

VERUS_XF __m128i _mm_setr_epi8_emu(u_char c0, u_char c1, u_char c2, u_char c3, u_char c4, u_char c5, u_char c6, u_char c7, u_char c8, u_char c9, u_char c10, u_char c11, u_char c12, u_char c13, u_char c14, u_char c15)
{
	__m128i result;
	((uint8_t *)&result)[0] = c0;
	((uint8_t *)&result)[1] = c1;
	((uint8_t *)&result)[2] = c2;
	((uint8_t *)&result)[3] = c3;
	((uint8_t *)&result)[4] = c4;
	((uint8_t *)&result)[5] = c5;
	((uint8_t *)&result)[6] = c6;
	((uint8_t *)&result)[7] = c7;
	((uint8_t *)&result)[8] = c8;
	((uint8_t *)&result)[9] = c9;
	((uint8_t *)&result)[10] = c10;
	((uint8_t *)&result)[11] = c11;
	((uint8_t *)&result)[12] = c12;
	((uint8_t *)&result)[13] = c13;
	((uint8_t *)&result)[14] = c14;
	((uint8_t *)&result)[15] = c15;

	/*
	const __m128i testresult = _mm_setr_epi8(c0,c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11,c12,c13,c14,c15);
	if (!memcmp(&testresult, &result, 16))
	{
	printf("_mm_setr_epi8_emu: Portable version passed!\n");
	}
	else
	{
	printf("_mm_setr_epi8_emu: Portable version failed!\n");
	}
	*/

	return result;
}

#define _mm_srli_si128_emu(a, imm) \
({ \
	__m128i ret; \
	if ((imm) <= 0) { \
		ret = a; \
	} \
	else if ((imm) > 15) { \
		ret = _mm_setzero_si128(); \
	} \
	else { \
		ret = vreinterpretq_m128i_s8(vextq_s8(vreinterpretq_s8_m128i(a), vdupq_n_s8(0), (imm))); \
	} \
	ret; \
})

VERUS_XF __m128i _mm_srli_si128_emu_old(__m128i a, int imm8)
{
	unsigned char result[16];
	uint8_t shift = imm8 & 0xff;
	if (shift > 15) shift = 16;

	int i;
	for (i = 0; i < (16 - shift); i++)
	{
		result[i] = ((unsigned char *)&a)[shift + i];
	}
	for (; i < 16; i++)
	{
		result[i] = 0;
	}

	/*
	const __m128i tmp1 = _mm_load_si128(&a);
	__m128i testresult = _mm_srli_si128(tmp1, imm8);
	if (!memcmp(&testresult, result, 16))
	{
	printf("_mm_srli_si128_emu: Portable version passed!\n");
	}
	else
	{
	printf("_mm_srli_si128_emu: Portable version failed! val: %lx%lx imm: %x emu: %lx%lx, intrin: %lx%lx\n",
	*((uint64_t *)&a + 1), *(uint64_t *)&a,
	imm8,
	*((uint64_t *)result + 1), *(uint64_t *)result,
	*((uint64_t *)&testresult + 1), *(uint64_t *)&testresult);
	}
	*/

	return *(__m128i *)result;
}

VERUS_XF __m128i _mm_xor_si128_emu(__m128i a, __m128i b)
{
	return a^ b; //vreinterpretq_m128i_s32( veorq_s32(vreinterpretq_s32_m128i(a), vreinterpretq_s32_m128i(b)) );

}

VERUS_XF __m128i _mm_load_si128_emu(const void *p)
{

return vreinterpretq_m128i_s32(vld1q_s32((int32_t *)p));
//	return *(__m128i *)p;
}

VERUS_XF void _mm_store_si128_emu(void *p, __m128i val)
{
	
  vst1q_s32((int32_t*) p, vreinterpretq_s32_m128i(val));
 // *(__m128i *)p = val;
}

VERUS_XF __m128i _mm_shuffle_epi8_emu(__m128i a, __m128i b)
{
	__m128i result;
	for (int i = 0; i < 16; i++)
	{
		if (((uint8_t *)&b)[i] & 0x80)
		{
			((uint8_t *)&result)[i] = 0;
		}
		else
		{
			((uint8_t *)&result)[i] = ((uint8_t *)&a)[((uint8_t *)&b)[i] & 0xf];
		}
	}

	/*
	const __m128i tmp1 = _mm_load_si128(&a);
	const __m128i tmp2 = _mm_load_si128(&b);
	__m128i testresult = _mm_shuffle_epi8(tmp1, tmp2);
	if (!memcmp(&testresult, &result, 16))
	{
	printf("_mm_shuffle_epi8_emu: Portable version passed!\n");
	}
	else
	{
	printf("_mm_shuffle_epi8_emu: Portable version failed!\n");
	}
	*/

	return result;
}

// portable
VERUS_XF __m128i lazyLengthHash_port(uint64_t keylength, uint64_t length) {
	const __m128i lengthvector = _mm_set_epi64x_emu(keylength, length);
	const __m128i clprod1 = _mm_clmulepi64_si128_emu(lengthvector, lengthvector, 0x10);
	return clprod1;
}

// modulo reduction to 64-bit value. The high 64 bits contain garbage, see precompReduction64
VERUS_XF __m128i precompReduction64_si128_port(__m128i A) {

	//const __m128i C = _mm_set_epi64x(1U,(1U<<4)+(1U<<3)+(1U<<1)+(1U<<0)); // C is the irreducible poly. (64,4,3,1,0)
	const __m128i C = _mm_cvtsi64_si128_emu((1U << 4) + (1U << 3) + (1U << 1) + (1U << 0));
	__m128i Q2 = _mm_clmulepi64_si128_emu(A, C, 0x01);
	__m128i Q3 = _mm_shuffle_epi8(_mm_setr_epi8(0, 27, 54, 45, 108, 119, 90, 65, (char)216, (char)195, (char)238, (char)245, (char)180, (char)175, (char)130, (char)153),
		_mm_srli_si128(Q2, 8));
	__m128i Q4 = _mm_xor_si128_emu(Q2, A);
	const __m128i final = _mm_xor_si128_emu(Q3, Q4);
	return final;/// WARNING: HIGH 64 BITS SHOULD BE ASSUMED TO CONTAIN GARBAGE
}

VERUS_XF uint64_t precompReduction64_port(__m128i A) {
	__m128i tmp = precompReduction64_si128_port(A);
	return _mm_cvtsi128_si64_emu(tmp);
}

VERUS_XF uint8x16_t _mm_aesenc_si128 (uint8x16_t a, uint8x16_t RoundKey)
{
    return vaesmcq_u8(vaeseq_u8(a, (uint8x16_t){})) ^ RoundKey;
}


// verus intermediate hash extra
/* JOURNAL = true: the original code, which saves the old value of both key positions every round so
 * FixKey() can undo the mutations afterwards. JOURNAL = false (variant "pristine"): no saves; the caller
 * restores the touched positions from a pristine copy of the key instead (64 fewer vector stores per hash). */
/* VerusHash 2.3 (solution version 9+): every round ends with this step, after the case body (so it also sees
 * the prand == prandex corner exactly as the reference does: both key words are read back from memory).
 * Reference: hellcatz/verushash-node verushash_v2_3_upgrade, verusclhash_sv2_2_loop_port with v2_3 = true:
 *   p, q, px, qx = buffer words (selector & 3) ^ 0, 1, 2, 3;  rc = (hi -1, lo round + 1)
 *   clp = clmul(p ^ qx ^ *prand ^ *prandex);  clq = clmul(q ^ px ^ p ^ clp ^ rc);  acc ^= clp ^ clq ^ rc
 * (clmul(x) = low half of x times high half of x, imm 0x10). */
FORCE_INLINE __m128i verus_v23_step(__m128i acc, const uint64_t selector, const uint64_t i, const __m128i *pbuf_copy,
		const __m128i *prand, const __m128i *prandex)
{
	const uint64_t pi = selector & 3;
	const __m128i p = _mm_load_si128_emu(pbuf_copy + pi);
	const __m128i q = _mm_load_si128_emu(pbuf_copy + (pi ^ 1));
	const __m128i px = _mm_load_si128_emu(pbuf_copy + (pi ^ 2));
	const __m128i qx = _mm_load_si128_emu(pbuf_copy + (pi ^ 3));
	const __m128i rcst = _mm_set_epi64x_emu((uint64_t)-1, i + 1);
	const __m128i addp = _mm_xor_si128_emu(_mm_xor_si128_emu(p, qx), _mm_xor_si128_emu(_mm_load_si128_emu(prand), _mm_load_si128_emu(prandex)));
	const __m128i clp = _mm_clmulepi64_si128_emu(addp, addp, 0x10);
	const __m128i p2 = _mm_xor_si128_emu(_mm_xor_si128_emu(p, clp), rcst);
	const __m128i addq = _mm_xor_si128_emu(_mm_xor_si128_emu(q, px), p2);
	const __m128i clq = _mm_clmulepi64_si128_emu(addq, addq, 0x10);
	return _mm_xor_si128_emu(acc, _mm_xor_si128_emu(_mm_xor_si128_emu(clp, clq), rcst));
}

/* The same step from a table built once per hash (verus_v23_table): pbuf_copy[4 + pi] = q ^ px ^ p and
 * pbuf_copy[8 + j] = p ^ qx (only two distinct values: j = 0 for pi 0 / 3, 1 for pi 1 / 2). Then
 *   clp = clmul(p ^ qx ^ *prand ^ *prandex);  t = clp ^ rc;  clq = clmul((q ^ px ^ p) ^ t);  acc ^= t ^ clq
 * which is the reference step with 2 loads and 4 XORs fewer per round. */
FORCE_INLINE void verus_v23_table(__m128i *pc)
{
	for (int pi = 0; pi < 4; pi++)
		pc[4 + pi] = _mm_xor_si128_emu(_mm_xor_si128_emu(pc[pi ^ 1], pc[pi ^ 2]), pc[pi]);
	pc[8] = _mm_xor_si128_emu(pc[0], pc[3]);
	pc[9] = _mm_xor_si128_emu(pc[1], pc[2]);
}
FORCE_INLINE __m128i verus_v23_step_t(__m128i acc, const uint64_t selector, const uint64_t i, const __m128i *pbuf_copy,
		const __m128i *prand, const __m128i *prandex)
{
	const uint64_t pi = selector & 3;
	const __m128i pqx = _mm_load_si128_emu(pbuf_copy + 8 + ((pi ^ (pi >> 1)) & 1));
	const __m128i qpxp = _mm_load_si128_emu(pbuf_copy + 4 + pi);
	const __m128i rcst = _mm_set_epi64x_emu((uint64_t)-1, i + 1);
	const __m128i addp = _mm_xor_si128_emu(pqx, _mm_xor_si128_emu(_mm_load_si128_emu(prand), _mm_load_si128_emu(prandex)));
	const __m128i clp = _mm_clmulepi64_si128_emu(addp, addp, 0x10);
	const __m128i t = _mm_xor_si128_emu(clp, rcst);
	const __m128i addq = _mm_xor_si128_emu(qpxp, t);
	const __m128i clq = _mm_clmulepi64_si128_emu(addq, addq, 0x10);
	return _mm_xor_si128_emu(acc, _mm_xor_si128_emu(t, clq));
}
/* verus_v23_step_t with the two key words the round just stored passed in registers (vpr / vpx = the last
 * values stored to prand / prandex). When prand == prandex both reads see the same word, so their XOR is 0. */
FORCE_INLINE __m128i verus_v23_step_r(__m128i acc, const uint64_t selector, const uint64_t i, const __m128i *pbuf_copy,
		const __m128i vpr, const __m128i vpx, const bool same)
{
	const uint64_t pi = selector & 3;
	const __m128i pqx = _mm_load_si128_emu(pbuf_copy + 8 + ((pi ^ (pi >> 1)) & 1));
	const __m128i qpxp = _mm_load_si128_emu(pbuf_copy + 4 + pi);
	const __m128i rcst = _mm_set_epi64x_emu((uint64_t)-1, i + 1);
	const __m128i keep = vreinterpretq_s64_u64(vdupq_n_u64(same ? 0 : ~0ULL));
	const __m128i addp = _mm_xor_si128_emu(pqx, vandq_s64(keep, _mm_xor_si128_emu(vpr, vpx)));
	const __m128i clp = _mm_clmulepi64_si128_emu(addp, addp, 0x10);
	const __m128i t = _mm_xor_si128_emu(clp, rcst);
	const __m128i addq = _mm_xor_si128_emu(qpxp, t);
	const __m128i clq = _mm_clmulepi64_si128_emu(addq, addq, 0x10);
	return _mm_xor_si128_emu(acc, _mm_xor_si128_emu(t, clq));
}
/* Lane code, 2.3: four 64-byte rows, one per selector & 3 (an outside review's suggestion, 2026-11-27):
 *   row[pi] = { P[pi], P[pi ^ 1], P[pi] ^ P[pi ^ 3], P[pi] ^ P[pi ^ 1] ^ P[pi ^ 2] }
 * The round's pbuf / pbsf are row[0] / row[1] and the step reads row[2] / row[3] (the verus_v23_table
 * values): one row address per round, fixed offsets. 256 bytes per lane instead of 160. */
FORCE_INLINE void verus_v23_rows(__m128i *pc, const __m128i *P)
{
	for (int pi = 0; pi < 4; pi++) {
		pc[4 * pi] = P[pi]; pc[4 * pi + 1] = P[pi ^ 1];
		pc[4 * pi + 2] = _mm_xor_si128_emu(P[pi], P[pi ^ 3]);
		pc[4 * pi + 3] = _mm_xor_si128_emu(_mm_xor_si128_emu(P[pi], P[pi ^ 1]), P[pi ^ 2]);
	}
}
FORCE_INLINE void verus_v23_rows_at(__m128i *pc, const __m128i *P)
{
	__m128i T[4];
	for (int x = 0; x < 4; x++) T[x] = (__m128i)vaesmcq_u8(vaeseq_u8((uint8x16_t)P[x], (uint8x16_t){}));
	for (int pi = 0; pi < 4; pi++) {
		pc[8 * pi] = P[pi]; pc[8 * pi + 1] = P[pi ^ 1];
		pc[8 * pi + 2] = _mm_xor_si128_emu(P[pi], P[pi ^ 3]);
		pc[8 * pi + 3] = _mm_xor_si128_emu(_mm_xor_si128_emu(P[pi], P[pi ^ 1]), P[pi ^ 2]);
		pc[8 * pi + 4] = T[pi]; pc[8 * pi + 5] = T[pi ^ 1];
		pc[8 * pi + 6] = pc[8 * pi + 7] = _mm_setzero_si128();
	}
}
FORCE_INLINE __m128i verus_v23_step_row(__m128i acc, const uint64_t i, const __m128i *row,
		const __m128i vpr, const __m128i vpx, const bool same, const bool early = false,
		const bool use_rcv = false, const __m128i rcv = __m128i{})
{
	const __m128i pqx = _mm_load_si128_emu(row + 2);
	const __m128i qpxp = _mm_load_si128_emu(row + 3);
	const __m128i rcst = use_rcv ? rcv : _mm_set_epi64x_emu((uint64_t)-1, i + 1);   /* SEL bit 29: from the caller */
#ifndef VERUS_V23MASK
	/* the XOR directly, and a (rarely taken) branch when both stores hit one slot. Measured on the S8
	 * (s8-e22501 0040-0043): +1.8% over the mask form below, in both rounds. -DVERUS_V23MASK keeps the mask. */
	__m128i addp = _mm_xor_si128_emu(pqx, _mm_xor_si128_emu(vpr, vpx));
	if (__builtin_expect(same, 0)) { addp = pqx; __asm__ volatile("" : "+w"(addp)); }
#else
	const __m128i keep = vreinterpretq_s64_u64(vdupq_n_u64(same ? 0 : ~0ULL));
	const __m128i addp = _mm_xor_si128_emu(pqx, vandq_s64(keep, _mm_xor_si128_emu(vpr, vpx)));
#endif
	const __m128i clp = _mm_clmulepi64_si128_emu(addp, addp, 0x10);
	if (early) {
		__m128i mask = _mm_xor_si128_emu(qpxp, rcst), base = _mm_xor_si128_emu(acc, rcst);
		__asm__("" : "+w"(mask)); __asm__("" : "+w"(base));   /* keep the compiler from re-associating them */
		const __m128i addq = _mm_xor_si128_emu(clp, mask);
		const __m128i clq = _mm_clmulepi64_si128_emu(addq, addq, 0x10);
		return _mm_xor_si128_emu(_mm_xor_si128_emu(base, clp), clq);
	}
	const __m128i t = _mm_xor_si128_emu(clp, rcst);
	const __m128i addq = _mm_xor_si128_emu(qpxp, t);
	const __m128i clq = _mm_clmulepi64_si128_emu(addq, addq, 0x10);
	return _mm_xor_si128_emu(acc, _mm_xor_si128_emu(t, clq));
}
#if defined(__aarch64__) && defined(__GNUC__)
/* The 2.3 step and the round's two key stores in a fixed order for the in-order Cortex-A53 (SEL bit 14 with rows in
 * registers, 2026-12-26 audit). Bit-exact with verus_v23_step_row when prand != prandex:
 *   addp = (vpr ^ pqx) ^ vpx; clp = clmul(addp); addq = clp ^ (qpxp ^ rc); acc' = ((acc ^ rc) ^ clp) ^ clmul(addq)
 * (= acc ^ t ^ clq with t = clp ^ rc). clang orders the step for longer NEON latencies than the A53 has (the a53load
 * chain test: 10 dependent ops in 12.8 cycles, so EOR ~1 cycle): it puts the two stores and two extra XORs on the
 * dependency chain. Here the chain is EOR, EOR, DUP, PMULL2, EOR, DUP, PMULL2, EOR, and the off-chain XORs and the
 * stores sit in the DUP / PMULL2 waits. */
FORCE_INLINE __m128i verus_v23_step_asm(__m128i acc, const __m128i vpr, const __m128i vpx, const __m128i pqx,
		const __m128i qpxp, const __m128i rc, __m128i *prand, __m128i *prandex)
{
	__m128i a, d, m;
	__asm__(
		"eor	%[a].16b, %[vr].16b, %[pqx].16b\n\t"
		"eor	%[a].16b, %[a].16b, %[vx].16b\n\t"
		"dup	%[d].2d, %[a].d[0]\n\t"
		"eor	%[m].16b, %[qpxp].16b, %[rc].16b\n\t"
		"pmull2	%[a].1q, %[a].2d, %[d].2d\n\t"
		"eor	%[acc].16b, %[acc].16b, %[rc].16b\n\t"
		"str	%q[vr], %[mpr]\n\t"
		"eor	%[m].16b, %[a].16b, %[m].16b\n\t"
		"dup	%[d].2d, %[m].d[0]\n\t"
		"eor	%[acc].16b, %[acc].16b, %[a].16b\n\t"
		"pmull2	%[m].1q, %[m].2d, %[d].2d\n\t"
		"str	%q[vx], %[mpx]\n\t"
		"eor	%[acc].16b, %[acc].16b, %[m].16b"
		: [acc] "+w"(acc), [a] "=&w"(a), [d] "=&w"(d), [m] "=&w"(m), [mpr] "=Q"(*prand), [mpx] "=Q"(*prandex)
		: [vr] "w"(vpr), [vx] "w"(vpx), [pqx] "w"(pqx), [qpxp] "w"(qpxp), [rc] "w"(rc));
	return acc;
}
#endif
/* V23 = true: VerusHash 2.3 (verus_v23_step at the end of every round). */
template<bool JOURNAL, bool PRE = false, bool V23 = false>
FORCE_INLINE __m128i verusclmul_repeat_port2_2_t(__m128i *randomsource, const __m128i buf[4], uint64_t keyMask, uint16_t * __restrict fixrand, 
										uint16_t * __restrict fixrandex, __m128i *g_prand, __m128i *g_prandex)
{
	__m128i const *pbuf, *pbsf;
   const __m128i pbuf_copy[4] = {_mm_xor_si128(buf[0],buf[2]), _mm_xor_si128(buf[1],buf[3]), buf[2], buf[3]}; 
	/*
	std::cout << "Random key start: ";
	std::cout << LEToHex(*randomsource) << ", ";
	std::cout << LEToHex(*(randomsource + 1));
	std::cout << std::endl;
	*/

	// divide key mask by 16 from bytes to __m128i
	//keyMask >>= 4;

	// the random buffer must have at least 32 16 byte dwords after the keymask to work with this
	// algorithm. we take the value from the last element inside the keyMask + 2, as that will never
	// be used to xor into the accumulator before it is hashed with other values first
	__m128i acc = _mm_load_si128_emu(randomsource + (keyMask + 2));

	for (uint64_t i = 0; i < 32; i++)
	{
		//std::cout << "LOOP " << i << " acc: " << LEToHex(acc) << std::endl;

		const uint64_t selector = _mm_cvtsi128_si64_emu(acc);
		const uint64_t selector_fudge = selector & 1 ? 1 : -1 ;

		// get two random locations in the key, which will be mutated and swapped
		fixrand[i]  = (uint16_t) ((selector >> 5) & keyMask);
		fixrandex[i] = (uint16_t) ((selector >>32) & keyMask);
		__m128i *prand = randomsource + fixrand[i];
		__m128i *prandex = randomsource + fixrandex[i];
		if (JOURNAL) {
			g_prand[i] = *prand;
			g_prandex[i] = *prandex;
		}



		// select random start and order of pbuf processing
		pbuf = pbuf_copy + (selector & 3);
		pbsf = pbuf - selector_fudge;
		/* PRE: load the four operands every case starts with before the case jump (see SEL bit 512) */
		__m128i preX, preY, preB, preS;
		if (PRE) { preX = _mm_load_si128_emu(prand); preY = _mm_load_si128_emu(prandex); preB = _mm_load_si128_emu(pbuf); preS = _mm_load_si128_emu(pbsf); }
		else { preX = preY = preB = preS = _mm_setzero_si128(); }
#define VPRE_X (PRE ? preX : _mm_load_si128_emu(prand))
#define VPRE_Y (PRE ? preY : _mm_load_si128_emu(prandex))
#define VPRE_B (PRE ? preB : _mm_load_si128_emu(pbuf))
#define VPRE_S (PRE ? preS : _mm_load_si128_emu(pbsf))
  
   		//fixrand[i] = prand_idx;
		//fixrandex[i] = prandex_idx;


		switch (VERUS_ABL_SWITCH(selector, i))
		{
		case 0:
		{
			const __m128i temp1 = VPRE_Y;
			const __m128i temp2 = VPRE_S;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			acc = _mm_xor_si128_emu(clprod1, acc);

			/*
			std::cout << "temp1: " << LEToHex(temp1) << std::endl;
			std::cout << "temp2: " << LEToHex(temp2) << std::endl;
			std::cout << "add1: " << LEToHex(add1) << std::endl;
			std::cout << "clprod1: " << LEToHex(clprod1) << std::endl;
			std::cout << "acc: " << LEToHex(acc) << std::endl;
			*/

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = VPRE_X;
			_mm_store_si128_emu(prand, tempa2);

			const __m128i temp22 = VPRE_B;
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			acc = _mm_xor_si128_emu(clprod12, acc);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
			//const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			*prandex  = _mm_xor_si128_emu(tempb1, temp12);
			//_mm_store_si128_emu(prandex, tempb2);
			break;
		}
		case 4:
		{
			const __m128i temp1 = VPRE_X;
			const __m128i temp2 = VPRE_B;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			acc = _mm_xor_si128_emu(clprod1, acc);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			acc = _mm_xor_si128_emu(clprod2, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = VPRE_Y;
			_mm_store_si128_emu(prandex, tempa2);

			const __m128i temp22 = VPRE_S;
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			acc = _mm_xor_si128_emu(add12, acc);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prand, tempb2);
			break;
		}
		case 8:
		{
			const __m128i temp1 = VPRE_Y;
			const __m128i temp2 = VPRE_B;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			acc = _mm_xor_si128_emu(add1, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = VPRE_X;
			_mm_store_si128_emu(prand, tempa2);

			const __m128i temp22 = VPRE_S;
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			acc = _mm_xor_si128_emu(clprod12, acc);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			acc = _mm_xor_si128_emu(clprod22, acc);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandex, tempb2);
			break;
		}
		case 0xc:
		{
			const __m128i temp1 = VPRE_X;
			const __m128i temp2 = VPRE_S;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);

			// cannot be zero here
			const int32_t divisor = (uint32_t)selector;

			acc = _mm_xor_si128_emu(add1, acc);

			const int64_t dividend = _mm_cvtsi128_si64_emu(acc);
                        asm(".global __use_realtime_division\n");
			const __m128i modulo = _mm_cvtsi32_si128_emu(VERUS_ABL_MOD(dividend, divisor));
			acc = _mm_xor_si128_emu(modulo, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			if (dividend & 1)
			{
				const __m128i temp12 = VPRE_Y;
				_mm_store_si128_emu(prandex, tempa2);

				const __m128i temp22 = VPRE_B;
				const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
				const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
				acc = _mm_xor_si128_emu(clprod12, acc);
				const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
				acc = _mm_xor_si128_emu(clprod22, acc);

				const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
				const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
				_mm_store_si128_emu(prand, tempb2);
			}
			else
			{
				const __m128i tempb3 = VPRE_Y;   /* prand == prandex: the reference stores prandex first, so the prand store wins (VerusCoin verus_clhash) */
				_mm_store_si128_emu(prandex, tempa2);
				_mm_store_si128_emu(prand, tempb3);
				const __m128i tempb4 = VPRE_B;
				acc = _mm_xor_si128_emu(tempb4, acc);
			}
			break;
		}
		case 0x10:
		{
			// a few AES operations
			const __m128i *rc = prand;
			__m128i tmp;

			__m128i temp1 = VPRE_S;
			__m128i temp2 = VPRE_B;

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			acc = _mm_xor_si128_emu(temp1, acc);
			acc = _mm_xor_si128_emu(temp2, acc);

			const __m128i tempa1 = VPRE_X;
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(acc, tempa1);

			const __m128i tempa4 = VPRE_Y;   /* prand == prandex: the reference stores prandex first, so the prand store wins (VerusCoin verus_clhash) */
			*prandex = _mm_xor_si128_emu(tempa1, tempa2);
			*prand = tempa4;
			break;
		}
		case 0x14:
		{
			// we'll just call this one the monkins loop, inspired by Chris
			const __m128i *buftmp = pbsf;
			__m128i tmp; // used by MIX2

			int64_t rounds = selector >> 61; // loop randomly between 1 and 8 times
			__m128i *rc = prand;
			uint64_t aesround = 0;
			__m128i onekey, temp1a, temp1b, temp2a, temp2b;

//			do
//			{
//				//std::cout << "acc: " << LEToHex(acc) << ", round check: " << LEToHex((selector & (0x10000000 << rounds))) << std::endl;
//
//				// note that due to compiler and CPUs, we expect this to do:
//				// if (selector & ((0x10000000 << rounds) & 0xffffffff) if rounds != 3 else selector & 0xffffffff80000000):
//				if (selector & ((uint64_t)0x10000000 << rounds))
//				{
//					onekey = _mm_load_si128_emu(rc++);
//					const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : buftmp);
//					const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
//					const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
//					acc = _mm_xor_si128_emu(clprod1, acc);
//				}
//				else
//				{
//					onekey = _mm_load_si128_emu(rc++);
//					__m128i temp2 = _mm_load_si128_emu(rounds & 1 ? buftmp : pbuf);
//					const uint64_t roundidx = aesround++ << 2;
//					AES2(onekey, temp2, roundidx);
//
//					/*
//					std::cout << " onekey1: " << LEToHex(onekey) << std::endl;
//					std::cout << "  temp21: " << LEToHex(temp2) << std::endl;
//					std::cout << "roundkey: " << LEToHex(rc[roundidx]) << std::endl;
//
//					aesenc((unsigned char *)&onekey, (unsigned char *)&(rc[roundidx]));
//
//					std::cout << "onekey2: " << LEToHex(onekey) << std::endl;
//					std::cout << "roundkey: " << LEToHex(rc[roundidx + 1]) << std::endl;
//
//					aesenc((unsigned char *)&temp2, (unsigned char *)&(rc[roundidx + 1]));
//
//					std::cout << " temp22: " << LEToHex(temp2) << std::endl;
//					std::cout << "roundkey: " << LEToHex(rc[roundidx + 2]) << std::endl;
//
//					aesenc((unsigned char *)&onekey, (unsigned char *)&(rc[roundidx + 2]));
//
//					std::cout << "onekey2: " << LEToHex(onekey) << std::endl;
//
//					aesenc((unsigned char *)&temp2, (unsigned char *)&(rc[roundidx + 3]));
//
//					std::cout << " temp22: " << LEToHex(temp2) << std::endl;
//					*/
//
//					MIX2_EMU(onekey, temp2);
//
//					/*
//					std::cout << "onekey3: " << LEToHex(onekey) << std::endl;
//					*/
//
//					acc = _mm_xor_si128_emu(onekey, acc);
//					acc = _mm_xor_si128_emu(temp2, acc);
//				}
//			} while (rounds--);
//
#pragma clang loop unroll(full)
                        //for ( int64_t count = 1; count <= 8; count++ )
                        for ( uint64_t count = 8; count--;  )
                        {
                                if ( rounds >= 0 )
                                {
                                                onekey = _mm_load_si128_emu(rc++);
                                                //printf("selector %" PRIu64 "\n", selector);

                                                if (VERUS_ABL_INNER(selector, rounds))
                                                {
                                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : pbsf);  //rounds is odd
                                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
                                                        const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                                        acc = _mm_xor_si128_emu(clprod1, acc);
                                                }
                                                else
                                                {
                                                        __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbsf : pbuf);  //rounds is odd
                                                        const uint64_t roundidx = aesround++ << 2;
                                                        AES2(onekey, temp2, roundidx);

                                                        MIX2_EMU(onekey, temp2);

                                                        acc ^= onekey ^ temp2;
                                                }
                                rounds--;
                                }
                        }


			const __m128i tempa1 = VPRE_X;
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(acc, tempa1);
			const __m128i tempa4 = VPRE_Y;   /* prand == prandex: the reference stores prandex first, so the prand store wins (VerusCoin verus_clhash) */
			*prandex = _mm_xor_si128_emu(tempa1, tempa2);
			*prand = tempa4;

			break;
		}
		case 0x18:
   {   
             const __m128i *buftmp = pbsf;
                __m128i tmp; // used by MIX2

                int64_t rounds = selector >> 61; // loop randomly between 1 and 8 times
                __m128i *rc = prand;
                __m128i onekey;

//                do
//                {
//                    if (selector & (((uint64_t)0x10000000) << rounds))
//                    {
//                        onekey = _mm_load_si128_emu(rc++);
//                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : buftmp);
//                        onekey = _mm_xor_si128_emu(onekey, temp2);
//                        // cannot be zero here, may be negative
//                        const int32_t divisor = (uint32_t)selector;
//                        const int64_t dividend = _mm_cvtsi128_si64_emu(onekey);
//                        const __m128i modulo = _mm_cvtsi32_si128_emu(dividend % divisor);
//                        acc = _mm_xor_si128_emu(modulo, acc);
//                    }
//                    else
//                    {
//                        onekey = _mm_load_si128_emu(rc++);
//                        __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? buftmp : pbuf);
//                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
//                        onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
//                        const __m128i clprod2 = _mm_mulhrs_epi16_emu(acc, onekey);
//                        acc = _mm_xor_si128_emu(clprod2, acc);
//                    }
//                } while (rounds--);
  
#pragma clang loop unroll(full)
                for ( uint64_t count = 8; count--;  )
                {
                        if ( rounds >= 0 )
                        {
                                    onekey = _mm_load_si128_emu(rc++);
                                    if (VERUS_ABL_INNER(selector, rounds))
                                    {
                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : pbsf );
                                        onekey = _mm_xor_si128_emu(onekey, temp2);
                                        // cannot be zero here, may be negative
  		                        const int32_t divisor = (uint32_t)selector;
                                        const int64_t dividend = _mm_cvtsi128_si64(onekey);
                                        asm(".global __use_realtime_division\n");
                                        const __m128i modulo = _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor));
                                        acc = _mm_xor_si128_emu(modulo, acc);
                                    }
                                    else
                                    {
                                        const __m128i temp4 = _mm_load_si128_emu(rounds & 1 ? pbsf : pbuf);
                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp4);
                                        onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                        const __m128i clprod2 = _mm_mulhrs_epi16_emu(acc, onekey);
                                        acc = _mm_xor_si128_emu(clprod2, acc);
                                    }
                                    rounds--;
                        }
                }


                const __m128i tempa4 = _mm_xor_si128_emu(VPRE_Y, acc);   /* prand == prandex: the reference stores prandex first, so the prand store wins (VerusCoin verus_clhash) */
                _mm_store_si128_emu(prandex, onekey);
                *prand = tempa4;
                break;
            }
		default: 
		{
			const __m128i temp1 = VPRE_B;
			const __m128i temp2 = VPRE_Y;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			acc = _mm_xor_si128_emu(clprod1, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = VPRE_X;
			_mm_store_si128_emu(prand, tempa2);

			acc = _mm_xor_si128_emu(tempa3, acc);
			const __m128i temp4 = VPRE_S;
			acc = _mm_xor_si128(temp4, acc);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandex, tempb2);
		//	break;
		}
		}

		if (V23) acc = verus_v23_step(acc, selector, i, pbuf_copy, prand, prandex);
	}
	return acc;
}
#undef VPRE_X
#undef VPRE_Y
#undef VPRE_B
#undef VPRE_S

VERUS_XF __m128i __verusclmulwithoutreduction64alignedrepeat_port2_2(__m128i *randomsource, const __m128i buf[4], uint64_t keyMask, uint16_t * __restrict fixrand, 
										uint16_t * __restrict fixrandex, __m128i *g_prand, __m128i *g_prandex)
{
	return verusclmul_repeat_port2_2_t<true>(randomsource, buf, keyMask, fixrand, fixrandex, g_prand, g_prandex);
}

#ifdef VERUS_STATS
/* statistics build only: selector of every round of the last x2 call, one row per lane */
uint64_t verus_dbg_sel[2][32];
uint32_t verus_dbg_n;
#endif
#ifdef VERUS_X2
/* One round of the 32-round clhash loop, identical to the loop body of
 * __verusclmulwithoutreduction64alignedrepeat_port2_2 above (generated from it, not rewritten), so two
 * independent nonces can be advanced in lockstep and the out-of-order core can overlap their dependency
 * chains. Each lane has its own key copy: a nonce mutates the key while hashing. */
/* SEL bit 4 (16), "light merge": cases 0, 4, 8 and 0x1c are one template,
 *   X = *A, Y = *B, P, Q = the two buffer words;  acc ^= F1(X, P);  *B = mulhrs(acc, X) ^ X;
 *   acc ^= F2(Y, Q);  *A = mulhrs(acc, Y) ^ Y
 * with F(v, p) = clmul(v ^ p) (CL), clmul(v ^ p) ^ clmul(p) (CL2) or v ^ p (LIN):
 *   case 0:    A = prandex, P = pbsf, F1 = CL,   F2 = CL
 *   case 4:    A = prand,   P = pbuf, F1 = CL2,  F2 = LIN
 *   case 8:    A = prandex, P = pbuf, F1 = LIN,  F2 = CL2
 *   case 0x1c: A = prandex, P = pbuf, F1 = CL,   F2 = LIN
 * so they run as ONE branch-free body (pointer choice by csel, F choice by masks from this table) and the
 * case jump has 5 targets instead of 8, one of them taken half the time. Indirect predictors do better on
 * that (expected mispredicts per round ~0.69 instead of ~0.88 for a last-target style predictor; Exynos
 * Mongoose's VPC predictor and M5's mispredict recovery buffer both cost more per extra target).
 * Rows: mask LIN for F1, mask "add clmul(P)" for F1, same two for F2. */
static const uint64_t verus_light_mask[4][8] __attribute__((aligned(64))) = {
	{ 0, 0,  0, 0,  0, 0,  0, 0 },                                   /* case 0 */
	{ 0, 0,  ~0ULL, ~0ULL,  ~0ULL, ~0ULL,  0, 0 },                   /* case 4 */
	{ ~0ULL, ~0ULL,  0, 0,  0, 0,  ~0ULL, ~0ULL },                   /* case 8 */
	{ 0, 0,  0, 0,  ~0ULL, ~0ULL,  0, 0 },                           /* case 0x1c */
};
FORCE_INLINE __m128i verus_light_f(const __m128i v, const __m128i p, const uint64_t *m)
{
	const __m128i cl = _mm_clmulepi64_si128_emu(v, v, 0x10);
	const __m128i cp = _mm_clmulepi64_si128_emu(p, p, 0x10);
	const uint64x2_t lin = vld1q_u64(m), addp = vld1q_u64(m + 2);
	return vreinterpretq_s64_u64(veorq_u64(vbslq_u64(lin, vreinterpretq_u64_s64(v), vreinterpretq_u64_s64(cl)),
		vandq_u64(addp, vreinterpretq_u64_s64(cp))));
}

/* FIXC >= 0: the case is known at compile time (fused dispatch, SEL bit 3), so the switch folds away. */
/* fold index of a selector: case | rounds << 3 (two instructions on AArch64) */
FORCE_INLINE uint64_t verus_fold_index(uint64_t selector)
{
#if defined(__aarch64__)
	uint64_t x;
	__asm__("lsr %0, %1, #58\n\tbfxil %0, %1, #2, #3" : "=&r"(x) : "r"(selector));
	return x;
#else
	return ((selector >> 58) & ~(uint64_t)7) | ((selector >> 2) & 7);
#endif
}
/* rows in registers (VERUS_RREG): selector & 3 | case << 2 | rounds << 5, also two instructions */
FORCE_INLINE uint64_t verus_rr_index(uint64_t selector)
{
#if defined(__aarch64__)
	uint64_t x;
	__asm__("lsr %0, %1, #56\n\tbfxil %0, %1, #0, #5" : "=&r"(x) : "r"(selector));
	return x;
#else
	return ((selector >> 56) & ~(uint64_t)31) | (selector & 31);
#endif
}
/* SEL bit 25 with rows in registers ("TL", S8 max-effort pass 2026-12-26): the end of every round in a fixed order. The
 * phone's cycle samples of 964232 (job 0254) put ~13.6 cycles of every round on the 10 instructions from the selector
 * move to the case jump: clang 21 issues the two key-position extracts after the index's BFXIL, so the first key load
 * waits ~3 cycles for its UBFX and the jump-table load waits behind it (LSR -> BFXIL ~2 cycles, UBFX -> load address ~3,
 * an LDR Q holds issue 2). Here both extracts issue in the LSR's shadow, the first key load fills the BFXIL -> load gap
 * and the jump-table load goes out as soon as its index is ready, so the jump resolves ~3 cycles sooner. Needs the
 * key loads in front of the jump (bits 12 + 9) and the constant key mask 511 (bit 19). */
/* SEL bit 26 with bit 25 ("RCT"): the 2.3 step's round constant rc = {i + 1, -1} stays in one register for the whole
 * hash; the round end writes the next round's i + 1 into its low lane (one INS in the BFXIL's wait), so no round makes
 * it (MOVI all-ones + ADD + INS, two NEON instructions on a NEON-bound body).
 * SEL bit 27 with bit 25 ("TP"): the bodies take the two key positions (p, q) and the chains' row offset (r, bytes)
 * from the round end instead of extracting them again after the jump: case 0x10 and the chains start their key and
 * row loads one ADD after the jump (the UBFX -> ADD -> LDP start waited ~3 cycles more in the 0254 samples). */
/* SEL bit 22 with bits 25-27 ("RX", S8 max-effort pass 2026-12-26): the case-table index in one instruction. The round
 * end above builds sel[4:0] | sel[63:61] << 5 with LSR then BFXIL; AND with a rotated register gives
 * sel[63:61] | sel[4:0] << 3 in one step (m = 255), and the table is stored in that order (tabx). In the a53fuse test
 * with the miner's own bodies it saved 0.36 cycles per round in one build and cost 0.34 in the next (code placement);
 * in the miner on the S8's A53 it cost 7 cycles per hash (0 of 4 runs better), so it is CI only. The constant is set
 * in the asm, in the selector move's shadow: as an input, clang sets it before the selector move of every round (it
 * has no register to keep it in across the bodies). Bit 22's meaning in the rounds (the FMOV remainder, a 2026-11-30
 * test) is never used by these forms. */
template<bool INC, bool RC, bool TP, bool RX = false>
FORCE_INLINE void verus_rr_tail(const __m128i &acc, const __m128i *rs, const void *const *tab, uint64_t &selv,
		__m128i &kx, __m128i &ky, const void *&tgt, uint64_t &i, __m128i &rcv, uint64_t &p, uint64_t &q, uint64_t &r)
{
	static_assert(!RX || (RC && TP), "rows in registers: bit 22 needs bits 26 and 27");
#if defined(__aarch64__)
	uint64_t ix, j, m;
#define VERUS_RR_TAIL_X(inc, ins, tpi, ix0, ix1, ix2) "fmov %[s], %d[a]\n\t" ix0 inc \
		ix1 \
		"ubfx %[p], %[s], #5, #9\n\t" \
		"ubfx %[q], %[s], #32, #9\n\t" ins \
		ix2 tpi \
		"ldr %q[kx], [%[rs], %[p], lsl #4]\n\t" \
		"ldr %[t], [%[tab], %[ix], lsl #3]\n\t" \
		"ldr %q[ky], [%[rs], %[q], lsl #4]"
#define VERUS_RR_TAIL_O [s] "=&r"(selv), [ix] "=&r"(ix), [p] "=&r"(p), [q] "=&r"(q), [t] "=&r"(tgt), [kx] "=&w"(kx), [ky] "=&w"(ky), [i] "+r"(i)
#define VERUS_RR_TAIL_I [a] "w"(acc), [rs] "r"(rs), [tab] "r"(tab), "m"(*(const __m128i (*)[512])rs)
#define VERUS_RR_TAIL_INC "add %[i], %[i], #1\n\t"   /* the next round's count, in the selector move's shadow */
#define VERUS_RR_TAIL_RCA "add %[j], %[i], #2\n\tadd %[i], %[i], #1\n\t"
#define VERUS_RR_TAIL_RCI "mov %[rc].d[0], %[j]\n\t"
#define VERUS_RR_TAIL_TPI "ubfiz %[r], %[s], #6, #2\n\t"
#define VERUS_RR_TAIL_T(inc, ins, tpi) VERUS_RR_TAIL_X(inc, ins, tpi, "", "lsr %[ix], %[s], #56\n\t", "bfxil %[ix], %[s], #0, #5\n\t")
#define VERUS_RR_TAIL_R(inc, ins, tpi) VERUS_RR_TAIL_X(inc, ins, tpi, "mov %[m], #255\n\t", "and %[ix], %[m], %[s], ror #61\n\t", "")
	if (RX && !INC) __asm__(VERUS_RR_TAIL_R("", "", VERUS_RR_TAIL_TPI) : VERUS_RR_TAIL_O, [r] "=&r"(r), [m] "=&r"(m) : VERUS_RR_TAIL_I);
	else if (RX) __asm__(VERUS_RR_TAIL_R(VERUS_RR_TAIL_RCA, VERUS_RR_TAIL_RCI, VERUS_RR_TAIL_TPI)
		: VERUS_RR_TAIL_O, [j] "=&r"(j), [rc] "+w"(rcv), [r] "=&r"(r), [m] "=&r"(m) : VERUS_RR_TAIL_I);
	else if (!INC) {
		if (TP) __asm__(VERUS_RR_TAIL_T("", "", VERUS_RR_TAIL_TPI) : VERUS_RR_TAIL_O, [r] "=&r"(r) : VERUS_RR_TAIL_I);
		else __asm__(VERUS_RR_TAIL_T("", "", "") : VERUS_RR_TAIL_O : VERUS_RR_TAIL_I);
	} else if (RC && TP) __asm__(VERUS_RR_TAIL_T(VERUS_RR_TAIL_RCA, VERUS_RR_TAIL_RCI, VERUS_RR_TAIL_TPI)
		: VERUS_RR_TAIL_O, [j] "=&r"(j), [rc] "+w"(rcv), [r] "=&r"(r) : VERUS_RR_TAIL_I);
	else if (RC) __asm__(VERUS_RR_TAIL_T(VERUS_RR_TAIL_RCA, VERUS_RR_TAIL_RCI, "")
		: VERUS_RR_TAIL_O, [j] "=&r"(j), [rc] "+w"(rcv) : VERUS_RR_TAIL_I);
	else if (TP) __asm__(VERUS_RR_TAIL_T(VERUS_RR_TAIL_INC, "", VERUS_RR_TAIL_TPI) : VERUS_RR_TAIL_O, [r] "=&r"(r) : VERUS_RR_TAIL_I);
	else __asm__(VERUS_RR_TAIL_T(VERUS_RR_TAIL_INC, "", "") : VERUS_RR_TAIL_O : VERUS_RR_TAIL_I);
	(void)j; (void)m;
#undef VERUS_RR_TAIL_X
#undef VERUS_RR_TAIL_R
#undef VERUS_RR_TAIL_T
#undef VERUS_RR_TAIL_O
#undef VERUS_RR_TAIL_I
#undef VERUS_RR_TAIL_INC
#undef VERUS_RR_TAIL_RCA
#undef VERUS_RR_TAIL_RCI
#undef VERUS_RR_TAIL_TPI
#else
	if (INC) i++;
	if (INC && RC) rcv = _mm_set_epi64x_emu((uint64_t)-1, i + 1);
	selv = (uint64_t)_mm_cvtsi128_si64_emu(acc);
	p = (selv >> 5) & 511; q = (selv >> 32) & 511;
	if (TP) r = (selv & 3) << 6;
	kx = _mm_load_si128_emu(rs + p);
	ky = _mm_load_si128_emu(rs + q);
	tgt = tab[RX ? (((selv & 31) << 3) | (selv >> 61)) : verus_rr_index(selv)];
#endif
}
typedef uint64_t __attribute__((may_alias)) verus_u64_alias;
typedef uint32_t __attribute__((may_alias)) verus_u32_alias;
/* (int32_t)(n % d) as verus_rem_rcp, from SMULH on the signed n: q is the truncated quotient or one toward -inf;
 * subtract b when r >= b (n >= 0) or r > 0 (n < 0) */
FORCE_INLINE uint32_t verus_rem_srcp(int64_t n, uint64_t b, uint64_t m)
{
	const int64_t q = (int64_t)(((__int128)n * (int64_t)m) >> 64);
	const int64_t r = (int64_t)((uint64_t)n - (uint64_t)q * b);
	const int64_t limit = (int64_t)((b - 1) & ~(uint64_t)(n >> 63));
	return (uint32_t)(r > limit ? r - (int64_t)b : r);
}
/* (int32_t)(a % d) for d != 0 with b = |d| and m = UINT64_MAX / b (VERUS_R18) */
FORCE_INLINE uint32_t verus_rem_rcp(int64_t a, uint64_t b, uint64_t m)
{
	const uint64_t ua = a < 0 ? 0 - (uint64_t)a : (uint64_t)a;
	const uint64_t q = (uint64_t)(((unsigned __int128)ua * m) >> 64);
	uint64_t r = ua - q * b;
	r = r >= b ? r - b : r;
	return (uint32_t)(a < 0 ? 0 - r : r);
}
/* the remainder into lane 0 of a vector, upper 96 bits zero: FMOV Sd, Wn (one instruction instead of MOVI + INS) */
FORCE_INLINE __m128i verus_rem_fmov(uint32_t r)
{
#if defined(__aarch64__)
	__m128i v; __asm__("fmov %s0, %w1" : "=w"(v) : "r"(r)); return v;
#else
	return _mm_cvtsi32_si128_emu((int32_t)r);
#endif
}
/* SEL bits 14 / 15 (16384 / 32768) with the threaded dispatch (4096) in 2.3, testing aid "early divide" (reviewer,
 * 2026-12-24): lane 0 (bit 14) / the last lane (bit 15) starts the case 0x0c divide in front of its case jump, in
 * every round, so the divide runs while a mispredicted jump is refetched. The dividend is formed in general
 * registers (low 64 bits of acc ^ *prand ^ *pbsf, as the case does) and is 0 when the round is not case 0x0c (the
 * divider then finishes at once). The case body only does the msub. (Outside the goto dispatch, 8192, bits 14-15
 * are free: there they are the "arms" count.) */
#define VERUS_EDIV0 16384
#define VERUS_EDIV1 32768
struct verus_ediv { uint64_t d; int64_t q; };
FORCE_INLINE verus_ediv verus_ediv0c(uint64_t selv, const __m128i *rs, const __m128i *pcb, uint64_t keyMask, uint64_t rowstride)
{
	/* byte offsets: key word (selv >> 5) & keyMask, buffer row (selv & 3) of rowstride words, its word 1 (pbsf) */
	const uint64_t x = *(const verus_u64_alias *)((const char *)rs + (((selv >> 5) & keyMask) << 4));
	const uint64_t s = *(const verus_u64_alias *)((const char *)(pcb + 1) + ((selv & 3) << (rowstride == 8 ? 7 : 6)));
	const int64_t b = (int64_t)(int32_t)(uint32_t)selv;
	uint64_t d;
	int64_t q;
#if defined(__aarch64__)
	/* csel in asm: in C the compiler turns the zero dividend into a branch around the loads (1 in 8 mispredicts) */
	__asm__("cmp %1, #0xc\n\tcsel %0, %2, xzr, eq" : "=r"(d) : "r"(selv & 0x1c), "r"(selv ^ x ^ s) : "cc");
	/* volatile: the result is only used in the case 0x0c body, and the compiler would sink the divide into it */
	__asm__ volatile("sdiv %0, %1, %2" : "=r"(q) : "r"(d), "r"(b));
#else
	d = ((selv & 0x1c) == 0x0c) ? (selv ^ x ^ s) : 0;
	q = b ? (int64_t)d / b : 0;
#endif
	return verus_ediv{ d, q };
}
/* PI >= 0 (rows in registers, VERUS_RREG): selector & 3 is known at compile time, so every row word is read at a fixed
 * place of pbuf_copy, which the caller keeps in registers. */
/* SEL bit 15 (32768) with rows in registers, "DREM" (VERUS_SEL1=964232 = 931464 + bit 15; S8 max-effort pass, 2026-12-26):
 * case 0x18's remainder one chain step later. On the in-order Cortex-A53 the MSUB right behind its SDIV holds every later
 * instruction until the remainder is in acc (the phone's cycle samples: ~4% of an A53 hash at the divides, ~9 per hash),
 * although the next step's key load, its arm branch and its PMULL don't need the remainder. Here a divide arm only starts its divide and leaves dividend and quotient in g_d / g_q; the next step does the
 * MSUB: a divide arm after its own dividend (the divider is busy until then anyway), a PMULL arm wherever the compiler
 * puts it before the SQRDMULH that reads acc (job 0250: the A53's divider holds issue, work after an SDIV overlaps only
 * ~2 cycles of it, so what this saves is the MSUB -> INS -> EOR chain that used to stall the next step: 1-5 cycles per
 * divide in the a53div test), the chain's end after the last step. Remainders wait in g_m (the low 32 bits that the
 * reference's _mm_cvtsi32_si128 keeps) until a PMULL arm or the end puts them into acc. Each step exists twice, entered
 * after a divide arm (p*, one divide pending) or not (c*), so no arm tests a flag. The empty asm statements keep the MSUB
 * behind the next dividend and hide the quotient, so the compiler can't turn d - q * b back into one remainder. The
 * divisor is never -1 or 0 (case 0x18: bits 3 and 4 set, bit 2 clear). A function of its own: its labels would otherwise
 * be compiled (and only then dropped) in every instantiation of the round code, ~+200 MB per piece with clang 21.
 * Entered at round R (R + 1 rounds); key word of round r: prand[R - r]; returns with f_ok = the last round's onekey. */
template<int SEL, int R, bool G, bool FK>
FORCE_INLINE void verus_g18_chain(__m128i &acc, __m128i &f_ok, const __m128i *prand, const uint64_t selector,
		const __m128i preB, const __m128i preS, const __m128i *pbuf, const __m128i *pbsf, const __m128i kx)
{
	(void)kx;   /* FK (SEL bit 6): the first round's key word, *prand, loaded by the caller (VERUS_FKEY) */
	static_assert((SEL & VERUS_V23) && !(SEL & (2 | 8388608 | VERUS_R18 | VERUS_R18T | VERUS_V23AT)), "DREM: the plain 2.3 divide arm only");
	const __m128i *const f_end = prand + R;
	uint64_t g_d = 0; int64_t g_q = 0; uint32_t g_m = 0;
	/* G (SEL bit 21 with bit 15, VERUS_SEL1=3061384): each dividend from an integer load of the key word's low half,
	 * issued next to the step's LDR Q (volatile, so the compiler doesn't turn it back into an FMOV from that vector),
	 * XORed with the row's low half, held in a general register for the whole chain; the vector XOR + FMOV of the
	 * divide arm go (an FMOV to a general register waits ~3 cycles on the A53). */
	const uint64_t g_rb = G ? *(const verus_u64_alias *)pbuf : 0, g_rs = G ? *(const verus_u64_alias *)pbsf : 0;
	(void)g_rb; (void)g_rs;
#define VERUS_G18_B ((SEL & 512) ? preB : _mm_load_si128_emu(pbuf))
#define VERUS_G18_S ((SEL & 512) ? preS : _mm_load_si128_emu(pbsf))
#define VERUS_G18_DIV ((int64_t)(int32_t)(uint32_t)selector)
#define VERUS_G18_MSUB (g_m ^= (uint32_t)g_d - (uint32_t)g_q * (uint32_t)VERUS_G18_DIV)
#define VERUS_G18(r, n) \
	c##r: { \
		__m128i onekey = (FK && (r) == R) ? kx : _mm_load_si128_emu(f_end - (r)); \
		const uint64_t klo_ = G ? *(volatile const uint64_t *)(const void *)(f_end - (r)) : 0; (void)klo_; \
		if (VERUS_ABL_INNER(selector, r)) { \
			onekey = _mm_xor_si128_emu(onekey, ((r) & 1 ? VERUS_G18_B : VERUS_G18_S)); \
			g_d = G ? klo_ ^ ((r) & 1 ? g_rb : g_rs) : (uint64_t)_mm_cvtsi128_si64(onekey); \
			g_q = (int64_t)g_d / VERUS_G18_DIV; __asm__("" : "+r"(g_q)); \
			f_ok = onekey; \
			goto p##n; \
		} else { \
			const __m128i add1 = _mm_xor_si128_emu(onekey, ((r) & 1 ? VERUS_G18_S : VERUS_G18_B)); \
			onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10); \
			acc = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, onekey), acc); \
			f_ok = onekey; \
			goto c##n; \
		} } \
	p##r: { \
		__m128i onekey = _mm_load_si128_emu(f_end - (r)); \
		const uint64_t klo_ = G ? *(volatile const uint64_t *)(const void *)(f_end - (r)) : 0; (void)klo_; \
		if (VERUS_ABL_INNER(selector, r)) { \
			onekey = _mm_xor_si128_emu(onekey, ((r) & 1 ? VERUS_G18_B : VERUS_G18_S)); \
			const uint64_t d_ = G ? klo_ ^ ((r) & 1 ? g_rb : g_rs) : (uint64_t)_mm_cvtsi128_si64(onekey); \
			__asm__("" : "+r"(g_q) : "r"(d_)); \
			VERUS_G18_MSUB; \
			g_d = d_; g_q = (int64_t)d_ / VERUS_G18_DIV; __asm__("" : "+r"(g_q)); \
			f_ok = onekey; \
			goto p##n; \
		} else { \
			const __m128i add1 = _mm_xor_si128_emu(onekey, ((r) & 1 ? VERUS_G18_S : VERUS_G18_B)); \
			VERUS_G18_MSUB; \
			onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10); \
			acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(g_m)); g_m = 0; \
			acc = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, onekey), acc); \
			f_ok = onekey; \
			goto c##n; \
		} }
	switch (R) { case 7: goto c7; case 6: goto c6; case 5: goto c5; case 4: goto c4; case 3: goto c3; case 2: goto c2; case 1: goto c1; default: goto c0; }
	VERUS_G18(7, 6) VERUS_G18(6, 5) VERUS_G18(5, 4) VERUS_G18(4, 3) VERUS_G18(3, 2) VERUS_G18(2, 1) VERUS_G18(1, 0) VERUS_G18(0, e)
	pe:
	VERUS_G18_MSUB;
	acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(g_m));
	ce:
	return;
#undef VERUS_G18
#undef VERUS_G18_MSUB
#undef VERUS_G18_DIV
#undef VERUS_G18_S
#undef VERUS_G18_B
}
template<int SEL, int FIXC = -1, int PI = -1, bool EXTK = false, bool EKEYS = false, bool SASM = false, bool DREM = false, bool DGPR = false, bool TPTR = false>
FORCE_INLINE void verus_round_port2_2(__m128i &acc, const uint64_t i, __m128i *randomsource,
		const __m128i *pbuf_copy, uint64_t keyMask, uint16_t * __restrict fixrand,
		uint16_t * __restrict fixrandex, __m128i *g_prand, __m128i *g_prandex, uint64_t presel = 0,
		__m128i *xprand = nullptr, __m128i *xprandex = nullptr, const __m128i *xpbuf = nullptr, const __m128i *xpbsf = nullptr,
		const __m128i rcv = __m128i{}, const bool ediv = false, const verus_ediv ed = verus_ediv{ 0, 0 },
		const __m128i kpx = __m128i{}, const __m128i kpy = __m128i{},   /* EXTK with bit 512: *prand / *prandex, loaded by the caller */
		const uint64_t tpi = 0, const uint64_t tpx = 0, const uint64_t trb = 0)   /* TPTR: both key positions and the row's byte offset, from the caller */
{
	__m128i const *pbuf, *pbsf;

		//std::cout << "LOOP " << i << " acc: " << LEToHex(acc) << std::endl;

		/* threaded dispatch (4096): the caller already moved the selector to a general register for its jump */
		/* goto dispatch (8192): the caller also wrote the journal and computed prand, prandex, pbuf, pbsf */
		const uint64_t selector = (SEL & (4096 | 8192)) ? presel : (uint64_t)_mm_cvtsi128_si64_emu(acc);
#ifdef VERUS_STATS
		verus_dbg_sel[(verus_dbg_n++) & 1][i] = selector;
#endif
		const uint64_t selector_fudge = selector & 1 ? 1 : -1 ;

		// get two random locations in the key, which will be mutated and swapped
		/* SEL bit 11 (2048), "lean": fewer instructions in front of the case jump (the same work, bit-exact):
		 * - the journal of touched key positions is ONE 64-bit store of the selector per round (both
		 *   positions are bit fields of it) instead of two 16-bit stores; verus_fixkey_pristine_sel() takes
		 *   the positions from it. fixrand must then hold 32 * 8 bytes; fixrandex is not used.
		 * - pbsf = pbuf -/+ 1 is index (selector & 3) ^ 1 of the same four words
		 * - with fold, the jump index is two instructions (lsr #58 + bfxil) */
		/* SEL bit 16 (65536) without goto / lean, "j32" (Astra round 4, 2026-12-25): the journal holds the round's two
		 * key positions as two 32-bit words side by side, so the restore (verus_fixkey_pristine_j32) loads a round's
		 * pair with one LDP and uses the positions as they are; the 16-bit journal needs shifts and masks there.
		 * fixrand must hold 32 * 8 bytes; fixrandex is not used. */
		constexpr bool J32 = (SEL & 65536) && !(SEL & (2048 | 8192));
		/* SASM: the step's round constant {i + 1, -1} is made here, at the top of the round (the empty volatile asm
		 * stays in front of the journal stores below); clang would make it right before the step, on its chain */
		__m128i rc_sa = _mm_setzero_si128(); (void)rc_sa;
		if (SASM) { rc_sa = _mm_set_epi64x_emu((uint64_t)-1, i + 1); __asm__ volatile("" : "+w"(rc_sa)); }
		if (SEL & 8192) {
		} else if ((SEL & 2048) && !(SEL & 131072)) {
			*(verus_u64_alias *)(fixrand + 4 * i) = selector;
		} else if (J32) {
			verus_u32_alias *j32 = (verus_u32_alias *)fixrand + 2 * i;
			j32[0] = (uint32_t)((selector >> 5) & keyMask); j32[1] = (uint32_t)((selector >> 32) & keyMask);
		} else {
		fixrand[i]  = (uint16_t) (TPTR ? tpi : ((selector >> 5) & keyMask));
		fixrandex[i] = (uint16_t) (TPTR ? tpx : ((selector >>32) & keyMask));
		}
		__m128i *prand = (SEL & 8192) ? xprand : randomsource + (TPTR ? tpi : ((SEL & 2048) || J32) ? ((selector >> 5) & keyMask) : (uint64_t)fixrand[i]);
		__m128i *prandex = (SEL & 8192) ? xprandex : randomsource + (TPTR ? tpx : ((SEL & 2048) || J32) ? ((selector >> 32) & keyMask) : (uint64_t)fixrandex[i]);
		/* 2.3: the values this round stores, handed to the step in registers instead of reloaded (bit-exact:
		 * when prand == prandex the step's *prand ^ *prandex is 0, see verus_v23_step_r) */
		__m128i v23_pr = _mm_setzero_si128(), v23_px = _mm_setzero_si128();
		(void)v23_pr; (void)v23_px;
		/* SASM (rows in registers + SEL bit 14): the two key stores wait for the 2.3 step (verus_v23_step_asm). Every
		 * case reads all its key words before its first store, so only the store order matters, and only when
		 * prand == prandex: v23_last says which store came last. */
		int v23_last = 0; (void)v23_last;
#define VST_PR(v) do { const __m128i vst_ = (v); if (!SASM) _mm_store_si128_emu(prand, vst_); v23_pr = vst_; v23_last = 1; } while (0)
#define VST_PX(v) do { const __m128i vst_ = (v); if (!SASM) _mm_store_si128_emu(prandex, vst_); v23_px = vst_; v23_last = 2; } while (0)
		if (!(SEL & 128)) {   /* bit 128: no journal, the caller restores from a pristine key copy */
			g_prand[i] = *prand;
			g_prandex[i] = *prandex;
		}



		// select random start and order of pbuf processing
		pbuf = (SEL & 8192) ? xpbuf : (TPTR && PI < 0) ? (const __m128i *)((const char *)pbuf_copy + trb)
			: (SEL & VERUS_V23) ? pbuf_copy + ((SEL & VERUS_V23AT) ? 8 : 4) * (PI >= 0 ? (uint64_t)PI : (selector & 3)) : pbuf_copy + (selector & 3);
		pbsf = (SEL & 8192) ? xpbsf : (SEL & VERUS_V23) ? pbuf + 1 : (SEL & 2048) ? pbuf_copy + ((selector & 3) ^ 1) : pbuf - selector_fudge;   /* 2.3: verus_v23_rows */
		/* SEL bit 9 (512), "preload": every case starts by reading *prand, *prandex, *pbuf and *pbsf (before
		 * any store of the round), so they are loaded here, BEFORE the unpredictable case jump. After a
		 * mispredict the case then starts with its operands ready instead of waiting for the loads. */
		__m128i preX, preY, preB, preS;
		if (SEL & 512) { preX = EXTK ? kpx : _mm_load_si128_emu(prand); preY = EXTK ? kpy : _mm_load_si128_emu(prandex); preB = _mm_load_si128_emu(pbuf); preS = _mm_load_si128_emu(pbsf); }
		else { preX = preY = preB = preS = _mm_setzero_si128(); (void)kpx; (void)kpy; }
#define VPRE_X ((SEL & 512) ? preX : _mm_load_si128_emu(prand))
#define VPRE_Y ((SEL & 512) ? preY : _mm_load_si128_emu(prandex))
#define VPRE_B ((SEL & 512) ? preB : _mm_load_si128_emu(pbuf))
#define VPRE_S ((SEL & 512) ? preS : _mm_load_si128_emu(pbsf))
  
   		//fixrand[i] = prand_idx;
		//fixrandex[i] = prandex_idx;


		uint64_t sw = (uint64_t)VERUS_ABL_SWITCH(selector, i);
		if (SEL & 16) {
			/* light merge: cases 0, 4, 8, 0x1c (index 0, 1, 2, 7 -> bit mask 0x87) all jump to case 0 */
			sw = ((0x87u >> ((sw >> 2) & 7)) & 1) ? 0 : sw;
		}
		/* SEL bit 10 (1024), "fold": the round count of cases 0x14 and 0x18 (selector >> 61, 1..8 rounds) is
		 * part of the jump index, and the jump enters the unrolled round chain at the right round (Duff's
		 * device: round r is followed by r-1 .. 0). The jump mispredicts 7 times in 8 anyway; the separate,
		 * equally unpredictable loop exit is gone, and inside a round the selector bit and the buffer word
		 * are constants. Round r of R reads the key word prand[R - r], as the original rc++ does. */
/* with bit 4096 (threaded dispatch in verusclhash_port2_2_xN) FIXC >= 0 is a fold index: case | rounds << 3 */
#define VERUS_FOLD ((SEL & 1024) && (FIXC < 0 || (SEL & (4096 | 8192))))
#define VERUS_CASE(c) (VERUS_FOLD ? (uint64_t)((c) >> 2) : (uint64_t)(c))
#define VERUS_CASEX(c, r) (VERUS_FOLD ? (uint64_t)(((c) >> 2) | ((r) << 3)) : (uint64_t)(0x1000 + (c) * 8 + (r)))   /* dead labels when not folding */
#define VERUS_CASEL(c) (VERUS_FOLD ? (uint64_t)(0x2000 + (c)) : (uint64_t)(c))                                 /* dead label when folding */
#define VERUS_CASE8(c) case VERUS_CASE(c): case VERUS_CASEX(c, 1): case VERUS_CASEX(c, 2): case VERUS_CASEX(c, 3): \
		case VERUS_CASEX(c, 4): case VERUS_CASEX(c, 5): case VERUS_CASEX(c, 6): case VERUS_CASEX(c, 7)
		/* dead labels when not folding; with them all 64 index values have a label (no range check) */
#define VERUS_CASED(r) (VERUS_FOLD ? (uint64_t)(7 | ((r) << 3)) : (uint64_t)(0x3000 + (r)))
		/* Set only by the entry stubs of cases 0x14 / 0x18 (so nothing is added in front of the jump for the
		 * other cases): entering at round r means R == r, so the last round's key word is prand + r. */
		const __m128i *f_end = prand;              /* key word of the last round (round 0) */
		uint64_t f_rb = 0, f_rm = 0;               /* VERUS_R18: |divisor| and its reciprocal (f_rm 0: use the divide) */
		uint64_t f_aes = 0;                        /* AES arms executed so far in case 0x14 */
		__m128i f_hb = acc, f_hs = acc;            /* VERUS_H14: first AES round of pbuf / pbsf, once per 0x14 visit */
		__m128i f_ok = acc;                        /* 'onekey' of the last round in case 0x18 */
		/* index = case | rounds << 3, as lsr #58 + bfxil (two instructions in front of the table load) */
		uint64_t fidx = ((selector >> 58) & ~(uint64_t)7) | ((selector >> 2) & 7);
#if defined(__aarch64__)
		if (VERUS_FOLD && ((SEL & 2048) || (SEL & 524288)) && FIXC < 0) {   /* SEL bit 19 (524288): this two-instruction index without bit 11's other changes (A53 test, 2026-11-30) */
			__asm__("lsr %0, %1, #58\n\tbfxil %0, %1, #2, #3" : "=&r"(fidx) : "r"(selector));
			if (fidx > 63) __builtin_unreachable();
		}
#endif
		switch (FIXC >= 0 ? (uint64_t)FIXC : VERUS_FOLD ? fidx : sw)
		{
		VERUS_CASE8(0):
		if (SEL & 16) {
			const uint64_t c = (selector >> 2) & 3;          /* 0: case 0, 1: case 4, 2: case 8, 3: case 0x1c */
			__m128i *pa = (c == 1) ? prand : prandex;
			__m128i *pb = (c == 1) ? prandex : prand;
			const __m128i *pp = (c == 0) ? pbsf : pbuf;
			const __m128i *pq = (c == 0) ? pbuf : pbsf;
			const uint64_t *mk = verus_light_mask[c];
			/* the buffer words never alias the key, so all loads go first; Y is read before *B is written, as
			 * in every original case (this also keeps the prand == prandex corner identical) */
			const __m128i X = _mm_load_si128_emu(pa);
			const __m128i Y = _mm_load_si128_emu(pb);
			const __m128i P = _mm_load_si128_emu(pp);
			const __m128i Q = _mm_load_si128_emu(pq);
			acc = _mm_xor_si128_emu(acc, verus_light_f(_mm_xor_si128_emu(X, P), P, mk));
			{ const __m128i vb_ = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, X), X); _mm_store_si128_emu(pb, vb_); v23_pr = vb_; }   /* (the 2.3 step only needs the XOR of both) */
			acc = _mm_xor_si128_emu(acc, verus_light_f(_mm_xor_si128_emu(Y, Q), Q, mk + 4));
			{ const __m128i va_ = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, Y), Y); _mm_store_si128_emu(pa, va_); v23_px = va_; }
			break;
		}
		{
			const __m128i temp1 = VPRE_Y;
			const __m128i temp2 = VPRE_S;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			acc = _mm_xor_si128_emu(clprod1, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = VPRE_X;
			VST_PR(tempa2);

			const __m128i temp22 = VPRE_B;
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			acc = _mm_xor_si128_emu(clprod12, acc);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
			VST_PX(_mm_xor_si128_emu(tempb1, temp12));
			break;
		}
		VERUS_CASE8(4):
		{
			const __m128i temp1 = VPRE_X;
			const __m128i temp2 = VPRE_B;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			acc = _mm_xor_si128_emu(clprod1, acc);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			acc = _mm_xor_si128_emu(clprod2, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = VPRE_Y;
			VST_PX(tempa2);

			const __m128i temp22 = VPRE_S;
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			acc = _mm_xor_si128_emu(add12, acc);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			VST_PR(tempb2);
			break;
		}
		VERUS_CASE8(8):
		{
			const __m128i temp1 = VPRE_Y;
			const __m128i temp2 = VPRE_B;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			acc = _mm_xor_si128_emu(add1, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = VPRE_X;
			VST_PR(tempa2);

			const __m128i temp22 = VPRE_S;
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			acc = _mm_xor_si128_emu(clprod12, acc);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			acc = _mm_xor_si128_emu(clprod22, acc);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			VST_PX(tempb2);
			break;
		}
		VERUS_CASE8(0xc):
		{
			const __m128i temp1 = VPRE_X;
			const __m128i temp2 = VPRE_S;
			/* SEL bit 21 (2097152, test 2026-11-30): load *prandex before the divide, so the load overlaps the
			 * SDIV latency. Safe in both arms: nothing in this round stores before they read *prandex. */
			const __m128i y0c = (SEL & 2097152) ? VPRE_Y : temp1;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);

			// cannot be zero here
			const int32_t divisor = (uint32_t)selector;

			acc = _mm_xor_si128_emu(add1, acc);
			if (SEL & 2097152) __asm__ volatile("" : "+w"(acc) : "w"(y0c));   /* the divide waits on this, so the load is issued first */

			const int64_t dividend = ediv ? (int64_t)ed.d : _mm_cvtsi128_si64_emu(acc);
                        asm(".global __use_realtime_division\n");
			__m128i modulo;
#if defined(__aarch64__)
			if (ediv) {   /* early divide (SEL bits 14 / 15): the quotient is ready, only the msub is left */
				modulo = _mm_cvtsi32_si128_emu((int32_t)(uint32_t)((uint64_t)dividend - (uint64_t)ed.q * (uint64_t)(int64_t)divisor));
			} else
			if (SEL & 4194304) {   /* SEL bit 22 (test 2026-11-30): FMOV Sd, Wn puts the remainder in lane 0 and clears the rest */
				const uint32_t r_ = (uint32_t)VERUS_ABL_MOD(dividend, divisor);
				__asm__("fmov %s0, %w1" : "=w"(modulo) : "r"(r_));
			} else
#endif
			modulo = _mm_cvtsi32_si128_emu(VERUS_ABL_MOD(dividend, divisor));
			acc = _mm_xor_si128_emu(modulo, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			if (SEL & 32) {
				/* SEL bit 5 (32): the 50/50 'dividend & 1' choice without a branch. Both arms are computed;
				 * both arms store prandex first and prand last, as the reference does, so the
				 * prand == prandex corner stays identical:
				 *   odd:  *prandex = tempa2; acc ^= clmul(Y ^ Q) ^ clmul(Q); *prand = mulhrs(acc, Y) ^ Y
				 *   even: *prandex = tempa2; *prand = Y;                     acc ^= Q */
				const uint64_t odd = (uint64_t)dividend & 1;
				const __m128i Y = ((SEL & 2097152) ? y0c : VPRE_Y);
				const __m128i Q = VPRE_B;
				const uint64x2_t m = vdupq_n_u64(0 - odd);
				const __m128i v = _mm_xor_si128_emu(Y, Q);
				const __m128i fodd = _mm_xor_si128_emu(_mm_clmulepi64_si128_emu(v, v, 0x10), _mm_clmulepi64_si128_emu(Q, Q, 0x10));
				acc = _mm_xor_si128_emu(acc, vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(fodd), vreinterpretq_u64_s64(Q))));
				const __m128i lastodd = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, Y), Y);
				/* both arms store prandex = tempa2 first, then prand (the reference order) */
				VST_PX(tempa2);
				VST_PR(vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(lastodd), vreinterpretq_u64_s64(Y))));
			} else
			if (dividend & 1)
			{
				const __m128i temp12 = ((SEL & 2097152) ? y0c : VPRE_Y);
				VST_PX(tempa2);

				const __m128i temp22 = VPRE_B;
				const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
				const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
				acc = _mm_xor_si128_emu(clprod12, acc);
				const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
				acc = _mm_xor_si128_emu(clprod22, acc);

				const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, temp12);
				const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
				VST_PR(tempb2);
			}
			else
			{
				const __m128i vy_last = ((SEL & 2097152) ? y0c : VPRE_Y);   /* prand == prandex: prandex is stored first, the prand store wins (as in the reference) */
				VST_PX(tempa2);
				VST_PR(vy_last);
				const __m128i tempb4 = VPRE_B;
				acc = _mm_xor_si128_emu(tempb4, acc);
			}
			break;
		}
		VERUS_CASE8(0x10):
		{
			// a few AES operations
			const __m128i *rc = prand;
			__m128i tmp;

			__m128i temp1, temp2;
			if ((SEL & VERUS_V23AT) && (SEL & VERUS_V23)) {   /* first round from the row: T ^ key */
				temp1 = _mm_xor_si128_emu(_mm_load_si128_emu(pbuf + 5), rc[0]);
				temp2 = _mm_xor_si128_emu(_mm_load_si128_emu(pbuf + 4), rc[1]);
				temp1 = _mm_aesenc_si128(temp1, rc[2]);
				temp2 = _mm_aesenc_si128(temp2, rc[3]);
			} else {
				temp1 = VPRE_S;
				temp2 = VPRE_B;
				if (EKEYS && TPTR && EXTK) AES2K0(temp1, temp2, kpx) else if (EKEYS) AES2K(temp1, temp2, 0) else { AES2(temp1, temp2, 0); }   /* TPTR: rc[0] = *prand, loaded by the caller */
			}
			MIX2_EMU(temp1, temp2);

			if (EKEYS) AES2K(temp1, temp2, 4) else { AES2(temp1, temp2, 4); }
			MIX2_EMU(temp1, temp2);

			if (EKEYS) AES2K(temp1, temp2, 8) else { AES2(temp1, temp2, 8); }
			MIX2_EMU(temp1, temp2);

			acc = _mm_xor_si128_emu(temp1, acc);
			acc = _mm_xor_si128_emu(temp2, acc);

			const __m128i tempa1 = VPRE_X;
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(acc, tempa1);

			{ const __m128i vy_last = VPRE_Y;   /* prand == prandex: prandex is stored first, the prand store wins (as in the reference) */

			  VST_PX(_mm_xor_si128_emu(tempa1, tempa2));

			  VST_PR(vy_last); }
			break;
		}
		case VERUS_CASEL(0x14):
		{
			// we'll just call this one the monkins loop, inspired by Chris
			const __m128i *buftmp = pbsf;
			__m128i tmp; // used by MIX2

			int64_t rounds = selector >> 61; // loop randomly between 1 and 8 times
			__m128i *rc = prand;
			uint64_t aesround = 0;
			__m128i onekey, temp1a, temp1b, temp2a, temp2b;
if (SEL & 4) {
			/* variant x2sel3: case 0x14 without any branch. The loop runs (selector >> 61) + 1 steps; every
			 * step's contribution depends only on the key, the buffer and the selector, never on acc, so all
			 * 8 possible steps are computed (independent, so they run in parallel on an out-of-order core) and
			 * masks keep exactly the steps and arms the original loop would execute. Same result. */
			const int64_t r0 = rounds;
			__m128i sum = _mm_setzero_si128();
#pragma clang loop unroll(full)
			for (int j = 0; j < 8; j++)
			{
				const int64_t rj = r0 - j;                       /* the original 'rounds' at this step */
				const uint64_t active = (rj >= 0) ? 1 : 0;
				const int64_t rs = rj & 7;                       /* any valid shift for inactive steps */
				const uint64_t bit = VERUS_ABL_INNER(selector, rs) ? 1 : 0;
				const __m128i key_j = _mm_load_si128_emu(prand + j);
				const __m128i tc = _mm_load_si128_emu(rs & 1 ? pbuf : pbsf);
				const __m128i addc = _mm_xor_si128_emu(key_j, tc);
				const __m128i clprodc = _mm_clmulepi64_si128_emu(addc, addc, 0x10);
				__m128i ka = key_j;
				__m128i ta = _mm_load_si128_emu(rs & 1 ? pbsf : pbuf);
				{
					const __m128i *rc = prand + j + 1;           /* the original rc after its ++ */
					const uint64_t roundidx = aesround << 2;
					AES2(ka, ta, roundidx);
				}
				MIX2_EMU(ka, ta);
				const __m128i aesv = _mm_xor_si128_emu(ka, ta);
				const uint64x2_t mb = vdupq_n_u64(0 - bit);
				const __m128i contrib = vreinterpretq_s64_u64(vbslq_u64(mb, vreinterpretq_u64_s64(clprodc), vreinterpretq_u64_s64(aesv)));
				sum = _mm_xor_si128_emu(sum, vreinterpretq_s64_u64(vandq_u64(vreinterpretq_u64_s64(contrib), vdupq_n_u64(0 - active))));
				aesround += active & (1 - bit);
			}
			acc = _mm_xor_si128_emu(acc, sum);
			rounds = -1;
			} else {
#pragma clang loop unroll(full)
                        //for ( int64_t count = 1; count <= 8; count++ )
                        for ( uint64_t count = 8; count--;  )
                        {
                                if ( rounds >= 0 )
                                {
                                                onekey = _mm_load_si128_emu(rc++);
                                                //printf("selector %" PRIu64 "\n", selector);

if (SEL & 1) {
                                                /* variant x2sel: both arms are computed and the result is selected
                                                 * without a branch. Neither arm depends on acc until the final XOR, so
                                                 * an out-of-order core runs them ahead; this removes a 50/50 branch
                                                 * per iteration. Same result as the if/else below. */
                                                {
                                                        const uint64_t bit = VERUS_ABL_INNER(selector, rounds) ? 1 : 0;
                                                        const __m128i tc = _mm_load_si128_emu(rounds & 1 ? pbuf : pbsf);
                                                        const __m128i addc = _mm_xor_si128_emu(onekey, tc);
                                                        const __m128i clprodc = _mm_clmulepi64_si128_emu(addc, addc, 0x10);
                                                        __m128i ka = onekey;
                                                        __m128i ta = _mm_load_si128_emu(rounds & 1 ? pbsf : pbuf);
                                                        const uint64_t roundidx = aesround << 2;
                                                        AES2(ka, ta, roundidx);
                                                        MIX2_EMU(ka, ta);
                                                        const __m128i aesv = _mm_xor_si128_emu(ka, ta);
                                                        const uint64x2_t m = vdupq_n_u64(0 - bit);
                                                        acc = _mm_xor_si128_emu(acc, vreinterpretq_s64_u64(vbslq_u64(m,
                                                                vreinterpretq_u64_s64(clprodc), vreinterpretq_u64_s64(aesv))));
                                                        aesround += 1 - bit;
                                                }
} else {
                                                if (VERUS_ABL_INNER(selector, rounds))
                                                {
                                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : pbsf);  //rounds is odd
                                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
                                                        const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                                        acc = _mm_xor_si128_emu(clprod1, acc);
                                                }
                                                else
                                                {
                                                        __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbsf : pbuf);  //rounds is odd
                                                        const uint64_t roundidx = aesround++ << 2;
                                                        AES2(onekey, temp2, roundidx);

                                                        MIX2_EMU(onekey, temp2);

                                                        acc ^= onekey ^ temp2;
                                                }
}
                                rounds--;
                                }
                        }
			}


			const __m128i tempa1 = VPRE_X;
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(acc, tempa1);
			{ const __m128i vy_last = VPRE_Y;   /* prand == prandex: prandex is stored first, the prand store wins (as in the reference) */
			  VST_PX(_mm_xor_si128_emu(tempa1, tempa2));
			  VST_PR(vy_last); }

			break;
		}
		case VERUS_CASEL(0x18):
   {   
             const __m128i *buftmp = pbsf;
                __m128i tmp; // used by MIX2

                int64_t rounds = selector >> 61; // loop randomly between 1 and 8 times
                __m128i *rc = prand;
                __m128i onekey;

//                do
//                {
//                    if (selector & (((uint64_t)0x10000000) << rounds))
//                    {
//                        onekey = _mm_load_si128_emu(rc++);
//                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : buftmp);
//                        onekey = _mm_xor_si128_emu(onekey, temp2);
//                        // cannot be zero here, may be negative
//                        const int32_t divisor = (uint32_t)selector;
//                        const int64_t dividend = _mm_cvtsi128_si64_emu(onekey);
//                        const __m128i modulo = _mm_cvtsi32_si128_emu(dividend % divisor);
//                        acc = _mm_xor_si128_emu(modulo, acc);
//                    }
//                    else
//                    {
//                        onekey = _mm_load_si128_emu(rc++);
//                        __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? buftmp : pbuf);
//                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
//                        onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
//                        const __m128i clprod2 = _mm_mulhrs_epi16_emu(acc, onekey);
//                        acc = _mm_xor_si128_emu(clprod2, acc);
//                    }
//                } while (rounds--);
  
#pragma clang loop unroll(full)
                for ( uint64_t count = 8; count--;  )
                {
                        if ( rounds >= 0 )
                        {
                                    onekey = _mm_load_si128_emu(rc++);
if (SEL & 2) {
                                    /* variant x2sel2: both arms computed, result selected without a branch.
                                     * The divide arm does not depend on acc, so it runs ahead on an
                                     * out-of-order core; the price is a divide on every iteration. */
                                    {
                                        const uint64_t bit = VERUS_ABL_INNER(selector, rounds) ? 1 : 0;
                                        const __m128i td = _mm_load_si128_emu(rounds & 1 ? pbuf : pbsf );
                                        const __m128i okd = _mm_xor_si128_emu(onekey, td);
                                        const int32_t divisor = (uint32_t)selector;
                                        const int64_t dividend = _mm_cvtsi128_si64(okd);
                                        asm(".global __use_realtime_division\n");
                                        const __m128i modulo = _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor));
                                        const __m128i accd = _mm_xor_si128_emu(modulo, acc);
                                        const __m128i tcl = _mm_load_si128_emu(rounds & 1 ? pbsf : pbuf);
                                        const __m128i addc = _mm_xor_si128_emu(onekey, tcl);
                                        const __m128i okc = _mm_clmulepi64_si128_emu(addc, addc, 0x10);
                                        const __m128i accc = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, okc), acc);
                                        const uint64x2_t m = vdupq_n_u64(0 - bit);
                                        acc = vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(accd), vreinterpretq_u64_s64(accc)));
                                        onekey = vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(okd), vreinterpretq_u64_s64(okc)));
                                    }
} else {
                                    if (VERUS_ABL_INNER(selector, rounds))
                                    {
                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbuf : pbsf );
                                        onekey = _mm_xor_si128_emu(onekey, temp2);
                                        // cannot be zero here, may be negative
  		                        const int32_t divisor = (uint32_t)selector;
                                        const int64_t dividend = _mm_cvtsi128_si64(onekey);
                                        asm(".global __use_realtime_division\n");
                                        const __m128i modulo = _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor));
                                        acc = _mm_xor_si128_emu(modulo, acc);
                                    }
                                    else
                                    {
                                        const __m128i temp4 = _mm_load_si128_emu(rounds & 1 ? pbsf : pbuf);
                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp4);
                                        onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                        const __m128i clprod2 = _mm_mulhrs_epi16_emu(acc, onekey);
                                        acc = _mm_xor_si128_emu(clprod2, acc);
                                    }
}
                                    rounds--;
                        }
                }


                { const __m128i vy_last = _mm_xor_si128_emu(VPRE_Y, acc);   /* prand == prandex: prandex is stored first, the prand store wins (as in the reference) */


                  VST_PX(onekey);


                  VST_PR(vy_last); }
                break;
            }
		if (VERUS_FOLD) {
			if (0) {
				/* entry stubs; the empty asm keeps each stub a block of its own, so its two settings are not
				 * moved in front of the case jump */
/* SEL bit 2 with bit 0 (VERUS_H14, reviewer 2026-12-24): the branch-free arms' first AES round of pbuf / pbsf, AESMC(AESE(P, 0)),
				 * once per visit; each arm then starts with AESE(rc[1], hoisted) (AESE xors its two inputs, so the fresh round key
				 * is the overwritten register and the hoisted value survives). clang already shares most of it (two arms per
				 * chain copy), this takes the rest: -18.5 instructions per hash (emulator), bit-exact. */
#define VERUS_H14SET if ((SEL & 1) && (SEL & VERUS_H14)) { \
					f_hb = vreinterpretq_s64_u8(vaesmcq_u8(vaeseq_u8(vreinterpretq_u8_s64(_mm_load_si128_emu(pbuf)), vdupq_n_u8(0)))); \
					f_hs = vreinterpretq_s64_u8(vaesmcq_u8(vaeseq_u8(vreinterpretq_u8_s64(_mm_load_si128_emu(pbsf)), vdupq_n_u8(0)))); }
#define VERUS_S14(r) case VERUS_CASEX(0x14, r): f_aes = 0; f_end = prand + (r); VERUS_H14SET __asm__ volatile(""); goto verus_f14_##r;
				VERUS_S14(7) VERUS_S14(6) VERUS_S14(5) VERUS_S14(4) VERUS_S14(3) VERUS_S14(2) VERUS_S14(1) VERUS_S14(0)
#undef VERUS_S14
#define VERUS_S18(r) case VERUS_CASEX(0x18, r): f_end = prand + (r); \
				if (SEL & (VERUS_R18 | VERUS_R18T)) { \
					const int32_t d_ = (int32_t)(uint32_t)selector; \
					f_rb = d_ < 0 ? 0 - (uint64_t)(int64_t)d_ : (uint64_t)d_; \
					const uint64_t bits_ = (selector >> 28) & ((2ULL << (r)) - 1); \
					f_rm = ((SEL & VERUS_R18) || (bits_ & (bits_ - 1))) ? UINT64_MAX / f_rb : 0; \
				} \
				__asm__ volatile(""); \
				if constexpr (DREM) { verus_g18_chain<SEL, r, DGPR, ((SEL & 64) && EXTK && FIXC >= 0)>(acc, f_ok, prand, selector, preB, preS, pbuf, pbsf, kpx); goto verus_f18_tail; } \
				goto verus_f18_##r;
				VERUS_S18(7) VERUS_S18(6) VERUS_S18(5) VERUS_S18(4) VERUS_S18(3) VERUS_S18(2) VERUS_S18(1) VERUS_S18(0)
#undef VERUS_S18
			}
/* SEL bit 6 (64) with rows in registers and bit 12 (VERUS_SEL1=964296 = 964232 + bit 6; S8 max-effort pass, 2026-12-26):
 * a chain body (FIXC = case | rounds << 3) takes its first round's key word, *prand, from kpx, which the previous body
 * loaded in front of the jump, instead of loading it again at its top (bit 6's other meaning, the generic fold path, is
 * never used by these forms) */
#define VERUS_FKEY(r) (((SEL & 64) && EXTK && FIXC >= 0 && (r) == (FIXC >> 3)) ? kpx : _mm_load_si128_emu(f_end - (r)))
#define VERUS_F14(r) verus_f14_##r: { \
			__m128i onekey = VERUS_FKEY(r); \
			const __m128i *rc = f_end - (r) + 1; __m128i tmp; \
			if (SEL & 1) { \
				const uint64_t bit = VERUS_ABL_INNER(selector, r) ? 1 : 0; \
				const __m128i tc = _mm_load_si128_emu((r) & 1 ? pbuf : pbsf); \
				const __m128i addc = _mm_xor_si128_emu(onekey, tc); \
				const __m128i clprodc = _mm_clmulepi64_si128_emu(addc, addc, 0x10); \
				const uint64_t roundidx = f_aes << 2; \
				__m128i ta; \
				if (SEL & VERUS_H14) { \
					ta = (r) & 1 ? f_hs : f_hb; \
					onekey = _mm_aesenc_si128(onekey, rc[roundidx]); \
					onekey = _mm_aesenc_si128(onekey, rc[roundidx + 2]); \
					ta = _mm_xor_si128_emu(vreinterpretq_s64_u8(vaesmcq_u8(vaeseq_u8(vreinterpretq_u8_s64(rc[roundidx + 1]), vreinterpretq_u8_s64(ta)))), rc[roundidx + 3]); \
				} else { \
					ta = _mm_load_si128_emu((r) & 1 ? pbsf : pbuf); \
					AES2(onekey, ta, roundidx); \
				} \
				MIX2_EMU(onekey, ta); \
				const __m128i aesv = _mm_xor_si128_emu(onekey, ta); \
				const uint64x2_t m = vdupq_n_u64(0 - bit); \
				acc = _mm_xor_si128_emu(acc, vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(clprodc), vreinterpretq_u64_s64(aesv)))); \
				f_aes += 1 - bit; \
			} else if (VERUS_ABL_INNER(selector, r)) { \
				const __m128i temp2 = ((r) & 1 ? VPRE_B : VPRE_S); \
				const __m128i add1 = _mm_xor_si128_emu(onekey, temp2); \
				const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10); \
				acc = _mm_xor_si128_emu(clprod1, acc); \
			} else if ((SEL & VERUS_V23AT) && (SEL & VERUS_V23)) { \
				__m128i temp2 = _mm_load_si128_emu((r) & 1 ? pbuf + 5 : pbuf + 4);   /* T of pbsf / pbuf */ \
				const uint64_t roundidx = f_aes++ << 2; \
				onekey = _mm_aesenc_si128(onekey, rc[roundidx]); \
				temp2 = _mm_xor_si128_emu(temp2, rc[roundidx + 1]); \
				onekey = _mm_aesenc_si128(onekey, rc[roundidx + 2]); \
				temp2 = _mm_aesenc_si128(temp2, rc[roundidx + 3]); \
				MIX2_EMU(onekey, temp2); \
				acc = _mm_xor_si128_emu(acc, _mm_xor_si128_emu(onekey, temp2)); \
			} else { \
				__m128i temp2 = ((r) & 1 ? VPRE_S : VPRE_B); \
				const uint64_t roundidx = f_aes++ << 2; \
				if (EKEYS) AES2K(onekey, temp2, roundidx) else { AES2(onekey, temp2, roundidx); } \
				MIX2_EMU(onekey, temp2); \
				acc = _mm_xor_si128_emu(acc, _mm_xor_si128_emu(onekey, temp2)); \
			} \
			(void)rc; (void)tmp; }
			VERUS_F14(7) VERUS_F14(6) VERUS_F14(5) VERUS_F14(4) VERUS_F14(3) VERUS_F14(2) VERUS_F14(1) VERUS_F14(0)
#undef VERUS_F14
			{
				const __m128i tempa1 = VPRE_X;
				const __m128i tempa2 = _mm_mulhrs_epi16_emu(acc, tempa1);
				{ const __m128i vy_last = VPRE_Y;   /* prand == prandex: prandex is stored first, the prand store wins (as in the reference) */
				  VST_PX(_mm_xor_si128_emu(tempa1, tempa2));
				  VST_PR(vy_last); }
			}
			break;
#define VERUS_F18(r) verus_f18_##r: { \
			__m128i onekey = VERUS_FKEY(r); \
			if (SEL & 2) { \
				const uint64_t bit = VERUS_ABL_INNER(selector, r) ? 1 : 0; \
				const __m128i td = _mm_load_si128_emu((r) & 1 ? pbuf : pbsf); \
				const __m128i okd = _mm_xor_si128_emu(onekey, td); \
				const int32_t divisor = (uint32_t)selector; \
				const int64_t dividend = _mm_cvtsi128_si64(okd); \
				/* with bit 25 the remainder from the visit's reciprocal (no divide per arm, reviewer 2026-12-24) */ \
				const __m128i modulo = ((SEL & VERUS_R18) || ((SEL & VERUS_R18T) && f_rm)) ? _mm_cvtsi32_si128((int32_t)((SEL & VERUS_R18S) ? verus_rem_srcp(dividend, f_rb, f_rm) : verus_rem_rcp(dividend, f_rb, f_rm))) : \
					(SEL & 8388608) ? verus_rem_fmov((uint32_t)VERUS_ABL_MOD(dividend, divisor)) : _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor)); /* SEL bit 23: FMOV (test 2026-11-30) */ \
				const __m128i accd = _mm_xor_si128_emu(modulo, acc); \
				const __m128i tcl = _mm_load_si128_emu((r) & 1 ? pbsf : pbuf); \
				const __m128i addc = _mm_xor_si128_emu(onekey, tcl); \
				const __m128i okc = _mm_clmulepi64_si128_emu(addc, addc, 0x10); \
				const __m128i accc = _mm_xor_si128_emu(_mm_mulhrs_epi16_emu(acc, okc), acc); \
				const uint64x2_t m = vdupq_n_u64(0 - bit); \
				acc = vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(accd), vreinterpretq_u64_s64(accc))); \
				f_ok = vreinterpretq_s64_u64(vbslq_u64(m, vreinterpretq_u64_s64(okd), vreinterpretq_u64_s64(okc))); \
			} else if (VERUS_ABL_INNER(selector, r)) { \
				const __m128i temp2 = ((r) & 1 ? VPRE_B : VPRE_S); \
				onekey = _mm_xor_si128_emu(onekey, temp2); \
				const int32_t divisor = (uint32_t)selector; \
				const int64_t dividend = _mm_cvtsi128_si64(onekey); \
				const __m128i modulo = ((SEL & VERUS_R18) || ((SEL & VERUS_R18T) && f_rm)) ? _mm_cvtsi32_si128((int32_t)((SEL & VERUS_R18S) ? verus_rem_srcp(dividend, f_rb, f_rm) : verus_rem_rcp(dividend, f_rb, f_rm))) : \
					(SEL & 8388608) ? verus_rem_fmov((uint32_t)VERUS_ABL_MOD(dividend, divisor)) : _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor)); /* SEL bit 23: FMOV (test 2026-11-30) */ \
				acc = _mm_xor_si128_emu(modulo, acc); \
				f_ok = onekey; \
			} else { \
				const __m128i temp4 = ((r) & 1 ? VPRE_S : VPRE_B); \
				const __m128i add1 = _mm_xor_si128_emu(onekey, temp4); \
				onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10); \
				const __m128i clprod2 = _mm_mulhrs_epi16_emu(acc, onekey); \
				acc = _mm_xor_si128_emu(clprod2, acc); \
				f_ok = onekey; \
			} }
			VERUS_F18(7) VERUS_F18(6) VERUS_F18(5) VERUS_F18(4) VERUS_F18(3) VERUS_F18(2) VERUS_F18(1) VERUS_F18(0)
#undef VERUS_F18
#undef VERUS_FKEY
			verus_f18_tail: __attribute__((unused));   /* DREM chains (verus_g18_chain) end here */
			{ const __m128i vy_last = _mm_xor_si128_emu(VPRE_Y, acc);   /* prand == prandex: prandex is stored first, the prand store wins (as in the reference) */
			  VST_PX(f_ok);
			  VST_PR(vy_last); }
			break;
		}
		case VERUS_CASED(0): case VERUS_CASED(1): case VERUS_CASED(2): case VERUS_CASED(3):
		case VERUS_CASED(4): case VERUS_CASED(5): case VERUS_CASED(6): case VERUS_CASED(7):
		verus_case_1c:
		{
			const __m128i temp1 = VPRE_B;
			const __m128i temp2 = VPRE_Y;
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			acc = _mm_xor_si128_emu(clprod1, acc);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(acc, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = VPRE_X;
			VST_PR(tempa2);

			acc = _mm_xor_si128_emu(tempa3, acc);
			const __m128i temp4 = VPRE_S;
			acc = _mm_xor_si128(temp4, acc);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(acc, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			VST_PX(tempb2);
			break;
		}
		default:
			/* lean + fold: the index comes from inline asm, so tell the compiler that every value has a
			 * label (no range check in front of the table jump) */
			if (VERUS_FOLD && (SEL & 2048) && FIXC < 0) __builtin_unreachable();
			goto verus_case_1c;
		}

		/* SEL bit 20 (VERUS_V23): VerusHash 2.3. The goto dispatch (8192) runs cases 0x14 / 0x18 outside this
		 * function and passes round 0, so it has no 2.3 form. */
		static_assert(!((SEL & VERUS_V23) && (SEL & 8192)), "VerusHash 2.3 is not implemented for the goto dispatch");
		/* (all 2.3 callers of this function are in verusclhash_port2_2_xN, whose pc has the table) */
#if defined(__aarch64__) && defined(__GNUC__)
		if constexpr (SASM) {
			static_assert(!SASM || ((SEL & VERUS_V23) && !(SEL & (VERUS_V23EM | VERUS_V23RC | VERUS_V23AT))), "the fixed-order 2.3 step: plain 2.3 only");
			if (__builtin_expect(prand == prandex, 0)) {
				/* both stores in the case's order (the last one wins), so that both values are made on both paths
				 * (clang would otherwise sink the unused one behind this branch, onto the step's chain) */
				if (v23_last == 2) { _mm_store_si128_emu(prand, v23_pr); _mm_store_si128_emu(prandex, v23_px); }
				else { _mm_store_si128_emu(prandex, v23_px); _mm_store_si128_emu(prand, v23_pr); }
				acc = verus_v23_step_row(acc, i, pbuf, v23_pr, v23_px, true);
			} else
				acc = verus_v23_step_asm(acc, v23_pr, v23_px, _mm_load_si128_emu(pbuf + 2), _mm_load_si128_emu(pbuf + 3),
					rc_sa, prand, prandex);
		} else
#endif
		if (SEL & VERUS_V23) acc = verus_v23_step_row(acc, i, pbuf, v23_pr, v23_px, prand == prandex, (SEL & VERUS_V23EM) != 0,
			(SEL & VERUS_V23RC) != 0, rcv);
#undef VST_PR
#undef VST_PX
	}

#undef VERUS_FOLD
#undef VERUS_CASE
#undef VERUS_CASEX
#undef VERUS_CASEL
#undef VERUS_CASE8
#undef VERUS_CASED
#undef VPRE_X
#undef VPRE_Y
#undef VPRE_B
#undef VPRE_S
/* N independent nonces in lockstep (N = 2..4), each lane with its own key. Round code is the same as the
 * single-nonce loop; only the order of execution differs. */
#if defined(__GNUC__)
/* SEL bit 13 (8192), "goto": the case jump of each lane is ONE computed goto through a table of label addresses
 * (ldr + br: no adr/add, one step less between the selector and the jump than the compiler's switch table).
 * The whole round set-up (journal store, prand, prandex, pbuf, pbsf) stays in front of the jump. Needs fold
 * (1024), lean (2048) and the pristine restore (128).
 * SEL bits 14-15 (16384, 32768) = A, "arms": the arm choices of the LAST A rounds of cases 0x14 / 0x18 (rounds
 * 0 .. A-1 test the fixed selector bits 28 .. 28+A-1) are part of the jump index too. The case jump mispredicts
 * anyway; with A arms known at the jump, those 50/50 arm branches are gone. The round chain of the two cases
 * exists 2^A times (one copy per arm combination; rounds >= A keep their branch), the tables hold 2^A x 64
 * addresses per lane.
 * One jump site per lane: the empty asm goto in front of 'goto vgb_disp' keeps the compiler from copying the
 * jump block to the end of every lane-0 case. SEL bit 16 (65536), "dup", leaves that copying to the compiler
 * (lane 0's cases then end with their own jump for lane 1, no branch back to a shared block).
 * Cases 0x14 / 0x18 here: prand itself walks over the key words of the rounds (round r of an entry at R reads
 * prand[R - r], as the original rc++ does); the last step recomputes the original prand from the selector. */
#if defined(__aarch64__)
#define VERUS_GT_LOAD(tgt, row, fi) __asm__("ldr %0, [%1, %2, lsl #3]" : "=r"(tgt) : "r"(row), "r"(fi))
#else
#define VERUS_GT_LOAD(tgt, row, fi) tgt = (row)[fi]
#endif
/* The jump block of a lane: 11 instructions (13 with arms); between the selector and the jump: fmov, lsr,
 * bfxil, ldr, br. The empty asm statements pin values to registers at this point: the accumulator (so this
 * lane's set-up is not hoisted into the other lane's block), the prandex pointer (otherwise every case starts
 * with a shift of the index). The table load is written out because the compiler splits it into add + ldr. */
#define VERUS_GT_DISP(TAB, l, AM) { \
	__asm__("" : "+w"(ac[l])); \
	selv = (uint64_t)_mm_cvtsi128_si64_emu(ac[l]); \
	*(verus_u64_alias *)((char *)frl[l] + i8) = selv; \
	prand = rsl[l] + ((selv >> 5) & keyMask); prandex = rsl[l] + ((selv >> 32) & keyMask); \
	__asm__("" : "+r"(prandex)); \
	pbi = selv & 3; psi = pbi ^ 1; \
	const void *const *row = (AM) ? (TAB) + (((selv >> 28) & (AM)) << 6) : (TAB); \
	const uint64_t fi = verus_fold_index(selv); const void *tgt; \
	VERUS_GT_LOAD(tgt, row, fi); \
	goto *tgt; }
#define VERUS_GT_SIMPLE(P, l, k, AFTER) P##c##k: \
	verus_round_port2_2<SEL, k>(ac[l], 0, rsl[l], pcb[l], keyMask, nullptr, nullptr, nullptr, nullptr, selv, prand, prandex, pcb[l] + pbi, pcb[l] + psi); AFTER
#define VERUS_GT_BIT(A, a, r) ((r) < (A) ? ((((a) >> (r)) & 1) != 0) : (VERUS_ABL_INNER(selv, r) != 0))
#define VERUS_GT_R14(P, l, A, a, r) P##f14_##a##_##r: { \
	__m128i onekey = _mm_load_si128_emu(prand); \
	const __m128i *rc = ++prand; __m128i tmp; \
	if (VERUS_GT_BIT(A, a, r)) { \
		const __m128i temp2 = _mm_load_si128_emu((r) & 1 ? pcb[l] + pbi : pcb[l] + psi); \
		const __m128i add1 = _mm_xor_si128_emu(onekey, temp2); \
		const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10); \
		ac[l] = _mm_xor_si128_emu(clprod1, ac[l]); \
	} else { \
		__m128i temp2 = _mm_load_si128_emu((r) & 1 ? pcb[l] + psi : pcb[l] + pbi); \
		const uint64_t roundidx = f_aes++ << 2; \
		AES2(onekey, temp2, roundidx); \
		MIX2_EMU(onekey, temp2); \
		ac[l] = _mm_xor_si128_emu(ac[l], _mm_xor_si128_emu(onekey, temp2)); \
	} (void)rc; (void)tmp; }
#define VERUS_GT_R18(P, l, A, a, r) P##f18_##a##_##r: { \
	__m128i onekey = _mm_load_si128_emu(prand); prand++; \
	if (VERUS_GT_BIT(A, a, r)) { \
		const __m128i temp2 = _mm_load_si128_emu((r) & 1 ? pcb[l] + pbi : pcb[l] + psi); \
		onekey = _mm_xor_si128_emu(onekey, temp2); \
		const int32_t divisor = (uint32_t)selv; \
		const int64_t dividend = _mm_cvtsi128_si64(onekey); \
		const __m128i modulo = _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor)); \
		ac[l] = _mm_xor_si128_emu(modulo, ac[l]); \
	} else { \
		const __m128i temp4 = _mm_load_si128_emu((r) & 1 ? pcb[l] + psi : pcb[l] + pbi); \
		const __m128i add1 = _mm_xor_si128_emu(onekey, temp4); \
		onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10); \
		const __m128i clprod2 = _mm_mulhrs_epi16_emu(ac[l], onekey); \
		ac[l] = _mm_xor_si128_emu(clprod2, ac[l]); \
	} f_ok = onekey; }
#define VERUS_GT_COPY(P, l, A, a, AFTER) \
	VERUS_GT_R14(P, l, A, a, 7) VERUS_GT_R14(P, l, A, a, 6) VERUS_GT_R14(P, l, A, a, 5) VERUS_GT_R14(P, l, A, a, 4) \
	VERUS_GT_R14(P, l, A, a, 3) VERUS_GT_R14(P, l, A, a, 2) VERUS_GT_R14(P, l, A, a, 1) VERUS_GT_R14(P, l, A, a, 0) \
	{ __m128i *p0 = rsl[l] + ((selv >> 5) & keyMask); \
	  const __m128i tempa1 = _mm_load_si128_emu(p0); \
	  const __m128i tempa2 = _mm_mulhrs_epi16_emu(ac[l], tempa1); \
	  const __m128i vy_last = _mm_load_si128_emu(prandex);   /* prandex first, prand last (reference order) */ \
	  *prandex = _mm_xor_si128_emu(tempa1, tempa2); \
	  *p0 = vy_last; \
	  f_aes = 0; } AFTER \
	VERUS_GT_R18(P, l, A, a, 7) VERUS_GT_R18(P, l, A, a, 6) VERUS_GT_R18(P, l, A, a, 5) VERUS_GT_R18(P, l, A, a, 4) \
	VERUS_GT_R18(P, l, A, a, 3) VERUS_GT_R18(P, l, A, a, 2) VERUS_GT_R18(P, l, A, a, 1) VERUS_GT_R18(P, l, A, a, 0) \
	{ __m128i *p0 = rsl[l] + ((selv >> 5) & keyMask); \
	  const __m128i vy_last = _mm_xor_si128_emu(_mm_load_si128_emu(prandex), ac[l]);   /* prandex first (reference order) */ \
	  _mm_store_si128_emu(prandex, f_ok); \
	  *p0 = vy_last; } AFTER
#define VERUS_GT_COPIES_0(P, l, A, AFTER) VERUS_GT_COPY(P, l, A, 0, AFTER)
#define VERUS_GT_COPIES_1(P, l, A, AFTER) VERUS_GT_COPY(P, l, A, 0, AFTER) VERUS_GT_COPY(P, l, A, 1, AFTER)
#define VERUS_GT_COPIES_2(P, l, A, AFTER) VERUS_GT_COPY(P, l, A, 0, AFTER) VERUS_GT_COPY(P, l, A, 1, AFTER) \
	VERUS_GT_COPY(P, l, A, 2, AFTER) VERUS_GT_COPY(P, l, A, 3, AFTER)
#define VERUS_GT_LANE(P, l, A, AFTER) \
	VERUS_GT_SIMPLE(P, l, 0, AFTER) VERUS_GT_SIMPLE(P, l, 1, AFTER) VERUS_GT_SIMPLE(P, l, 2, AFTER) \
	VERUS_GT_SIMPLE(P, l, 3, AFTER) VERUS_GT_SIMPLE(P, l, 4, AFTER) VERUS_GT_SIMPLE(P, l, 7, AFTER) \
	VERUS_GT_COPIES_##A(P, l, A, AFTER)
/* table row r: jump indices r*8 .. r*8+7 = the eight cases with (selector >> 61) == r */
#define VERUS_GT_ROW(P, a, r) &&P##c0, &&P##c1, &&P##c2, &&P##c3, &&P##c4, &&P##f14_##a##_##r, &&P##f18_##a##_##r, &&P##c7
#define VERUS_GT_TAB(P, a) { VERUS_GT_ROW(P, a, 0), VERUS_GT_ROW(P, a, 1), VERUS_GT_ROW(P, a, 2), VERUS_GT_ROW(P, a, 3), \
	VERUS_GT_ROW(P, a, 4), VERUS_GT_ROW(P, a, 5), VERUS_GT_ROW(P, a, 6), VERUS_GT_ROW(P, a, 7) }
#define VERUS_GT_TABS_0(P) VERUS_GT_TAB(P, 0)
#define VERUS_GT_TABS_1(P) VERUS_GT_TAB(P, 0), VERUS_GT_TAB(P, 1)
#define VERUS_GT_TABS_2(P) VERUS_GT_TAB(P, 0), VERUS_GT_TAB(P, 1), VERUS_GT_TAB(P, 2), VERUS_GT_TAB(P, 3)
#define VERUS_GOTO_FUNC(NAME, A) \
template<int N, int SEL> \
static __attribute__((noinline)) void NAME(__m128i *acc, __m128i *const *rs, const __m128i (*pc)[4], uint16_t *const *fr, uint64_t keyMask) \
{ \
	static const void *const tab_a[1 << (A)][64] = { VERUS_GT_TABS_##A(vga_) }; \
	static const void *const tab_b[1 << (A)][64] = { VERUS_GT_TABS_##A(vgb_) }; \
	uint64_t i8 = 0, selv = 0, f_aes = 0, pbi = 0, psi = 0;   /* i8: round number x 8 (journal offset) */ \
	__m128i *prand = nullptr, *prandex = nullptr; \
	__m128i ac[2] = { acc[0], acc[N - 1] }; \
	__m128i f_ok = ac[0]; \
	__m128i *rsl[2] = { rs[0], rs[N - 1] }; \
	uint16_t *frl[2] = { fr[0], fr[N - 1] }; \
	const __m128i *pcb[2] = { pc[0], pc[N - 1] }; \
	__asm__("" : "+r"(pcb[0])); __asm__("" : "+r"(pcb[1])); \
	const void *const *ta = &tab_a[0][0]; const void *const *tb = &tab_b[0][0];   /* table addresses in registers */ \
	__asm__("" : "+r"(ta)); __asm__("" : "+r"(tb)); \
	goto vga_disp; \
	vga_disp: VERUS_GT_DISP(ta, 0, (1 << (A)) - 1) \
	vgb_disp: VERUS_GT_DISP(tb, N - 1, (1 << (A)) - 1) \
	VERUS_GT_LANE(vga_, 0, A, { if (N == 2) { if (!(SEL & 65536)) __asm__ goto("" : : : : vgb_disp); goto vgb_disp; } if ((i8 += 8) == 256) goto vg_done; goto vga_disp; }) \
	VERUS_GT_LANE(vgb_, N - 1, A, { if ((i8 += 8) == 256) goto vg_done; goto vga_disp; }) \
	vg_done: acc[0] = ac[0]; if (N == 2) acc[N - 1] = ac[N - 1]; \
}
VERUS_GOTO_FUNC(verus_goto_a0, 0)
VERUS_GOTO_FUNC(verus_goto_a1, 1)
VERUS_GOTO_FUNC(verus_goto_a2, 2)
/* only the (N, SEL) pairs that ask for it instantiate a goto function (A = -1: not this variant) */
template<int N, int SEL, int A> struct verus_goto_sel {
	FORCE_INLINE void run(__m128i *, __m128i *const *, const __m128i (*)[4], uint16_t *const *, uint64_t) {} };
template<int N, int SEL> struct verus_goto_sel<N, SEL, 0> {
	FORCE_INLINE void run(__m128i *acc, __m128i *const *rs, const __m128i (*pc)[4], uint16_t *const *fr, uint64_t keyMask) { verus_goto_a0<N, SEL>(acc, rs, pc, fr, keyMask); } };
template<int N, int SEL> struct verus_goto_sel<N, SEL, 1> {
	FORCE_INLINE void run(__m128i *acc, __m128i *const *rs, const __m128i (*pc)[4], uint16_t *const *fr, uint64_t keyMask) { verus_goto_a1<N, SEL>(acc, rs, pc, fr, keyMask); } };
template<int N, int SEL> struct verus_goto_sel<N, SEL, 2> {
	FORCE_INLINE void run(__m128i *acc, __m128i *const *rs, const __m128i (*pc)[4], uint16_t *const *fr, uint64_t keyMask) { verus_goto_a2<N, SEL>(acc, rs, pc, fr, keyMask); } };
#endif


#if defined(__GNUC__)
/* SEL bit 3 with the threaded dispatch (4096), "fused pair": its own function, because a function whose label addresses
 * are taken is never inlined and two such dispatch blocks cannot share one function (see verusclhash_port2_2_xN) */
template<int SEL>
static __attribute__((noinline)) void verus_fused_pair(__m128i *acc_io, __m128i *const *rs_in, const __m128i *pc0, const __m128i *pc1,
		uint16_t *const *fr_in, uint16_t *const *fre_in, __m128i *const *gp_in, __m128i *const *gpx_in, uint64_t keyMask)
{
	__m128i acc[2] = { acc_io[0], acc_io[1] };
	__m128i *rs[2] = { rs_in[0], rs_in[1] };
	uint16_t * __restrict fr[2] = { fr_in[0], fr_in[1] }; uint16_t * __restrict fre[2] = { fre_in[0], fre_in[1] };
	__m128i *gp[2] = { gp_in[0], gp_in[1] }, *gpx[2] = { gpx_in[0], gpx_in[1] };
	const __m128i *pcb[2] = { pc0, pc1 };
	__asm__("" : "+r"(pcb[0])); __asm__("" : "+r"(pcb[1]));
	/* SEL bit 3 with the threaded dispatch (4096), "fused pair" (reviewer, 2026-12-24): ONE 64-way jump per round
	 * on the pair (case of lane 0, case of lane 1), from a table of label addresses, no sorting, no extra keys.
	 * Only pairs of straight-line cases (0x00 0x04 0x08 0x0c 0x10 0x1c, 36 of 64) get one block with both bodies.
	 * A pair with one loop case (0x14 / 0x18) runs the straight lane's body, then the loop lane's fold-index jump
	 * (its round count, as in the threaded dispatch); two loop cases take both lanes' fold-index jumps.
	 * Jumps per round: 1 (36/64), 2 (24/64), 3 (4/64), against 2 in the threaded dispatch. The lanes stay
	 * independent, so running lane 1 before lane 0 in a round (loop case in lane 0) gives the same hashes.
	 * Every block ends with its own copy of the next round's pair jump. */
	static_assert(!(SEL & (VERUS_EDIV0 | VERUS_EDIV1)), "the fused pair dispatch has no early divide");
	uint64_t i = 0, sa, sb;
	__m128i rcv = vreinterpretq_s64_u64((uint64x2_t){ 1, ~0ULL });
	__m128i rcdec = vreinterpretq_s64_u64((uint64x2_t){ ~0ULL, 0 }); __asm__("" : "+w"(rcdec));
#define VERUS_FP_LANETAB(P) { \
		&&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##5,  &&P##6,  &&P##7,  &&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##13, &&P##14, &&P##7, \
		&&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##21, &&P##22, &&P##7, &&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##29, &&P##30, &&P##7, \
		&&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##37, &&P##38, &&P##7, &&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##45, &&P##46, &&P##7, \
		&&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##53, &&P##54, &&P##7, &&P##0, &&P##1, &&P##2, &&P##3, &&P##4, &&P##61, &&P##62, &&P##7 }
	/* lane 0 then lane 1 (two loop cases), lane 1 alone; lane 0 alone (loop case in lane 0, lane 1 already done):
	 * only its 16 loop-case bodies are reachable, the other entries point at the straight bodies of tab_a */
	static const void *const tab_a[64] = VERUS_FP_LANETAB(verus_fpa_);
	static const void *const tab_b[64] = VERUS_FP_LANETAB(verus_fpb_);
	static const void *const tab_c[64] = {
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_5,  &&verus_fpc_6,  &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_13, &&verus_fpc_14, &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_21, &&verus_fpc_22, &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_29, &&verus_fpc_30, &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_37, &&verus_fpc_38, &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_45, &&verus_fpc_46, &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_53, &&verus_fpc_54, &&verus_fpa_7,
		&&verus_fpa_0, &&verus_fpa_1, &&verus_fpa_2, &&verus_fpa_3, &&verus_fpa_4, &&verus_fpc_61, &&verus_fpc_62, &&verus_fpa_7 };
	/* the pair table: index case0 << 3 | case1 (case = selector bits 2-4) */
#define VERUS_FP_ROW(I) &&verus_fps_##I##_0, &&verus_fps_##I##_1, &&verus_fps_##I##_2, &&verus_fps_##I##_3, &&verus_fps_##I##_4, \
		&&verus_fpsl_##I, &&verus_fpsl_##I, &&verus_fps_##I##_7,
#define VERUS_FP_LROW &&verus_fpls_0, &&verus_fpls_1, &&verus_fpls_2, &&verus_fpls_3, &&verus_fpls_4, &&verus_fpll, &&verus_fpll, &&verus_fpls_7,
	static const void *const tab_p[64] = { VERUS_FP_ROW(0) VERUS_FP_ROW(1) VERUS_FP_ROW(2) VERUS_FP_ROW(3) VERUS_FP_ROW(4)
		VERUS_FP_LROW VERUS_FP_LROW VERUS_FP_ROW(7) };
#undef VERUS_FP_ROW
#undef VERUS_FP_LROW
#undef VERUS_FP_LANETAB
#if defined(__aarch64__)
#define VERUS_FP_PIDX(x) __asm__("ubfiz %0, %1, #1, #5\n\tbfxil %0, %2, #2, #3" : "=&r"(x) : "r"(sa), "r"(sb))
#else
#define VERUS_FP_PIDX(x) x = ((sa & 0x1c) << 1) | ((sb >> 2) & 7)
#endif
	/* the next round's pair jump */
#define VERUS_FP_NEXT { if (++i == 32) goto verus_fp_done; if (SEL & VERUS_V23RC) rcv = vsubq_s64(rcv, rcdec); \
		sa = (uint64_t)_mm_cvtsi128_si64_emu(acc[0]); sb = (uint64_t)_mm_cvtsi128_si64_emu(acc[1]); \
		uint64_t px; VERUS_FP_PIDX(px); goto *tab_p[px]; }
#define VERUS_FP_R(l, t, s) verus_round_port2_2<SEL, t>(acc[l], i, rs[l], pcb[l], keyMask, fr[l], fre[l], gp[l], gpx[l], s, nullptr, nullptr, nullptr, nullptr, rcv);
	/* the lane bodies for loop cases (and for tab_a / tab_b's straight entries, used by the two-loop pair) */
#define VERUS_FP_BODY(P, l, s, t, AFTER) P##t: VERUS_FP_R(l, t, s) AFTER
#define VERUS_FP_LANE(P, l, s, AFTER) \
	VERUS_FP_BODY(P, l, s, 0, AFTER) VERUS_FP_BODY(P, l, s, 1, AFTER) VERUS_FP_BODY(P, l, s, 2, AFTER) VERUS_FP_BODY(P, l, s, 3, AFTER) \
	VERUS_FP_BODY(P, l, s, 4, AFTER) VERUS_FP_BODY(P, l, s, 7, AFTER) VERUS_FP_LOOPS(P, l, s, AFTER)
#define VERUS_FP_LOOPS(P, l, s, AFTER) \
	VERUS_FP_BODY(P, l, s, 5, AFTER) VERUS_FP_BODY(P, l, s, 13, AFTER) VERUS_FP_BODY(P, l, s, 21, AFTER) VERUS_FP_BODY(P, l, s, 29, AFTER) \
	VERUS_FP_BODY(P, l, s, 37, AFTER) VERUS_FP_BODY(P, l, s, 45, AFTER) VERUS_FP_BODY(P, l, s, 53, AFTER) VERUS_FP_BODY(P, l, s, 61, AFTER) \
	VERUS_FP_BODY(P, l, s, 6, AFTER) VERUS_FP_BODY(P, l, s, 14, AFTER) VERUS_FP_BODY(P, l, s, 22, AFTER) VERUS_FP_BODY(P, l, s, 30, AFTER) \
	VERUS_FP_BODY(P, l, s, 38, AFTER) VERUS_FP_BODY(P, l, s, 46, AFTER) VERUS_FP_BODY(P, l, s, 54, AFTER) VERUS_FP_BODY(P, l, s, 62, AFTER)
	/* straight pair blocks; straight lane 0 + loop lane 1; loop lane 0 + straight lane 1 (lane 1 first) */
#define VERUS_FP_SS(I, J) verus_fps_##I##_##J: VERUS_FP_R(0, I, sa) VERUS_FP_R(1, J, sb) VERUS_FP_NEXT
#define VERUS_FP_SROW(I) VERUS_FP_SS(I, 0) VERUS_FP_SS(I, 1) VERUS_FP_SS(I, 2) VERUS_FP_SS(I, 3) VERUS_FP_SS(I, 4) VERUS_FP_SS(I, 7) \
	verus_fpsl_##I: VERUS_FP_R(0, I, sa) goto *tab_b[verus_fold_index(sb)]; \
	verus_fpls_##I: VERUS_FP_R(1, I, sb) goto *tab_c[verus_fold_index(sa)];
	sa = (uint64_t)_mm_cvtsi128_si64_emu(acc[0]); sb = (uint64_t)_mm_cvtsi128_si64_emu(acc[1]);
	{ uint64_t px; VERUS_FP_PIDX(px); goto *tab_p[px]; }
	VERUS_FP_SROW(0) VERUS_FP_SROW(1) VERUS_FP_SROW(2) VERUS_FP_SROW(3) VERUS_FP_SROW(4) VERUS_FP_SROW(7)
verus_fpll: goto *tab_a[verus_fold_index(sa)];
	VERUS_FP_LANE(verus_fpa_, 0, sa, goto *tab_b[verus_fold_index(sb)];)
	VERUS_FP_LANE(verus_fpb_, 1, sb, VERUS_FP_NEXT)
	VERUS_FP_LOOPS(verus_fpc_, 0, sa, VERUS_FP_NEXT)
verus_fp_done: ;
#undef VERUS_FP_PIDX
#undef VERUS_FP_NEXT
#undef VERUS_FP_R
#undef VERUS_FP_BODY
#undef VERUS_FP_LANE
#undef VERUS_FP_LOOPS
#undef VERUS_FP_SS
#undef VERUS_FP_SROW
	acc_io[0] = acc[0]; acc_io[1] = acc[1];
}
/* only the SEL values that ask for it instantiate the fused pair function */
template<int SEL, bool ON> struct verus_fp_sel {
	FORCE_INLINE void run(__m128i *, __m128i *const *, const __m128i *, const __m128i *, uint16_t *const *, uint16_t *const *,
		__m128i *const *, __m128i *const *, uint64_t) {} };
template<int SEL> struct verus_fp_sel<SEL, true> {
	FORCE_INLINE void run(__m128i *acc, __m128i *const *rs, const __m128i *pc0, const __m128i *pc1, uint16_t *const *fr,
		uint16_t *const *fre, __m128i *const *gp, __m128i *const *gpx, uint64_t keyMask) {
		verus_fused_pair<SEL>(acc, rs, pc0, pc1, fr, fre, gp, gpx, keyMask); } };
#endif
#if defined(__GNUC__)
/* the one-lane 2.3 clhash with the rows in registers (VERUS_RREG): its own function, because its computed gotos may
 * not share one with the other dispatch forms' labels */
template<int SEL>
static void verus_rr_clhash(void **random, const unsigned char **buf, uint64_t keyMask_in, uint16_t **fixrand_in,
		uint16_t **fixrandex_in, __m128i **g_prand_in, __m128i **g_prandex_in, uint64_t *out)
{
	/* SEL bit 19 (524288) here, "K9" (VERUS_SEL1=787592 = 263304 + bit 19; 2026-12-26 audit): the key mask as the
	 * constant 511 that every caller passes (verus_x2.h). The pinned (out-of-line) clhash only sees a run-time mask:
	 * clang 21 then masks each key position twice per round (keyMask & 0xffff for the address, keyMask for the 16-bit
	 * journal store) after a separate shift; with 511 both are one UBFX. Bit 19's fold-index form has no effect here. */
	constexpr bool K9 = (SEL & 524288) != 0;
	if (K9 && keyMask_in != 511) __builtin_trap();
	const uint64_t keyMask = K9 ? 511 : keyMask_in;
	/* rows in registers (SEL bit 3 with one lane, VERUS_RREG; S8 audit 2026-12-26). On the in-order Cortex-A53 a
	 * 128-bit load holds issue ~2 cycles, and the phone's cycle samples put ~290 cycles of every 3,670-cycle hash on
	 * the loads of the round's row words: pbuf / pbsf in the case bodies and the 2.3 step's two words. Here each
	 * round jumps on selector & 3 too (index = selector & 3 | case << 2 | rounds << 5, still two instructions in
	 * front of the table load), so the bodies of cases 0x00, 0x04, 0x08, 0x0c, 0x10 and 0x1c exist once per
	 * selector & 3 and read the row words at fixed places of rr, which the compiler keeps in registers (rr is only
	 * read at fixed places). The 0x14 / 0x18 chains exist once per round count, as in the threaded dispatch (bit
	 * 4096), and read the row words from memory (pcb). Every body ends with its own copy of the next jump. */
	/* SEL bit 25 (33554432) here: the round end in a fixed order (verus_rr_tail); bit 26 (67108864) with it: the round
	 * constant in one register, set by the round end (the rounds then take it as with bit 29). Their reciprocal 0x18
	 * meanings are never used by these forms. */
	constexpr bool TL = (SEL & VERUS_R18) != 0, RCT = (SEL & VERUS_R18T) != 0, TPF = (SEL & VERUS_R18S) != 0;
	static_assert(!(RCT || TPF) || TL, "rows in registers: bits 26 and 27 need bit 25");
	/* SEL bit 22 (4194304) here, with bits 25-27: the case-table index in one instruction (RX, verus_rr_tail) */
	constexpr bool RX = (SEL & 4194304) != 0;
	static_assert(!RX || (TL && RCT && TPF), "rows in registers: bit 22 needs bits 25, 26 and 27");
	constexpr int TS = ((SEL | 4096) & ~(8192 | 16384 | 32768 | 2097152 | 4194304 | VERUS_R18 | VERUS_R18T | VERUS_R18S)) | (RCT ? VERUS_V23RC : 0);   /* the rounds as the threaded dispatch runs them: selector from here, case fixed */
	/* SEL bit 15 (32768) here: case 0x18's remainder one chain step later (DREM, verus_g18_chain); bit 21 (2097152) with
	 * it: that chain's dividends from integer loads (DGPR). Their meanings elsewhere (the early divide, the early
	 * *prandex load) are never used by these forms. */
	constexpr bool DR = (SEL & 32768) != 0, DG = (SEL & 2097152) != 0;
	static_assert(!DG || DR, "rows in registers: bit 21 needs bit 15");
	/* SEL bit 14 (16384) here (VERUS_SEL1=939656 with the b8 restore): the 2.3 step and the round's key stores in a
	 * fixed instruction order (verus_v23_step_asm). Bit 14's early divide is never used by these forms. */
	constexpr bool SA = (SEL & 16384) != 0;
	/* SEL bit 13 (8192) here (VERUS_SEL1=800392 = 792200 + bit 13): case 0x10 and the 0x14 AES arm load each group of
	 * four round keys before its AES instructions (AES2K). Bit 13's goto dispatch is never used by these forms. */
	constexpr bool EK = (SEL & 8192) != 0;
	/* SEL bit 9 (512) here: only the chains preload (VERUS_SEL1=263816). A chain body then reads pbuf / pbsf once at
	 * its top instead of once per step: clang 21 gives each step's two arms their own LDR Q of the word (8 chain
	 * visits per hash, up to 8 steps each), used 1-3 instructions later. The short-case bodies keep the rows in rr.
	 * SEL bit 12 (4096) here, with 512 (VERUS_SEL1=267912): the next round's *prand and *prandex are loaded in front
	 * of its jump and handed to every body, so they arrive while the mispredicted jump refetches (7 in 8 of these
	 * jumps mispredict) instead of being waited for at the top of the body. Nothing is stored in between. */
	constexpr bool PK = (SEL & 4096) && (SEL & 512);
	static_assert(!(SEL & 4096) || PK, "rows in registers: bit 12 needs bit 9");
	static_assert(!TL || (PK && K9), "rows in registers: bit 25 needs bits 12, 9 and 19");
	__m128i kx = _mm_setzero_si128(), ky = _mm_setzero_si128();
	__m128i *const rs = (__m128i *)random[0];
	uint16_t * __restrict const fr = fixrand_in[0], * __restrict const fre = fixrandex_in[0];
	__m128i *const gp = g_prand_in[0], *const gpx = g_prandex_in[0];
	const __m128i *a = (const __m128i *)buf[0];
	const __m128i P[4] = { _mm_xor_si128(a[0], a[2]), _mm_xor_si128(a[1], a[3]), a[2], a[3] };
	__m128i rr[16];                       /* read only at fixed places: registers */
	alignas(64) __m128i pm[16];           /* the same rows in memory, for the chains */
	verus_v23_rows(rr, P);
	verus_v23_rows(pm, P);
	const __m128i *pcb = pm;
	__asm__("" : "+r"(pcb));   /* the chains read the copy in memory at a run-time row */
	__m128i acc = _mm_load_si128_emu(rs + (keyMask + 2));
	static const void *const tab[256] = {
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c5, &&verus_rr_c5, &&verus_rr_c5, &&verus_rr_c5, &&verus_rr_c6, &&verus_rr_c6, &&verus_rr_c6, &&verus_rr_c6, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c13, &&verus_rr_c13, &&verus_rr_c13, &&verus_rr_c13, &&verus_rr_c14, &&verus_rr_c14, &&verus_rr_c14, &&verus_rr_c14, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c21, &&verus_rr_c21, &&verus_rr_c21, &&verus_rr_c21, &&verus_rr_c22, &&verus_rr_c22, &&verus_rr_c22, &&verus_rr_c22, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c29, &&verus_rr_c29, &&verus_rr_c29, &&verus_rr_c29, &&verus_rr_c30, &&verus_rr_c30, &&verus_rr_c30, &&verus_rr_c30, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c37, &&verus_rr_c37, &&verus_rr_c37, &&verus_rr_c37, &&verus_rr_c38, &&verus_rr_c38, &&verus_rr_c38, &&verus_rr_c38, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c45, &&verus_rr_c45, &&verus_rr_c45, &&verus_rr_c45, &&verus_rr_c46, &&verus_rr_c46, &&verus_rr_c46, &&verus_rr_c46, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c53, &&verus_rr_c53, &&verus_rr_c53, &&verus_rr_c53, &&verus_rr_c54, &&verus_rr_c54, &&verus_rr_c54, &&verus_rr_c54, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3,
		&&verus_rr_0_0, &&verus_rr_0_1, &&verus_rr_0_2, &&verus_rr_0_3, &&verus_rr_1_0, &&verus_rr_1_1, &&verus_rr_1_2, &&verus_rr_1_3, &&verus_rr_2_0, &&verus_rr_2_1, &&verus_rr_2_2, &&verus_rr_2_3, &&verus_rr_3_0, &&verus_rr_3_1, &&verus_rr_3_2, &&verus_rr_3_3, &&verus_rr_4_0, &&verus_rr_4_1, &&verus_rr_4_2, &&verus_rr_4_3, &&verus_rr_c61, &&verus_rr_c61, &&verus_rr_c61, &&verus_rr_c61, &&verus_rr_c62, &&verus_rr_c62, &&verus_rr_c62, &&verus_rr_c62, &&verus_rr_7_0, &&verus_rr_7_1, &&verus_rr_7_2, &&verus_rr_7_3 };
	/* RX: the same table in the order of sel[63:61] | sel[4:0] << 3 */
#define VERUS_RR_X8(l) &&l, &&l, &&l, &&l, &&l, &&l, &&l, &&l
#define VERUS_RR_X4(c) VERUS_RR_X8(verus_rr_##c##_0), VERUS_RR_X8(verus_rr_##c##_1), VERUS_RR_X8(verus_rr_##c##_2), VERUS_RR_X8(verus_rr_##c##_3)
#define VERUS_RR_X5 &&verus_rr_c5, &&verus_rr_c13, &&verus_rr_c21, &&verus_rr_c29, &&verus_rr_c37, &&verus_rr_c45, &&verus_rr_c53, &&verus_rr_c61
#define VERUS_RR_X6 &&verus_rr_c6, &&verus_rr_c14, &&verus_rr_c22, &&verus_rr_c30, &&verus_rr_c38, &&verus_rr_c46, &&verus_rr_c54, &&verus_rr_c62
	static const void *const tabx[256] = { VERUS_RR_X4(0), VERUS_RR_X4(1), VERUS_RR_X4(2), VERUS_RR_X4(3), VERUS_RR_X4(4),
		VERUS_RR_X5, VERUS_RR_X5, VERUS_RR_X5, VERUS_RR_X5, VERUS_RR_X6, VERUS_RR_X6, VERUS_RR_X6, VERUS_RR_X6, VERUS_RR_X4(7) };
#undef VERUS_RR_X8
#undef VERUS_RR_X4
#undef VERUS_RR_X5
#undef VERUS_RR_X6
	const void *const *const tabu = RX ? tabx : tab;
	uint64_t i = 0, selv;
	__m128i rcv = vreinterpretq_s64_u64((uint64x2_t){ 1, ~0ULL });   /* RCT: round 0's constant */
	uint64_t tp = 0, tq = 0, tr = 0;   /* TPF: the key positions and the row offset from the round end */
#define VERUS_RR_TAIL(inc) { const void *tgt_; verus_rr_tail<inc, RCT, TPF, RX>(acc, rs, tabu, selv, kx, ky, tgt_, i, rcv, tp, tq, tr); goto *tgt_; }
#define VERUS_RR_NEXT { if (TL) VERUS_RR_TAIL(false) \
	selv = (uint64_t)_mm_cvtsi128_si64_emu(acc); \
	if (PK) { kx = _mm_load_si128_emu(rs + ((selv >> 5) & keyMask)); ky = _mm_load_si128_emu(rs + ((selv >> 32) & keyMask)); } \
	goto *tab[verus_rr_index(selv)]; }
#define VERUS_RR_AFTER { if (TL) { if (i == 31) goto verus_rr_done; VERUS_RR_TAIL(true) } if (++i == 32) goto verus_rr_done; VERUS_RR_NEXT }
#define VERUS_RR_B(c, p) verus_rr_##c##_##p: verus_round_port2_2<(PK ? TS : (TS & ~512)), c, p, PK, EK, SA, false, false, TPF>(acc, i, rs, rr, keyMask, fr, fre, gp, gpx, selv, \
	nullptr, nullptr, nullptr, nullptr, rcv, false, verus_ediv{ 0, 0 }, kx, ky, tp, tq, tr); VERUS_RR_AFTER
#define VERUS_RR_C(t) verus_rr_c##t: verus_round_port2_2<TS, t, -1, PK, EK, SA, DR, DG, TPF>(acc, i, rs, pcb, keyMask, fr, fre, gp, gpx, selv, \
	nullptr, nullptr, nullptr, nullptr, rcv, false, verus_ediv{ 0, 0 }, kx, ky, tp, tq, tr); VERUS_RR_AFTER
	VERUS_RR_NEXT
	VERUS_RR_B(0, 0) VERUS_RR_B(0, 1) VERUS_RR_B(0, 2) VERUS_RR_B(0, 3)
	VERUS_RR_B(1, 0) VERUS_RR_B(1, 1) VERUS_RR_B(1, 2) VERUS_RR_B(1, 3)
	VERUS_RR_B(2, 0) VERUS_RR_B(2, 1) VERUS_RR_B(2, 2) VERUS_RR_B(2, 3)
	VERUS_RR_B(3, 0) VERUS_RR_B(3, 1) VERUS_RR_B(3, 2) VERUS_RR_B(3, 3)
	VERUS_RR_B(4, 0) VERUS_RR_B(4, 1) VERUS_RR_B(4, 2) VERUS_RR_B(4, 3)
	VERUS_RR_B(7, 0) VERUS_RR_B(7, 1) VERUS_RR_B(7, 2) VERUS_RR_B(7, 3)
	VERUS_RR_C(5) VERUS_RR_C(13) VERUS_RR_C(21) VERUS_RR_C(29) VERUS_RR_C(37) VERUS_RR_C(45) VERUS_RR_C(53) VERUS_RR_C(61)
	VERUS_RR_C(6) VERUS_RR_C(14) VERUS_RR_C(22) VERUS_RR_C(30) VERUS_RR_C(38) VERUS_RR_C(46) VERUS_RR_C(54) VERUS_RR_C(62)
	verus_rr_done:
	acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
	out[0] = precompReduction64_port(acc);
#undef VERUS_RR_NEXT
#undef VERUS_RR_TAIL
#undef VERUS_RR_AFTER
#undef VERUS_RR_B
#undef VERUS_RR_C
}
#endif
template<int N, int SEL>
void verusclhash_port2_2_xN(void **random, const unsigned char **buf, uint64_t keyMask,
		uint16_t **fixrand_in, uint16_t **fixrandex_in, __m128i **g_prand_in, __m128i **g_prandex_in, uint64_t *out)
{
#if defined(__GNUC__)
	constexpr bool RR = N == 1 && (SEL & VERUS_RREG) && (SEL & 1024) && (SEL & 128) && (SEL & VERUS_V23);
	/* bit 28 (early step masks) is allowed: it only changes verus_v23_step_row, which the bodies share; bit 24 here is
	 * VERUS_RRT55 (the forms of piece 6, whose code is tuned for the Cortex-A55), stripped before the rounds */
	static_assert(!RR || !(SEL & (VERUS_V23RC | VERUS_DEFER | 2048)), "rows in registers: the plain one-lane 2.3 fold form only");
	if constexpr (RR) { verus_rr_clhash<SEL & ~VERUS_RRT55>(random, buf, keyMask, fixrand_in, fixrandex_in, g_prand_in, g_prandex_in, out); return; } else {
	/* (not instantiated for rows in registers, where SEL bit 13 means early round keys, not the goto dispatch) */
#endif
	/* Copy the per-lane pointers into locals first: with -fno-strict-aliasing the compiler would otherwise
	 * reload them from memory after every store through them. After full unrolling these become registers. */
	__m128i *rs[N];
	uint16_t * __restrict fr[N], * __restrict fre[N];
	__m128i *gp[N], *gpx[N];
	alignas(64) __m128i pc[N][(SEL & VERUS_V23) ? ((SEL & VERUS_V23AT) ? 32 : 16) : 4];   /* 2.3: verus_v23_rows */
	__m128i acc[N];
#pragma clang loop unroll(full)
	for (int l = 0; l < N; l++) {
		const __m128i *a = (const __m128i *)buf[l];
		rs[l] = (__m128i *)random[l];
		fr[l] = fixrand_in[l]; fre[l] = fixrandex_in[l]; gp[l] = g_prand_in[l]; gpx[l] = g_prandex_in[l];
		if (SEL & VERUS_V23) {
			const __m128i P[4] = { _mm_xor_si128(a[0], a[2]), _mm_xor_si128(a[1], a[3]), a[2], a[3] };
			if (SEL & VERUS_V23AT) verus_v23_rows_at(pc[l], P); else verus_v23_rows(pc[l], P);
		} else {
			pc[l][0] = _mm_xor_si128(a[0], a[2]); pc[l][1] = _mm_xor_si128(a[1], a[3]); pc[l][2] = a[2]; pc[l][3] = a[3];
		}
		acc[l] = _mm_load_si128_emu(rs[l] + (keyMask + 2));
	}
#if defined(__GNUC__)
	if ((N == 1 || N == 2) && (SEL & 8192)) {
		verus_goto_sel<N, SEL, ((N == 1 || N == 2) && (SEL & 8192)) ? ((SEL >> 14) & 3) : -1>::run(acc, rs, (const __m128i (*)[4])pc, (uint16_t *const *)fr, keyMask);   /* (never 2.3) */
	} else
	if (N == 2 && (SEL & 4096) && (SEL & 8)) {
		verus_fp_sel<SEL, (N == 2 && (SEL & 4096) && (SEL & 8))>::run(acc, rs, pc[0], pc[N - 1], (uint16_t *const *)fr, (uint16_t *const *)fre, gp, gpx, keyMask);
	} else
	if ((N == 1 || N == 2) && (SEL & 4096)) {
		/* SEL bit 12 (4096), "threaded": needs fold (1024). Every case body ends with its own copy of the
		 * next lane's case jump (computed goto through a table of label addresses: ldr + br, no adr/add,
		 * no shared jump block to branch back to). Bodies are specialised per fold index; in front of the
		 * jump there is only the index (fmov, lsr, bfxil), the rest of the round set-up runs after it. */
		static_assert(!(!(SEL & 8192) && (SEL & (VERUS_EDIV0 | VERUS_EDIV1)) && !(SEL & VERUS_V23)), "the early divide (SEL bits 14 / 15) is a 2.3 form");
#define VERUS_TH_EDIV(l) ((SEL & VERUS_V23) && ((l) == 0 ? (SEL & VERUS_EDIV0) : (SEL & VERUS_EDIV1)) != 0)
#define VERUS_TH_NEXT(tab, l) { selv = (uint64_t)_mm_cvtsi128_si64_emu(acc[l]); \
		if (VERUS_TH_EDIV(l)) edv[l] = verus_ediv0c(selv, rs[l], pcb[l], keyMask, (SEL & VERUS_V23AT) ? 8 : 4); \
		goto *tab[verus_fold_index(selv)]; }
#define VERUS_TH_BODY(P, l, t, AFTER) P##t: verus_round_port2_2<SEL, t>(acc[l], i, rs[l], pcb[l], keyMask, fr[l], fre[l], gp[l], gpx[l], selv, nullptr, nullptr, nullptr, nullptr, rcv, VERUS_TH_EDIV(l), edv[l]); AFTER
#define VERUS_TH_LANE(P, l, AFTER) \
		VERUS_TH_BODY(P, l, 0, AFTER) VERUS_TH_BODY(P, l, 1, AFTER) VERUS_TH_BODY(P, l, 2, AFTER) VERUS_TH_BODY(P, l, 3, AFTER) \
		VERUS_TH_BODY(P, l, 4, AFTER) VERUS_TH_BODY(P, l, 7, AFTER) \
		VERUS_TH_BODY(P, l, 5, AFTER) VERUS_TH_BODY(P, l, 13, AFTER) VERUS_TH_BODY(P, l, 21, AFTER) VERUS_TH_BODY(P, l, 29, AFTER) \
		VERUS_TH_BODY(P, l, 37, AFTER) VERUS_TH_BODY(P, l, 45, AFTER) VERUS_TH_BODY(P, l, 53, AFTER) VERUS_TH_BODY(P, l, 61, AFTER) \
		VERUS_TH_BODY(P, l, 6, AFTER) VERUS_TH_BODY(P, l, 14, AFTER) VERUS_TH_BODY(P, l, 22, AFTER) VERUS_TH_BODY(P, l, 30, AFTER) \
		VERUS_TH_BODY(P, l, 38, AFTER) VERUS_TH_BODY(P, l, 46, AFTER) VERUS_TH_BODY(P, l, 54, AFTER) VERUS_TH_BODY(P, l, 62, AFTER)
		static const void *const tab_a[64] = {
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_5,  &&verus_ta_6,  &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_13, &&verus_ta_14, &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_21, &&verus_ta_22, &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_29, &&verus_ta_30, &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_37, &&verus_ta_38, &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_45, &&verus_ta_46, &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_53, &&verus_ta_54, &&verus_ta_7,
			&&verus_ta_0, &&verus_ta_1, &&verus_ta_2, &&verus_ta_3, &&verus_ta_4, &&verus_ta_61, &&verus_ta_62, &&verus_ta_7 };
		static const void *const tab_b[64] = {
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_5,  &&verus_tb_6,  &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_13, &&verus_tb_14, &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_21, &&verus_tb_22, &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_29, &&verus_tb_30, &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_37, &&verus_tb_38, &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_45, &&verus_tb_46, &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_53, &&verus_tb_54, &&verus_tb_7,
			&&verus_tb_0, &&verus_tb_1, &&verus_tb_2, &&verus_tb_3, &&verus_tb_4, &&verus_tb_61, &&verus_tb_62, &&verus_tb_7 };
		uint64_t i = 0, selv;
		/* SEL bit 29: the 2.3 round constant (hi -1, lo i + 1), one vector ADD per round for both lanes */
		__m128i rcv = vreinterpretq_s64_u64((uint64x2_t){ 1, ~0ULL });
		/* rc - {-1, 0}: {-1, 0} is one MOVI d (no literal load), opaque so the compiler keeps the SUB */
		__m128i rcdec = vreinterpretq_s64_u64((uint64x2_t){ ~0ULL, 0 }); __asm__("" : "+w"(rcdec));
#define VERUS_TH_RCINC if (SEL & VERUS_V23RC) rcv = vsubq_s64(rcv, rcdec);
		/* the four buffer words of each lane live on the stack; keep their address in a register (sp cannot
		 * be the base of a scaled-index load, the compiler would copy it in every round) */
		const __m128i *pcb[N];
#pragma clang loop unroll(full)
		for (int l = 0; l < N; l++) { pcb[l] = pc[l]; __asm__("" : "+r"(pcb[l])); }
		verus_ediv edv[N] = {};   /* early divide (SEL bits 14 / 15) of each lane's current round */
		VERUS_TH_NEXT(tab_a, 0)
		/* after a lane-0 body: with two lanes the other lane's jump, with one lane the next round */
#define VERUS_TH_AFTER_A { if (N == 2) VERUS_TH_NEXT(tab_b, N - 1) if (++i == 32) goto verus_th_done; VERUS_TH_RCINC VERUS_TH_NEXT(tab_a, 0) }
#define VERUS_TH_AFTER_B { if (++i == 32) goto verus_th_done; VERUS_TH_RCINC VERUS_TH_NEXT(tab_a, 0) }
		VERUS_TH_LANE(verus_ta_, 0, VERUS_TH_AFTER_A)
		VERUS_TH_LANE(verus_tb_, N - 1, VERUS_TH_AFTER_B)
	verus_th_done: ;
#undef VERUS_TH_NEXT
#undef VERUS_TH_EDIV
#undef VERUS_TH_BODY
#undef VERUS_TH_LANE
#undef VERUS_TH_AFTER_A
#undef VERUS_TH_AFTER_B
#undef VERUS_TH_RCINC
	} else
#endif
#if defined(__aarch64__)
	if ((N == 1 || N == 2) && (SEL & 64) && (SEL & 1024)) {
		/* SEL bits 64 + 1024 (+ 2048): fold with the branch-table jump. One jump per lane to base + 4 * fold
		 * index, where each of the 64 slots is a direct branch to the body specialised for that index (the
		 * same bodies as the threaded dispatch, bit 4096). No table load in front of the indirect jump. */
		constexpr int S = (SEL & ~64) | 4096;
#define VERUS_FB_ROW(a, b) "\tb %l1\n\tb %l2\n\tb %l3\n\tb %l4\n\tb %l5\n\tb %l" #a "\n\tb %l" #b "\n\tb %l6\n"
#define VERUS_FB_BODY(P, l, t) P##t: verus_round_port2_2<S, t>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l], selv); goto P##d;
#define VERUS_FB_LANE(l, P) \
			selv = (uint64_t)_mm_cvtsi128_si64_emu(acc[l]); \
			asm goto("adr x16, 1f\n\tadd x16, x16, %0, lsl #2\n\tbr x16\n1:\n" VERUS_FB_ROW(7, 15) VERUS_FB_ROW(8, 16) VERUS_FB_ROW(9, 17) VERUS_FB_ROW(10, 18) VERUS_FB_ROW(11, 19) VERUS_FB_ROW(12, 20) VERUS_FB_ROW(13, 21) VERUS_FB_ROW(14, 22) \
				: : "r"(verus_fold_index(selv)) : "x16" : P##0, P##1, P##2, P##3, P##4, P##7, P##5, P##13, P##21, P##29, P##37, P##45, P##53, P##61, P##6, P##14, P##22, P##30, P##38, P##46, P##54, P##62); \
			VERUS_FB_BODY(P, l, 0) \
			VERUS_FB_BODY(P, l, 1) \
			VERUS_FB_BODY(P, l, 2) \
			VERUS_FB_BODY(P, l, 3) \
			VERUS_FB_BODY(P, l, 4) \
			VERUS_FB_BODY(P, l, 7) \
			VERUS_FB_BODY(P, l, 5) \
			VERUS_FB_BODY(P, l, 13) \
			VERUS_FB_BODY(P, l, 21) \
			VERUS_FB_BODY(P, l, 29) \
			VERUS_FB_BODY(P, l, 37) \
			VERUS_FB_BODY(P, l, 45) \
			VERUS_FB_BODY(P, l, 53) \
			VERUS_FB_BODY(P, l, 61) \
			VERUS_FB_BODY(P, l, 6) \
			VERUS_FB_BODY(P, l, 14) \
			VERUS_FB_BODY(P, l, 22) \
			VERUS_FB_BODY(P, l, 30) \
			VERUS_FB_BODY(P, l, 38) \
			VERUS_FB_BODY(P, l, 46) \
			VERUS_FB_BODY(P, l, 54) \
			VERUS_FB_BODY(P, l, 62) \
			P##d: ;
		uint64_t i = 0, selv;
	verus_fb_loop:
		VERUS_FB_LANE(0, verus_fb_a)
		if (N == 2) { VERUS_FB_LANE(N - 1, verus_fb_b) }
		if (++i < 32) goto verus_fb_loop;
#undef VERUS_FB_ROW
#undef VERUS_FB_BODY
#undef VERUS_FB_LANE
	} else
	if ((N == 1 || N == 2) && (SEL & 64)) {
		/* SEL bit 6 (64): branch-table dispatch. A jump table needs a load of the table entry before the
		 * indirect jump can resolve, and that load sits on the path of every mispredict (~7 of 8 rounds).
		 * Here the jump goes to base + 4 * case, where each slot is a direct branch to that case's body
		 * (the case is a compile-time constant there, so each body is specialised as in the fused path). */
		constexpr int S = SEL & ~64;
		/* no declarations between the asm goto and its labels: clang <= 17 rejects jumps that cross any scope */
#define VERUS_BT_LANE(l, P) \
			asm goto("adr x16, 1f\n\tadd x16, x16, %0, lsl #2\n\tbr x16\n1:\n\tb %l1\n\tb %l2\n\tb %l3\n\tb %l4\n\tb %l5\n\tb %l6\n\tb %l7\n\tb %l8\n" \
				: : "r"((((uint64_t)_mm_cvtsi128_si64_emu(acc[l])) >> 2) & 7) : "x16" : P##0, P##1, P##2, P##3, P##4, P##5, P##6, P##7); \
			P##0: verus_round_port2_2<S, 0x00>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##1: verus_round_port2_2<S, 0x04>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##2: verus_round_port2_2<S, 0x08>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##3: verus_round_port2_2<S, 0x0c>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##4: verus_round_port2_2<S, 0x10>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##5: verus_round_port2_2<S, 0x14>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##6: verus_round_port2_2<S, 0x18>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); goto P##d; \
			P##7: verus_round_port2_2<S, 0x1c>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]); \
			P##d: ;
		uint64_t i = 0;
	verus_bt_loop:
		VERUS_BT_LANE(0, verus_bt_a)
		if (N == 2) { VERUS_BT_LANE(N - 1, verus_bt_b) }
		if (++i < 32) goto verus_bt_loop;
#undef VERUS_BT_LANE
	} else
#endif
	if (N == 2 && (SEL & 8)) {
		/* SEL bit 3: fused dispatch. One 64-way jump per round on the pair (case of lane 0, case of lane 1);
		 * every pair is a straight-line block with both case bodies (as primo-arm-miner's x2f path). */
#pragma clang loop unroll(disable)
		for (uint64_t i = 0; i < 32; i++) {
			const uint32_t fz = (uint32_t)(((_mm_cvtsi128_si64_emu(acc[0]) & 0x1c) << 1) | ((_mm_cvtsi128_si64_emu(acc[N - 1]) & 0x1c) >> 2));
#define VERUS_F64_CASE(I, J) case ((I) << 3) | (J): \
			verus_round_port2_2<SEL, (I) * 4>(acc[0], i, rs[0], pc[0], keyMask, fr[0], fre[0], gp[0], gpx[0]); \
			verus_round_port2_2<SEL, (J) * 4>(acc[N - 1], i, rs[N - 1], pc[N - 1], keyMask, fr[N - 1], fre[N - 1], gp[N - 1], gpx[N - 1]); \
			break;
#define VERUS_F64_ROW(I) VERUS_F64_CASE(I, 0) VERUS_F64_CASE(I, 1) VERUS_F64_CASE(I, 2) VERUS_F64_CASE(I, 3) \
			VERUS_F64_CASE(I, 4) VERUS_F64_CASE(I, 5) VERUS_F64_CASE(I, 6) VERUS_F64_CASE(I, 7)
			switch (fz) {
			VERUS_F64_ROW(0) VERUS_F64_ROW(1) VERUS_F64_ROW(2) VERUS_F64_ROW(3)
			VERUS_F64_ROW(4) VERUS_F64_ROW(5) VERUS_F64_ROW(6) VERUS_F64_ROW(7)
			}
#undef VERUS_F64_ROW
#undef VERUS_F64_CASE
		}
	} else
	if (N == 1 && (SEL & VERUS_DEFER) && (SEL & 128) && (SEL & VERUS_V23)) {
		/* defer (SEL bit 8 with one lane, VERUS_DEFER, Verus2hash_xN): every round puts two positions of the OTHER working
		 * key (g_prand_in[0]) back to their pristine value (g_prand_in[1]). The positions are the previous nonce's journal
		 * (g_prand_in[2]: 32 fixrand then 32 fixrandex entries, and 2 more readable ones); round i puts back entries 2i and
		 * 2i + 1, one 32-bit load for both, issued a round ahead. Any order works: every store writes the pristine value
		 * of its own position. An entry is two 64-bit loads from two base registers the compiler cannot relate (it would
		 * pair them into an LDP, which holds issue ~2 cycles on the A53, against ~0.3 for an LDR X next to NEON work) and
		 * one STP. This clhash never reads that key. SEL bit 17 (131072): the loads and stores go in front of the round,
		 * where the round waits for the selector's move to a general register, instead of after its 2.3 step. */
		unsigned char *const ko = (unsigned char *)g_prand_in[0];
		const unsigned char *const pr = (const unsigned char *)g_prand_in[1];
		const unsigned char *pr8 = pr + 8;
		__asm__("" : "+r"(pr8));
		const uint16_t *const jp = (const uint16_t *)g_prand_in[2];
		uint32_t w = *(const verus_u32_alias *)jp;
		uint64_t a = (uint64_t)(w & 0xffff) << 4, b = (uint64_t)(w >> 16) << 4;
#define VERUS_DEFER_PUT do { \
			const uint64_t a0 = *(const verus_u64_alias *)(pr + a), a1 = *(const verus_u64_alias *)(pr8 + a); \
			const uint64_t b0 = *(const verus_u64_alias *)(pr + b), b1 = *(const verus_u64_alias *)(pr8 + b); \
			verus_u64_alias *const ka = (verus_u64_alias *)(ko + a), *const kb = (verus_u64_alias *)(ko + b); \
			ka[0] = a0; ka[1] = a1; kb[0] = b0; kb[1] = b1; } while (0)
		for (uint64_t i = 0; i < 32; i++)
		{
			w = *(const verus_u32_alias *)(jp + 2 * i + 2);   /* the next round's pair (after round 31: entries 64 / 65, unused) */
			if (SEL & 131072) VERUS_DEFER_PUT;
			verus_round_port2_2<SEL>(acc[0], i, rs[0], pc[0], keyMask, fr[0], fre[0], gp[0], gpx[0]);
			if (!(SEL & 131072)) VERUS_DEFER_PUT;
			a = (uint64_t)(w & 0xffff) << 4; b = (uint64_t)(w >> 16) << 4;
		}
#undef VERUS_DEFER_PUT
	} else
	if (SEL & VERUS_V23RC) {
		/* SEL bit 29: the 2.3 round constant in a NEON register, shared by the lanes, one vector ADD per round */
		__m128i rcv = vreinterpretq_s64_u64((uint64x2_t){ 1, ~0ULL });
		__m128i rcdec = vreinterpretq_s64_u64((uint64x2_t){ ~0ULL, 0 }); __asm__("" : "+w"(rcdec));
		for (uint64_t i = 0; i < 32; i++)
		{
#pragma clang loop unroll(full)
			for (int l = 0; l < N; l++)
				verus_round_port2_2<SEL>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l], 0, nullptr, nullptr, nullptr, nullptr, rcv);
			rcv = vsubq_s64(rcv, rcdec);
		}
	} else
	for (uint64_t i = 0; i < 32; i++)
	{
#pragma clang loop unroll(full)
		for (int l = 0; l < N; l++)
			verus_round_port2_2<SEL>(acc[l], i, rs[l], pc[l], keyMask, fr[l], fre[l], gp[l], gpx[l]);
	}
#pragma clang loop unroll(full)
	for (int l = 0; l < N; l++) {
		acc[l] = _mm_xor_si128_emu(acc[l], _mm_cvtsi32_si128_emu(0x10000));
		out[l] = precompReduction64_port(acc[l]);
	}
#if defined(__GNUC__)
	}   /* if constexpr (RR) ... else */
#endif
}
#if VERUS_GROUP(1)
/* VERUS_SEL1=964232 (with the b8 restore): 931464 + case 0x18's remainder one chain step later (SEL bit 15 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=269399752 (with the b8 restore): 964296 + the early 2.3 step masks (SEL bit 28) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_V23EM) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 0>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<2, 1>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 2>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 3>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 4>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 5>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 7>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 8>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 9>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 11>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 16>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 32>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 48>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 19>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 35>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 51>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 64>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 67>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 99>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 39>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<2, 128>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<2, 131>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<2, 163>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 227>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<2, 1152>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 1155>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 1187>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 3200>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<2, 2211>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<2, 3235>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 2176>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<2, 7296>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<2, 5248>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 11392>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 27776>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 44160>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 76928>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 93312>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 109696>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 134272>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<3, 3200>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 3264>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 3264>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 134336>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<3, 163>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<3, 2211>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<2, 512>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 515>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 547>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 640>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 643>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 675>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
/* VERUS_SEL1=263808 / 263816: the A53's 263296 / 263304 with SEL bit 9 (preload). 263808: every round loads *prand,
 * *prandex, *pbuf and *pbsf in front of its case jump, and the 0x14 / 0x18 chain steps use the preloaded row words
 * instead of loading them once per step. 263816: rows in registers, only the chains preload. Testing aids. */
template void verusclhash_port2_2_xN<1, (1152 | 512) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#if VERUS_GROUP(2)
/* one lane (single-nonce cores through the same round code, VERUS_SEL1) */
template void verusclhash_port2_2_xN<1, 128>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<1, 129>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 130>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 131>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 160>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 163>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 192>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 224>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<1, 1152>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<1, 1155>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 3200>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 2176>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 7296>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 5248>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 11392>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 27776>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 44160>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<1, 134272>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<1, 640>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 672>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<3, 0>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<4, 0>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
/* VerusHash 2.3 (SEL bit 20): the clhash values of the per-core defaults (7552 -> 7296, 2467 -> 2211, 419 -> 163,
 * 483 -> 227, 384 -> 128; one lane 263296 -> 1152, 396416 -> 134272) and the plain fallbacks (two lanes 0, one lane 128) */
template void verusclhash_port2_2_xN<2, 0 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 128 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 163 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 227 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 2211 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 7296 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#if VERUS_GROUP(3)
/* 2.3 testing aid (VERUS_SEL=7584): 7552 with the branch-free case 0x0c (SEL bit 32) */
template void verusclhash_port2_2_xN<2, 7328 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aids (2026-11-30): VERUS_SEL=3456 (7552 with the shared dispatch instead of per-case jumps) and
 * VERUS_SEL1=787584 (the A53's 263296 with the two-instruction fold index, SEL bit 19) */
template void verusclhash_port2_2_xN<2, 3200 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aid: VERUS_SEL=2104704 (7552 with the case 0x0c *prandex load ahead of the divide, SEL bit 21) */
template void verusclhash_port2_2_xN<2, (7296 | 2097152) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aid: VERUS_SEL=4201856 (7552 with FMOV for the case 0x0c remainder, SEL bit 22) */
template void verusclhash_port2_2_xN<2, (7296 | 4194304) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aid: VERUS_SEL=12590464 (4201856 plus FMOV for the case 0x18 remainders, SEL bit 23) */
template void verusclhash_port2_2_xN<2, (7296 | 4194304 | 8388608) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aid: VERUS_SEL=14687616 (7552 with every small M2 change together: 0x0c load hoist, FMOV 0x0c and 0x18) */
template void verusclhash_port2_2_xN<2, (7296 | 2097152 | 4194304 | 8388608) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 1152 | 524288 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aid (Astra round 4, 2026-12-25): VERUS_SEL1=328832 / 459904, the A53's 263296 with the 32-bit journal
 * (SEL bit 16, j32); bit 17 picks the restore code only (verus_x2.h), so both run this one clhash. Dropped the same day
 * (flat on the S8 A53, verus_clhash.h), so only with VERUS_ALL_VARIANTS */
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<1, 1152 | 65536 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
/* 2.3 testing aid (2026-12-01): VERUS_SEL=16784768 / VERUS_SEL1=17040512, the M2 7552 and the A53 263296 with the
 * first AES round of the buffer words taken from the row table (SEL bit 24, VERUS_V23AT) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_V23AT) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, (1152 | VERUS_V23AT) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* 2.3 testing aids (2026-12-01): VERUS_SEL=33561984 / 67116416, 7552 with the case 0x18 remainders from one reciprocal
 * per visit (SEL bit 25: every visit; bit 26: visits with at least two divide arms) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_R18) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#if VERUS_GROUP(4)
/* VERUS_SEL1=3061384 (with the b8 restore): 964232 with that chain's dividends from integer loads (SEL bit 21 with bit 15) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 2097152) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, (7296 | VERUS_R18T) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL=167779712: 33561984 with the reciprocal on the signed dividend (SEL bit 27, SMULH) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_R18 | VERUS_R18S) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL=301997440: 33561984 with the 2.3 step masks formed early (SEL bit 28) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_R18 | VERUS_V23EM) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL=570432896 / VERUS_SEL1=537134208: 33561984 / 263296 with the 2.3 round constant in a NEON register (SEL bit 29) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_R18 | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* testing aids (reviewer, 2026-12-24) on the S8 M2 default 1644174720: VERUS_SEL=1644174722 / 1778392450, the branch-free
 * case 0x18 arms (SEL bit 1) with the remainder from the visit's reciprocal (UMULH / SMULH, bit 27); VERUS_SEL=1644191104
 * / 1644223872, the case 0x0c divide started in front of the case jump in lane 0 / both lanes (bits 14 / 14 + 15) */
#ifdef VERUS_ALL_VARIANTS   /* dropped 2026-12-24: CI only (phone builds of the S8 ran out of memory) */
template void verusclhash_port2_2_xN<2, (7298 | VERUS_R18 | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<2, (7298 | VERUS_R18 | VERUS_R18S | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* testing aids (reviewer, 2026-12-24): VERUS_SEL=1778392451 / 1778392458, the M2 default 1778392450 with the branch-free
 * case 0x14 arms (SEL bit 0) / the fused pair jump (bit 3 with the threaded dispatch); VERUS_SEL=167779714, the A75's 7552
 * with the SMULH reciprocal (167779712) and the branch-free case 0x18 arms (bit 1) */
template void verusclhash_port2_2_xN<2, (7299 | VERUS_R18 | VERUS_R18S | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS   /* dropped 2026-12-24: CI only (phone builds of the S8 ran out of memory) */
template void verusclhash_port2_2_xN<2, (7306 | VERUS_R18 | VERUS_R18S | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
/* testing aids (reviewer, 2026-12-24, cheaper branch-free 0x14): VERUS_SEL=1778392455, the S8 M2 default 1778392451 with
 * case 0x14's first AES round of pbuf / pbsf once per visit (VERUS_H14, SEL bit 2); VERUS_SEL=7553 / 7557, the A75's 7552
 * with the branch-free case 0x14 arms (bit 0) / and the hoisted first round (bits 0 + 2) */
template void verusclhash_port2_2_xN<2, (7303 | VERUS_R18 | VERUS_R18S | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, 7297 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=263304: the A53's 263296 with the rows in registers (SEL bit 3 with one lane) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=267912: 263816 + the next round's two keys loaded in front of its jump (SEL bit 12 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS   /* lost (0249, +38 / +57 cycles): CI only since 2026-12-26 */
/* VERUS_SEL1=947848 (with the b8 restore): 792200 + early AES round keys (bit 13) + the fixed-order 2.3 step (bit 14) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 16384) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#endif
#if VERUS_GROUP(3)
/* VERUS_SEL1=787592: 263304 with the key mask as the constant 511 (SEL bit 19 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 524288) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=269366920 (with the b8 restore): 931464 + the 2.3 step's row[3] ^ rc and acc ^ rc formed during its first PMULL
 * (SEL bit 28), so one EOR instead of two sits between the step's two PMULLs in every round (S8 max-effort pass, 2026-12-26) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | VERUS_V23EM) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#if VERUS_GROUP(5)
template void verusclhash_port2_2_xN<2, 7301 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<2, (7298 | VERUS_R18 | VERUS_R18S) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS   /* dropped 2026-12-24: CI only (phone builds of the S8 ran out of memory) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_EDIV0 | VERUS_R18 | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#ifdef VERUS_ALL_VARIANTS   /* dropped 2026-12-24: CI only (phone builds of the S8 ran out of memory) */
template void verusclhash_port2_2_xN<2, (7296 | VERUS_EDIV0 | VERUS_EDIV1 | VERUS_R18 | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
template void verusclhash_port2_2_xN<1, (1152 | VERUS_V23RC) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=33817728: the A53's 263296 with the bit 25 reciprocal */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_R18) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=263552 / 394624: the A53's 263296 with the key restore inside the next nonce's clhash (defer, SEL bit 8 with
 * one lane), its loads and stores after / in front of each round (SEL bit 17) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_DEFER) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, (1152 | VERUS_DEFER | 131072) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<3, 163 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<3, 2211 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* three lanes without the two-arm divide (SEL bit 2 off: 2465 / 417, testing aid) */
template void verusclhash_port2_2_xN<3, 2209 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<3, 161 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#if VERUS_GROUP(7)
/* piece 7 (verus_clhash_part7.cpp): tuned for the Cortex-A55 like piece 6 (VERUS_RRT55); its own piece for memory */
/* VERUS_SEL1=118404808 (with the b8 restore): 51295944 (the round end in a fixed order, A55 schedule) + the round constant in one register, set by the round end (SEL bit 26) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_R18 | VERUS_R18T | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=252622536 (with the b8 restore): 118404808 + the key positions and the chains' row offset from the round end, case 0x10's first key from the preload (SEL bit 27) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_R18 | VERUS_R18T | VERUS_R18S | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS   /* lost in the miner (S8 A53, +7 cycles/hash, 0 of 4 runs better): CI only since 2026-12-26 */
/* VERUS_SEL1=256816840 (with the b8 restore): 252622536 + the case-table index in one instruction (SEL bit 22) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_R18 | VERUS_R18T | VERUS_R18S | 4194304 | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#endif
#if VERUS_GROUP(6)
/* piece 6 (verus_clhash_part6.cpp): every function here is tuned for the Cortex-A55 (VERUS_RRT55) */
/* VERUS_SEL1=17708680 (with the b8 restore): 931464 with the Cortex-A55-tuned rounds (SEL bit 24 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=17741512 (with the b8 restore): 964296 with the Cortex-A55-tuned rounds (SEL bit 24 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=286176968 (with the b8 restore): 269399752 (964296 + early 2.3 step masks) with the Cortex-A55-tuned rounds (SEL bit 24 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_V23EM | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=51295944: 34518728 (964296 + the round end in a fixed order) with the Cortex-A55 schedule */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_R18 | VERUS_RRT55) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#if VERUS_GROUP(0)
/* VERUS_SEL1=964296 (with the b8 restore): 964232 + the chains' first key word from the preload in front of the jump (SEL bit 6 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=34518728 (with the b8 restore): 964296 + the round end in a fixed order (SEL bit 25 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | VERUS_R18) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=792200 / 923272: rows in registers with all three of the audit's additions (chain preload, the keys loaded
 * in front of the jump, the constant key mask); 923272 = the same with the b8 restore (the same clhash) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
/* VERUS_SEL1=800392: 792200 + the round keys of case 0x10 and the 0x14 AES arm loaded first (SEL bit 13 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 8192) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ALL_VARIANTS   /* lost (0249, +38 cycles): CI only since 2026-12-26 */
/* VERUS_SEL1=939656 (with the b8 restore): 792200 + the 2.3 step in a fixed instruction order (SEL bit 14 with rows in registers) */
template void verusclhash_port2_2_xN<1, (1152 | VERUS_RREG | 512 | 4096 | 524288 | 16384) | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
/* four lanes (VERUS_X4=1, testing aid for the 64 KB-L1D big cores) */
template void verusclhash_port2_2_xN<4, 2211 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<5, 2211 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<4, 163 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 128 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 1152 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<1, 134272 | VERUS_V23>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#ifdef VERUS_ABL_LANES_EXTRA   /* tests/verus_ablate.cpp only (timing experiments): more lanes of the SEL 419 rounds */
#ifdef VERUS_ALL_VARIANTS
template void verusclhash_port2_2_xN<4, 163>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
template void verusclhash_port2_2_xN<6, 163>(void **, const unsigned char **, uint64_t, uint16_t **, uint16_t **, __m128i **, __m128i **, uint64_t *);
#endif
#endif
#endif
/* BEGIN GENERATED x2fuse (tools/gen_fuse.py; the prand == prandex store order of cases 0x0c / 0x10 / 0x14 / 0x18
 * was fixed by hand afterwards, 2026-11-26: prandex first, prand last, as the reference) */
#ifdef VERUS_ALL_VARIANTS   /* sorted hashing: measured slower on every core, test builds only */
#include "verus_sort.h"
uint64_t verus_sort_reduce(const __m128i *acc)
{
	return precompReduction64_port(_mm_xor_si128_emu(*acc, _mm_cvtsi32_si128_emu(0x10000)));
}
/* the next step: the fullest list (the count and the case packed in one value), four hashes taken off it.
 * Returns the case, or 8 if no list holds four (cannot happen with 28 waiting; stops the run). */
FORCE_INLINE unsigned verus_sort_pick(struct verus_sort *S, uint8_t *g)
{
	uint32_t *const cnt = S->cnt;
	uint32_t m = cnt[0] << 3;
#pragma clang loop unroll(full)
	for (uint32_t k = 1; k < 8; k++) { const uint32_t v = (cnt[k] << 3) | k; m = v > m ? v : m; }
	const unsigned c = m & 7; uint32_t n = m >> 3;
	if (__builtin_expect(n < 4, 0)) return 8;
	/* take the four OLDEST entries (the bottom of the list) and move four others into their place: a hash
	 * left at the bottom of a list that is never emptied would wait forever otherwise */
	uint8_t *const b = S->bk[c];
	memcpy(g, b, 4);
	uint32_t t; memcpy(&t, b + (n >= 8 ? n - 4 : 4), 4); memcpy(b, &t, 4);
	cnt[c] = n - 4;
	return c;
}
/* one round of case C for four hashes; each is then queued for its next case (list 8 after round 31) */
template<int C, int PF>
FORCE_INLINE void verus_sort_group(struct verus_sort *S, const uint32_t g4)
{
	struct verus_slane *const lane = S->lane; uint32_t *const cnt = S->cnt;
#pragma clang loop unroll(full)
	for (int k = 0; k < 4; k++) {
		const uint32_t id = (g4 >> (8 * k)) & 0xff;
		struct verus_slane *const s = lane + id;
		__m128i acc = s->acc; const uint64_t i = s->i;
		verus_round_port2_2<163, C * 4>(acc, i, s->key, s->pc, 511, s->fr, s->fre, nullptr, nullptr);
		s->acc = acc; s->i = i + 1;
		const uint64_t sel = (uint64_t)_mm_cvtsi128_si64_emu(acc);
		const uint64_t nb = (i == 31) ? 8 : ((sel >> 2) & 7);
		const uint32_t n = cnt[nb]; S->bk[nb][n] = (uint8_t)id; cnt[nb] = n + 1;
		if (PF) { __builtin_prefetch(s->key + ((sel >> 5) & 511), 1); __builtin_prefetch(s->key + ((sel >> 32) & 511), 1); }
	}
}
template<int PF>
static __attribute__((noinline)) void verus_sort_run_t(struct verus_sort *S, int (*cb)(void *), void *ctx)
{
	uint32_t g, ng; uint8_t t[4];
	unsigned c = verus_sort_pick(S, t), nc; memcpy(&g, t, 4);
	while (c < 8) {
		/* the step after this one is chosen BEFORE this step runs: its case jump does not wait for these rounds */
		nc = verus_sort_pick(S, t); memcpy(&ng, t, 4);
		switch (c) {
		case 0: verus_sort_group<0, PF>(S, g); break;
		case 1: verus_sort_group<1, PF>(S, g); break;
		case 2: verus_sort_group<2, PF>(S, g); break;
		case 3: verus_sort_group<3, PF>(S, g); break;
		case 4: verus_sort_group<4, PF>(S, g); break;
		case 5: verus_sort_group<5, PF>(S, g); break;
		case 6: verus_sort_group<6, PF>(S, g); break;
		default: verus_sort_group<7, PF>(S, g); break;
		}
		if (S->cnt[8] && cb(ctx)) return;
		c = nc; g = ng;
	}
}
/* prefetch != 0: the two key words of a hash's next round are prefetched when its round ends */
void verus_sort_run(struct verus_sort *S, int (*cb)(void *), void *ctx, int prefetch)
{
	if (prefetch) verus_sort_run_t<1>(S, cb, ctx); else verus_sort_run_t<0>(S, cb, ctx);
}
#endif
#ifdef VERUS_FUSE
/* variant x2fuse: two lanes with ONE 64-way jump per round on the pair (case of lane A, case of lane B).
 * GENERATED by gen_fuse.py from the case bodies of verus_round_port2_2 above; do not edit by hand.
 * - pairs where both cases are straight-line (0, 4, 8, 0x10, 0x1c) run both bodies in one block, so the
 *   compiler can interleave the two lanes (fills stall cycles on in-order cores);
 * - other pairs go through a stub: lane A's body, then an indirect jump to lane B's body whose target is
 *   predictable from branch history (the 64-way jump already chose it), so big cores take ~1 unpredictable
 *   jump per round pair instead of 2.
 * Lanes use separate keys, journals and buffers, hence the __restrict qualifiers. */
void verusclhash_port2_2_fuse2(__m128i * __restrict rsA, __m128i * __restrict rsB,
		const unsigned char *bufA, const unsigned char *bufB, uint64_t keyMask,
		uint16_t * __restrict fixrandA, uint16_t * __restrict fixrandexA, __m128i * __restrict g_prandA, __m128i * __restrict g_prandexA,
		uint16_t * __restrict fixrandB, uint16_t * __restrict fixrandexB, __m128i * __restrict g_prandB, __m128i * __restrict g_prandexB,
		uint64_t out[2])
{
	const __m128i *a = (const __m128i *)bufA;
	const __m128i *b = (const __m128i *)bufB;
	const __m128i pcA[4] = {_mm_xor_si128(a[0],a[2]), _mm_xor_si128(a[1],a[3]), a[2], a[3]};
	const __m128i pcB[4] = {_mm_xor_si128(b[0],b[2]), _mm_xor_si128(b[1],b[3]), b[2], b[3]};
	__m128i accA = _mm_load_si128_emu(rsA + (keyMask + 2));
	__m128i accB = _mm_load_si128_emu(rsB + (keyMask + 2));
	static void *const dispatch[64] = {
		&&F_0_0, &&F_0_1, &&F_0_2, &&P_0_3, &&F_0_4, &&P_0_5, &&P_0_6, &&F_0_7,
		&&F_1_0, &&F_1_1, &&F_1_2, &&P_1_3, &&F_1_4, &&P_1_5, &&P_1_6, &&F_1_7,
		&&F_2_0, &&F_2_1, &&F_2_2, &&P_2_3, &&F_2_4, &&P_2_5, &&P_2_6, &&F_2_7,
		&&P_3_0, &&P_3_1, &&P_3_2, &&P_3_3, &&P_3_4, &&P_3_5, &&P_3_6, &&P_3_7,
		&&F_4_0, &&F_4_1, &&F_4_2, &&P_4_3, &&F_4_4, &&P_4_5, &&P_4_6, &&F_4_7,
		&&P_5_0, &&P_5_1, &&P_5_2, &&P_5_3, &&P_5_4, &&P_5_5, &&P_5_6, &&P_5_7,
		&&P_6_0, &&P_6_1, &&P_6_2, &&P_6_3, &&P_6_4, &&P_6_5, &&P_6_6, &&P_6_7,
		&&F_7_0, &&F_7_1, &&F_7_2, &&P_7_3, &&F_7_4, &&P_7_5, &&P_7_6, &&F_7_7};
	uint64_t i = 0;
	__m128i *prandA, *prandexA, *prandB, *prandexB;
	__m128i const *pbufA, *pbsfA, *pbufB, *pbsfB;
	uint64_t selectorA, selectorB;
	void *nextB;
ROUND:
	{
		selectorA = _mm_cvtsi128_si64_emu(accA);
		selectorB = _mm_cvtsi128_si64_emu(accB);
		const uint64_t fudgeA = selectorA & 1 ? 1 : -1;
		const uint64_t fudgeB = selectorB & 1 ? 1 : -1;
		fixrandA[i]  = (uint16_t) ((selectorA >> 5) & keyMask);
		fixrandexA[i] = (uint16_t) ((selectorA >> 32) & keyMask);
		fixrandB[i]  = (uint16_t) ((selectorB >> 5) & keyMask);
		fixrandexB[i] = (uint16_t) ((selectorB >> 32) & keyMask);
		prandA = rsA + fixrandA[i]; prandexA = rsA + fixrandexA[i];
		prandB = rsB + fixrandB[i]; prandexB = rsB + fixrandexB[i];
		g_prandA[i] = *prandA; g_prandexA[i] = *prandexA;
		g_prandB[i] = *prandB; g_prandexB[i] = *prandexB;
		pbufA = pcA + (selectorA & 3); pbsfA = pbufA - fudgeA;
		pbufB = pcB + (selectorB & 3); pbsfB = pbufB - fudgeB;
	}
	goto *dispatch[((selectorA & 0x1c) << 1) | ((selectorB & 0x1c) >> 2)];

F_0_0:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			
			*prandexA  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			
			*prandexB  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto NEXT;
F_0_1:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			
			*prandexA  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accB = _mm_xor_si128_emu(clprod2, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexB);
			_mm_store_si128_emu(prandexB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accB = _mm_xor_si128_emu(add12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandB, tempb2);
			
	}
	goto NEXT;
F_0_2:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			
			*prandexA  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accB = _mm_xor_si128_emu(add1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accB = _mm_xor_si128_emu(clprod22, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexB, tempb2);
			
	}
	goto NEXT;
P_0_3: nextB = &&B_3; goto A_0;
F_0_4:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			
			*prandexA  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	{
			
			const __m128i *rc = prandB;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfB);
			__m128i temp2 = _mm_load_si128_emu(pbufB);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accB = _mm_xor_si128_emu(temp1, accB);
			accB = _mm_xor_si128_emu(temp2, accB);

			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);

			{ const __m128i vy_last = *prandexB;

			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandB = vy_last; }
			
	}
	goto NEXT;
P_0_5: nextB = &&B_5; goto A_0;
P_0_6: nextB = &&B_6; goto A_0;
F_0_7:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			
			*prandexA  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufB);
			const __m128i temp2 = _mm_load_si128_emu(prandexB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			accB = _mm_xor_si128_emu(tempa3, accB);
			const __m128i temp4 = _mm_load_si128_emu(pbsfB);
			accB = _mm_xor_si128(temp4, accB);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexB, tempb2);
		
		
	}
	goto NEXT;
F_1_0:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accA = _mm_xor_si128_emu(clprod2, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexA);
			_mm_store_si128_emu(prandexA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accA = _mm_xor_si128_emu(add12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			
			*prandexB  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto NEXT;
F_1_1:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accA = _mm_xor_si128_emu(clprod2, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexA);
			_mm_store_si128_emu(prandexA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accA = _mm_xor_si128_emu(add12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accB = _mm_xor_si128_emu(clprod2, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexB);
			_mm_store_si128_emu(prandexB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accB = _mm_xor_si128_emu(add12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandB, tempb2);
			
	}
	goto NEXT;
F_1_2:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accA = _mm_xor_si128_emu(clprod2, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexA);
			_mm_store_si128_emu(prandexA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accA = _mm_xor_si128_emu(add12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accB = _mm_xor_si128_emu(add1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accB = _mm_xor_si128_emu(clprod22, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexB, tempb2);
			
	}
	goto NEXT;
P_1_3: nextB = &&B_3; goto A_1;
F_1_4:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accA = _mm_xor_si128_emu(clprod2, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexA);
			_mm_store_si128_emu(prandexA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accA = _mm_xor_si128_emu(add12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandA, tempb2);
			
	}
	{
			
			const __m128i *rc = prandB;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfB);
			__m128i temp2 = _mm_load_si128_emu(pbufB);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accB = _mm_xor_si128_emu(temp1, accB);
			accB = _mm_xor_si128_emu(temp2, accB);

			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);

			{ const __m128i vy_last = *prandexB;

			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandB = vy_last; }
			
	}
	goto NEXT;
P_1_5: nextB = &&B_5; goto A_1;
P_1_6: nextB = &&B_6; goto A_1;
F_1_7:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accA = _mm_xor_si128_emu(clprod2, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexA);
			_mm_store_si128_emu(prandexA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accA = _mm_xor_si128_emu(add12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufB);
			const __m128i temp2 = _mm_load_si128_emu(prandexB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			accB = _mm_xor_si128_emu(tempa3, accB);
			const __m128i temp4 = _mm_load_si128_emu(pbsfB);
			accB = _mm_xor_si128(temp4, accB);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexB, tempb2);
		
		
	}
	goto NEXT;
F_2_0:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accA = _mm_xor_si128_emu(add1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accA = _mm_xor_si128_emu(clprod22, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			
			*prandexB  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto NEXT;
F_2_1:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accA = _mm_xor_si128_emu(add1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accA = _mm_xor_si128_emu(clprod22, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accB = _mm_xor_si128_emu(clprod2, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexB);
			_mm_store_si128_emu(prandexB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accB = _mm_xor_si128_emu(add12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandB, tempb2);
			
	}
	goto NEXT;
F_2_2:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accA = _mm_xor_si128_emu(add1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accA = _mm_xor_si128_emu(clprod22, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accB = _mm_xor_si128_emu(add1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accB = _mm_xor_si128_emu(clprod22, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexB, tempb2);
			
	}
	goto NEXT;
P_2_3: nextB = &&B_3; goto A_2;
F_2_4:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accA = _mm_xor_si128_emu(add1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accA = _mm_xor_si128_emu(clprod22, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexA, tempb2);
			
	}
	{
			
			const __m128i *rc = prandB;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfB);
			__m128i temp2 = _mm_load_si128_emu(pbufB);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accB = _mm_xor_si128_emu(temp1, accB);
			accB = _mm_xor_si128_emu(temp2, accB);

			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);

			{ const __m128i vy_last = *prandexB;

			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandB = vy_last; }
			
	}
	goto NEXT;
P_2_5: nextB = &&B_5; goto A_2;
P_2_6: nextB = &&B_6; goto A_2;
F_2_7:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accA = _mm_xor_si128_emu(add1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accA = _mm_xor_si128_emu(clprod22, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexA, tempb2);
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufB);
			const __m128i temp2 = _mm_load_si128_emu(prandexB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			accB = _mm_xor_si128_emu(tempa3, accB);
			const __m128i temp4 = _mm_load_si128_emu(pbsfB);
			accB = _mm_xor_si128(temp4, accB);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexB, tempb2);
		
		
	}
	goto NEXT;
P_3_0: nextB = &&B_0; goto A_3;
P_3_1: nextB = &&B_1; goto A_3;
P_3_2: nextB = &&B_2; goto A_3;
P_3_3: nextB = &&B_3; goto A_3;
P_3_4: nextB = &&B_4; goto A_3;
P_3_5: nextB = &&B_5; goto A_3;
P_3_6: nextB = &&B_6; goto A_3;
P_3_7: nextB = &&B_7; goto A_3;
F_4_0:
	{
			
			const __m128i *rc = prandA;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfA);
			__m128i temp2 = _mm_load_si128_emu(pbufA);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accA = _mm_xor_si128_emu(temp1, accA);
			accA = _mm_xor_si128_emu(temp2, accA);

			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);

			{ const __m128i vy_last = *prandexA;

			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandA = vy_last; }
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			
			*prandexB  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto NEXT;
F_4_1:
	{
			
			const __m128i *rc = prandA;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfA);
			__m128i temp2 = _mm_load_si128_emu(pbufA);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accA = _mm_xor_si128_emu(temp1, accA);
			accA = _mm_xor_si128_emu(temp2, accA);

			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);

			{ const __m128i vy_last = *prandexA;

			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandA = vy_last; }
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accB = _mm_xor_si128_emu(clprod2, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexB);
			_mm_store_si128_emu(prandexB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accB = _mm_xor_si128_emu(add12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandB, tempb2);
			
	}
	goto NEXT;
F_4_2:
	{
			
			const __m128i *rc = prandA;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfA);
			__m128i temp2 = _mm_load_si128_emu(pbufA);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accA = _mm_xor_si128_emu(temp1, accA);
			accA = _mm_xor_si128_emu(temp2, accA);

			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);

			{ const __m128i vy_last = *prandexA;

			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandA = vy_last; }
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accB = _mm_xor_si128_emu(add1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accB = _mm_xor_si128_emu(clprod22, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexB, tempb2);
			
	}
	goto NEXT;
P_4_3: nextB = &&B_3; goto A_4;
F_4_4:
	{
			
			const __m128i *rc = prandA;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfA);
			__m128i temp2 = _mm_load_si128_emu(pbufA);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accA = _mm_xor_si128_emu(temp1, accA);
			accA = _mm_xor_si128_emu(temp2, accA);

			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);

			{ const __m128i vy_last = *prandexA;

			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandA = vy_last; }
			
	}
	{
			
			const __m128i *rc = prandB;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfB);
			__m128i temp2 = _mm_load_si128_emu(pbufB);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accB = _mm_xor_si128_emu(temp1, accB);
			accB = _mm_xor_si128_emu(temp2, accB);

			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);

			{ const __m128i vy_last = *prandexB;

			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandB = vy_last; }
			
	}
	goto NEXT;
P_4_5: nextB = &&B_5; goto A_4;
P_4_6: nextB = &&B_6; goto A_4;
F_4_7:
	{
			
			const __m128i *rc = prandA;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfA);
			__m128i temp2 = _mm_load_si128_emu(pbufA);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accA = _mm_xor_si128_emu(temp1, accA);
			accA = _mm_xor_si128_emu(temp2, accA);

			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);

			{ const __m128i vy_last = *prandexA;

			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandA = vy_last; }
			
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufB);
			const __m128i temp2 = _mm_load_si128_emu(prandexB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			accB = _mm_xor_si128_emu(tempa3, accB);
			const __m128i temp4 = _mm_load_si128_emu(pbsfB);
			accB = _mm_xor_si128(temp4, accB);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexB, tempb2);
		
		
	}
	goto NEXT;
P_5_0: nextB = &&B_0; goto A_5;
P_5_1: nextB = &&B_1; goto A_5;
P_5_2: nextB = &&B_2; goto A_5;
P_5_3: nextB = &&B_3; goto A_5;
P_5_4: nextB = &&B_4; goto A_5;
P_5_5: nextB = &&B_5; goto A_5;
P_5_6: nextB = &&B_6; goto A_5;
P_5_7: nextB = &&B_7; goto A_5;
P_6_0: nextB = &&B_0; goto A_6;
P_6_1: nextB = &&B_1; goto A_6;
P_6_2: nextB = &&B_2; goto A_6;
P_6_3: nextB = &&B_3; goto A_6;
P_6_4: nextB = &&B_4; goto A_6;
P_6_5: nextB = &&B_5; goto A_6;
P_6_6: nextB = &&B_6; goto A_6;
P_6_7: nextB = &&B_7; goto A_6;
F_7_0:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufA);
			const __m128i temp2 = _mm_load_si128_emu(prandexA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			accA = _mm_xor_si128_emu(tempa3, accA);
			const __m128i temp4 = _mm_load_si128_emu(pbsfA);
			accA = _mm_xor_si128(temp4, accA);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexA, tempb2);
		
		
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			
			*prandexB  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto NEXT;
F_7_1:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufA);
			const __m128i temp2 = _mm_load_si128_emu(prandexA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			accA = _mm_xor_si128_emu(tempa3, accA);
			const __m128i temp4 = _mm_load_si128_emu(pbsfA);
			accA = _mm_xor_si128(temp4, accA);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexA, tempb2);
		
		
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accB = _mm_xor_si128_emu(clprod2, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexB);
			_mm_store_si128_emu(prandexB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accB = _mm_xor_si128_emu(add12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandB, tempb2);
			
	}
	goto NEXT;
F_7_2:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufA);
			const __m128i temp2 = _mm_load_si128_emu(prandexA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			accA = _mm_xor_si128_emu(tempa3, accA);
			const __m128i temp4 = _mm_load_si128_emu(pbsfA);
			accA = _mm_xor_si128(temp4, accA);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexA, tempb2);
		
		
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accB = _mm_xor_si128_emu(add1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accB = _mm_xor_si128_emu(clprod22, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexB, tempb2);
			
	}
	goto NEXT;
P_7_3: nextB = &&B_3; goto A_7;
F_7_4:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufA);
			const __m128i temp2 = _mm_load_si128_emu(prandexA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			accA = _mm_xor_si128_emu(tempa3, accA);
			const __m128i temp4 = _mm_load_si128_emu(pbsfA);
			accA = _mm_xor_si128(temp4, accA);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexA, tempb2);
		
		
	}
	{
			
			const __m128i *rc = prandB;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfB);
			__m128i temp2 = _mm_load_si128_emu(pbufB);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accB = _mm_xor_si128_emu(temp1, accB);
			accB = _mm_xor_si128_emu(temp2, accB);

			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);

			{ const __m128i vy_last = *prandexB;

			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandB = vy_last; }
			
	}
	goto NEXT;
P_7_5: nextB = &&B_5; goto A_7;
P_7_6: nextB = &&B_6; goto A_7;
F_7_7:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufA);
			const __m128i temp2 = _mm_load_si128_emu(prandexA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			accA = _mm_xor_si128_emu(tempa3, accA);
			const __m128i temp4 = _mm_load_si128_emu(pbsfA);
			accA = _mm_xor_si128(temp4, accA);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexA, tempb2);
		
		
	}
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufB);
			const __m128i temp2 = _mm_load_si128_emu(prandexB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			accB = _mm_xor_si128_emu(tempa3, accB);
			const __m128i temp4 = _mm_load_si128_emu(pbsfB);
			accB = _mm_xor_si128(temp4, accB);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexB, tempb2);
		
		
	}
	goto NEXT;
A_0:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			
			*prandexA  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto *nextB;
A_1:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accA = _mm_xor_si128_emu(clprod2, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexA);
			_mm_store_si128_emu(prandexA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accA = _mm_xor_si128_emu(add12, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandA, tempb2);
			
	}
	goto *nextB;
A_2:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexA);
			const __m128i temp2 = _mm_load_si128_emu(pbufA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accA = _mm_xor_si128_emu(add1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfA);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accA = _mm_xor_si128_emu(clprod12, accA);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accA = _mm_xor_si128_emu(clprod22, accA);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexA, tempb2);
			
	}
	goto *nextB;
A_3:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandA);
			const __m128i temp2 = _mm_load_si128_emu(pbsfA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);

			
			const int32_t divisor = (uint32_t)selectorA;

			accA = _mm_xor_si128_emu(add1, accA);

			const int64_t dividend = _mm_cvtsi128_si64_emu(accA);
                        asm(".global __use_realtime_division\n");
			const __m128i modulo = _mm_cvtsi32_si128_emu(VERUS_ABL_MOD(dividend, divisor));
			accA = _mm_xor_si128_emu(modulo, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			if (dividend & 1)
			{
				const __m128i temp12 = _mm_load_si128_emu(prandexA);
				_mm_store_si128_emu(prandexA, tempa2);

				const __m128i temp22 = _mm_load_si128_emu(pbufA);
				const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
				const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
				accA = _mm_xor_si128_emu(clprod12, accA);
				const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
				accA = _mm_xor_si128_emu(clprod22, accA);

				const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, temp12);
				const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
				_mm_store_si128_emu(prandA, tempb2);
			}
			else
			{
				{ const __m128i vy_last = *prandexA;
				  _mm_store_si128_emu(prandexA, tempa2);
				  *prandA = vy_last; }
				const __m128i tempb4 = _mm_load_si128_emu(pbufA);
				accA = _mm_xor_si128_emu(tempb4, accA);
			}
			
	}
	goto *nextB;
A_4:
	{
			
			const __m128i *rc = prandA;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfA);
			__m128i temp2 = _mm_load_si128_emu(pbufA);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accA = _mm_xor_si128_emu(temp1, accA);
			accA = _mm_xor_si128_emu(temp2, accA);

			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);

			{ const __m128i vy_last = *prandexA;

			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandA = vy_last; }
			
	}
	goto *nextB;
A_5:
	{
			
			const __m128i *buftmp = pbsfA;
			__m128i tmp; 

			int64_t rounds = selectorA >> 61; 
			__m128i *rc = prandA;
			uint64_t aesround = 0;
			__m128i onekey, temp1a, temp1b, temp2a, temp2b;

































#pragma clang loop unroll(full)
                        
                        for ( uint64_t count = 8; count--;  )
                        {
                                if ( rounds >= 0 )
                                {
                                                onekey = _mm_load_si128_emu(rc++);
                                                

                                                if (VERUS_ABL_INNER(selectorA, rounds))
                                                {
                                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbufA : pbsfA);  
                                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
                                                        const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                                        accA = _mm_xor_si128_emu(clprod1, accA);
                                                }
                                                else
                                                {
                                                        __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbsfA : pbufA);  
                                                        const uint64_t roundidx = aesround++ << 2;
                                                        AES2(onekey, temp2, roundidx);

                                                        MIX2_EMU(onekey, temp2);

                                                        accA ^= onekey ^ temp2;
                                                }
                                rounds--;
                                }
                        }


			const __m128i tempa1 = _mm_load_si128_emu(prandA);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accA, tempa1);
			{ const __m128i vy_last = *prandexA;
			  *prandexA = _mm_xor_si128_emu(tempa1, tempa2);
			  *prandA = vy_last; }

			
	}
	goto *nextB;
A_6:
	{   
             const __m128i *buftmp = pbsfA;
                __m128i tmp; 

                int64_t rounds = selectorA >> 61; 
                __m128i *rc = prandA;
                __m128i onekey;
























  
#pragma clang loop unroll(full)
                for ( uint64_t count = 8; count--;  )
                {
                        if ( rounds >= 0 )
                        {
                                    onekey = _mm_load_si128_emu(rc++);
                                    if (VERUS_ABL_INNER(selectorA, rounds))
                                    {
                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbufA : pbsfA );
                                        onekey = _mm_xor_si128_emu(onekey, temp2);
                                        
  		                        const int32_t divisor = (uint32_t)selectorA;
                                        const int64_t dividend = _mm_cvtsi128_si64(onekey);
                                        asm(".global __use_realtime_division\n");
                                        const __m128i modulo = _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor));
                                        accA = _mm_xor_si128_emu(modulo, accA);
                                    }
                                    else
                                    {
                                        const __m128i temp4 = _mm_load_si128_emu(rounds & 1 ? pbsfA : pbufA);
                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp4);
                                        onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                        const __m128i clprod2 = _mm_mulhrs_epi16_emu(accA, onekey);
                                        accA = _mm_xor_si128_emu(clprod2, accA);
                                    }
                                    rounds--;
                        }
                }


                { const __m128i vy_last = _mm_xor_si128_emu(*prandexA, accA);


                  _mm_store_si128_emu(prandexA, onekey);


                  *prandA = vy_last; }
                
	}
	goto *nextB;
A_7:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufA);
			const __m128i temp2 = _mm_load_si128_emu(prandexA);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accA = _mm_xor_si128_emu(clprod1, accA);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accA, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandA);
			_mm_store_si128_emu(prandA, tempa2);

			accA = _mm_xor_si128_emu(tempa3, accA);
			const __m128i temp4 = _mm_load_si128_emu(pbsfA);
			accA = _mm_xor_si128(temp4, accA);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accA, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexA, tempb2);
		
		
	}
	goto *nextB;
B_0:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbufB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			
			*prandexB  = _mm_xor_si128_emu(tempb1, temp12);
			
			
	}
	goto NEXT;
B_1:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);
			const __m128i clprod2 = _mm_clmulepi64_si128_emu(temp2, temp2, 0x10);
			accB = _mm_xor_si128_emu(clprod2, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandexB);
			_mm_store_si128_emu(prandexB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			accB = _mm_xor_si128_emu(add12, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandB, tempb2);
			
	}
	goto NEXT;
B_2:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandexB);
			const __m128i temp2 = _mm_load_si128_emu(pbufB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			accB = _mm_xor_si128_emu(add1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			const __m128i temp12 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			const __m128i temp22 = _mm_load_si128_emu(pbsfB);
			const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
			const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
			accB = _mm_xor_si128_emu(clprod12, accB);
			const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
			accB = _mm_xor_si128_emu(clprod22, accB);

			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
			_mm_store_si128_emu(prandexB, tempb2);
			
	}
	goto NEXT;
B_3:
	{
			const __m128i temp1 = _mm_load_si128_emu(prandB);
			const __m128i temp2 = _mm_load_si128_emu(pbsfB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);

			
			const int32_t divisor = (uint32_t)selectorB;

			accB = _mm_xor_si128_emu(add1, accB);

			const int64_t dividend = _mm_cvtsi128_si64_emu(accB);
                        asm(".global __use_realtime_division\n");
			const __m128i modulo = _mm_cvtsi32_si128_emu(VERUS_ABL_MOD(dividend, divisor));
			accB = _mm_xor_si128_emu(modulo, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp1);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp1);

			if (dividend & 1)
			{
				const __m128i temp12 = _mm_load_si128_emu(prandexB);
				_mm_store_si128_emu(prandexB, tempa2);

				const __m128i temp22 = _mm_load_si128_emu(pbufB);
				const __m128i add12 = _mm_xor_si128_emu(temp12, temp22);
				const __m128i clprod12 = _mm_clmulepi64_si128_emu(add12, add12, 0x10);
				accB = _mm_xor_si128_emu(clprod12, accB);
				const __m128i clprod22 = _mm_clmulepi64_si128_emu(temp22, temp22, 0x10);
				accB = _mm_xor_si128_emu(clprod22, accB);

				const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, temp12);
				const __m128i tempb2 = _mm_xor_si128_emu(tempb1, temp12);
				_mm_store_si128_emu(prandB, tempb2);
			}
			else
			{
				{ const __m128i vy_last = *prandexB;
				  _mm_store_si128_emu(prandexB, tempa2);
				  *prandB = vy_last; }
				const __m128i tempb4 = _mm_load_si128_emu(pbufB);
				accB = _mm_xor_si128_emu(tempb4, accB);
			}
			
	}
	goto NEXT;
B_4:
	{
			
			const __m128i *rc = prandB;
			__m128i tmp;

			__m128i temp1 = _mm_load_si128_emu(pbsfB);
			__m128i temp2 = _mm_load_si128_emu(pbufB);

			AES2(temp1, temp2, 0);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 4);
			MIX2_EMU(temp1, temp2);

			AES2(temp1, temp2, 8);
			MIX2_EMU(temp1, temp2);

			accB = _mm_xor_si128_emu(temp1, accB);
			accB = _mm_xor_si128_emu(temp2, accB);

			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);

			{ const __m128i vy_last = *prandexB;

			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);

			  *prandB = vy_last; }
			
	}
	goto NEXT;
B_5:
	{
			
			const __m128i *buftmp = pbsfB;
			__m128i tmp; 

			int64_t rounds = selectorB >> 61; 
			__m128i *rc = prandB;
			uint64_t aesround = 0;
			__m128i onekey, temp1a, temp1b, temp2a, temp2b;

































#pragma clang loop unroll(full)
                        
                        for ( uint64_t count = 8; count--;  )
                        {
                                if ( rounds >= 0 )
                                {
                                                onekey = _mm_load_si128_emu(rc++);
                                                

                                                if (VERUS_ABL_INNER(selectorB, rounds))
                                                {
                                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbufB : pbsfB);  
                                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp2);
                                                        const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                                        accB = _mm_xor_si128_emu(clprod1, accB);
                                                }
                                                else
                                                {
                                                        __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbsfB : pbufB);  
                                                        const uint64_t roundidx = aesround++ << 2;
                                                        AES2(onekey, temp2, roundidx);

                                                        MIX2_EMU(onekey, temp2);

                                                        accB ^= onekey ^ temp2;
                                                }
                                rounds--;
                                }
                        }


			const __m128i tempa1 = _mm_load_si128_emu(prandB);
			const __m128i tempa2 = _mm_mulhrs_epi16_emu(accB, tempa1);
			{ const __m128i vy_last = *prandexB;
			  *prandexB = _mm_xor_si128_emu(tempa1, tempa2);
			  *prandB = vy_last; }

			
	}
	goto NEXT;
B_6:
	{   
             const __m128i *buftmp = pbsfB;
                __m128i tmp; 

                int64_t rounds = selectorB >> 61; 
                __m128i *rc = prandB;
                __m128i onekey;
























  
#pragma clang loop unroll(full)
                for ( uint64_t count = 8; count--;  )
                {
                        if ( rounds >= 0 )
                        {
                                    onekey = _mm_load_si128_emu(rc++);
                                    if (VERUS_ABL_INNER(selectorB, rounds))
                                    {
                                        const __m128i temp2 = _mm_load_si128_emu(rounds & 1 ? pbufB : pbsfB );
                                        onekey = _mm_xor_si128_emu(onekey, temp2);
                                        
  		                        const int32_t divisor = (uint32_t)selectorB;
                                        const int64_t dividend = _mm_cvtsi128_si64(onekey);
                                        asm(".global __use_realtime_division\n");
                                        const __m128i modulo = _mm_cvtsi32_si128(VERUS_ABL_MOD(dividend, divisor));
                                        accB = _mm_xor_si128_emu(modulo, accB);
                                    }
                                    else
                                    {
                                        const __m128i temp4 = _mm_load_si128_emu(rounds & 1 ? pbsfB : pbufB);
                                        const __m128i add1 = _mm_xor_si128_emu(onekey, temp4);
                                        onekey = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
                                        const __m128i clprod2 = _mm_mulhrs_epi16_emu(accB, onekey);
                                        accB = _mm_xor_si128_emu(clprod2, accB);
                                    }
                                    rounds--;
                        }
                }


                { const __m128i vy_last = _mm_xor_si128_emu(*prandexB, accB);


                  _mm_store_si128_emu(prandexB, onekey);


                  *prandB = vy_last; }
                
	}
	goto NEXT;
B_7:
	{
			const __m128i temp1 = _mm_load_si128_emu(pbufB);
			const __m128i temp2 = _mm_load_si128_emu(prandexB);
			const __m128i add1 = _mm_xor_si128_emu(temp1, temp2);
			const __m128i clprod1 = _mm_clmulepi64_si128_emu(add1, add1, 0x10);
			accB = _mm_xor_si128_emu(clprod1, accB);

			const __m128i tempa1 = _mm_mulhrs_epi16_emu(accB, temp2);
			const __m128i tempa2 = _mm_xor_si128_emu(tempa1, temp2);

			const __m128i tempa3 = _mm_load_si128_emu(prandB);
			_mm_store_si128_emu(prandB, tempa2);

			accB = _mm_xor_si128_emu(tempa3, accB);
			const __m128i temp4 = _mm_load_si128_emu(pbsfB);
			accB = _mm_xor_si128(temp4, accB);
			const __m128i tempb1 = _mm_mulhrs_epi16_emu(accB, tempa3);
			const __m128i tempb2 = _mm_xor_si128_emu(tempb1, tempa3);
			_mm_store_si128_emu(prandexB, tempb2);
		
		
	}
	goto NEXT;
NEXT:
	if (++i < 32) goto ROUND;
	accA = _mm_xor_si128_emu(accA, _mm_cvtsi32_si128_emu(0x10000));
	accB = _mm_xor_si128_emu(accB, _mm_cvtsi32_si128_emu(0x10000));
	out[0] = precompReduction64_port(accA);
	out[1] = precompReduction64_port(accB);
}
#endif /* VERUS_FUSE */
/* END GENERATED x2fuse */
#endif /* VERUS_X2 */

#if VERUS_PART == 0   /* to the end of the file: the single-nonce functions */
// hashes 64 bytes only by doing a carryless multiplication and reduction of the repeated 64 byte sequence 16 times, 
// returning a 64 bit hash value
uint64_t verusclhash_port2_2(void * random, const unsigned char buf[64], uint64_t keyMask, uint16_t *  __restrict fixrand, uint16_t * __restrict fixrandex,
								 __m128i *g_prand, __m128i *g_prandex) {
    const unsigned int  m = 128;// we process the data in chunks of 16 cache lines
    __m128i * rs64 = (__m128i *)random;
    const __m128i * string = (const __m128i *) buf;

    __m128i  acc = __verusclmulwithoutreduction64alignedrepeat_port2_2(rs64, string, keyMask, fixrand, fixrandex, g_prand, g_prandex);
    //acc = _mm_xor_si128_emu(acc, lazyLengthHash_port(1024, 64));
    acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
    return precompReduction64_port(acc);
}

/* variant "pristine": like verusclhash_port2_2 but saves nothing; the caller restores the key positions
 * listed in fixrand/fixrandex from a pristine copy of the key (verus_fixkey_pristine in verus_clhash.h). */
uint64_t verusclhash_port2_2_nojournal(void * random, const unsigned char buf[64], uint64_t keyMask, uint16_t *  __restrict fixrand,
		uint16_t * __restrict fixrandex) {
    __m128i  acc = verusclmul_repeat_port2_2_t<false>((__m128i *)random, (const __m128i *)buf, keyMask, fixrand, fixrandex, 0, 0);
    acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
    return precompReduction64_port(acc);
}
/* VerusHash 2.3 counterparts of the three single-nonce functions (verus_v23_step after every round) */
uint64_t verusclhash_port2_3(void * random, const unsigned char buf[64], uint64_t keyMask, uint16_t *  __restrict fixrand, uint16_t * __restrict fixrandex,
								 __m128i *g_prand, __m128i *g_prandex) {
    __m128i  acc = verusclmul_repeat_port2_2_t<true, false, true>((__m128i *)random, (const __m128i *)buf, keyMask, fixrand, fixrandex, g_prand, g_prandex);
    acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
    return precompReduction64_port(acc);
}
uint64_t verusclhash_port2_3_nojournal(void * random, const unsigned char buf[64], uint64_t keyMask, uint16_t *  __restrict fixrand,
		uint16_t * __restrict fixrandex) {
    __m128i  acc = verusclmul_repeat_port2_2_t<false, false, true>((__m128i *)random, (const __m128i *)buf, keyMask, fixrand, fixrandex, 0, 0);
    acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
    return precompReduction64_port(acc);
}
uint64_t verusclhash_port2_3_nojournal_pre(void * random, const unsigned char buf[64], uint64_t keyMask, uint16_t *  __restrict fixrand,
		uint16_t * __restrict fixrandex) {
    __m128i  acc = verusclmul_repeat_port2_2_t<false, true, true>((__m128i *)random, (const __m128i *)buf, keyMask, fixrand, fixrandex, 0, 0);
    acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
    return precompReduction64_port(acc);
}
/* the same with the four common operands loaded before the case jump ("preload", VERUS_PRE1=1) */
uint64_t verusclhash_port2_2_nojournal_pre(void * random, const unsigned char buf[64], uint64_t keyMask, uint16_t *  __restrict fixrand,
		uint16_t * __restrict fixrandex) {
    __m128i  acc = verusclmul_repeat_port2_2_t<false, true>((__m128i *)random, (const __m128i *)buf, keyMask, fixrand, fixrandex, 0, 0);
    acc = _mm_xor_si128_emu(acc, _mm_cvtsi32_si128_emu(0x10000));
    return precompReduction64_port(acc);
}
#endif /* VERUS_PART == 0 */
