/* VERUS_KEYPICK test: the miner's own scanhash_verus (verus/verusscan.cpp is included) with the startup block picking
 * on. For random work it must report exactly the first nonce whose independently computed hash (portable code) meets
 * the target, with the same 256-bit hash, before and after a place was chosen. The first calls run with a pending job
 * restart, so the probe is cut short and has to start again. Usage: keypicktest [WORKS] (-DVERUS_TEST_V23: 2.3).
 * Environment VERUS_KEYPICK is taken as it is (0 = off, the normal stack placement). Unset, it checks the default of a
 * core type: KT_PART=d03 (Cortex-A53) must pick in a phone with Mongoose M1/M2 big cores (the S8), any other part
 * (d05 = Cortex-A55) must not, and neither must an A53 next to other big cores (KT_BIG=0). pack = one block, no pick.
 * The probe scans with Htarg = 0, which a hash with a zero top word still passes. Nothing it finds may reach the live
 * work: zero_hash() runs a work whose nonce ZERO_NONCE has such a hash (found by a search over 2^32 hashes) as a share,
 * as a share above the pool target, and with a new job arriving at that very hash. Built with
 * -DVERUS_KEYPICK_HTARG=0xffffffffu every hash of the probe is such a hit. KT_SEL1=N runs that VERUS_SEL1 instead of 263296
 * (263552 / 394624: the restore inside the next nonce's clhash, two working keys in turn). */
#include <stdarg.h>
#include <pthread.h>
#include "../verus/verusscan.cpp"

bool opt_benchmark = false, opt_submit_low = false;
volatile unsigned long verus_not_sent = 0, verus_mismatch = 0;
static struct work_restart wr[1]; struct work_restart *work_restart = wr;
static int g_picked = 0, g_packed = 0, g_restart_on_hit = 0; static uint32_t g_hash[8];
extern "C" {
void applog(int, const char *f, ...) {
	if (!strcmp(f, "VERUS_KEYPICK: thread %d: %s")) { va_list a; va_start(a, f); (void)va_arg(a, int); if (!strcmp(va_arg(a, const char *), "one packed block, no picking")) g_packed++; va_end(a); }
	if (strstr(f, "VERUS_KEYPICK: thread %d on cpu")) { g_picked++; va_list a; va_start(a, f); vprintf(f, a); va_end(a); printf("\n"); } }
void gpulog(int, int, const char *, ...) {}
void bn_store_hash_target_ratio(uint32_t *h, uint32_t *, struct work *, int) { memcpy(g_hash, h, 32); if (g_restart_on_hit) wr[0].restart = 1; }
}
#ifdef VERUS_TEST_V23
#  define KT_V23 1
#  define KT_NAME "keypicktest 2.3"
#  define ZERO_SEED 1975
#  define ZERO_NONCE 1807
#else
#  define KT_V23 0
#  define KT_NAME "keypicktest"
#  define ZERO_SEED 1017590
#  define ZERO_NONCE 14618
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

static __m128i *g_key; static unsigned char *g_half;
static void random_work(struct work *w)
{
	memset(w, 0, sizeof(*w));
	for (int i = 0; i < 35; i++) w->data[i] = (uint32_t)rnd();
	for (int i = 0; i < 1344; i++) ((unsigned char *)w->solution)[i] = (unsigned char)rnd();
	w->solution[0] = 0;   /* no merged-mining header clearing, nonce space all zero */
	static unsigned char blk[1487]; memcpy(blk, w->data, 140); blk[140] = 0xfd; blk[141] = 0x40; blk[142] = 0x05; memcpy(blk + 143, w->solution, 1344);
	VerusHashHalf(g_half, blk, 1487); GenNewCLKey(g_half, g_key);
}
/* a call that reports nothing must leave the live work as it was (scanhash itself only advances the header nonce) */
static bool untouched(const struct work *w, const struct work *before)
{
	static struct work b; memcpy(&b, before, sizeof(b)); b.data[NONCE_OFT]++;
	return !memcmp(&b, w, sizeof(b));
}

/* one case per thread, because the chosen place is kept per thread */
struct zero_case { int mode; bool on; long bad; };
static void *zero_hash(void *p)
{
	struct zero_case *z = (struct zero_case *)p;
	static const char *const name[3] = { "share", "above the pool target", "new job at the hit" };
	static struct work w, before; uint32_t h[8], got = 0; unsigned long done = 0;
	#define KT_EXPECT(cond, what) do { if (!(cond)) { z->bad++; printf("  zero top word, %s: %s\n", name[z->mode], what); } } while (0)
	rs = ZERO_SEED * 0x9E3779B97F4A7C15ULL; random_work(&w);
	reference(h, g_half, ZERO_NONCE, g_key);
	KT_EXPECT(h[7] == 0 && h[6] > 0, "the reference hash has no zero top word");
	memset(w.target, 0xff, 32); w.target[7] = 0; w.target[6] = z->mode == 1 ? h[6] - 1 : h[6];
	memcpy(&before, &w, sizeof(w));
	const int picked0 = g_picked; const unsigned long not_sent0 = verus_not_sent;
	wr[0].restart = 0;
	if (z->mode == 2 && z->on) {
		g_restart_on_hit = 1;
		int rc = scanhash_verus(0, &w, 20000, &done);
		KT_EXPECT(wr[0].restart, "the probe did not meet the hash");
		KT_EXPECT(rc == 0 && untouched(&w, &before) && g_picked == picked0, "the interrupted probe changed the live work");
		g_restart_on_hit = 0; wr[0].restart = 0; memcpy(&w, &before, sizeof(w));
	}
	int rc = scanhash_verus(0, &w, 20000, &done);
	KT_EXPECT(g_picked == picked0 + z->on, "the probe was not finished in one call");
	if (z->mode == 1) {
		KT_EXPECT(rc == 0 && untouched(&w, &before), "reported");
		KT_EXPECT(verus_not_sent == not_sent0 + 1, "not counted exactly once as not sent");
	} else {
		memcpy(&got, (unsigned char *)w.extra + 1332 + 11, 4);
		KT_EXPECT(rc == 1 && got == ZERO_NONCE && done == ZERO_NONCE + 1ul && !memcmp(h, g_hash, 32), "not reported by the real scan");
		KT_EXPECT(verus_not_sent == not_sent0, "counted as not sent");
	}
	return NULL;
}

int main(int argc, char **argv)
{
	const int works = argc > 1 ? atoi(argv[1]) : 200; long bad = 0, hashes = 0;
	const char *ks = getenv("KT_SEL1");
	setenv("VERUS_LANES", "1", 1); setenv("VERUS_SEL1", ks ? ks : "263296", 1); setenv("VERUS_V23", KT_V23 ? "1" : "0", 1);
	const char *e = getenv("VERUS_KEYPICK"), *p = getenv("KT_PART"); const int part = p ? (int)strtol(p, NULL, 16) : 0xd03;
	const char *b = getenv("KT_BIG"); const bool s8 = !b || strcmp(b, "0") != 0;
	const bool on = e ? atoi(e) > 0 : part == 0xd03 && s8;
	char mode[64]; if (e) snprintf(mode, sizeof(mode), "%s%s%s", e, ks ? ", VERUS_SEL1=" : "", ks ? ks : ""); else snprintf(mode, sizeof(mode), "unset, part %03x%s", part, s8 ? " with M2" : "");
	if (!e) {                                     /* this core's own default, as if every CPU were of the given type */
		int sel; unsetenv("VERUS_SEL1"); verus_lanes_for_this_core(0, &sel);
		for (int i = 0; i < 1024; i++) { g_impl[i] = 0x41; g_part[i] = (uint16_t)part; }
		if (s8) { g_impl[1023] = 0x53; g_part[1023] = 0x001; }
	}
	static struct work w, before; alignas(64) static __m128i key[VERUS_KEY_SIZE128 + 8]; alignas(16) static unsigned char half[64]; int found = 0;
	g_key = key; g_half = half;
	for (int it = 0; it < works; it++) {
		random_work(&w);
		memset(w.target, 0xff, 32); w.target[7] = 0x003fffff;   /* one hash in 1,024 */
		memcpy(&before, &w, sizeof(w));
		wr[0].restart = it < 3;                       /* a new job is already waiting: at most one hash per scan */
		unsigned long done = 0;
		int rc = scanhash_verus(0, &w, 200000, &done);
		if (wr[0].restart && on && (rc || !untouched(&w, &before))) { bad++; printf("  work %d: the interrupted probe changed the live work\n", it); }
		if (wr[0].restart && !rc) continue;
		if (rc < 1) { bad++; printf("  work %d: nothing found in %lu\n", it, done); continue; }
		uint32_t got; memcpy(&got, (unsigned char *)w.extra + 1332 + 11, 4);
		uint32_t h[8]; bool ok = done == (unsigned long)got + 1;
		for (uint32_t n = 0; n <= got; n++) { reference(h, half, n, key); hashes++; if (h[7] <= w.target[7] && n != got) ok = false; }
		if (h[7] > w.target[7] || memcmp(h, g_hash, 32)) ok = false;
		if (ok) found++; else if (bad++ < 8) printf("  work %d: nonce %u differs from the reference\n", it, got);
	}
	if (verus_not_sent) { bad++; printf("  %lu shares not sent\n", verus_not_sent); }
	for (int m = 0; m < 3; m++) {
		struct zero_case z = { m, on, 0 }; pthread_t t;
		if (pthread_create(&t, NULL, zero_hash, &z)) { bad++; break; }
		pthread_join(t, NULL); bad += z.bad;
	}
	if (g_picked != (on ? 4 : 0)) { bad++; printf("  places chosen: %d\n", g_picked); }
	if (g_packed != (e && !strcmp(e, "pack") ? 4 : 0)) { bad++; printf("  packed blocks: %d\n", g_packed); }
	if (verus_mismatch || !found) bad++;
	printf(KT_NAME " VERUS_KEYPICK=%s: %d shares, %ld reference hashes, %ld failures -> %s\n", mode, found, hashes, bad, bad ? "FAIL" : "PASS");
	return bad ? 1 : 0;
}
