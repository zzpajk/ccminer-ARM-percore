/* Multi-nonce interleaved Verus2hash (variants x2, x3, x4, auto). Only compiled with -DVERUS_X2.
 * Hashes N nonces in lockstep (N = VERUS_LANES, default 2). Each lane has its own copy of the 8,832-byte key
 * because a nonce mutates the key while it is hashed (and restores it afterwards), so lanes must not share it.
 * The per-lane steps are the same code as the single-nonce path; only the order of execution differs, which
 * lets an out-of-order core overlap the dependency chains. Results must be bit-identical to running
 * Verus2hash N times (tests/verus_x2test.cpp checks that). */
#ifndef VERUS_X2_H
#define VERUS_X2_H
#ifdef VERUS_X2

#include <string.h>
#include <stdint.h>
#include "verus_clhash.h"
#ifdef __cplusplus
extern "C" {
#endif
#include "haraka.h"
#ifdef __cplusplus
}
#endif

#ifndef VERUS_LANES
#define VERUS_LANES 2
#endif

struct verus_lane {
	__m128i *key;                   /* private copy of the generated key (>= 552 x 16 bytes) */
	uint16_t *fixrand, *fixrandex;  /* 32 entries each; fixrand 128 entries (256 bytes) for SEL bit 2048 */
	__m128i *gp, *gpx;              /* 32 entries each */
	unsigned char *buf;             /* private 64-byte VerusHashHalf copy */
	const __m128i *pristine;        /* untouched copy of the key (SEL bit 128); NULL if not used */
};

static inline void verus_fixkey_lane(const struct verus_lane *l)
{
	for (int i = 31; i >= 0; i--) {
		l->key[l->fixrand[i]] = l->gp[i];
		l->key[l->fixrandex[i]] = l->gpx[i];
	}
}

/* Same sequence as Verus2hash() for each lane. nonce[l] points to the 15 nonce bytes of lane l;
 * hash[l] receives that lane's 32-byte result. */
/* SEL bit 256: the two Haraka512 of a lane pair in one interleaved function (haraka512_keyed_x2).
 * SEL bit 128: no per-round key journal in the two-nonce rounds; the touched positions are restored from
 * L[l].pristine instead (as variant "pristine" does for the single-nonce loop). Neither changes the hash. */
template<int N, int SEL = VERUS_SEL_DEFAULT>
static inline void Verus2hash_xN(unsigned char *const *hash, struct verus_lane *L, const unsigned char *const *nonce)
{
	/* j32 (SEL bit 16 without goto / lean, 32-bit journal): bit 17 picks the restore code, it is not a clhash bit there */
	constexpr bool J32 = (SEL & 65536) && !(SEL & (2048 | 8192));
	static_assert(!J32 || (SEL & 128), "the 32-bit journal (SEL bit 16) needs the pristine restore (bit 128)");
	/* defer (SEL bit 8 with one lane, VERUS_DEFER): the clhash puts back the other working key (L[0].gp) from the pristine
	 * copy, at the positions in the previous nonce's journal (L[0].gpx, 64 entries); no restore after Haraka. The scan
	 * (verus_scan_lanes) alternates the two keys and journals. SEL bit 17 (131072; there is no restore code to pick
	 * with defer) picks where the round code puts those loads and stores: in front of the round instead of after its
	 * 2.3 step (testing aid). */
	constexpr bool DEFER = N == 1 && (SEL & VERUS_DEFER) && (SEL & 128) && (SEL & VERUS_V23);
	/* b16 (SEL bit 17 with the batch bit 18, without lean / goto / j32 / defer): the restore eight rounds per step, not a clhash bit either */
	/* rows in registers (one lane, SEL bit 3 with fold, pristine and 2.3): bit 13 there means early AES keys, not goto */
	constexpr bool RRF = N == 1 && (SEL & 8) && (SEL & 1024) && (SEL & 128) && (SEL & VERUS_V23);
	constexpr bool B16 = !DEFER && (SEL & 131072) && (SEL & 262144) && !(SEL & (2048 | 65536)) && (RRF || !(SEL & 8192));
	static_assert(!B16 || (SEL & 128), "the b16 restore (SEL bits 17 + 18) needs the pristine restore (bit 128)");
	static_assert(!DEFER || !(J32 || B16 || (SEL & (2048 | 8192))), "defer (one lane, SEL bit 8) goes with the 16-bit journal");
	constexpr int CS = SEL & ~((DEFER ? 0 : 256) | 262144 | VERUS_PACKBUF | ((J32 || B16) ? 131072 : 0));   /* bits that matter to the clhash rounds */
	/* S8 A53 (one lane, CS 1152 | V23): the default, its 32-bit journal form (bit 16) and the 2.3 test forms whose inner
	 * clhash is pinned out of line below: bit 19 fold index (VERUS_SEL1=787584), bit 24 AES row (17040512), bit 25 0x18
	 * reciprocal (33817728), bit 29 round constant in NEON (537134208); the b16 restore (394368) shares the default's
	 * clhash (bit 17 is stripped from CS). Without the pin LTO inlined all four test forms
	 * (scans of 4.3-4.6 KB against the default's 1.6 KB, s8-e22501 0204), so they started ~2.6% behind the default. */
	constexpr int A53V23 __attribute__((unused)) = 1152 | VERUS_V23;
	constexpr bool A53PIN __attribute__((unused)) = N == 1 && (CS == A53V23 || CS == (A53V23 | 65536) || CS == (A53V23 | 524288)
			|| CS == (A53V23 | 16777216) || CS == (A53V23 | 33554432) || CS == (A53V23 | 536870912)
			|| CS == (A53V23 | VERUS_DEFER) || CS == (A53V23 | VERUS_DEFER | 131072) || CS == (A53V23 | VERUS_RREG)
			|| CS == (A53V23 | 512) || CS == (A53V23 | VERUS_RREG | 512) || CS == (A53V23 | VERUS_RREG | 512 | 4096) || CS == (A53V23 | VERUS_RREG | 524288) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 16384) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 16384)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 2097152)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 33554432)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 33554432 | 16777216)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 33554432 | 67108864 | 16777216)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 33554432 | 67108864 | 134217728 | 16777216)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 33554432 | 67108864 | 134217728 | 4194304 | 16777216)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 268435456) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 268435456)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 16777216) || CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 16777216)
			|| CS == (A53V23 | VERUS_RREG | 512 | 4096 | 524288 | 8192 | 32768 | 64 | 268435456 | 16777216));
	void *rs[N]; const unsigned char *bf[N]; uint16_t *fr[N], *fre[N]; __m128i *gp[N], *gpx[N]; uint64_t im[N];
	__m128i *dv[3] = { L[0].gp, (__m128i *)L[0].pristine, L[0].gpx };   /* defer: other key, pristine copy, previous journal */
	__m128i **const gpa = DEFER ? dv : gp;
	for (int l = 0; l < N; l++) {
		unsigned char *b = L[l].buf;
		if (SEL & VERUS_PACKBUF) {
			/* bytes 32..63 = nonce[0..14] | S[0..15] | S[0], S = b[0..15]: lo = nonce | S[0], hi = S rotated by one */
			const uint8x16_t S = vld1q_u8(b);
			uint8x16_t nv = vdupq_n_u8(0); memcpy(&nv, nonce[l], 15);
			vst1q_u8(b + 32, vcopyq_laneq_u8(nv, 15, S, 0));
			vst1q_u8(b + 48, vextq_u8(S, S, 1));
		} else {
		memcpy(b + 47, b, 16);  memcpy(b + 63, b, 1);
		memcpy(b + 32, nonce[l], 15);
		}
		rs[l] = L[l].key; bf[l] = b; fr[l] = L[l].fixrand; fre[l] = L[l].fixrandex; gp[l] = L[l].gp; gpx[l] = L[l].gpx;
	}
#ifdef VERUS_FUSE
	if (N == 2 && !(SEL & VERUS_V23))   /* the generated fuse code is 2.2 only */
		verusclhash_port2_2_fuse2((__m128i *)rs[0], (__m128i *)rs[1], bf[0], bf[1], 511,
				fr[0], fre[0], gp[0], gpx[0], fr[N - 1], fre[N - 1], gp[N - 1], gpx[N - 1], im);
	else
#endif
#if defined(__clang__) && __clang_major__ >= 15
	/* S8 A53 default (one lane, CS 1152 | V23, and its 32-bit journal form): keep the inner clhash out of line. Builds where LTO inlined it into
	 * verus_scan_lanes ran ~2.6% more cycles per hash on the A53 at the same instruction count (job 0136,
	 * deaa572 vs deaa572 + this); in today's builds LTO already keeps it separate, so this only pins that.
	 * The A53 2.3 test forms (A53PIN above) get the same pin, so a test compares like with like. Testing aids only. */
	if constexpr (A53PIN) {
		[[clang::noinline]] verusclhash_port2_2_xN<N, CS>(rs, bf, 511, fr, fre, gpa, gpx, im);
	} else
#endif
	verusclhash_port2_2_xN<N, CS>(rs, bf, 511, fr, fre, gpa, gpx, im);
	for (int l = 0; l < N; l++) {
		unsigned char *b = L[l].buf;
		if (SEL & VERUS_PACKBUF) {
			/* the same layout with S = im | im: byte 47 = im[0], bytes 48..63 = (im | im) rotated by one */
			const uint8x16_t S = vreinterpretq_u8_u64(vdupq_n_u64(im[l]));
			vst1q_u8(b + 32, vcopyq_laneq_u8(vld1q_u8(b + 32), 15, S, 0));
			vst1q_u8(b + 48, vextq_u8(S, S, 1));
		} else {
		memcpy(b + 47, &im[l], 8); memcpy(b + 55, &im[l], 8); memcpy(b + 63, &im[l], 1);
		}
	}
#ifndef VERUS_ABL_NOHARAKA
	if (N == 2 && (SEL & 256))
		haraka512_keyed_x2(hash[0], L[0].buf, L[0].key + (im[0] & 511), hash[N - 1], L[N - 1].buf, L[N - 1].key + (im[N - 1] & 511));
	else if (N == 3 && (SEL & 256)) {
		haraka512_keyed_x2(hash[0], L[0].buf, L[0].key + (im[0] & 511), hash[1], L[1].buf, L[1].key + (im[1] & 511));
		haraka512_keyed(hash[N - 1], L[N - 1].buf, L[N - 1].key + (im[N - 1] & 511));
	} else if (N == 4 && (SEL & 256)) {   /* four lanes: two pairs */
		haraka512_keyed_x2(hash[0], L[0].buf, L[0].key + (im[0] & 511), hash[1], L[1].buf, L[1].key + (im[1] & 511));
		haraka512_keyed_x2(hash[2], L[2].buf, L[2].key + (im[2] & 511), hash[N - 1], L[N - 1].buf, L[N - 1].key + (im[N - 1] & 511));
	} else if (N == 5 && (SEL & 256)) {   /* five lanes: two pairs and a single */
		haraka512_keyed_x2(hash[0], L[0].buf, L[0].key + (im[0] & 511), hash[1], L[1].buf, L[1].key + (im[1] & 511));
		haraka512_keyed_x2(hash[2], L[2].buf, L[2].key + (im[2] & 511), hash[3], L[3].buf, L[3].key + (im[3] & 511));
		haraka512_keyed(hash[N - 1], L[N - 1].buf, L[N - 1].key + (im[N - 1] & 511));
	} else
		for (int l = 0; l < N; l++) haraka512_keyed(hash[l], L[l].buf, L[l].key + (im[l] & 511));
#else
	for (int l = 0; l < N; l++) hash[l][28] = (unsigned char)im[l];   /* timing experiment only (tests/verus_ablate.cpp) */
#endif
#ifndef VERUS_ABL_NOFIX
	constexpr bool SJ = (SEL & 128) && (SEL & 2048) && !(SEL & 131072);   /* selector journal */
	if (DEFER) {
		/* defer: the next nonce's clhash puts this key back (verus_scan_lanes) */
	} else
#if defined(__clang__) && __clang_major__ >= 15
	/* j32: out of line, as LTO leaves the A53 default's _b4 restore, so that only the restore code differs from it */
	if constexpr (J32 && (SEL & 131072)) {
		for (int l = 0; l < N; l++) [[clang::noinline]] verus_fixkey_pristine_j32sh(L[l].fixrand, L[l].key, L[l].pristine);
	} else if constexpr (J32) {
		for (int l = 0; l < N; l++) [[clang::noinline]] verus_fixkey_pristine_j32(L[l].fixrand, L[l].key, L[l].pristine);
	} else if constexpr (B16) {   /* out of line like the default's _b4, so that only the restore code differs */
		for (int l = 0; l < N; l++) [[clang::noinline]] verus_fixkey_pristine_b16(L[l].fixrand, L[l].fixrandex, L[l].key, L[l].pristine);
	} else
#endif
	if (J32 && (SEL & 131072))
		for (int l = 0; l < N; l++) verus_fixkey_pristine_j32sh(L[l].fixrand, L[l].key, L[l].pristine);
	else if (J32)
		for (int l = 0; l < N; l++) verus_fixkey_pristine_j32(L[l].fixrand, L[l].key, L[l].pristine);
	else if (B16)
		for (int l = 0; l < N; l++) verus_fixkey_pristine_b16(L[l].fixrand, L[l].fixrandex, L[l].key, L[l].pristine);
	else if (SJ && (SEL & 262144))
		for (int l = 0; l < N; l++) verus_fixkey_pristine_sel_b4(L[l].fixrand, L[l].key, L[l].pristine);
	else if (SJ)
		for (int l = 0; l < N; l++) verus_fixkey_pristine_sel(L[l].fixrand, L[l].key, L[l].pristine);
	else if ((SEL & 128) && (SEL & 262144))
		for (int l = 0; l < N; l++) verus_fixkey_pristine_b4(L[l].fixrand, L[l].fixrandex, L[l].key, L[l].pristine);
	else if (SEL & 128)
		for (int l = 0; l < N; l++) verus_fixkey_pristine(L[l].fixrand, L[l].fixrandex, L[l].key, L[l].pristine);
	else
		for (int l = 0; l < N; l++) verus_fixkey_lane(&L[l]);
#endif
}

#endif /* VERUS_X2 */
#endif
