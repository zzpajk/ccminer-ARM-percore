/* Checks that overlay sorted hashing (verus/verus_ovl.h: 32 hashes in flight on one shared clean key) gives exactly
 * what single-nonce runs give: same 32-byte hashes, clean key untouched, tables restored. VerusHash 2.2 and 2.3,
 * branchy (VERUS_OVL=1) and branch-free (VERUS_OVL=2) cases. Build with -DVERUS_X2.
 * usage: ovltest [hashes] [v23 0/1] [bf 0/1] */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "verus_ovl.h"
extern "C" {
#include "haraka.h"
}

static uint64_t rs = 0x9E3779B97F4A7C15ULL;
static uint64_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return rs; }
static void fill(void *p, size_t n) { unsigned char *c = (unsigned char *)p; for (size_t i = 0; i < n; i++) c[i] = (unsigned char)rnd(); }

static int v23 = 0;
static void single(unsigned char *hash, unsigned char *buf, const unsigned char *nonce, __m128i *key,
		uint16_t *fr, uint16_t *fre, __m128i *gp, __m128i *gpx)
{
	memcpy(buf + 47, buf, 16); memcpy(buf + 63, buf, 1);
	memcpy(buf + 32, nonce, 15);
	uint64_t im = v23 ? verusclhash_port2_3(key, buf, 511, fr, fre, gp, gpx) : verusclhash_port2_2(key, buf, 511, fr, fre, gp, gpx);
	memcpy(buf + 47, &im, 8); memcpy(buf + 55, &im, 8); memcpy(buf + 63, &im, 1);
	haraka512_keyed(hash, buf, key + (im & 511));
	for (int i = 31; i > -1; i--) { key[fr[i]] = gp[i]; key[fre[i]] = gpx[i]; }
}

enum { NL = VERUS_OVL_LANES, M = 1000 };
static struct verus_ovl S;
static __m128i key0[560] __attribute__((aligned(64))), keyS[560] __attribute__((aligned(64)));
static unsigned char half[64] __attribute__((aligned(16))), nonce0[15];
static unsigned char hL[M][32];
static uint32_t next, got;

static void put_nonce(unsigned char *n, uint32_t v) { memcpy(n, nonce0, 15); memcpy(n + 11, &v, 4); }
static uint32_t lane_nonce[NL];
static int cb(void *)
{
	for (uint32_t k = 0; k < S.cnt[8]; k++) {
		const int id = S.bk[8][k];
		unsigned char h[32]; memset(h, 0, 32);
		verus_ovl_finish(&S, id, h);
		if (lane_nonce[id] < M) { memcpy(hL[lane_nonce[id]], h, 32); got++; }
		unsigned char n[15]; lane_nonce[id] = next++; put_nonce(n, lane_nonce[id]);
		verus_ovl_start(&S, id, half, n);
	}
	S.cnt[8] = 0;
	return got >= M;
}

int main(int argc, char **argv)
{
	long iters = argc > 1 ? atol(argv[1]) : 20000, bad = 0, done = 0;
	v23 = argc > 2 ? atoi(argv[2]) : 0;
	const int bf = argc > 3 ? atoi(argv[3]) : 0;
	static __m128i gpS[32], gpxS[32]; static uint16_t frS[32], freS[32];
	void *mem = NULL;
	if (posix_memalign(&mem, 64, verus_ovl_bytes())) return 2;
	while (done < iters) {
		alignas(16) unsigned char bS[64];
		fill(key0, sizeof(key0)); fill(half, 64); fill(nonce0, 15);
		memcpy(keyS, key0, sizeof(key0));
		verus_ovl_init(&S, mem, key0, v23, bf);
		next = 0; got = 0;
		for (int l = 0; l < NL; l++) {
			unsigned char n[15]; lane_nonce[l] = next++; put_nonce(n, lane_nonce[l]);
			verus_ovl_start(&S, l, half, n);
		}
		verus_ovl_run(&S, cb, NULL);
		long b = (got != M);
		if (memcmp(S.base, key0, 552 * 16)) b++;
		for (uint32_t v = 0; v < M; v++) {
			unsigned char n[15], hS[32]; memset(hS, 0, 32); put_nonce(n, v);
			memcpy(bS, half, 64);
			single(hS, bS, n, keyS, frS, freS, gpS, gpxS);
			if (memcmp(hS, hL[v], 32)) b++;
		}
		if (b && bad < 5) printf("mismatches in block at %ld: %ld\n", done, b);
		bad += b; done += M;
	}
	printf("ovltest (%d in flight, v23 %d, bf %d): %ld hashes, %ld mismatches -> %s\n", NL, v23, bf, done, bad, bad ? "FAIL" : "PASS");
	return bad ? 1 : 0;
}
