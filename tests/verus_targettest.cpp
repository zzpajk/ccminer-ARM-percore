/* targettest: mining.set_target -> work->target, old rebuilt target vs the pool's exact one (VERUS_EXACT_TARGET).
 * Build: c++ -std=gnu++11 -I. -DHAVE_CONFIG_H tests/verus_targettest.cpp equi/equi-stratum.cpp -ljansson -lpthread
 * Run:   ./targettest [count]   (prints how many rebuilt targets equal / are stricter / looser than the pool's;
 *        PASS when every exact target matches the pool hex and every pool hex round-trips) */
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <miner.h>

/* stubs for what equi-stratum.cpp links against */
bool opt_debug = false, opt_protocol = false;
struct stratum_ctx stratum;
pthread_mutex_t stratum_work_lock = PTHREAD_MUTEX_INITIALIZER;
static bool verbose = false;
void applog(int prio, const char *fmt, ...)
{
	if (!verbose) return;
	va_list ap; va_start(ap, fmt); vprintf(fmt, ap); va_end(ap); printf("\n");
}
bool hex2bin(void *output, const char *hexstr, size_t len)
{
	unsigned char *p = (unsigned char *)output;
	while (*hexstr && len) {
		unsigned int v;
		if (!hexstr[1] || sscanf(hexstr, "%2x", &v) != 1) return false;
		*p++ = (unsigned char)v; hexstr += 2; len--;
	}
	return len == 0;
}
void cbin2hex(char *out, const char *in, size_t len) { for (size_t i = 0; i < len; i++) sprintf(out + 2*i, "%02x", (unsigned char)in[i]); }
char *bin2hex(const unsigned char *in, size_t len) { char *s = (char *)malloc(2*len + 1); cbin2hex(s, (const char *)in, len); return s; }
void bn_store_hash_target_ratio(uint32_t*, uint32_t*, struct work*, int) {}
bool stratum_send_line(struct stratum_ctx *, char *) { return true; }

void diff_to_target_equi(uint32_t *target, double diff);

static void set_target(const char *hex)
{
	json_t *p = json_array(); json_array_append_new(p, json_string(hex));
	equi_stratum_set_target(&stratum, p); json_decref(p);
	/* the notify step that moves next_target into the job (equi_stratum_notify does exactly this under the lock) */
	stratum.job.diff = stratum.next_diff;
	stratum.job.has_target = stratum.has_next_target;
	if (stratum.has_next_target) memcpy(stratum.job.target, stratum.next_target, 32);
}

static int cmp(const uint32_t *a, const uint32_t *b)
{
	for (int i = 7; i >= 0; i--) if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
	return 0;
}

static uint64_t rng = 0x9e3779b97f4a7c15ULL;
static unsigned rnd8(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return (unsigned)(rng >> 24) & 0xff; }

int main(int argc, char **argv)
{
	int n = argc > 1 ? atoi(argv[1]) : 4096;
	verbose = getenv("TT_VERBOSE") != NULL;
	setenv("VERUS_EXACT_TARGET", "1", 1);
	int same = 0, stricter = 0, looser = 0, bad = 0;
	double worst_drop = 0.;
	for (int t = 0; t < n + 1; t++) {
		unsigned char be[32];
		if (t == n) {   /* the reviewer's example: 000000001dffff.. */
			memset(be, 0xff, 32); memset(be, 0, 4); be[4] = 0x1d;
		} else {        /* 2..6 zero bytes, then a random mantissa; half the targets end in all-f like pool targets */
			int z = 2 + (int)(rnd8() % 5);
			for (int i = 0; i < 32; i++) be[i] = i < z ? 0 : (unsigned char)rnd8();
			if (!be[z]) be[z] = 1;
			if (t & 1) for (int i = z + 3; i < 32; i++) be[i] = 0xff;
		}
		char hex[65]; cbin2hex(hex, (const char *)be, 32);
		set_target(hex);

		struct work w; memset(&w, 0, sizeof(w));
		equi_work_set_target(&w, stratum.job.diff, &stratum.job, false);
		uint32_t pool[8]; unsigned char *pl = (unsigned char *)pool;
		for (int i = 0; i < 32; i++) pl[31 - i] = be[i];
		if (!stratum.job.has_target || cmp(w.target, pool)) { bad++; printf("exact target mismatch for %s\n", hex); }

		struct work s; memset(&s, 0, sizeof(s));
		equi_work_set_target(&s, stratum.job.diff, &stratum.job, true);   /* scaled by -f/-m: the rebuilt target */
		uint32_t reb[8]; diff_to_target_equi(reb, stratum.job.diff);
		if (cmp(s.target, reb)) { bad++; printf("scaled path does not use the rebuilt target for %s\n", hex); }
		int c = cmp(reb, pool);
		if (!c) same++; else if (c < 0) stricter++; else looser++;
		double tp = (double)pool[7] * 4294967296.0 + pool[6], tr = (double)reb[7] * 4294967296.0 + reb[6];
		if (c < 0 && (tp - tr) / tp > worst_drop) worst_drop = (tp - tr) / tp;
		if (t == n) printf("example %.16s..: rebuilt %08x%08x.. drops %.2f%% of qualifying hashes\n", hex, reb[7], reb[6], (tp - tr) * 100. / tp);
	}
	printf("targettest: %d targets, rebuilt target equal %d, stricter %d, looser %d, worst drop %.2f%%\n",
		n + 1, same, stricter, looser, worst_drop * 100.);
	printf("targettest exact: %s\n", bad ? "FAIL" : "PASS");
	return bad ? 1 : 0;
}
