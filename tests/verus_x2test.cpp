/* Checks that the two-nonce interleaved path (variant x2) produces exactly what two single-nonce runs
 * produce: same 32-byte hashes, same restored key. Build with -DVERUS_X2 (see the CI workflow).
 * -DVERUS_TEST_V23: the same for VerusHash 2.3 (lane code with SEL bit 20 against verusclhash_port2_3).
 * One lane with SEL bit 8 (defer, VERUS_DEFER): the two working keys and journals in turn, as verus_scan_lanes keeps them;
 * after every nonce the other key must be whole again, and every 100 nonces the last key, put back by its journal. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "verus_x2.h"
#ifdef VERUS_TEST_V23
#  define VT_CL verusclhash_port2_3
#  define VT_SEL (VERUS_SEL_DEFAULT | VERUS_V23)
#  define VT_NAME "x2test 2.3"
#else
#  define VT_CL verusclhash_port2_2
#  define VT_SEL VERUS_SEL_DEFAULT
#  define VT_NAME "x2test"
#endif

static uint64_t rs = 0x9E3779B97F4A7C15ULL;
static uint64_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return rs; }
static void fill(void *p, size_t n) { unsigned char *c = (unsigned char *)p; for (size_t i = 0; i < n; i++) c[i] = (unsigned char)rnd(); }

/* the single-nonce sequence exactly as Verus2hash() + FixKey() in verusscan.cpp */
static void single(unsigned char *hash, unsigned char *buf, const unsigned char *nonce, __m128i *key,
		uint16_t *fr, uint16_t *fre, __m128i *gp, __m128i *gpx)
{
	memcpy(buf + 47, buf, 16); memcpy(buf + 63, buf, 1);
	memcpy(buf + 32, nonce, 15);
	uint64_t im = VT_CL(key, buf, 511, fr, fre, gp, gpx);
	memcpy(buf + 47, &im, 8); memcpy(buf + 55, &im, 8); memcpy(buf + 63, &im, 1);
	haraka512_keyed(hash, buf, key + (im & 511));
	for (int i = 31; i > -1; i--) { key[fr[i]] = gp[i]; key[fre[i]] = gpx[i]; }
}

#define XM (VERUS_LANES > 4 ? VERUS_LANES : 4)
#define VT_DEFER (VERUS_LANES == 1 && (VT_SEL & 256) && (VT_SEL & 128) && (VT_SEL & VERUS_V23))
int main(int argc, char **argv)
{
	const int N = VERUS_LANES;
	long iters = argc > 1 ? atol(argv[1]) : 20000, bad = 0;
	alignas(64) __m128i key0[560], keyS[560], keyL[XM][560];
	alignas(64) __m128i gpL[XM][32], gpxL[XM][32], gpS[32], gpxS[32];
	alignas(16) uint16_t frL[XM][128], freL[XM][32], frS[32], freS[32];
	alignas(64) static __m128i keyD[2][560]; alignas(16) static uint16_t jD[2 * 72]; int da = 0;   /* defer */
	for (long it = 0; it < iters; it++) {
		if (VT_DEFER && it % 100 == 0 && it > 0) {   /* the last nonce's key, put back by its journal */
			verus_fixkey_pristine(jD + 72 * (da ^ 1), jD + 72 * (da ^ 1) + 32, keyD[da ^ 1], key0);
			if (memcmp(keyD[0], key0, sizeof(key0)) || memcmp(keyD[1], key0, sizeof(key0))) { if (bad < 5) printf("defer: key not whole at iteration %ld\n", it); bad++; }
		}
		if (it % 100 == 0) { fill(key0, sizeof(key0)); if (VT_DEFER) { memcpy(keyD[0], key0, sizeof(key0)); memcpy(keyD[1], key0, sizeof(key0)); memset(jD, 0, sizeof(jD)); da = 0; } }
		alignas(16) unsigned char half[64], bS[64], bL[XM][64];
		fill(half, 64);
		unsigned char nonce[XM][15], hS[XM][32], hL[XM][32];
		memset(hS, 0, sizeof(hS)); memset(hL, 0, sizeof(hL));
		memcpy(keyS, key0, sizeof(key0));
		for (int l = 0; l < N; l++) { fill(nonce[l], 15); memcpy(keyL[l], key0, sizeof(key0)); memcpy(bL[l], half, 64); }

		for (int l = 0; l < N; l++) {
			memcpy(bS, half, 64);
			single(hS[l], bS, nonce[l], keyS, frS, freS, gpS, gpxS);
		}
		struct verus_lane L[XM];
		unsigned char *hp[XM]; const unsigned char *np[XM];
		for (int l = 0; l < N; l++) {
			L[l] = (struct verus_lane){ keyL[l], frL[l], freL[l], gpL[l], gpxL[l], bL[l], key0 };   /* key0 = pristine copy (SEL bit 128) */
			hp[l] = hL[l]; np[l] = nonce[l];
		}
		if (VT_DEFER) L[0] = (struct verus_lane){ keyD[da], jD + 72 * da, jD + 72 * da + 32, keyD[da ^ 1], (__m128i *)(jD + 72 * (da ^ 1)), bL[0], key0 };
		Verus2hash_xN<VERUS_LANES, VT_SEL>(hp, L, np);

		bool ok = !memcmp(keyS, key0, sizeof(key0));
		/* defer: the other key is whole again, the key just used is not (its restore is the next nonce's job) */
		if (VT_DEFER) { ok = ok && !memcmp(hS[0], hL[0], 32) && !memcmp(keyD[da ^ 1], key0, sizeof(key0)) && memcmp(keyD[da], key0, sizeof(key0)); da ^= 1; }
		else
		for (int l = 0; l < N; l++)
			ok = ok && !memcmp(hS[l], hL[l], 32) && !memcmp(keyL[l], key0, sizeof(key0));
		if (!ok) { if (bad < 5) printf("mismatch at iteration %ld\n", it); bad++; }
	}
	printf(VT_NAME " (%d lanes): %ld iterations, %ld mismatches -> %s\n", N, iters, bad, bad ? "FAIL" : "PASS");
	return bad != 0;
}
