/* VERUS_KEYPICK test: the miner's own scanhash_verus (verus/verusscan.cpp is included) with the startup block picking
 * on. For random work it must report exactly the first nonce whose independently computed hash (portable code) meets
 * the target, with the same 256-bit hash, before and after a place was chosen. The first calls run with a pending job
 * restart, so the probe is cut short and has to start again. Usage: keypicktest [WORKS] (-DVERUS_TEST_V23: 2.3).
 * Environment VERUS_KEYPICK is taken as it is (0 = off, the normal stack placement). Unset, it checks the default of a
 * core type: KT_PART=d03 (Cortex-A53) must pick, any other part (d05 = Cortex-A55) must not. */
#include <stdarg.h>
#include "../verus/verusscan.cpp"

bool opt_benchmark = false, opt_submit_low = false;
volatile unsigned long verus_not_sent = 0, verus_mismatch = 0;
static struct work_restart wr[1]; struct work_restart *work_restart = wr;
static int g_picked = 0; static uint32_t g_hash[8];
extern "C" {
void applog(int, const char *f, ...) { if (strstr(f, "VERUS_KEYPICK: thread %d on cpu")) { g_picked++; va_list a; va_start(a, f); vprintf(f, a); va_end(a); printf("\n"); } }
void gpulog(int, int, const char *, ...) {}
void bn_store_hash_target_ratio(uint32_t *h, uint32_t *, struct work *, int) { memcpy(g_hash, h, 32); }
}
#ifdef VERUS_TEST_V23
#  define KT_V23 1
#  define KT_NAME "keypicktest 2.3"
#else
#  define KT_V23 0
#  define KT_NAME "keypicktest"
#endif
static uint64_t rs = 0x9E3779B97F4A7C15ULL;
static uint64_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return rs; }

static void reference(uint32_t *out, const unsigned char *half, uint32_t nonce, __m128i *key)
{
	alignas(64) __m128i gp[32], gpx[32]; uint16_t fr[32], fre[32]; alignas(16) unsigned char buf[64];
	unsigned char n15[15] = { 0 }; memcpy(n15 + 11, &nonce, 4);
	memcpy(buf, half, 64); memcpy(buf + 47, buf, 16); memcpy(buf + 63, buf, 1); memcpy(buf + 32, n15, 15);
	uint64_t im = (KT_V23 ? verusclhash_port2_3 : verusclhash_port2_2)(key, buf, 511, fr, fre, gp, gpx);
	memcpy(buf + 47, &im, 8); memcpy(buf + 55, &im, 8); memcpy(buf + 63, &im, 1);
	haraka512_port_keyed((unsigned char *)out, buf, key + (im & 511));
	for (int i = 31; i > -1; i--) { key[fr[i]] = gp[i]; key[fre[i]] = gpx[i]; }
}

int main(int argc, char **argv)
{
	const int works = argc > 1 ? atoi(argv[1]) : 200; long bad = 0, hashes = 0;
	setenv("VERUS_LANES", "1", 1); setenv("VERUS_SEL1", "263296", 1); setenv("VERUS_V23", KT_V23 ? "1" : "0", 1);
	const char *e = getenv("VERUS_KEYPICK"), *p = getenv("KT_PART"); const int part = p ? (int)strtol(p, NULL, 16) : 0xd03;
	const bool on = e ? atoi(e) > 0 : part == 0xd03;
	char mode[32]; if (e) snprintf(mode, sizeof(mode), "%s", e); else snprintf(mode, sizeof(mode), "unset, part %03x", part);
	if (!e) {                                     /* this core's own default, as if every CPU were of the given type */
		int sel; unsetenv("VERUS_SEL1"); verus_lanes_for_this_core(0, &sel);
		for (int i = 0; i < 1024; i++) { g_impl[i] = 0x41; g_part[i] = (uint16_t)part; }
	}
	static struct work w; alignas(64) static __m128i key[VERUS_KEY_SIZE128 + 8]; int found = 0;
	for (int it = 0; it < works; it++) {
		memset(&w, 0, sizeof(w));
		for (int i = 0; i < 35; i++) w.data[i] = (uint32_t)rnd();
		for (int i = 0; i < 1344; i++) ((unsigned char *)w.solution)[i] = (unsigned char)rnd();
		w.solution[0] = 0;   /* no merged-mining header clearing, nonce space all zero */
		memset(w.target, 0xff, 32); w.target[7] = 0x003fffff;   /* one hash in 1,024 */
		static unsigned char blk[1487]; memcpy(blk, w.data, 140); blk[140] = 0xfd; blk[141] = 0x40; blk[142] = 0x05; memcpy(blk + 143, w.solution, 1344);
		alignas(16) unsigned char half[64];
		VerusHashHalf(half, blk, 1487); GenNewCLKey(half, key);
		wr[0].restart = it < 3;                       /* a new job is already waiting: at most one hash per scan */
		unsigned long done = 0;
		int rc = scanhash_verus(0, &w, 200000, &done);
		if (wr[0].restart && !rc) continue;
		if (rc < 1) { bad++; printf("  work %d: nothing found in %lu\n", it, done); continue; }
		uint32_t got; memcpy(&got, (unsigned char *)w.extra + 1332 + 11, 4);
		uint32_t h[8]; bool ok = done == (unsigned long)got + 1;
		for (uint32_t n = 0; n <= got; n++) { reference(h, half, n, key); hashes++; if (h[7] <= w.target[7] && n != got) ok = false; }
		if (h[7] > w.target[7] || memcmp(h, g_hash, 32)) ok = false;
		if (ok) found++; else if (bad++ < 8) printf("  work %d: nonce %u differs from the reference\n", it, got);
	}
	if (g_picked != (on ? 1 : 0)) { bad++; printf("  places chosen: %d\n", g_picked); }
	if (verus_mismatch || !found) bad++;
	printf(KT_NAME " VERUS_KEYPICK=%s: %d shares, %ld reference hashes, %ld failures -> %s\n", mode, found, hashes, bad, bad ? "FAIL" : "PASS");
	return bad ? 1 : 0;
}
