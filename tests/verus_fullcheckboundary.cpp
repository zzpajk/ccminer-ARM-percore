/* Target boundary test of the miner's own verus_full_check (verus/verusscan.cpp is included, so the static
 * function is the one the miner links, with whatever attributes the source gives it: inlined, noinline, cold).
 * For random keys, buffers and nonces it computes the full hash independently (portable clhash + portable keyed
 * Haraka512, key restored afterwards) and then calls verus_full_check with targets placed exactly on the hash,
 * one unit above and one unit below it in each of the eight 32-bit words, plus a wrong fast top word:
 *   target == hash               -> 1 (meets the target: submit)
 *   target  = hash + 1 in word w -> 1
 *   target  = hash - 1 in word w -> 0 (above the target: not sent)
 *   fast top word != full top    -> -1 and verus_mismatch counts it
 * It also checks that full[] is the independent hash and that the caller's key is left unchanged.
 * Usage: fullcheckboundary [ITERATIONS] (build with -DVERUS_TEST_V23 for VerusHash 2.3). Testing aid for the
 * FULLCHECK_NOINLINE experiment (2026-12-21). */
#include "../verus/verusscan.cpp"

/* the miner symbols verusscan.cpp refers to (only the full check runs here) */
bool opt_benchmark = false, opt_submit_low = false;
volatile unsigned long verus_not_sent = 0, verus_mismatch = 0;
struct work_restart *work_restart = NULL;
static int g_logs = 0;
extern "C" {
void applog(int, const char *, ...) { g_logs++; }
void gpulog(int, int, const char *, ...) { g_logs++; }
void bn_store_hash_target_ratio(uint32_t *, uint32_t *, struct work *, int) {}
}

#ifdef VERUS_TEST_V23
#  define FB_V23 true
#  define FB_NAME "fullcheckboundary 2.3"
#else
#  define FB_V23 false
#  define FB_NAME "fullcheckboundary"
#endif

static uint64_t fb_rs = 0x9E3779B97F4A7C15ULL;
static uint64_t fb_rnd(void) { fb_rs ^= fb_rs << 13; fb_rs ^= fb_rs >> 7; fb_rs ^= fb_rs << 17; return fb_rs; }
static void fb_fill(void *p, size_t n) { unsigned char *c = (unsigned char *)p; for (size_t i = 0; i < n; i++) c[i] = (unsigned char)fb_rnd(); }

/* the independent full hash: same sequence as the miner's single-nonce hash, portable code throughout */
static void fb_reference(uint32_t *out, const unsigned char *half, const unsigned char *nonce, __m128i *key)
{
	alignas(64) __m128i gp[32], gpx[32];
	uint16_t fr[32], fre[32];
	alignas(16) unsigned char buf[64];
	memcpy(buf, half, 64);
	memcpy(buf + 47, buf, 16); memcpy(buf + 63, buf, 1);
	memcpy(buf + 32, nonce, 15);
	uint64_t im = (FB_V23 ? verusclhash_port2_3 : verusclhash_port2_2)(key, buf, 511, fr, fre, gp, gpx);
	memcpy(buf + 47, &im, 8); memcpy(buf + 55, &im, 8); memcpy(buf + 63, &im, 1);
	haraka512_port_keyed((unsigned char *)out, buf, key + (im & 511));
	for (int i = 31; i > -1; i--) { key[fr[i]] = gp[i]; key[fre[i]] = gpx[i]; }
}

int main(int argc, char **argv)
{
	long iters = argc > 1 ? atol(argv[1]) : 20000, bad = 0, calls = 0;
	alignas(64) static __m128i key[VERUS_KEY_SIZE128 + 8], key0[VERUS_KEY_SIZE128 + 8], kref[VERUS_KEY_SIZE128 + 8];
	alignas(16) unsigned char half[64];
	load_constants_port();
	#define FB_EXPECT(cond, ...) do { if (!(cond)) { if (bad++ < 8) { printf("  it %ld: ", it); printf(__VA_ARGS__); printf("\n"); } } } while (0)
	for (long it = 0; it < iters; it++) {
		if (it % 500 == 0) { fb_fill(key0, sizeof(key0)); fb_fill(half, 64); }
		unsigned char nonce[15];
		fb_fill(nonce, 15);
		uint32_t ref[8], full[8], target[8];
		memcpy(kref, key0, sizeof(key0));
		fb_reference(ref, half, nonce, kref);
		memcpy(key, key0, sizeof(key0));
		/* exactly on the target */
		memcpy(target, ref, sizeof(target));
		memset(full, 0, sizeof(full));
		int r = verus_full_check(full, half, nonce, key, target, ref[7], FB_V23); calls++;
		FB_EXPECT(r == 1, "target == hash returned %d", r);
		FB_EXPECT(!memcmp(full, ref, sizeof(ref)), "full[] differs from the independent hash");
		/* one unit above / below in each word (skip words where +1 / -1 would wrap) */
		for (int w = 0; w < 8; w++) {
			if (ref[w] != 0xffffffffu) {
				memcpy(target, ref, sizeof(target)); target[w]++;
				r = verus_full_check(full, half, nonce, key, target, ref[7], FB_V23); calls++;
				FB_EXPECT(r == 1, "target one above the hash in word %d returned %d", w, r);
			}
			if (ref[w] != 0) {
				memcpy(target, ref, sizeof(target)); target[w]--;
				r = verus_full_check(full, half, nonce, key, target, ref[7], FB_V23); calls++;
				FB_EXPECT(r == 0, "target one below the hash in word %d returned %d", w, r);
			}
		}
		/* fast top word that disagrees with the full hash: -1, counted */
		unsigned long m0 = verus_mismatch;
		memcpy(target, ref, sizeof(target));
		r = verus_full_check(full, half, nonce, key, target, ref[7] ^ 1u, FB_V23); calls++;
		FB_EXPECT(r == -1 && verus_mismatch == m0 + 1, "disagreeing fast top word returned %d (mismatch count %lu -> %lu)", r, m0, (unsigned long)verus_mismatch);
		FB_EXPECT(!memcmp(key, key0, VERUS_KEY_SIZE128 * sizeof(__m128i)), "the caller's key was modified");
	}
	printf(FB_NAME ": %ld hashes, %ld full checks, %ld failures -> %s\n", iters, calls, bad, bad ? "FAIL" : "PASS");
	return bad ? 1 : 0;
}
