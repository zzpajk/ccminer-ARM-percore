/*
* Equihash solver interface for ccminer (compatible with linux and windows)
* Solver taken from nheqminer, by djeZo (and NiceHash)
* tpruvot - 2017 (GPL v3)
*/
//#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <sched.h>
#include <sys/mman.h>
#include <assert.h>
//#include <stringlib.h>   // dmi
#define VERUS_KEY_SIZE 8832
#define VERUS_KEY_SIZE128 552
#include <stdexcept>
#include <vector>

#include "verus_clhash.h"
#include "uint256.h"
//#include "hash.h"
#include <miner.h>
//#include "primitives/block.h"

#include "sse2neon.h"
extern "C" 
{
//#include "haraka.h"
#include "haraka_portable.h"
#include "haraka.h"
}
#include "verus_x2.h"
#include "verus_sort.h"

enum
{
	// primary actions
	SER_NETWORK = (1 << 0),
	SER_DISK = (1 << 1),
	SER_GETHASH = (1 << 2),
};
// input here is 140 for the header and 1344 for the solution (equi.cpp)
static const int PROTOCOL_VERSION = 170002;

//#include <cuda_helper.h>

#define EQNONCE_OFFSET 30 /* 27:34 */
#define NONCE_OFT EQNONCE_OFFSET

static bool init[MAX_GPUS] = { 0 };

static __thread uint32_t throughput = 0;



#ifndef htobe32
#define htobe32(x) swab32(x)
#endif

void GenNewCLKey(unsigned char *seedBytes32, __m128i *keyback)
{
	// generate a new key by chain hashing with Haraka256 from the last curbuf
	uint32_t n256blks = VERUS_KEY_SIZE >> 5;  //8832 >> 5
	uint32_t nbytesExtra = VERUS_KEY_SIZE & 0x1f;  //8832 & 0x1f
	unsigned char *pkey = (unsigned char*)keyback;
	unsigned char *psrc = seedBytes32;
#pragma clang unroll(full) vectorize(enable)
	for (uint32_t i = 0; i < n256blks; i++)
	{
		haraka256_port(pkey, psrc);

		psrc = pkey;
		pkey += 32;
	}
	//if (nbytesExtra)
	//{
	//	unsigned char buf[32];
	//	haraka256_port(buf, psrc);
	//	memcpy(pkey, buf, nbytesExtra);
	//}
}

//extern "C" void FixKey(uint16_t *fixrand, uint16_t *fixrandex, __m128i *keyback, __m128i *keyback_master)
inline void FixKey(uint16_t * __restrict fixrand,  uint16_t * __restrict fixrandex, __m128i *  __restrict keyback,
	__m128i * __restrict g_prand, __m128i * __restrict g_prandex)
{

        for ( int64_t i = 31; i > -1; i-- )
	{
		keyback[fixrand[i]] = g_prand[i];
		keyback[fixrandex[i]] = g_prandex[i];
		//printf("%" PRIu32 " %" PRIu32 "\n",fixrand[i],fixrandex[i]);
	}

//	for ( uint8_t i = 32; i--;  )
//	{
//		keyback[fixrand[i]] = keyback_master[fixrand[i]];
//		//printf("%" PRIu32 " %" PRIu32 "\n",fixrand[i],fixrandex[i]);
//	}
//
//	for ( uint8_t i = 32; i--;  )
//	{
//		keyback[fixrandex[i]] = keyback_master[fixrandex[i]];
//		//printf("%" PRIu32 " %" PRIu32 "\n",fixrand[i],fixrandex[i]);
//	}

	//printf("--------------\n");
	//note - I tried memcpy(keyback,keyback_master,VERUS_KEY_SIZE) instead of this loop
	//and while it worked  it was noticeably slower to copy those 8832 bytes 
	//than to just do the random 64 array insertions above.
	//__memcpy_aarch64(keyback, keyback_master, VERUS_KEY_SIZE);

//#pragma clang loop unroll(full) vectorize(enable)
//	for ( uint16_t i = 0; i < 552; i++)
//	{
//	 		keyback[i] = keyback_master[i];
//	}

}


extern "C" void VerusHashHalf(void *result2, unsigned char *data, size_t len)
{
	alignas(16) unsigned char buf1[64] = { 0 }, buf2[64];
	unsigned char *curBuf = buf1, *result = buf2;
	size_t curPos = 0;
	//unsigned char result[64];
	curBuf = buf1;
	result = buf2;
	curPos = 0;
	std::fill(buf1, buf1 + sizeof(buf1), 0);

	unsigned char *tmp;

	load_constants_port();

	// digest up to 32 bytes at a time
	for (int pos = 0; pos < len; )
	{
		int room = 32 - curPos;

		if (len - pos >= room)
		{
			memcpy(curBuf + 32 + curPos, data + pos, room);
			haraka512_port(result, curBuf);
			tmp = curBuf;
			curBuf = result;
			result = tmp;
			pos += room;
			curPos = 0;
		}
		else
		{
			memcpy(curBuf + 32 + curPos, data + pos, len - pos);
			curPos += len - pos;
			pos = len;
		}
	}

	memcpy(curBuf + 47, curBuf, 16);
	memcpy(curBuf + 63, curBuf, 1);
	//	FillExtra((__m128i *)curBuf);
	memcpy(result2, curBuf, 64);
};




extern "C" void Verus2hash(unsigned char *hash, unsigned char *curBuf, unsigned char *nonce,
        __m128i * __restrict data_key, uint8_t *gpu_init, uint16_t * __restrict fixrand, uint16_t * __restrict fixrandex, __m128i * __restrict g_prand,
        __m128i * __restrict g_prandex, int version)   /* version >= 9: VerusHash 2.3 */
{
	//uint64_t mask = VERUS_KEY_SIZE128; //552
	//if (!gpu_init[0]) {
	//	GenNewCLKey(curBuf, data_key);  //data_key a global static 2D array data_key[16][8832];
	//	gpu_init[0] = 1;
	//
	//}
	memcpy(curBuf + 47, curBuf, 16);
	memcpy(curBuf + 63, curBuf, 1);
	//	FillExtra((__m128i *)curBuf);

	uint64_t intermediate;
	memcpy(curBuf + 32, nonce, 15);  //copy the 15bytes nonce

	intermediate = (version >= 9 ? verusclhash_port2_3 : verusclhash_port2_2)(data_key, curBuf, 511, fixrand, fixrandex, g_prand, g_prandex);

	//__builtin_prefetch(&data_key[fixrand[0]],1,0);
	//__builtin_prefetch(&data_key[fixrandex[0]],1,0);
	//__builtin_prefetch(&g_prand[0],0,0);
	//__builtin_prefetch(&g_prandex[0],0,0);

	//FillExtra

	memcpy(curBuf + 47, &intermediate, 8);
	memcpy(curBuf + 55, &intermediate, 8);
	memcpy(curBuf + 63, &intermediate, 1);
	//intermediate &= 511;
 	haraka512_keyed(hash, curBuf, data_key + ( intermediate & 511 ));
	//__builtin_prefetch(&data_key[272],1,3);
	//__builtin_prefetch(&data_key_master[272],0,3);
	FixKey(fixrand, fixrandex, data_key, g_prand, g_prandex);
}
#ifdef VERUS_PRISTINE
/* variant "pristine" (plain single-nonce loop only): no per-round journal of the old key values; the
 * touched positions are copied back from a pristine copy of the key made once per scan call. */
static inline void Verus2hash_pristine(unsigned char *hash, unsigned char *curBuf, unsigned char *nonce,
        __m128i * __restrict data_key, const __m128i * __restrict pristine, uint16_t * __restrict fixrand, uint16_t * __restrict fixrandex,
        uint64_t (*clfn)(void *, const unsigned char *, uint64_t, uint16_t *, uint16_t *))
{
	memcpy(curBuf + 47, curBuf, 16);
	memcpy(curBuf + 63, curBuf, 1);
	memcpy(curBuf + 32, nonce, 15);
	uint64_t intermediate = clfn(data_key, curBuf, 511, fixrand, fixrandex);
	memcpy(curBuf + 47, &intermediate, 8);
	memcpy(curBuf + 55, &intermediate, 8);
	memcpy(curBuf + 63, &intermediate, 1);
	haraka512_keyed(hash, curBuf, data_key + (intermediate & 511));
	verus_fixkey_pristine(fixrand, fixrandex, data_key, pristine);
}
#endif

#ifdef _WIN32

#define posix_memalign(p, a, s) (((*(p)) = _aligned_malloc((s), (a))), *(p) ?0 :errno)
#endif

/* VerusHash 2.3 replaces 2.2 from solution version 9 (hellcatz/verushash-node, branch verushash_v2_3_upgrade:
 * versions 4..8 hash with 2.2, 9 and above with 2.3). The job's solution version picks it, so 2.2 stays in use
 * until the chain activates 2.3. VERUS_V23=1 forces 2.3 (benchmarks before activation, the benchmark job has
 * solution version 0), VERUS_V23=0 forces 2.2. */
static bool verus_v23(int thr_id, uint8_t version)
{
	static int env = -2;
	if (env == -2) { const char *e = getenv("VERUS_V23"); env = (e && (e[0] == '0' || e[0] == '1') && !e[1]) ? e[0] - '0' : -1; }
	const bool on = env >= 0 ? env == 1 : version >= 9;
	static __thread int logged = -1;
	if (logged != (int)on) { logged = (int)on; applog(LOG_INFO, "Verus thread %d: VerusHash %s (solution version %d%s)", thr_id, on ? "2.3" : "2.2", version, env >= 0 ? ", forced by VERUS_V23" : ""); }
	return on;
}

/* Full-hash check for share candidates.
 * The fast Haraka512 (haraka512_keyed) stores only the top 32 bits of the hash: that is all the search loop
 * compares with the target, and upstream submitted every nonce whose top word was <= the target's top word.
 * The pool checks the whole 256-bit hash, so part of those shares were rejected ("low difficulty"), and the
 * share difficulty in the log was computed from a hash whose other 224 bits were 0 (diff 0.000, or the same
 * constant every time). For a candidate (about once per share, so it costs nothing measurable) this recomputes
 * the full hash with the portable reference code from the restored key (the state at the start of every
 * hash; nothing is modified). Returns 1 if the full hash meets the target, 0 if it does not (do not submit),
 * -1 if the portable top word differs from the fast one (should never happen: the caller then submits as
 * before). full[] receives the 8 hash words (little endian, word 7 most significant). */
static int verus_full_check(uint32_t *full, const uint8_t *blockhash_half, const uint8_t *nonce15,
		const __m128i *key, const uint32_t *target, uint32_t fast_top, bool v23)
{
	static __thread __m128i *kc = NULL;
	if (!kc && posix_memalign((void **)&kc, 64, (VERUS_KEY_SIZE128 + 8) * sizeof(__m128i))) { kc = NULL; return -1; }
	alignas(64) __m128i gp[32], gpx[32];
	uint16_t fr[32], fre[32];
	alignas(16) unsigned char buf[64];
	memcpy(kc, key, VERUS_KEY_SIZE128 * sizeof(__m128i));
	memcpy(buf, blockhash_half, 64);
	memcpy(buf + 47, buf, 16); memcpy(buf + 63, buf, 1);
	memcpy(buf + 32, nonce15, 15);
	uint64_t im = (v23 ? verusclhash_port2_3 : verusclhash_port2_2)(kc, buf, 511, fr, fre, gp, gpx);
	memcpy(buf + 47, &im, 8); memcpy(buf + 55, &im, 8); memcpy(buf + 63, &im, 1);
	haraka512_port_keyed((unsigned char *)full, buf, kc + (im & 511));
	if (full[7] != fast_top) {
		unsigned long n = __sync_add_and_fetch(&verus_mismatch, 1);
		applog(LOG_WARNING, "verus: full-hash check disagrees with the fast hash (%lu so far), submitting unchecked", n);
		return -1;
	}
	for (int i = 7; i >= 0; i--) {
		if (full[i] < target[i]) return 1;
		if (full[i] > target[i]) return 0;
	}
	return 1;
}


#ifdef VERUS_X2
/* How many nonces to hash in lockstep on the core this thread is running on.
 * VERUS_AUTO: in-order ARM cores (A34/A35/A53/A55/A510/A520, Kryo Silver) do not overlap the lanes and lose a little
 * (measured -3% on an A53), so they use the plain single-nonce loop; every other core uses VERUS_LANES.
 * Without VERUS_AUTO every core uses VERUS_LANES. Decided once per scan call from the current cpu. */
#ifdef VERUS_AUTO
#include <stdio.h>
#include <sched.h>
static uint8_t g_inorder[1024];
static uint16_t g_impl[1024], g_part[1024];
static void verus_scan_cpuinfo()
{
	FILE *f = fopen("/proc/cpuinfo", "r");
	if (!f) return;
	char line[256]; int cpu = -1; unsigned impl = 0, part = 0; bool have_i = false, have_p = false;
	while (fgets(line, sizeof(line), f)) {
		int v; unsigned u;
		if (sscanf(line, "processor : %d", &v) == 1) { cpu = v; have_i = have_p = false; }
		else if (sscanf(line, "CPU implementer : 0x%x", &u) == 1) { impl = u; have_i = true; }
		else if (sscanf(line, "CPU part : 0x%x", &u) == 1) { part = u; have_p = true; }
		if (cpu >= 0 && cpu < 1024 && have_i && have_p) {
			/* in-order cores: Cortex-A34/A35/A53/A55/A510/A520, and Qualcomm Kryo "Silver" cores, which are
			 * A53/A55 derivatives with Qualcomm part numbers (Snapdragon 835: 0x801, 845: 0x803, 855: 0x805) */
			g_inorder[cpu] = (impl == 0x41 && (part == 0xd02 || part == 0xd03 || part == 0xd04 || part == 0xd05 || part == 0xd46 || part == 0xd80))
				|| (impl == 0x51 && (part == 0x801 || part == 0x803 || part == 0x805));
			g_impl[cpu] = (uint16_t)impl; g_part[cpu] = (uint16_t)part;
			have_i = have_p = false;
		}
	}
	fclose(f);
}
#if defined(VERUS_PERCORE) && defined(VERUS_PRISTINE)
/* a Galaxy S8 (Exynos 8895): Mongoose M2 big cores next to its Cortex-A53s. The A53's 2.3 test forms were measured
 * only there, so only there does the A53 get one of them as its default */
static bool verus_m2_phone()
{
	for (int i = 0; i < 1024; i++) if (g_impl[i] == 0x53 && g_part[i] == 0x001) return true;
	return false;
}
#endif
#endif
/* x2percore: which two-nonce code to use on an out-of-order core (SEL bit 0 = branch-free choice in
 * case 0x14, bit 1 = same in case 0x18, which costs extra divides). Measured on S8/S20:
 *   Mongoose M2 (0x53:0x001, slow divider): plain x2 best, sel2 -3..-4% (S8 sweep: sel +0.5% = noise)
 *   Mongoose M4 (0x53:0x003, S10): sel2 +3..4% over sel, +7..9% over x2 (both sweep rounds)
 *   Mongoose M5 (0x53:0x004, S20): sel2 +8..9% over x2;  Cortex-A76 (0x41:0xd0b): sel2 +4% over x2
 *   Mongoose M3 (0x53:0x002, S9): sel2 +4% over sel, +7% over x2 (both sweep rounds)
 *   Cortex-A75 (0x41:0xd0a, S10): x2, sel, sel2 equal within heat drift; gets the default sel2
 *   Cortex-A73 (0x41:0xd09, Galaxy A40): x2 best (bench x2 +12.5% vs sel2 +7.8% over plain; sweep round 1
 *   x2 > sel > sel2, round 2 a tie while throttling)
 * So Mongoose M1/M2 and Cortex-A73 use plain x2; every other out-of-order core uses sel2, plus (SEL bit 5) the
 * branch-free case 0x0c except on the A75: sweep 2026-10-28 vs sel2: M3 +2.0%, M5 +1.2..1.4%, M4 +0.9%,
 * A76 +0.4%, A78 +0.4%, X1 +0.1%, A75 -1.7%. (Bit 4, the light-case merge, lost 3..12% on every core.)
 * Branch-table dispatch (bit 6) vs that: A76 +2.2/+2.3% (both S20s), X1 +0.7%, A75/A78 +-0.1%, Mongoose
 * M2..M5 -2.7..-5.8%, so only the A76 uses it (SEL 99). All of them add bits 256 + 128, and ARM cores other
 * than A73/A76 also preload (512): see below. VERUS_SEL=0..3 in the environment
 * overrides the choice for all out-of-order cores (for testing); VERUS_SEL=7 adds the fully branch-free
 * case 0x14 (x2sel3). Bit 16 (light merge of cases 0/4/8/0x1c) and bit 32 (branch-free case 0x0c) are
 * selectable for testing: VERUS_SEL=16, 32, 48 (on top of x2) or 19, 35, 51 (on top of sel2). */
/* the VERUS_SEL values the dispatch switch in verus_scan_lanes' caller knows */
/* The default build only contains the variants that are a default on some core (a full build needs ~2.4 GB to
 * compile, which stalls 4 GB phones); -DVERUS_ALL_VARIANTS (CI, tools/termux-install.sh --all-variants) builds
 * every measured variant for VERUS_SEL / VERUS_SELMAP / VERUS_SEL1 / VERUS_SORT comparisons. */
static inline bool verus_sel_ok(long x)
{
#ifndef VERUS_ALL_VARIANTS
	return x == 384 || x == 419 || x == 483 || x == 7552 || x == 2467 || x == 2465 || x == 417 || x == 7584 || x == 3456 || x == 2104704 || x == 4201856 || x == 12590464 || x == 14687616 || x == 16784768 || x == 33561984 || x == 67116416 || x == 167779712 || x == 301997440 || x == 570432896 || x == 1644174720 || x == 1778392450 || x == 1778392451 || x == 167779714 || x == 1778392455 || x == 7553 || x == 7557;   /* 16784768: 7552 + AES row table; 2465 / 417 / 7584 / 3456 / 2104704 / 4201856 / 12590464 / 14687616: 2.3 testing aids */
#endif
	return x == 3520 || x == 2467 || x == 2465 || x == 417 || x == 7584 || x == 2104704 || x == 4201856 || x == 12590464 || x == 14687616 || x == 16784768 || x == 33561984 || x == 67116416 || x == 167779712 || x == 301997440 || x == 570432896 || x == 1644174720 || x == 1644174722 || x == 1778392450 || x == 1644191104 || x == 1644223872 || x == 1778392451 || x == 1778392458 || x == 167779714 || x == 1778392455 || x == 7553 || x == 7557 || x == 3456 || x == 3491 || x == 0 || x == 1 || x == 2 || x == 3 || x == 4 || x == 5 || x == 7 || x == 8 || x == 9 || x == 11 || x == 16 || x == 32 || x == 48 || x == 19 || x == 35 || x == 51 || x == 64 || x == 67 || x == 99 || x == 39 || x == 128 || x == 131 || x == 163 || x == 227 || x == 256 || x == 259 || x == 291 || x == 355 || x == 384 || x == 387 || x == 419 || x == 483 || x == 512 || x == 515 || x == 547 || x == 640 || x == 643 || x == 675 || x == 768 || x == 771 || x == 803 || x == 896 || x == 899 || x == 931 || x == 1408 || x == 1411 || x == 1443 || x == 2432 || x == 3456 || x == 5504 || x == 7552 || x == 11648 || x == 28032 || x == 44416 || x == 77184 || x == 93568 || x == 109952 || x == 265600 || x == 134528 || x == 396672;
}

#ifdef VERUS_PERCORE
/* testing aid: VERUS_SELMAP="impl:part=N,..." (hex implementer and part as in /proc/cpuinfo, N a VERUS_SEL
 * value) sets the SEL of one core type, e.g. VERUS_SELMAP=41:d0a=1443,53:003=3456 on the Exynos 9820
 * (Cortex-A75 and Mongoose M4). An entry for the core's type wins over VERUS_SEL. Unknown values are ignored. */
struct verus_selmap_t { int n, impl[16], part[16], val[16]; };
static verus_selmap_t verus_selmap_parse()
{
	verus_selmap_t m; m.n = 0;
	const char *e = getenv("VERUS_SELMAP");
	while (e && *e && m.n < 16) {
		char *end; long a = strtol(e, &end, 16);
		if (*end != ':') break;
		long b = strtol(end + 1, &end, 16);
		if (*end != '=') break;
		long v = strtol(end + 1, &end, 10);
		if (verus_sel_ok(v)) { m.impl[m.n] = (int)a; m.part[m.n] = (int)b; m.val[m.n] = (int)v; m.n++; }
		if (*end != ',') break;
		e = end + 1;
	}
	return m;
}
static int verus_selmap(int cpu)
{
	static const verus_selmap_t m = verus_selmap_parse();   /* C++11: initialised once, thread-safe */
	for (int k = 0; k < m.n; k++)
		if (g_impl[cpu] == m.impl[k] && g_part[cpu] == m.part[k]) return m.val[k];
	return -1;
}
#endif

/* VERUS_SEL as a number the dispatch knows, else -1. Read through a function-local static const (thread-safe
 * initialisation): before 2026-12-24 a worker starting together with another could take the per-core default
 * (s8-4e4f34 0134, s8-e22501 0199: one M2 worker ran 7552 while VERUS_SEL asked for 1778392455). */
static int verus_sel_env()
{
	const char *e = getenv("VERUS_SEL");
	if (e && e[0]) { char *end; long x = strtol(e, &end, 10); if (!*end && verus_sel_ok(x)) return (int)x; }
	return -1;
}

static int verus_sel_for_cpu(int cpu)
{
	int sel = VERUS_SEL_DEFAULT;
#ifdef VERUS_PERCORE
	if (cpu >= 0 && cpu < 1024) {
		if (g_impl[cpu] == 0x53) sel = (g_part[cpu] == 0x001) ? 0 : 35;
		else if (g_impl[cpu] == 0x41 && g_part[cpu] == 0xd09) sel = 0;   /* Cortex-A73 */
		else if (g_impl[cpu] == 0x41 && g_part[cpu] == 0xd0a) sel = 3;   /* Cortex-A75: selc -1.7% (S10 sweep) */
		else if (g_impl[cpu] == 0x41 && g_part[cpu] == 0xd0b) sel = 99;  /* Cortex-A76: + branch-table dispatch */
		else sel = 35;                                                   /* sel2 + branch-free case 0x0c */
		/* every core: both Haraka512 interleaved (256) + journal-free key restore (128). Sweep 2026-10-28 vs
		 * the paths above: A76 +4.2%, M3 +3.6%, X1 +3.4%, M5 +2.7/+3.2%, M4 +2.7%, A78 +1.9%, M2 +1.8%,
		 * A75 +1.5%. (128 is dropped below when the build has no pristine key copy.) */
		sel |= 256 | 128;
		/* ARM-designed out-of-order cores except the A73: branch table + 384 (483), as the A76. Built with clang 17
		 * (what build-verus.sh uses) 483 beats preload (931) on A75 +3.9%, X1 +3.1%, A78 +1.9% (sweep -C 17);
		 * with clang 14 preload had looked better (A75 +3.2%, A78 +1.8%, X1 +1.3% over 419). Mongoose: 419. */
		if (g_impl[cpu] == 0x41 && g_part[cpu] != 0xd09) sel = 483;
		/* Cortex-A75: threaded (7552). S10 (Exynos 9820), one thread, simpleperf 2026-11-13: 483 1140 kH/s, 2021
		 * cycles, 2690 instructions per hash -> 7552 1300 kH/s (+14.0%), 1773 cycles, 1965 instructions; 3456
		 * (lean) 1248. Sustained all-core with the A55 change below: 6.464 -> 6.863 MH/s. Mongoose M3/M4 keep 419
		 * (fold / lean / threaded -5..-11% there). Other A7x/X cores not measured yet. */
		/* Cortex-A76 too: S20 (Exynos 990), 2026-11-14: one thread 483 1642 -> 7552 1701 kH/s (+3.6%); sustained
		 * all-core 7.070 -> 7.191 MH/s (+1.7%). */
		if (g_impl[cpu] == 0x41 && (g_part[cpu] == 0xd0a || g_part[cpu] == 0xd0b)) sel = 7552;
		/* Mongoose M1/M2: fold (1024), the round count of cases 0x14 / 0x18 in the case jump. S8 (M2), one
		 * thread, simpleperf 2026-11-11: 384 -> 1408 = 59.5 -> 48.4 mispredicts and 2281 -> 2177 instructions
		 * per hash, 2365 -> 2294 cycles, 973 -> 1004 kH/s (+3.1%, two runs each). On top of sel2 (387 -> 1411,
		 * 1443) it gains nothing on the M2; other cores not measured yet. */
		if (g_impl[cpu] == 0x53 && g_part[cpu] == 0x001) sel |= 1024;
		/* ... and lean (2048): 13 instead of 17 instructions in front of the case jump, selector journal.
		 * S8 M2, same build, one thread: 1408 985 kH/s (2337 cycles, 2238 instructions per hash) -> 3456
		 * 1032-1036 kH/s (2228 cycles, 2133 instructions, same mispredicts), three runs. Threaded dispatch
		 * (7552) is equal (1032) with more code and 5 more mispredicts per hash; on the A53 lean and
		 * threaded both lose 5-8% to 1152 (set-up after the jump / restore loop), so the A53 keeps 1152. */
		if (g_impl[cpu] == 0x53 && g_part[cpu] == 0x001) sel |= 2048;
		/* ... and threaded (4096): each case body ends with its own copy of the case jump. S8 M2, one thread
		 * (2026-11-12): 3456 1029 kH/s, 2240 cycles, 2140 instructions per hash -> 7552 1042 kH/s, 2211
		 * cycles, 1962 instructions (8% fewer); sustained all-core in the cold room 6.141 -> 6.173 MH/s.
		 * Measured and not taken on the M2: three lanes (VERUS_X3=1: -1%, L1D misses 0.5 -> 21 per hash,
		 * three key copies do not fit), batched restore (bit 18: neutral), 16-bit journal (bit 17: -3.5%). */
		if (g_impl[cpu] == 0x53 && g_part[cpu] == 0x001) sel |= 4096;
		/* Mongoose M3 / M5: lean without fold (2467), run with three lanes (verus_x3). 20-min sustained all-core
		 * 2026-11-15, x3 419 -> x3 2467: S9 (M3) 6.363 -> 6.411 MH/s (+0.7%), S20 (M5) 7.209 -> 7.242 (+0.4%).
		 * The M4 (S10) tied (7.005 / 7.016) and keeps 419. */
		if (g_impl[cpu] == 0x53 && (g_part[cpu] == 0x002 || g_part[cpu] == 0x004)) sel |= 2048;
		/* Qualcomm Kryo Gold cores report implementer 0x51 but are Cortex derivatives: use the path of the
		 * Cortex core they are built on. NOT measured yet (no such phone tested): 0x800 Kryo 280 Gold (A73,
		 * SD835), 0x802 Kryo 385 Gold (A75, SD845 / 7xx), 0x804 Kryo 485 Gold (A76, SD855 / 7xx). */
		if (g_impl[cpu] == 0x51) {
			if (g_part[cpu] == 0x800) sel = 384;
			else if (g_part[cpu] == 0x802) sel = 483;
			else if (g_part[cpu] == 0x804) sel = 483;
		}
	}
#ifdef VERUS_PERCORE3
	sel |= 4;   /* x2percore3: also the fully branch-free case 0x14 on every out-of-order core */
#endif
	static const int env = verus_sel_env();   /* C++11: initialised once, thread-safe (workers start together) */
	if (env >= 0) sel = env;
	if (cpu >= 0 && cpu < 1024) { const int m = verus_selmap(cpu); if (m >= 0) sel = m; }
#ifndef VERUS_PRISTINE
	sel &= ~128;   /* the journal-free two-nonce restore needs the pristine key copy */
#endif
#else
	(void)cpu;
#endif
	return sel;
}

/* testing aid: VERUS_X3=1 runs three nonces per step on the cores whose SEL is 3456 or 265600 (lean) */
/* Three nonces per step (applies to SEL 419 / 2467 / 3456 / 265600). VERUS_X3=1 forces it on, VERUS_X3=0 off;
 * unset: on for Mongoose M3 / M4 / M5 (53:002-004), whose 64 KB L1D holds three key copies. 20-min sustained,
 * 2026-11-14: S9 (M3) 6.231 -> 6.360 MH/s, S10 (M4) 7.034 -> 7.110, S20 (M5) 7.071 -> 7.120. The S8's M2
 * (32 KB L1D) loses with it. Decided once per thread (threads are pinned). */
/* VerusHash 2.3 on the Mongoose M2 (S8) with no VERUS_SEL set: the 7552 rounds with the case 0x18 remainders from one
 * reciprocal per visit (SEL bit 25, 33561984). s8-e22501 CPU 4 (2026-12-01, 0097): 2598 -> 2559 cycles per hash,
 * 890.2 -> 903.7 kH/s (+1.5%, four passes each). Eight workers, 20 min, outdoor pair: s8-9b3502 5231 -> 5261 kH/s
 * (+0.6%, M2 threads +0.6%), s8-4e4f34 5302 -> 5316 (+0.3%, M2 threads +1.0%; three of its four runs). The A53 form (VERUS_SEL1=33817728)
 * was flat (0099) and is not used. VERUS_SEL=7552 still runs the plain form.
 * Since 2026-12-20 also with the 2.3 round constant kept in a NEON register (SEL bit 29, 570432896). s8-e22501 CPU 4
 * (0116, ABBA x2): 2564.8 -> 2531.7 cycles per hash, 901.8 -> 913.8 kH/s (+1.3%, all four pairs). Eight workers,
 * 20 min, outdoor pair: s8-4e4f34 5351.8 -> 5388.3 kH/s (+0.7%, M2 threads 902 -> 914), s8-9b3502 5205.2 -> 5259.8
 * (+1.0%, M2 threads 871 -> 886). The A53 form (VERUS_SEL1=537134208) lost 1.2% (0117) and is not used.
 * Since 2026-12-20 also with the Haraka input tail written by two vector stores (SEL bit 30, PACKBUF, 1644174720).
 * s8-e22501 CPU 4 (0123): 2515.9 -> 2501.9 cycles per hash (-0.56%, all four pairs), 920.2 -> 925.4 kH/s. Eight
 * workers, 20 min: s8-4e4f34 5437.3 -> 5478.5 kH/s (+0.8%), s8-9b3502 5325.0 -> 5352.9 (+0.5%). The A53 form
 * (VERUS_SEL1=1074005120) was flat over 16 passes (0124, 0125) and is not used.
 * Since 2026-12-24 also with the case 0x18 inner arms branch-free, the divide arm's remainder from the visit's reciprocal
 * with SMULH (SEL bits 1 + 27, 1778392450; reviewer idea 2 of the stage profile). s8-4e4f34 CPU 4 (0113, 8 runs per
 * form): 2506.3 -> 2475.5 cycles per hash (-1.23%, every run), mispredicts 51.2 -> 43.0, +154 instructions per hash,
 * 921.4 -> 932.2 kH/s (the UMULH form 1644174722 was +0.98% cycles). Eight workers, 30 min, mirrored ABBA:
 * s8-4e4f34 (2314 MHz throughout) 5497.8 -> 5541.5 kH/s (+0.8%, M2 threads +1.2%, ~0.9 C cooler); s8-9b3502 (switching
 * 2314 / 2158 MHz) 5381.4 -> 5435.6 (+1.0%, M2 kH/s per MHz +1.2%, same temperature, M2 mean clock 2253 -> 2261).
 * Since 2026-12-24 (evening) also with the case 0x14 inner arms branch-free (SEL bit 0, 1778392451; reviewer round 2).
 * s8-4e4f34 CPU 4 (0122, 8 runs per form): 2481.4 -> 2461.1 cycles per hash (-0.82%, every run), mispredicts 43.5 -> 34.1,
 * +234 instructions per hash. Eight workers, 30 min, mirrored ABBA: s8-4e4f34 (2314 MHz throughout) 5534.5 -> 5565.6 kH/s
 * (+0.56%, M2 threads +0.8%, no hotter); s8-9b3502 (switching 2314 / 2158 MHz) 5391.7 -> 5430.1 (+0.71%, M2 threads +1.1%,
 * M2 mean clock 2240 -> 2243, same temperature).
 * Since 2026-12-25 also with case 0x14's first AES round of pbuf / pbsf once per visit (SEL bit 2, 1778392455; reviewer
 * round 3): -18.5 instructions per hash (emulator). Single core, 8 runs per form: s8-4e4f34 (0130) 2465.9 -> 2439.1 cycles
 * per hash (-1.09%), s8-e22501 (0194) 2465.2 -> 2439.6 (-1.04%), every run; L1d misses 4.3 -> 2.1 too. Eight workers,
 * 30 min, three mirrored pairs per phone: s8-4e4f34 (2314 MHz throughout) 5563.6 -> 5601.3 kH/s (+0.68%, M2 threads
 * +1.1%, ~1.5 C cooler on mngs); s8-e22501 5492.1 -> 5551.3 (+1.08%, M2 threads +1.6%, M2 kH/s per MHz +1.1%, same
 * temperature). Every run of the new form above every control run.
 * VERUS_SEL=1778392451 / 1778392450 / 1644174720 / 570432896 / 33561984 run the previous M2 defaults. */
static inline bool verus_m2_rcp18()
{
	static __thread int t = -1;
	if (t < 0) {
		t = 0;
#ifdef VERUS_PERCORE
		const int cpu = sched_getcpu();
		if (!getenv("VERUS_SEL") && cpu >= 0 && cpu < 1024 && g_impl[cpu] == 0x53 && g_part[cpu] == 0x001) t = 1;
#endif
	}
	return t == 1;
}
static inline bool verus_x3()
{
	static int env = -2;
	if (env == -2) { const char *e = getenv("VERUS_X3"); env = (e && (e[0] == '0' || e[0] == '1') && !e[1]) ? e[0] - '0' : -1; }
	if (env >= 0) return env == 1;
	static __thread int t = -1;
	if (t < 0) {
		t = 0;
#ifdef VERUS_PERCORE
		const int cpu = sched_getcpu();
		if (cpu >= 0 && cpu < 1024 && g_impl[cpu] == 0x53 && g_part[cpu] >= 0x002 && g_part[cpu] <= 0x004) t = 1;
#endif
	}
	return t == 1;
}

/* VerusHash 2.3 only: four nonces per step on the cores whose 2.3 SEL is 7552, 2467 or 419 (four key copies,
 * ~35 KB of L1D). 7552 cores run the 2467 form, since 7552's threaded rounds are two-lane only. VERUS_X4=1 forces
 * it on, VERUS_X4=0 off; unset: on for Cortex-A76 (41:d0b) and Mongoose M5 (53:004), the S20's big cores.
 * 20-min sustained 2.3, 8 threads, 2026-11-28 (with the selector rows): S20 6.08 -> 6.32 MH/s (A76 threads
 * 1260 -> 1340, M5 1270 -> 1305); S10 (A75 + M4) 5.82 -> 5.71, so not there. Decided once per thread. */
static inline bool verus_x4()
{
	struct x4_t { int env; unsigned long long mask; };   /* env -1 unset, 0 / 1, 2 = only the CPUs in mask */
	static const x4_t x4 = [] {
		x4_t r = { -1, 0 }; const char *e = getenv("VERUS_X4");
		if (e && (e[0] == '0' || e[0] == '1') && !e[1]) r.env = e[0] - '0';
		if (e && e[0] == '0' && (e[1] == 'x' || e[1] == 'X') && e[2]) { char *end; unsigned long long m = strtoull(e + 2, &end, 16); if (!*end) { r.mask = m; r.env = 2; } }
		if (r.env == 1) applog(LOG_INFO, "VERUS_X4=1: four nonces per step on the 2.3 SEL 7552 / 2467 / 419 cores");
		if (r.env == 2) applog(LOG_INFO, "VERUS_X4=0x%llx: four nonces per step on those CPUs only (2.3 SEL 7552 / 2467 / 419)", r.mask);
		return r; }();   /* C++11: initialised once, thread-safe (workers start together) */
	const int env = x4.env; const unsigned long long mask = x4.mask;
	if (env == 0 || env == 1) return env == 1;
	static __thread int t = -1;
	if (t < 0) {
		t = 0;
		const int cpu = sched_getcpu();
		if (env == 2) t = (cpu >= 0 && cpu < 64 && ((mask >> cpu) & 1)) ? 1 : 0;
#ifdef VERUS_PERCORE
		else
		if (cpu >= 0 && cpu < 1024 && ((g_impl[cpu] == 0x41 && g_part[cpu] == 0xd0b) || (g_impl[cpu] == 0x53 && (g_part[cpu] == 0x004 || g_part[cpu] == 0x002)))) t = 1;   /* A76, M5, M3 */
#endif
	}
	return t == 1;
}

/* VERUS_X5=0xMASK: five nonces per step (SEL 2467 form) on the CPUs in the mask; a 2.3 test, off by default */
static inline bool verus_x5()
{
	/* C++11: initialised once, thread-safe (the old form set env 0 before it parsed the mask, so a worker could miss it) */
	static const unsigned long long mask = [] { unsigned long long m = 0; const char *e = getenv("VERUS_X5");
		if (e && e[0] == '0' && (e[1] == 'x' || e[1] == 'X') && e[2]) { char *end; m = strtoull(e + 2, &end, 16); if (*end) m = 0; }
		if (m) applog(LOG_INFO, "VERUS_X5=0x%llx: five nonces per step on those CPUs (2.3 SEL 7552 / 2467)", m);
		return m; }();
	if (!mask) return false;
	static __thread int t = -1;
	if (t < 0) { const int cpu = sched_getcpu(); t = (cpu >= 0 && cpu < 64 && ((mask >> cpu) & 1)) ? 1 : 0; }
	return t == 1;
}

/* the lane count and SEL the 2.3 dispatch really runs, once per thread */
static inline void verus_v23_log(int thr_id, int lanes, int sel)
{
	static __thread int logged = 0;
	if (!logged) { logged = 1; applog(LOG_INFO, "Verus thread %d on cpu %d: VerusHash 2.3, %d nonces per step (SEL %d)", thr_id, sched_getcpu(), lanes, sel); }
}

static int verus_lanes_for_this_core(int thr_id, int *sel)
{
#ifdef VERUS_AUTO
	static bool once = (verus_scan_cpuinfo(), true); (void)once;
	int cpu = sched_getcpu();
	int lanes = (cpu >= 0 && cpu < 1024 && g_inorder[cpu]) ? 1 : VERUS_LANES;
	/* testing aid: VERUS_LANES=1 forces the plain single-nonce loop on every core, VERUS_LANES=N (the
	 * compiled lane count) forces the multi-nonce loop on every core, in-order ones included */
	static int envl = -2;
	if (envl == -2) { const char *e = getenv("VERUS_LANES"); envl = (e && (e[0] == '1' || e[0] - '0' == VERUS_LANES) && !e[1]) ? e[0] - '0' : -1; }
	if (envl > 0) lanes = envl;
	*sel = (lanes > 1 && VERUS_LANES == 2) ? verus_sel_for_cpu(cpu) : 0;
	static __thread int logged = 0;
	if (!logged) { logged = 1; applog(LOG_INFO, "Verus thread %d on cpu %d: %d nonce(s) per step%s (SEL %d)", thr_id, cpu, (lanes > 1 && (*sel == 3456 || *sel == 265600 || *sel == 419 || *sel == 2467) && verus_x3()) ? 3 : lanes,
		lanes == 1 ? "" : (*sel >= 65536 ? ", +goto+dup" : *sel >= 40960 ? ", +goto+arms2" : *sel >= 24576 ? ", +goto+arms1" : *sel >= 8192 ? ", +goto" : *sel >= 4096 ? ", +fold+threaded" : *sel >= 3072 ? ", +fold+lean" : *sel >= 2048 ? ", +lean" : *sel >= 1024 ? ", +fold" : *sel >= 512 ? ", +preload" : *sel >= 128 ? ((*sel & 256) ? ((*sel & 128) ? ", +haraka2+pristine" : ", +haraka2") : ", +pristine") : *sel == 39 ? ", sel3+selc" : *sel == 99 ? ", sel2+selc+bt" : *sel == 67 ? ", sel2+bt" : *sel == 64 ? ", bt" : *sel == 51 ? ", sel2+light+selc" : *sel == 35 ? ", sel2+selc" : *sel == 19 ? ", sel2+light" : *sel == 48 ? ", light+selc" : *sel == 32 ? ", selc" : *sel == 16 ? ", light" : *sel == 11 ? ", fuse+sel2" : *sel == 9 ? ", fuse+sel" : *sel == 8 ? ", fuse" : *sel == 7 ? ", sel3" : *sel == 5 ? ", sel14+full14" : *sel == 4 ? ", full14" : *sel == 3 ? ", sel2" : *sel == 1 ? ", sel" : *sel == 2 ? ", sel18" : ""), *sel); }
	return lanes;
#else
	(void)thr_id;
	*sel = (VERUS_LANES == 2) ? VERUS_SEL_DEFAULT : 0;
	return VERUS_LANES;
#endif
}
#endif


/* testing aid BUFALIGN (2026-12-21): VERUS_ADDRLOG=1 logs, once per worker thread, where the hot hashing
 * buffers sit (address mod 16 / 64 / 128 / 4096). Read once, outside the hash loop. */
static int verus_addrlog()
{
	static int env = -2;
	if (env == -2) { const char *e = getenv("VERUS_ADDRLOG"); env = (e && e[0] == '1' && !e[1]) ? 1 : 0; }
	return env;
}
static void verus_addr_log(int thr_id, const char *name, const void *p)
{
	const uintptr_t a = (uintptr_t)p;
	applog(LOG_INFO, "Verus addr thread %d: %-16s mod16 %2u mod64 %2u mod128 %3u mod4096 %4u", thr_id, name,
		(unsigned)(a & 15), (unsigned)(a & 63), (unsigned)(a & 127), (unsigned)(a & 4095));
}

#ifdef VERUS_X2
struct verus_scan_ctx {
	struct work *work; int thr_id; uint32_t max_nonce; unsigned long *hashes_done; uint32_t nonce_buf;
	uint8_t *nonceSpace; uint8_t *full_data; uint8_t *sol_data; uint32_t Htarg; uint32_t *vhash;
	__m128i *data_key; uint16_t *fixrand; uint16_t *fixrandex; __m128i *gp; __m128i *gpx;
	uint8_t *blockhash_half; struct timeval tv_start; const __m128i *pristine; bool v23;
	__m128i *key2; uint16_t *jdefer;   /* defer (one lane, VERUS_DEFER): second working key and the two journals; NULL = on the scan's stack */
};

/* variants x2/x3/x4/auto: VERUS_LANES nonces per iteration, each lane with its own key copy (see verus_x2.h). */
template<int SEL, int NLT = VERUS_LANES>
static __attribute__((noinline)) void verus_scan_lanes(struct verus_scan_ctx *c)
{
	struct work *work = c->work;
	uint32_t nonce_buf = c->nonce_buf;
	const uint32_t Htarg = c->Htarg;
	uint8_t *nonceSpace = c->nonceSpace;
	struct timeval tv_now;
	const int NL = NLT;
	constexpr int NX = NLT > 1 ? NLT - 1 : 1;   /* extra lanes (at least 1 so the arrays are valid) */
	alignas(64) __m128i keyL[NX][VERUS_KEY_SIZE128 + 8];
	/* testing aid (2026-12-01): VERUS_KOFF=N (0-127) puts the extra lanes' key copies in a 4 KB-aligned heap
	 * block at N * 64 bytes instead of on the stack (the stack frame stays the same), to map L1d set conflicts */
	__m128i (*keyLp)[VERUS_KEY_SIZE128 + 8] = keyL;
	{
		static const int koff = [] { const char *e = getenv("VERUS_KOFF"); int k = (e && e[0]) ? atoi(e) : -1; if (k > 127) k = 127;   /* once, thread-safe */
			if (k >= 0) applog(LOG_INFO, "VERUS_KOFF=%d: extra lanes' key copies at heap offset %d bytes (mod 4096: %d)", k, k * 64, (k * 64) % 4096);
			return k; }();
		static __thread unsigned char *kmem = NULL;
		if (koff >= 0 && !kmem && posix_memalign((void **)&kmem, 4096, sizeof(keyL) + 8192)) kmem = NULL;
		if (koff >= 0 && kmem) keyLp = (__m128i (*)[VERUS_KEY_SIZE128 + 8])(kmem + koff * 64);
	}
	alignas(64) __m128i gpL[NX][32], gpxL[NX][32];
	alignas(16) uint8_t halfL[NX][64];
	uint16_t fixrandL[NX][128] __attribute__((aligned(16))), fixrandexL[NX][32] __attribute__((aligned(16)));   /* 128: selector journal (SEL bit 2048) */
	struct verus_lane L[NLT];
	L[0] = (struct verus_lane){ c->data_key, c->fixrand, c->fixrandex, c->gp, c->gpx, c->blockhash_half, c->pristine };
	for (int l = 1; l < NL; l++) {
		memcpy(keyLp[l - 1], c->data_key, VERUS_KEY_SIZE128 * sizeof(__m128i));
		memcpy(halfL[l - 1], c->blockhash_half, 64);
		L[l] = (struct verus_lane){ keyLp[l - 1], fixrandL[l - 1], fixrandexL[l - 1], gpL[l - 1], gpxL[l - 1], halfL[l - 1], c->pristine };
	}
	/* defer (VERUS_DEFER, one lane, verus_x2.h): two working keys in turn, the second a fresh copy of the pristine key.
	 * Each nonce's clhash puts back the other key at the positions of that key's journal (72 entries each: 32 fixrand,
	 * 32 fixrandex, 2 that the clhash reads ahead). The first nonce's other journal is all zeros (position 0 of a pristine
	 * key: no change). The key of the last nonce is put back when the scan stops, and before a full check. */
	constexpr bool DEFER = NLT == 1 && (SEL & VERUS_DEFER) && (SEL & 128) && (SEL & VERUS_V23);
	enum { JDN = 72 };
	alignas(64) uint16_t jdL[2 * JDN];
	__m128i *dk[2] = { c->data_key, c->data_key };
	uint16_t *dj = jdL;
	int da = 0;
	if (DEFER) {
		dk[1] = c->key2 ? c->key2 : keyLp[0];
		if (c->jdefer) dj = c->jdefer;
		memcpy(dk[1], c->pristine, VERUS_KEY_SIZE128 * sizeof(__m128i));
		memset(dj, 0, 2 * JDN * sizeof(uint16_t));
	}
	uint8_t nonceL[NLT][15];
	uint32_t vh[NLT][8];
	unsigned char *hp[NLT]; const unsigned char *np[NLT];
	for (int l = 0; l < NL; l++) { hp[l] = (unsigned char *)vh[l]; np[l] = nonceL[l]; }
	throughput = NL;
	memset(vh, 0, sizeof(vh));   /* once: the fast finalizers write only word 7, so words 0..6 stay zero */
	do {
		*c->hashes_done = nonce_buf + throughput;
		for (int l = 0; l < NL; l++) {
			memcpy(nonceL[l], nonceSpace, 15);
			((uint32_t *)(&nonceL[l][11]))[0] = nonce_buf + l;
		}

		if (DEFER) {
			L[0].key = dk[da]; L[0].fixrand = dj + JDN * da; L[0].fixrandex = dj + JDN * da + 32;
			L[0].gp = dk[da ^ 1]; L[0].gpx = (__m128i *)(dj + JDN * (da ^ 1));
		}
		constexpr int S0 = SEL & ~VERUS_V23;
		Verus2hash_xN<NLT, ((NLT <= 2 || (NLT == 3 && (S0 == 3456 || S0 == 265600 || S0 == 419 || S0 == 2467 || ((SEL & VERUS_V23) && (S0 == 2465 || S0 == 417)))) || (NLT == 4 && (SEL & VERUS_V23) && (S0 == 419 || S0 == 2467)) || (NLT == 5 && (SEL & VERUS_V23) && S0 == 2467)) ? SEL : 0)>(hp, L, np);   /* 3/4 lanes: only these values are instantiated */

		for (int lane = 0; lane < NL; lane++) {
			if (vh[lane][7] <= Htarg) {
				if (DEFER) verus_fixkey_pristine(L[0].fixrand, L[0].fixrandex, L[0].key, c->pristine);   /* both keys pristine again */
				((uint32_t *)(&nonceSpace[11]))[0] = nonce_buf + lane;
				uint32_t full[8];
				int ok = verus_full_check(full, c->blockhash_half, nonceSpace, c->data_key, work->target, vh[lane][7], (SEL & VERUS_V23) != 0);
				if (ok == 0 && !opt_submit_low) {   /* top word passed, full hash above the target: the pool would reject it */
					gpulog(LOG_INFO, c->thr_id, "share above the pool target, not sent (%lu so far)",
						__sync_add_and_fetch(&verus_not_sent, 1));
					continue;
				}
				memcpy(c->vhash, ok >= 0 ? full : vh[lane], 8 * sizeof(uint32_t));
				work->valid_nonces++;
				memcpy(work->data, c->full_data, 140);
				int nonce = work->valid_nonces - 1;
				memcpy(work->extra, c->sol_data, 1347);
				memcpy(work->extra + 1332, nonceSpace, 15);
				bn_store_hash_target_ratio(c->vhash, work->target, work, nonce);
				work->nonces[work->valid_nonces - 1] = ((uint32_t*)c->full_data)[NONCE_OFT];
				return;
			}
		}
		if (DEFER) da ^= 1;
		if ( __builtin_expect ( (uint64_t)throughput + (uint64_t)nonce_buf >= (uint64_t)c->max_nonce, 0) )
			break;
		nonce_buf += throughput;
		if (opt_benchmark && (nonce_buf & 0x3FF) == 0) {
			gettimeofday(&tv_now, NULL);
			if ((int64_t)(tv_now.tv_sec - c->tv_start.tv_sec) * 1000000 + (tv_now.tv_usec - c->tv_start.tv_usec) >= 1000000)
				break;
		}
	} while (!work_restart[c->thr_id].restart);
	if (DEFER) verus_fixkey_pristine(dj + JDN * (da ^ 1), dj + JDN * (da ^ 1) + 32, dk[da ^ 1], c->pristine);   /* the last nonce's key */
}

#ifdef VERUS_PRISTINE
/* VERUS_KEYPICK=N (2-32 blocks; 1 = 12; 0 = off), one-lane cores (Cortex-A53 / A55) only. Unset: 12 blocks on the
 * S8's Cortex-A53 (an A53 in a phone whose big cores are Mongoose M1/M2), off on every other core. Default there since
 * 2026-12-23: eight-worker 20-minute runs on two S8s (s8-4e4f34 0075-0082, s8-9b3502 0070-0077), A53 total +0.53% /
 * +0.65%, every run with it ahead of every run without. Other phones' A53s are not measured. Off on the A55: its L1
 * (S10: also 32 KB, 4-way) picks the set by a VIRTUAL page-number bit, so physical pages do not matter there
 * (tests/l1geom.c; S10, 16 starts: 0.32-0.33 misses per hash with and without, speed +0.07%; 2026-12-23, S20 not
 * tested). A run with VERUS_BUFOFF places its own buffer, so there the default is off.
 * The A53's L1 data cache is 4-way with 8 KB per way, so the lowest bit of the PHYSICAL page number decides
 * which half of the sets a 4 KB page uses, and with it how often the working key, its pristine copy, the stack and the
 * tables push each other out: 0.2 to 13 L1 misses per hash, about 10 cycles each, for the same binary (S8 A53, jobs
 * 0153 / 0154, 2026-12-22). A program cannot see or choose physical pages without root, so at the start each worker
 * hashes the same nonces with both keys in N separately mapped blocks and on the stack, keeps the fastest place and
 * frees the rest (about 3 s per worker, once; those hashes are not counted). The hash loops only get other pointers.
 * The probe never touches the live work: it runs on a scratch struct work, so nothing it finds can be submitted. Its
 * Htarg of 0 still lets a hash with a zero top word through (the loop compares with <=, one nonce in 2^32); such a hit
 * is dropped and the step goes on after it. The real scan starts again at the first nonce and reports it once.
 * VERUS_KEYPICK=pack (testing aid): the same five-page layout in ONE block, taken as the system hands it out, without
 * a probe. Tells the gain of packing apart from the gain of picking. */
#ifndef VERUS_KEYPICK_HTARG
#define VERUS_KEYPICK_HTARG 0            /* tests/verus_keypicktest.cpp raises it to make hits in the probe common */
#endif
struct verus_keypick {
	/* a block holds all of the lane's hot data back to back in five pages: key, pristine key, hashed buffer, journals.
	 * With only the two keys moved, three pages each, clean placements ran ~8 cycles per hash behind clean stack
	 * placements at the same L1 misses (s8-4e4f34 0072, s8-9b3502 0067), probably from the extra pages (TLB). */
	enum { KEYB = VERUS_KEY_SIZE128 * 16, PRI = KEYB, BUF = 2 * KEYB, FR = BUF + 64, FRX = FR + 256, PAGES = 5, BLOCK = PAGES * 4096, NONCES = 16384, ROUNDS = 6, MAXN = 32 };
	/* defer (VERUS_DEFER, one lane): seven pages, the same five plus the second working key and the two journals */
	enum { K2 = FRX + 64, JD = K2 + KEYB, DPAGES = 7 };
	int pages;                           /* PAGES, or DPAGES for defer */
	int n, state, tries;                 /* state: 0 = to probe, 1 = decided */
	int at, round, use;                  /* place in use now: 0 = the stack, 1..n = block */
	unsigned char *block[MAXN + 1], *pad; size_t padlen;
	uint16_t *stack_fr, *stack_frx; uint8_t *stack_buf;
	uint64_t t0, wall0, best[MAXN + 1];
	uint32_t max_nonce, Htarg, nonce0;
	struct work *live, *probe;           /* the pool's work, and the scratch one the probe scans instead */
};
static uint64_t verus_ns(clockid_t c) { struct timespec t; clock_gettime(c, &t); return (uint64_t)t.tv_sec * 1000000000ull + t.tv_nsec; }
static void verus_keypick_free(struct verus_keypick *k, int keep)
{
	for (int i = 1; i <= k->n; i++) if (i != keep && k->block[i]) { munmap(k->block[i], (size_t)k->pages * 4096); k->block[i] = NULL; }
	if (k->pad) { munmap(k->pad, k->padlen); k->pad = NULL; }
	free(k->probe); k->probe = NULL;
}
static struct verus_keypick *verus_keypick_get(int thr_id, bool defer = false)
{
	enum { PACK = -3 };
	static int env = -2;                 /* -1 = not set: the default of the core; PACK = one block, no probe */
	if (env == -2) { const char *e = getenv("VERUS_KEYPICK"); int x = e ? atoi(e) : 0;
		env = (!e || !e[0]) ? (getenv("VERUS_BUFOFF") ? 0 : -1) : !strcmp(e, "pack") ? (int)PACK : (x == 1 ? 12 : (x < 2 ? 0 : (x > verus_keypick::MAXN ? (int)verus_keypick::MAXN : x))); }
	if (!env) return NULL;
	static __thread struct verus_keypick *k = NULL;
	if (k) return k;
	int n = env;
	if (n == PACK) n = 1;
	if (n < 0) {
		n = 0;
#ifdef VERUS_PERCORE
		const int cpu = sched_getcpu();
		if (cpu >= 0 && cpu < 1024 && g_impl[cpu] == 0x41 && g_part[cpu] == 0xd03)
			for (int i = 0; i < 1024; i++) if (g_impl[i] == 0x53 && g_part[i] == 0x001) { n = 12; break; }
#endif
		if (!n) return NULL;
	}
	k = (struct verus_keypick *)calloc(1, sizeof(*k));
	if (!k) return NULL;
	k->pages = defer ? (int)verus_keypick::DPAGES : (int)verus_keypick::PAGES;
	if (env == PACK) {
		void *b = mmap(NULL, (size_t)k->pages * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		k->n = 1; k->state = 1;
		if (b != MAP_FAILED) { k->block[1] = (unsigned char *)b; k->at = 1; }
		applog(k->at ? LOG_INFO : LOG_WARNING, "VERUS_KEYPICK: thread %d: %s", thr_id, k->at ? "one packed block, no picking" : "no memory, keys stay on the stack");
		return k;
	}
	k->n = n; k->padlen = (size_t)n * k->pages * 3 * 4096;
	/* first touch with 0-3 unrelated pages in between, so that the blocks do not all get the same run of physical pages */
	unsigned seed = (unsigned)verus_ns(CLOCK_MONOTONIC) + 7919u * (unsigned)thr_id; size_t np = 0;
	k->pad = (unsigned char *)mmap(NULL, k->padlen, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (k->pad == MAP_FAILED) k->pad = NULL;
	for (int i = 1; i <= n && k->pad; i++) {
		k->block[i] = (unsigned char *)mmap(NULL, (size_t)k->pages * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (k->block[i] == MAP_FAILED) { k->block[i] = NULL; verus_keypick_free(k, 0); break; }
		for (int pg = 0; pg < k->pages; pg++) {
			for (int j = rand_r(&seed) >> 7 & 3; j > 0; j--) k->pad[4096 * np++] = 1;
			k->block[i][4096 * (size_t)pg] = 1;
		}
	}
	/* target all ones: a hit counts as a share of the scratch work, not as a "share above the pool target" */
	if (k->pad && (k->probe = (struct work *)calloc(1, sizeof(struct work)))) memset(k->probe->target, 0xff, sizeof(k->probe->target));
	else verus_keypick_free(k, 0);
	if (!k->probe) { k->state = 1; applog(LOG_WARNING, "VERUS_KEYPICK: thread %d: no memory, keys stay on the stack", thr_id); }
	return k;
}
static void verus_keypick_place(struct verus_keypick *k, struct verus_scan_ctx *c, int i, __m128i *stack_key, const __m128i *stack_pri)
{
	k->use = i; c->data_key = stack_key; c->pristine = stack_pri; c->blockhash_half = k->stack_buf; c->fixrand = k->stack_fr; c->fixrandex = k->stack_frx;
	c->key2 = NULL; c->jdefer = NULL;   /* defer on the stack: the scan's own arrays */
	if (!i) return;
	unsigned char *b = k->block[i];
	memcpy(b, stack_pri, verus_keypick::KEYB); memcpy(b + verus_keypick::PRI, stack_pri, verus_keypick::KEYB); memcpy(b + verus_keypick::BUF, k->stack_buf, 64);
	c->data_key = (__m128i *)b; c->pristine = (const __m128i *)(b + verus_keypick::PRI); c->blockhash_half = b + verus_keypick::BUF;
	c->fixrand = (uint16_t *)(b + verus_keypick::FR); c->fixrandex = (uint16_t *)(b + verus_keypick::FRX);
	if (k->pages == verus_keypick::DPAGES) { c->key2 = (__m128i *)(b + verus_keypick::K2); c->jdefer = (uint16_t *)(b + verus_keypick::JD); }
}
/* before a scan: decided = use the chosen place; otherwise start the probe (it runs inside this one scan call) */
static void verus_keypick_begin(struct verus_keypick *k, struct verus_scan_ctx *c, __m128i *stack_key, const __m128i *stack_pri)
{
	k->stack_buf = c->blockhash_half; k->stack_fr = c->fixrand; k->stack_frx = c->fixrandex;
	if (k->state) { verus_keypick_place(k, c, k->at, stack_key, stack_pri); return; }
	k->at = 0; k->round = 0; k->wall0 = verus_ns(CLOCK_MONOTONIC); k->max_nonce = c->max_nonce; k->Htarg = c->Htarg; k->nonce0 = c->nonce_buf;
	k->live = c->work; c->work = k->probe; k->probe->valid_nonces = 0;
	for (int i = 0; i <= k->n; i++) k->best[i] = ~0ull;
	c->max_nonce = c->nonce_buf + verus_keypick::NONCES; c->Htarg = VERUS_KEYPICK_HTARG;
	verus_keypick_place(k, c, 0, stack_key, stack_pri);
	k->t0 = verus_ns(CLOCK_THREAD_CPUTIME_ID);
}
/* after a scan: true = scan again (next probe step, or the real scan once the place is chosen) */
static bool verus_keypick_next(struct verus_keypick *k, struct verus_scan_ctx *c, __m128i *stack_key, const __m128i *stack_pri)
{
	if (k->state) return false;
	const uint64_t t = verus_ns(CLOCK_THREAD_CPUTIME_ID) - k->t0;
	const unsigned long end = (unsigned long)k->nonce0 + verus_keypick::NONCES;
	if (k->probe->valid_nonces) {
		/* a hit ends the scan call: drop it and finish the step (every place meets the same hits, so the times compare) */
		k->probe->valid_nonces = 0;
		if (*c->hashes_done < end && !work_restart[c->thr_id].restart) { c->nonce_buf = (uint32_t)*c->hashes_done; return true; }
	}
	c->nonce_buf = k->nonce0;
	if (*c->hashes_done != end) {
		/* cut short by a new job: probe again in the next call, not forever */
		c->work = k->live;
		if (++k->tries >= 20) { k->state = 1; k->at = 0; verus_keypick_free(k, 0); applog(LOG_WARNING, "VERUS_KEYPICK: thread %d: probe interrupted too often, keys stay on the stack", c->thr_id); }
		*c->hashes_done = 1; return false;
	}
	if (t < k->best[k->use]) k->best[k->use] = t;
	int i = k->use + 1; if (i > k->n) { i = 0; k->round++; }
	gettimeofday(&c->tv_start, NULL);
	if (k->round < verus_keypick::ROUNDS) { verus_keypick_place(k, c, i, stack_key, stack_pri); k->t0 = verus_ns(CLOCK_THREAD_CPUTIME_ID); return true; }
	int b = 0, w = 0;
	for (int j = 1; j <= k->n; j++) { if (k->best[j] < k->best[b]) b = j; if (k->best[j] > k->best[w]) w = j; }
	const double q = 1.0 / verus_keypick::NONCES;
	applog(LOG_INFO, "VERUS_KEYPICK: thread %d on cpu %d: keys %s (%d of %d blocks), %.2f ns/hash (stack %.2f, slowest %.2f), probe %.1f s, %d interrupted before", c->thr_id, sched_getcpu(),
		b ? "in a block" : "left on the stack", b, k->n, k->best[b] * q, k->best[0] * q, k->best[w] * q, (verus_ns(CLOCK_MONOTONIC) - k->wall0) * 1e-9, k->tries);
	c->work = k->live; k->state = 1; k->at = b; verus_keypick_free(k, b);
	c->max_nonce = k->max_nonce; c->Htarg = k->Htarg;
	verus_keypick_place(k, c, b, stack_key, stack_pri);
	return true;
}
#endif

#ifdef VERUS_ALL_VARIANTS
/* VERUS_SORT=1 (experimental): 32 hashes in flight, rounds grouped by case (verus/verus_sort.h). Hashes still
 * in flight when the scan ends are dropped (at most 32 nonces per call). */
struct verus_sort_scan {
	struct verus_scan_ctx *c; struct verus_sort S; uint32_t next; int found; uint32_t tick;
};
static int verus_sort_cb(void *p)
{
	struct verus_sort_scan *q = (struct verus_sort_scan *)p;
	struct verus_scan_ctx *c = q->c; struct work *work = c->work;
	int stop = 0;
	for (uint32_t k = 0; k < q->S.cnt[8]; k++) {
		const int id = q->S.bk[8][k]; struct verus_slane *s = q->S.lane + id;
		uint32_t vh[8]; memset(vh, 0, sizeof(vh));
		verus_sort_finish(s, (unsigned char *)vh, c->pristine);
		if (vh[7] <= c->Htarg && !q->found) {
			((uint32_t *)(&c->nonceSpace[11]))[0] = s->nonce;
			uint32_t full[8];
			int ok = verus_full_check(full, c->blockhash_half, c->nonceSpace, c->data_key, work->target, vh[7], c->v23);
			if (ok == 0 && !opt_submit_low) {
				gpulog(LOG_INFO, c->thr_id, "share above the pool target, not sent (%lu so far)",
					__sync_add_and_fetch(&verus_not_sent, 1));
			} else {
				memcpy(c->vhash, ok >= 0 ? full : vh, 8 * sizeof(uint32_t));
				work->valid_nonces++;
				memcpy(work->data, c->full_data, 140);
				int nonce = work->valid_nonces - 1;
				memcpy(work->extra, c->sol_data, 1347);
				memcpy(work->extra + 1332, c->nonceSpace, 15);
				bn_store_hash_target_ratio(c->vhash, work->target, work, nonce);
				work->nonces[work->valid_nonces - 1] = ((uint32_t*)c->full_data)[NONCE_OFT];
				q->found = 1; stop = 1;
			}
		}
		uint8_t n15[15]; memcpy(n15, c->nonceSpace, 15);
		s->nonce = q->next++; ((uint32_t *)(&n15[11]))[0] = s->nonce;
		verus_sort_start(&q->S, id, n15);
	}
	q->S.cnt[8] = 0;
	*c->hashes_done = q->next;
	if ((uint64_t)q->next + VERUS_SORT_LANES >= (uint64_t)c->max_nonce || work_restart[c->thr_id].restart) stop = 1;
	if (opt_benchmark && (++q->tick & 0xFF) == 0) {
		struct timeval tv_now; gettimeofday(&tv_now, NULL);
		if ((int64_t)(tv_now.tv_sec - c->tv_start.tv_sec) * 1000000 + (tv_now.tv_usec - c->tv_start.tv_usec) >= 1000000) stop = 1;
	}
	return stop;
}
static int verus_sort_env = -2;   /* VERUS_SORT: 1 = on, 2 = on without key prefetch */
static __attribute__((noinline)) void verus_scan_sorted(struct verus_scan_ctx *c)
{
	enum { NL = VERUS_SORT_LANES, KW = VERUS_KEY_SIZE128 + 8 };
	static __thread unsigned char *mem = NULL;
	if (!mem && posix_memalign((void **)&mem, 64, NL * (KW * sizeof(__m128i) + 64) + NL * sizeof(struct verus_slane))) { mem = NULL; return; }
	__m128i *keys = (__m128i *)mem; unsigned char *bufs = mem + NL * KW * sizeof(__m128i);
	struct verus_sort_scan q; memset(&q, 0, sizeof(q));
	q.c = c; q.S.lane = (struct verus_slane *)(bufs + NL * 64); q.next = c->nonce_buf;
	throughput = NL;
	for (int l = 0; l < NL; l++) {
		struct verus_slane *s = q.S.lane + l;
		s->key = keys + l * KW; s->buf = bufs + l * 64;
		memcpy(s->key, c->data_key, VERUS_KEY_SIZE128 * sizeof(__m128i));
		memcpy(s->buf, c->blockhash_half, 64);
		uint8_t n15[15]; memcpy(n15, c->nonceSpace, 15);
		s->nonce = q.next++; ((uint32_t *)(&n15[11]))[0] = s->nonce;
		verus_sort_start(&q.S, l, n15);
	}
	verus_sort_run(&q.S, verus_sort_cb, &q, verus_sort_env == 1);
}
static bool verus_sort_on(int thr_id)
{
	if (verus_sort_env == -2) { const char *e = getenv("VERUS_SORT"); verus_sort_env = (e && (e[0] == '1' || e[0] == '2') && !e[1]) ? e[0] - '0' : 0; }
	static __thread int logged = 0;
	if (verus_sort_env > 0 && !logged) { logged = 1; applog(LOG_INFO, "Verus thread %d: VERUS_SORT=%d, %d hashes in flight, rounds grouped by case", thr_id, verus_sort_env, VERUS_SORT_LANES); }
	return verus_sort_env > 0;
}
#else
static inline bool verus_sort_on(int) { return false; }
#endif
#endif

extern "C" int scanhash_verus(int thr_id, struct work *work, uint32_t max_nonce, unsigned long *hashes_done)
{
	//uint32_t _ALIGN(16) endiandata[35];
	uint32_t *pdata = work->data;
	uint32_t *ptarget = work->target;

	alignas(16) uint8_t blockhash_stk[64] = { 0 };
	uint8_t *blockhash_half = blockhash_stk;
	uint8_t gpuinit = 0;
	struct timeval tv_start, tv_end, tv_now, diff;
	double secs, solps;

	//__m128i *data_key =  (__m128i *)malloc(VERUS_KEY_SIZE);
	__m128i data[VERUS_KEY_SIZE] __attribute__ ((aligned(64)));
	__m128i *data_key = &data[0];
	//__m128i *data_key_prand =  (__m128i *)malloc(32 * 16);
	__m128i data_key_rand[32 * 16] __attribute__ ((aligned(64))); 
	__m128i *data_key_prand = &data_key_rand[0];
	//__m128i *data_key_prandex =  (__m128i *)malloc(32 * 16);
	__m128i data_key_randex[32 * 16] __attribute__ ((aligned(64)));  
	__m128i *data_key_prandex = &data_key_randex[0];
	//__m128i *data_key_prand = data_key + VERUS_KEY_SIZE128 ;
	//__m128i *data_key_prandex = data_key + VERUS_KEY_SIZE128 + 32;

	uint32_t nonce_buf = 0;
	uint16_t fixrand[128] __attribute__ ((aligned(64)));   /* 128: room for the selector journal (SEL bit 2048) */
	uint16_t fixrandex[32] __attribute__ ((aligned(64)));

	unsigned char block_41970[3] = { 0xfd, 0x40, 0x05};
	uint8_t  full_data[140 + 3 + 1344] = { 0 };
	uint8_t* sol_data = &full_data[140];


	memcpy(full_data, pdata, 140);
	memcpy(sol_data, block_41970, 3);
	memcpy(sol_data + 3, work->solution, 1344);
	uint8_t version = work->solution[0];
	const bool v23 = verus_v23(thr_id, version);
	uint8_t nonceSpace[15] = {0};  //pool nonce (32bit) + round(32bit) + thrd id (byte) + padding(2bytes) + counting nonce(32bit)

    if (version >= 7 && work->solution[5] > 0) {


        // clear non-canonical data from header/solution before hashing; required for merged mining
                memset(full_data + 4, 0, 96);                        // hashPrevBlock, hashMerkleRoot, hashFinalSaplingRoot
                memset(full_data + 4 + 32 + 32 + 32 + 4, 0, 4);      // nBits
                memset(full_data + 4 + 32 + 32 + 32 + 4 + 4, 0, 32); // nNonce
                memset(sol_data + 3 + 8, 0, 64);                     // hashPrevMMRRoot, hashBlockMMRRoot
                memcpy(nonceSpace, &pdata[EQNONCE_OFFSET - 3], 7 );
                memcpy(nonceSpace + 7, &pdata[EQNONCE_OFFSET + 2], 4 );
        }

	uint32_t vhash[8] = { 0 };

	VerusHashHalf(blockhash_half, (unsigned char*)full_data, 1487);
	GenNewCLKey((unsigned char*)blockhash_half, data_key);  //data_key a global static 2D array data_key[16][8832];
	{
		/* testing aid BUFALIGN (2026-12-21): VERUS_BUFOFF=N (0-4032) moves the hashed 64-byte buffer (the first lane's,
		 * and the A53's only lane) from this stack frame to byte N of a 4 KB-aligned per-thread heap block. The
		 * hashing code is the same: it only gets another pointer. Unset: the stack buffer, as before. */
		static const int bufoff = [] { const char *e = getenv("VERUS_BUFOFF"); int b = (e && e[0] >= '0' && e[0] <= '9') ? atoi(e) : -1; if (b > 4032) b = 4032;   /* once, thread-safe */
			if (b >= 0) applog(LOG_INFO, "VERUS_BUFOFF=%d: hashed buffer at heap offset %d (mod 16 %d, mod 64 %d, mod 128 %d)", b, b, b & 15, b & 63, b & 127);
			return b; }();
		static __thread unsigned char *bmem = NULL;
		if (bufoff >= 0 && !bmem && posix_memalign((void **)&bmem, 4096, 4096)) bmem = NULL;
		if (bufoff >= 0 && bmem) { blockhash_half = bmem + bufoff; memcpy(blockhash_half, blockhash_stk, 64); }
	}
#ifdef VERUS_PRISTINE
	__m128i pristine_key[VERUS_KEY_SIZE128] __attribute__ ((aligned(64)));
	memcpy(pristine_key, data_key, sizeof(pristine_key));
#endif
#ifdef VERUS_X2
	if (verus_addrlog()) {
		/* logged here, not in the lane code, so the hash loops compile exactly as without the log */
		static __thread int logged = 0;
		if (!logged) {
			logged = 1;
			verus_addr_log(thr_id, "blockhash_half", blockhash_half);
			verus_addr_log(thr_id, "data_key", data_key);
#ifdef VERUS_PRISTINE
			verus_addr_log(thr_id, "pristine_key", pristine_key);
#endif
			verus_addr_log(thr_id, "fixrand", fixrand);
			verus_addr_log(thr_id, "fixrandex", fixrandex);
			verus_addr_log(thr_id, "gp", data_key_prand);
			verus_addr_log(thr_id, "gpx", data_key_prandex);
			/* No function addresses here: the build that logged them (3a8c258) ran the S8 A53 default at ~3,900 cycles
			 * and ~2,800 instructions per hash (f92cc14: ~3,712 / ~2,650). Taking the address of the static lane / clhash
			 * functions can change what LTO does with them. Hot code addresses: phone-perf.sh record mode. */
		}
	}
#endif

	//__builtin_prefetch(&fixrand[0],1,3);
	//__builtin_prefetch(&fixrand[15],1,3);
	//__builtin_prefetch(&fixrandex[0],1,3);
	//__builtin_prefetch(&fixrandex[15],1,3);

	gettimeofday(&tv_start, NULL);

	throughput = 1;
	const uint32_t Htarg = ptarget[7];
#ifdef VERUS_PRISTINE
	/* testing aid: VERUS_PRE1=1 runs the single-nonce loop with its four common operands loaded before the
	 * case jump ("preload") */
	static int pre1 = -1;
	if (pre1 < 0) { const char *e = getenv("VERUS_PRE1"); pre1 = (e && e[0] == '1' && !e[1]) ? 1 : 0; }
	uint64_t (*clfn)(void *, const unsigned char *, uint64_t, uint16_t *, uint16_t *) = v23 ?
		(pre1 ? verusclhash_port2_3_nojournal_pre : verusclhash_port2_3_nojournal) :
		(pre1 ? verusclhash_port2_2_nojournal_pre : verusclhash_port2_2_nojournal);
#endif
#ifdef VERUS_X2
	int sel = 0;
	if (verus_lanes_for_this_core(thr_id, &sel) > 1)
	{
		/* The multi-nonce loop lives in its own noinline function so that this function (and the plain loop
		 * below, which is the baseline code) is compiled exactly as in the baseline build. */
		struct verus_scan_ctx c = { work, thr_id, max_nonce, hashes_done, nonce_buf, nonceSpace, full_data, sol_data,
			Htarg, vhash, data_key, fixrand, fixrandex, data_key_prand, data_key_prandex, blockhash_half, tv_start,
#ifdef VERUS_PRISTINE
			pristine_key,
#else
			NULL,
#endif
			v23 };
		if (v23) {
			/* VerusHash 2.3: the per-core defaults have a 2.3 form (SEL bit 20); any other VERUS_SEL value runs plain x2 */
			switch (sel) {
			case 7552: case 2467:   /* 7552's threaded form is two-lane only: 3 to 5 lanes use the 2467 form */
				if (verus_x5()) { verus_v23_log(thr_id, 5, 2467); verus_scan_lanes<2467 | VERUS_V23, 5>(&c); }
				else if (verus_x4()) { verus_v23_log(thr_id, 4, 2467); verus_scan_lanes<2467 | VERUS_V23, 4>(&c); }
				else if (sel == 7552 && verus_m2_rcp18()) { verus_v23_log(thr_id, 2, 1778392455); verus_scan_lanes<1778392455 | VERUS_V23>(&c); }
				else if (sel == 7552) { verus_v23_log(thr_id, 2, 7552); verus_scan_lanes<7552 | VERUS_V23>(&c); }
				else if (verus_x3()) { verus_v23_log(thr_id, 3, 2467); verus_scan_lanes<2467 | VERUS_V23, 3>(&c); }
				else { verus_v23_log(thr_id, 2, 2467); verus_scan_lanes<2467 | VERUS_V23>(&c); }
				break;
			/* testing aid: 7552 with the branch-free case 0x0c (SEL bit 32), two lanes */
			case 7584: verus_v23_log(thr_id, 2, 7584); verus_scan_lanes<7584 | VERUS_V23>(&c); break;
			/* testing aid: 7552 with the shared dispatch (no per-case jumps, SEL bit 12 off), two lanes */
			case 3456: verus_v23_log(thr_id, 2, 3456); verus_scan_lanes<3456 | VERUS_V23>(&c); break;
			/* testing aid: 7552 with the case 0x0c *prandex load ahead of the divide (SEL bit 21), two lanes */
			case 2104704: verus_v23_log(thr_id, 2, 2104704); verus_scan_lanes<2104704 | VERUS_V23>(&c); break;
			/* testing aid: 7552 with FMOV for the case 0x0c remainder (SEL bit 22), two lanes */
			case 4201856: verus_v23_log(thr_id, 2, 4201856); verus_scan_lanes<4201856 | VERUS_V23>(&c); break;
			/* testing aid: 4201856 plus FMOV for the case 0x18 remainders (SEL bit 23), two lanes */
			case 12590464: verus_v23_log(thr_id, 2, 12590464); verus_scan_lanes<12590464 | VERUS_V23>(&c); break;
			/* testing aid: all small M2 changes together (0x0c load hoist + FMOV 0x0c / 0x18), two lanes */
			case 14687616: verus_v23_log(thr_id, 2, 14687616); verus_scan_lanes<14687616 | VERUS_V23>(&c); break;
			/* testing aid: 7552 with the first AES round of the buffer words from the row table (SEL bit 24), two lanes */
			case 16784768: verus_v23_log(thr_id, 2, 16784768); verus_scan_lanes<16784768 | VERUS_V23>(&c); break;
			/* testing aids: 7552 with the case 0x18 remainders from one reciprocal per visit (bit 25 every visit, bit 26 two+ divides) */
			case 33561984: verus_v23_log(thr_id, 2, 33561984); verus_scan_lanes<33561984 | VERUS_V23>(&c); break;
			case 67116416: verus_v23_log(thr_id, 2, 67116416); verus_scan_lanes<67116416 | VERUS_V23>(&c); break;
			/* testing aid: 33561984 with the reciprocal on the signed dividend (SMULH, SEL bit 27) */
			case 167779712: verus_v23_log(thr_id, 2, 167779712); verus_scan_lanes<167779712 | VERUS_V23>(&c); break;
			/* testing aid: 33561984 with the 2.3 step masks formed during the first PMULL (SEL bit 28) */
			case 301997440: verus_v23_log(thr_id, 2, 301997440); verus_scan_lanes<301997440 | VERUS_V23>(&c); break;
			/* testing aid: 33561984 with the 2.3 round constant kept in a NEON register (SEL bit 29) */
			case 570432896: verus_v23_log(thr_id, 2, 570432896); verus_scan_lanes<570432896 | VERUS_V23>(&c); break;
			/* testing aid: 570432896 with the Haraka input tail written by two vector stores (SEL bit 30, PACKBUF) */
			case 1644174720: verus_v23_log(thr_id, 2, 1644174720); verus_scan_lanes<1644174720 | VERUS_V23>(&c); break;
			/* testing aids (reviewer, 2026-12-24): 1644174720 with the branch-free case 0x18 arms, remainder from the visit's
			 * reciprocal (SEL bit 1), and the same with SMULH (bit 27); 1644174720 with the case 0x0c divide started in
			 * front of the case jump, lane 0 only (bit 14) or both lanes (bits 14 + 15) */
#ifdef VERUS_ALL_VARIANTS
			case 1644174722: verus_v23_log(thr_id, 2, 1644174722); verus_scan_lanes<1644174722 | VERUS_V23>(&c); break;
#endif
			case 1778392450: verus_v23_log(thr_id, 2, 1778392450); verus_scan_lanes<1778392450 | VERUS_V23>(&c); break;
#ifdef VERUS_ALL_VARIANTS
			case 1644191104: verus_v23_log(thr_id, 2, 1644191104); verus_scan_lanes<1644191104 | VERUS_V23>(&c); break;
#endif
#ifdef VERUS_ALL_VARIANTS
			case 1644223872: verus_v23_log(thr_id, 2, 1644223872); verus_scan_lanes<1644223872 | VERUS_V23>(&c); break;
#endif
			/* testing aids (reviewer, 2026-12-24): the M2 default 1778392450 with the branch-free case 0x14 arms (SEL bit 0) and
			 * with the fused pair jump (bit 3: one 64-way jump on both lanes' cases, straight-line pairs only); 167779712 (the
			 * A75's 7552 with the SMULH reciprocal) with the branch-free case 0x18 arms (bit 1) */
			case 1778392451: verus_v23_log(thr_id, 2, 1778392451); verus_scan_lanes<1778392451 | VERUS_V23>(&c); break;
#ifdef VERUS_ALL_VARIANTS
			case 1778392458: verus_v23_log(thr_id, 2, 1778392458); verus_scan_lanes<1778392458 | VERUS_V23>(&c); break;
#endif
			case 167779714: verus_v23_log(thr_id, 2, 167779714); verus_scan_lanes<167779714 | VERUS_V23>(&c); break;
			/* testing aids (reviewer, 2026-12-24): the M2 default 1778392451 with case 0x14's first AES round of pbuf / pbsf
			 * once per visit (SEL bit 2); the A75's 7552 with the branch-free case 0x14 arms (bit 0), and with both */
			case 1778392455: verus_v23_log(thr_id, 2, 1778392455); verus_scan_lanes<1778392455 | VERUS_V23>(&c); break;
			case 7553: verus_v23_log(thr_id, 2, 7553); verus_scan_lanes<7553 | VERUS_V23>(&c); break;
			case 7557: verus_v23_log(thr_id, 2, 7557); verus_scan_lanes<7557 | VERUS_V23>(&c); break;
			case 483: verus_v23_log(thr_id, 2, 483); verus_scan_lanes<483 | VERUS_V23>(&c); break;
			case 419: if (verus_x4()) { verus_v23_log(thr_id, 4, 419); verus_scan_lanes<419 | VERUS_V23, 4>(&c); }
				else if (verus_x3()) { verus_v23_log(thr_id, 3, 419); verus_scan_lanes<419 | VERUS_V23, 3>(&c); }
				else { verus_v23_log(thr_id, 2, 419); verus_scan_lanes<419 | VERUS_V23>(&c); } break;
			case 384: verus_v23_log(thr_id, 2, 384); verus_scan_lanes<384 | VERUS_V23>(&c); break;
			/* testing aid: 2467 / 419 without SEL bit 2 (the divide arm only when the selector takes it), always 3 lanes */
			case 2465: verus_v23_log(thr_id, 3, 2465); verus_scan_lanes<2465 | VERUS_V23, 3>(&c); break;
			case 417: verus_v23_log(thr_id, 3, 417); verus_scan_lanes<417 | VERUS_V23, 3>(&c); break;
			default:
				{ static __thread int logged = 0; if (!logged && sel != 0) { logged = 1; applog(LOG_WARNING, "Verus thread %d: SEL %d has no VerusHash 2.3 form, using SEL 0", thr_id, sel); } }
				verus_scan_lanes<0 | VERUS_V23>(&c); break;
			}
			goto out;
		}
		if (c.pristine && verus_sort_on(thr_id)) sel = -7;
		switch (sel) {
#ifdef VERUS_ALL_VARIANTS
		case -7: verus_scan_sorted(&c); break;
		case 396672: verus_scan_lanes<396672>(&c); break;
		case 265600: if (verus_x3()) verus_scan_lanes<265600, 3>(&c); else verus_scan_lanes<265600>(&c); break;
		case 134528: verus_scan_lanes<134528>(&c); break;
		case 109952: verus_scan_lanes<109952>(&c); break;
		case 93568: verus_scan_lanes<93568>(&c); break;
		case 77184: verus_scan_lanes<77184>(&c); break;
		case 44416: verus_scan_lanes<44416>(&c); break;
		case 28032: verus_scan_lanes<28032>(&c); break;
		case 11648: verus_scan_lanes<11648>(&c); break;
#endif
		case 7552: verus_scan_lanes<7552>(&c); break;
#ifdef VERUS_ALL_VARIANTS
		case 5504: verus_scan_lanes<5504>(&c); break;
		case 3520: verus_scan_lanes<3520>(&c); break;
#endif
		case 2467: if (verus_x3()) verus_scan_lanes<2467, 3>(&c); else verus_scan_lanes<2467>(&c); break;
#ifdef VERUS_ALL_VARIANTS
		case 3491: verus_scan_lanes<3491>(&c); break;
		case 3456: if (verus_x3()) verus_scan_lanes<3456, 3>(&c); else verus_scan_lanes<3456>(&c); break;
		case 2432: verus_scan_lanes<2432>(&c); break;
		case 1443: verus_scan_lanes<1443>(&c); break;
		case 1411: verus_scan_lanes<1411>(&c); break;
		case 1408: verus_scan_lanes<1408>(&c); break;
		case 931: verus_scan_lanes<931>(&c); break;
		case 899: verus_scan_lanes<899>(&c); break;
		case 896: verus_scan_lanes<896>(&c); break;
		case 803: verus_scan_lanes<803>(&c); break;
		case 771: verus_scan_lanes<771>(&c); break;
		case 768: verus_scan_lanes<768>(&c); break;
		case 675: verus_scan_lanes<675>(&c); break;
		case 643: verus_scan_lanes<643>(&c); break;
		case 640: verus_scan_lanes<640>(&c); break;
		case 547: verus_scan_lanes<547>(&c); break;
		case 515: verus_scan_lanes<515>(&c); break;
		case 512: verus_scan_lanes<512>(&c); break;
#endif
		case 483: verus_scan_lanes<483>(&c); break;
		case 419: if (verus_x3()) verus_scan_lanes<419, 3>(&c); else verus_scan_lanes<419>(&c); break;
#ifdef VERUS_ALL_VARIANTS
		case 387: verus_scan_lanes<387>(&c); break;
#endif
		case 384: verus_scan_lanes<384>(&c); break;
#ifdef VERUS_ALL_VARIANTS
		case 355: verus_scan_lanes<355>(&c); break;
		case 291: verus_scan_lanes<291>(&c); break;
		case 259: verus_scan_lanes<259>(&c); break;
		case 256: verus_scan_lanes<256>(&c); break;
		case 227: verus_scan_lanes<227>(&c); break;
		case 163: verus_scan_lanes<163>(&c); break;
		case 131: verus_scan_lanes<131>(&c); break;
		case 128: verus_scan_lanes<128>(&c); break;
		case 39: verus_scan_lanes<39>(&c); break;
		case 99: verus_scan_lanes<99>(&c); break;
		case 67: verus_scan_lanes<67>(&c); break;
		case 64: verus_scan_lanes<64>(&c); break;
		case 51: verus_scan_lanes<51>(&c); break;
		case 35: verus_scan_lanes<35>(&c); break;
		case 19: verus_scan_lanes<19>(&c); break;
		case 48: verus_scan_lanes<48>(&c); break;
		case 32: verus_scan_lanes<32>(&c); break;
		case 16: verus_scan_lanes<16>(&c); break;
		case 11: verus_scan_lanes<11>(&c); break;
		case 9:  verus_scan_lanes<9>(&c); break;
		case 8:  verus_scan_lanes<8>(&c); break;
		case 7:  verus_scan_lanes<7>(&c); break;
		case 5:  verus_scan_lanes<5>(&c); break;
		case 4:  verus_scan_lanes<4>(&c); break;
		case 1:  verus_scan_lanes<1>(&c); break;
		case 2:  verus_scan_lanes<2>(&c); break;
		case 3:  verus_scan_lanes<3>(&c); break;
#endif
		default: verus_scan_lanes<0>(&c); break;
		}
		goto out;
	}
#ifdef VERUS_PRISTINE
	{
		/* testing aid: VERUS_SEL1=N runs single-nonce cores through the two-nonce round code with one lane
		 * and SEL N (128 = journal-free, i.e. the same algorithm as the default single-nonce loop) */
		/* read once, before any worker uses it (C++11: thread-safe). The old "static int sel1 = -2" set -1 before it
		 * parsed the value, so a worker that started at that moment ran the core's default instead (Astra round 4) */
		static const int sel1 = [] {
			const char *e = getenv("VERUS_SEL1"); char *end;
			if (!e || !e[0]) return -1;
			const long x = strtol(e, &end, 10);
			if (*end) return -1;
			if (x == 0) return -3;   /* VERUS_SEL1=0: always the plain single-nonce loop */
#ifdef VERUS_ALL_VARIANTS
			if (x == 328832 || x == 459904) return (int)x;   /* dropped testing aids (32-bit journal, Astra round 4) */
			if (x == 256816840) return (int)x;   /* dropped testing aid (the case-table index in one instruction) */
#endif
			return (x == 263552 || x == 394624 || x == 263304 || x == 263808 || x == 263816 || x == 267912 || x == 394376 || x == 787592 || x == 792200 || x == 923272 || x == 800392 || x == 931464 || x == 964232 || x == 3061384 || x == 964296 || x == 34518728 || x == 51295944 || x == 118404808 || x == 252622536 || x == 269366920 || x == 269399752 || x == 17708680 || x == 17741512 || x == 286176968 || x == 787584 || x == 394368 || x == 537134208 || x == 1074005120 || x == 17040512 || x == 33817728 || x == 128 || x == 129 || x == 130 || x == 131 || x == 160 || x == 163 || x == 192 || x == 224 || x == 640 || x == 672 || x == 1152 || x == 1155 || x == 2176 || x == 3200 || x == 5248 || x == 7296 || x == 11392 || x == 27776 || x == 44160 || x == 3264 || x == 396480 || x == 263296 || x == 134272 || x == 396416 || x == 265344 || x == 306304) ? (int)x : -1; }();
		int use1 = sel1;
#ifdef VERUS_PERCORE
		/* Cortex-A53: one lane through the lane code with fold (1152) instead of the plain loop. S8, one
		 * thread, simpleperf 2026-11-11: 55.4 -> 48.1 mispredicts, 2376 -> 2135 instructions, 3322 -> 3076
		 * cycles per hash, 506.5 -> 547.1 kH/s (+8.0%, two runs each; s128 without fold: 502). The A55 has its
		 * own value below; other in-order cores (A510 ...) are not measured and keep the plain loop. */
		if (sel1 == -1) { int cpu = sched_getcpu(); if (cpu >= 0 && cpu < 1024 && g_impl[cpu] == 0x41 && g_part[cpu] == 0xd03) use1 = (v23 && verus_m2_phone()) ? 252622536 : 263296;
			/* Cortex-A55: one lane with lean + 16-bit journal + batched restore (396416). S9 / S10, one thread
			 * (2026-11-13): plain loop 536.9 / 593.5 kH/s -> 396416 574.0 / 633.5 (+6.9% / +6.7%); 1152 +5.4%,
			 * 263296 +6.3%. Sustained all-core on the S9: 6.068 -> 6.212 MH/s (A55 only). */
			if (cpu >= 0 && cpu < 1024 && g_impl[cpu] == 0x41 && g_part[cpu] == 0xd05) use1 = 396416; }
		/* 263296 = 1152 + batched key restore (bit 18: four rounds per step, loads before stores). S8 A53, one
		 * thread, two runs each (2026-11-12): 1152 540.9 / 541.8 kH/s, 263296 542.0 / 543.9. Lean on the A53,
		 * split: 3200 526, + 16-bit journal 535-539, + batched restore 533, both 540 = the fold level, with
		 * 100 fewer instructions per hash; nothing beats 1152 + batch by more than noise.
		 * Galaxy S8 A53 in VerusHash 2.3: 252622536 = 263296 + the 2.3 rows in registers (bit 3), the preload in the
		 * chain bodies (9), the next round's keys loaded before each case jump (12), the constant key mask (19), the
		 * AES round keys first (13), case 0x18's remainder one step later (15), the chains' first key word from the
		 * preload (6), the eight-per-batch key restore (17), and a round end in a fixed order (25) that also sets the
		 * round constant (26) and hands the key positions and row offset to the bodies (27), all with clang's
		 * Cortex-A55 schedule (24, piece 7). One S8, CPU3, one thread, 4 runs each (2026-12-26): 3,677 -> 3,146 cycles
		 * per hash (-14.4%), each step measured against the form before it. Other phones' A53s are not measured and
		 * keep 263296, as does 2.2 (the rows in registers are a 2.3-only form). */
#endif
		if (use1 >= 0) {
			{ static __thread int logged1 = 0; if (!logged1) { logged1 = 1; applog(LOG_INFO, "Verus thread %d on cpu %d: single-nonce lane code, SEL %d%s", thr_id, sched_getcpu(), use1, use1 >= 1024 ? " (fold)" : ""); } }
			struct verus_scan_ctx c = { work, thr_id, max_nonce, hashes_done, nonce_buf, nonceSpace, full_data, sol_data,
				Htarg, vhash, data_key, fixrand, fixrandex, data_key_prand, data_key_prandex, blockhash_half, tv_start, pristine_key, v23 };
			struct verus_keypick *kpk = verus_keypick_get(thr_id, v23 && (use1 & VERUS_DEFER));   /* NULL = off: the keys stay on the stack */
			if (kpk) verus_keypick_begin(kpk, &c, data_key, pristine_key);
one_again:
			if (v23) {
				/* VerusHash 2.3: the A53 / A55 defaults have a 2.3 form; other VERUS_SEL1 values run SEL 128 */
				switch (use1) {
				case 396416: verus_scan_lanes<396416 | VERUS_V23, 1>(&c); break;
				case 263296: verus_scan_lanes<263296 | VERUS_V23, 1>(&c); break;
				case 787584: verus_scan_lanes<787584 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + two-instruction fold index */
				case 394368: verus_scan_lanes<394368 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + key restore eight rounds per step (b16, SEL bit 17) */
				case 263552: verus_scan_lanes<263552 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + restore inside the next nonce's clhash (defer, SEL bit 8) */
				case 394624: verus_scan_lanes<394624 | VERUS_V23, 1>(&c); break;   /* testing aid: the same, its loads and stores in front of each round (SEL bit 17) */
				case 263304: verus_scan_lanes<263304 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + the 2.3 rows in registers (SEL bit 3) */
				case 263808: verus_scan_lanes<263808 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + preload (SEL bit 9), chains included */
				case 263816: verus_scan_lanes<263816 | VERUS_V23, 1>(&c); break;   /* testing aid: 263304 + preload in the chains only */
				case 267912: verus_scan_lanes<267912 | VERUS_V23, 1>(&c); break;   /* testing aid: 263816 + the next round's keys loaded in front of its jump (SEL bit 12) */
				case 394376: verus_scan_lanes<394376 | VERUS_V23, 1>(&c); break;   /* testing aid: 263304 + the b8 key restore (SEL bit 17), the same clhash */
				case 787592: verus_scan_lanes<787592 | VERUS_V23, 1>(&c); break;   /* testing aid: 263304 with the key mask as the constant 511 (SEL bit 19) */
				case 792200: verus_scan_lanes<792200 | VERUS_V23, 1>(&c); break;   /* testing aid: 263304 + chain preload + keys before the jump + constant key mask */
				case 923272: verus_scan_lanes<923272 | VERUS_V23, 1>(&c); break;   /* testing aid: 792200 + the b8 key restore */
				case 800392: verus_scan_lanes<800392 | VERUS_V23, 1>(&c); break;   /* testing aid: 792200 + the AES round keys loaded first (SEL bit 13) */
				case 931464: verus_scan_lanes<931464 | VERUS_V23, 1>(&c); break;   /* testing aid: 923272 + the AES round keys loaded first (SEL bit 13) */
				case 964232: verus_scan_lanes<964232 | VERUS_V23, 1>(&c); break;   /* testing aid: 931464 + case 0x18's remainder one step later (SEL bit 15) */
				case 3061384: verus_scan_lanes<3061384 | VERUS_V23, 1>(&c); break;   /* testing aid: 964232 with the 0x18 dividends from integer loads (SEL bit 21) */
				case 964296: verus_scan_lanes<964296 | VERUS_V23, 1>(&c); break;   /* testing aid: 964232 + the chains' first key word from the preload (SEL bit 6) */
				case 34518728: verus_scan_lanes<34518728 | VERUS_V23, 1>(&c); break;   /* testing aid: 964296 + the round end in a fixed order (SEL bit 25) */
				case 51295944: verus_scan_lanes<51295944 | VERUS_V23, 1>(&c); break;   /* testing aid: 34518728 with the Cortex-A55-tuned rounds (SEL bit 24) */
				case 118404808: verus_scan_lanes<118404808 | VERUS_V23, 1>(&c); break;   /* testing aid: 51295944 + the round constant set by the round end (SEL bit 26) */
				case 252622536: verus_scan_lanes<252622536 | VERUS_V23, 1>(&c); break;   /* testing aid: 118404808 + the key positions and row offset from the round end (SEL bit 27) */
				case 269366920: verus_scan_lanes<269366920 | VERUS_V23, 1>(&c); break;   /* testing aid: 931464 + the early 2.3 step masks (SEL bit 28) */
				case 269399752: verus_scan_lanes<269399752 | VERUS_V23, 1>(&c); break;   /* testing aid: 964296 + the early 2.3 step masks (SEL bit 28) */
				case 17708680: verus_scan_lanes<17708680 | VERUS_V23, 1>(&c); break;   /* testing aid: 931464 with the Cortex-A55-tuned rounds (SEL bit 24) */
				case 17741512: verus_scan_lanes<17741512 | VERUS_V23, 1>(&c); break;   /* testing aid: 964296 with the Cortex-A55-tuned rounds (SEL bit 24) */
				case 286176968: verus_scan_lanes<286176968 | VERUS_V23, 1>(&c); break;   /* testing aid: 269399752 with the Cortex-A55-tuned rounds (SEL bit 24) */
#ifdef VERUS_ALL_VARIANTS
				case 256816840: verus_scan_lanes<256816840 | VERUS_V23, 1>(&c); break;   /* testing aid: 252622536 + the case-table index in one instruction (SEL bit 22), lost */
				case 328832: verus_scan_lanes<328832 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + 32-bit journal (SEL bit 16) */
				case 459904: verus_scan_lanes<459904 | VERUS_V23, 1>(&c); break;   /* testing aid: the same, restore with the index shifted first (bit 17) */
#endif
				case 17040512: verus_scan_lanes<17040512 | VERUS_V23, 1>(&c); break;
				case 33817728: verus_scan_lanes<33817728 | VERUS_V23, 1>(&c); break;
				case 537134208: verus_scan_lanes<537134208 | VERUS_V23, 1>(&c); break;
				case 1074005120: verus_scan_lanes<1074005120 | VERUS_V23, 1>(&c); break;   /* testing aid: 263296 + PACKBUF (SEL bit 30) */   /* testing aid: 263296 + 2.3 round constant in a NEON register (SEL bit 29) */   /* testing aid: 263296 + case 0x18 reciprocal (SEL bit 25) */   /* testing aid: 263296 + AES row table (SEL bit 24) */
				default:     verus_scan_lanes<128 | VERUS_V23, 1>(&c); break;
				}
				goto one_done;
			}
			switch (use1) {
#ifdef VERUS_ALL_VARIANTS
			case 306304: verus_scan_lanes<306304, 1>(&c); break;
			case 265344: verus_scan_lanes<265344, 1>(&c); break;
#endif
			case 396416: verus_scan_lanes<396416, 1>(&c); break;
#ifdef VERUS_ALL_VARIANTS
			case 134272: verus_scan_lanes<134272, 1>(&c); break;
#endif
			case 263296: verus_scan_lanes<263296, 1>(&c); break;
#ifdef VERUS_ALL_VARIANTS
			case 3264: verus_scan_lanes<3264, 1>(&c); break;
			case 396480: verus_scan_lanes<396480, 1>(&c); break;
			case 44160: verus_scan_lanes<44160, 1>(&c); break;
			case 27776: verus_scan_lanes<27776, 1>(&c); break;
			case 11392: verus_scan_lanes<11392, 1>(&c); break;
			case 7296: verus_scan_lanes<7296, 1>(&c); break;
			case 5248: verus_scan_lanes<5248, 1>(&c); break;
			case 3200: verus_scan_lanes<3200, 1>(&c); break;
			case 2176: verus_scan_lanes<2176, 1>(&c); break;
			case 1152: verus_scan_lanes<1152, 1>(&c); break;
			case 1155: verus_scan_lanes<1155, 1>(&c); break;
			case 129: verus_scan_lanes<129, 1>(&c); break;
			case 130: verus_scan_lanes<130, 1>(&c); break;
			case 131: verus_scan_lanes<131, 1>(&c); break;
			case 160: verus_scan_lanes<160, 1>(&c); break;
			case 163: verus_scan_lanes<163, 1>(&c); break;
			case 192: verus_scan_lanes<192, 1>(&c); break;
			case 224: verus_scan_lanes<224, 1>(&c); break;
			case 640: verus_scan_lanes<640, 1>(&c); break;
			case 672: verus_scan_lanes<672, 1>(&c); break;
#endif
			default:  verus_scan_lanes<128, 1>(&c); break;
			}
one_done:
			if (kpk && verus_keypick_next(kpk, &c, data_key, pristine_key)) goto one_again;
			goto out;
		}
	}
#endif
#endif
	do {

		*hashes_done = nonce_buf + throughput;
				((uint32_t *)(&nonceSpace[11]))[0] = nonce_buf;

		((uint32_t *)(&nonceSpace[11]))[0] = nonce_buf;

#ifdef VERUS_PRISTINE
		Verus2hash_pristine((unsigned char *)vhash, (unsigned char *)blockhash_half, nonceSpace, data_key,
				pristine_key, fixrand, fixrandex, clfn);
#else
		Verus2hash((unsigned char *)vhash, (unsigned char *)blockhash_half, nonceSpace, data_key,
				&gpuinit, fixrand, fixrandex , data_key_prand, data_key_prandex, v23 ? 9 : 4);
#endif

		if (  vhash[7] <= Htarg )
		{
			uint32_t full[8];
			int ok = verus_full_check(full, blockhash_half, nonceSpace, data_key, work->target, vhash[7], v23);
			if (ok == 0 && !opt_submit_low) {   /* top word passed, full hash above the target: the pool would reject it */
				gpulog(LOG_INFO, thr_id, "share above the pool target, not sent (%lu so far)",
					__sync_add_and_fetch(&verus_not_sent, 1));
				goto next_nonce;
			}
			if (ok >= 0) memcpy(vhash, full, sizeof(full));
			work->valid_nonces++;
			memcpy(work->data, full_data, 140);
			int nonce = work->valid_nonces - 1;
			memcpy(work->extra, sol_data, 1347);
			memcpy(work->extra + 1332, nonceSpace, 15);  //copy in the valid nonce 15 bytes to the solution part
			bn_store_hash_target_ratio(vhash, work->target, work, nonce);

			work->nonces[work->valid_nonces - 1] = ((uint32_t*)full_data)[NONCE_OFT];
			//pdata[NONCE_OFT] = endiandata[NONCE_OFT] + 1;
			goto out;
		}

		//}
next_nonce:
		if ( __builtin_expect ( (uint64_t)throughput + (uint64_t)nonce_buf >= (uint64_t)max_nonce, 0) ) {

			break;
		}
		nonce_buf += throughput;

		/* Benchmark mode only. There are no pool jobs, so nothing ever sets work_restart, and the range
		 * test above compares this counter (which starts at 0) with the miner thread's absolute max_nonce,
		 * which includes a random start offset of up to ~4 billion. One scan call could therefore run for
		 * minutes to hours and --benchmark / --time-limit would never report. Bound each call to about
		 * one second instead, so the hashrate is measured and the time limit is honoured. */
		if (opt_benchmark && (nonce_buf & 0x3FF) == 0) {
			gettimeofday(&tv_now, NULL);
			if ((int64_t)(tv_now.tv_sec - tv_start.tv_sec) * 1000000 + (tv_now.tv_usec - tv_start.tv_usec) >= 1000000)
				break;
		}

	} while (!work_restart[thr_id].restart);


out:
	gettimeofday(&tv_end, NULL);

	pdata[NONCE_OFT] = ((uint32_t*)full_data)[NONCE_OFT] + 1;
	//free(data_key);

	return work->valid_nonces;
}

// cleanup
void free_verushash(int thr_id)
{
	if (!init[thr_id])
		return;



	init[thr_id] = false;
}
