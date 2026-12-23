/* l1geom CPU...: measures the L1 data cache of a core: ways, bytes per way, and whether the PHYSICAL or the VIRTUAL page
 * number picks the set. Old Android kernels do not list the cache in sysfs, and an A55 may have 16, 32 or 64 KB.
 * tools/phone-perf.sh mode "geom" builds and runs it as root (page numbers from /proc/self/pagemap, own counters).
 *
 * Every test walks a ring of cache lines in random order (each load gives the next address) and counts L1 data refills
 * per load. All lines sit at the same offset of different 4 KB pages, so only page-number bits can separate their sets:
 *   ways: k pages with equal low page-number bits (physical and virtual) share one set. Refills start at k = ways + 1.
 *   bits: W such pages plus W pages that differ in one low bit. No refills = that bit picks the set (another set is
 *         used), refills = it does not. Bytes per way = 4 KB << (number of bits that do).
 *   size: all lines of N consecutive KB, a plain check of the result.
 * Without counters the time per load still shows the steps. 64-byte lines are assumed. Not part of the miner. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

enum { NPG = 4096, PG = 4096, LOADS = 200000, TRIALS = 5, MAXRING = 4096 };
static unsigned char *buf; static uint64_t pfn[NPG]; static int fd = -1; static unsigned seed = 12345;

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e9 + t.tv_nsec; }
static uint64_t refills(void) { uint64_t v = 0; if (fd < 0 || read(fd, &v, 8) != 8) return 0; return v; }
static void *walk(void *p, long n) { while (n--) p = *(void *volatile *)p; return p; }

/* ring of n lines, random order -> refills and ns per load */
static void ring(void **line, int n, double *miss, double *ns)
{
	for (int i = n - 1; i > 0; i--) { int j = rand_r(&seed) % (i + 1); void *t = line[i]; line[i] = line[j]; line[j] = t; }
	for (int i = 0; i < n; i++) *(void **)line[i] = line[(i + 1) % n];
	void *volatile p = walk(line[0], 20000 + 4L * n);
	const uint64_t r0 = refills(); const double t0 = now();
	p = walk(p, LOADS);
	*ns += (now() - t0) / LOADS / TRIALS; *miss += (double)(refills() - r0) / LOADS / TRIALS;
}
/* add n pages with the given low physical (p) and virtual (v) page-number bits, from a random start; returns the new count */
static int pick(void **line, int have, int n, int p, int v, int off)
{
	const int s = rand_r(&seed) % NPG;
	for (int i = 0; i < NPG && n; i++) {
		const int g = (s + i) % NPG; unsigned char *a = buf + (size_t)g * PG;
		if ((int)(pfn[g] & 7) != p || (int)((uintptr_t)a / PG & 7) != v) continue;
		line[have++] = a + off; n--;
	}
	return n ? -1 : have;
}

int main(int argc, char **argv)
{
	buf = mmap(NULL, (size_t)NPG * PG, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (buf == MAP_FAILED) { perror("mmap"); return 1; }
#ifdef MADV_NOHUGEPAGE
	madvise(buf, (size_t)NPG * PG, MADV_NOHUGEPAGE);
#endif
	/* first touch in random order: otherwise runs of pages get consecutive frames and the two kinds of bits move together */
	static int ord[NPG]; for (int i = 0; i < NPG; i++) ord[i] = i;
	for (int i = NPG - 1; i > 0; i--) { const int j = rand_r(&seed) % (i + 1), t = ord[i]; ord[i] = ord[j]; ord[j] = t; }
	for (int i = 0; i < NPG; i++) buf[(size_t)ord[i] * PG] = 1;
	mlock(buf, (size_t)NPG * PG);
	const int pm = open("/proc/self/pagemap", O_RDONLY); int bad = 0;
	for (int i = 0; i < NPG; i++) {
		uint64_t v = 0; if (pm < 0 || pread(pm, &v, 8, (off_t)((uintptr_t)buf / PG + i) * 8) != 8 || !(v >> 63 & 1) || !(v & ((1ull << 55) - 1))) bad++;
		pfn[i] = v & ((1ull << 55) - 1);
	}
	if (bad) { printf("GEOM no physical page numbers for %d of %d pages (needs root)\n", bad, NPG); return 1; }
	static void *line[MAXRING];
	for (int a = 1; a < argc; a++) {
		const int cpu = atoi(argv[a]); cpu_set_t cs; CPU_ZERO(&cs); CPU_SET(cpu, &cs);
		if (sched_setaffinity(0, sizeof(cs), &cs)) { printf("GEOM cpu%d: %s\n", cpu, strerror(errno)); continue; }
		usleep(20000); if (fd >= 0) close(fd);
		struct perf_event_attr e; memset(&e, 0, sizeof(e)); e.size = sizeof(e); e.type = PERF_TYPE_RAW; e.config = 0x03;   /* ARMv8 L1D_CACHE_REFILL */
#ifndef __aarch64__
		e.type = PERF_TYPE_HW_CACHE; e.config = PERF_COUNT_HW_CACHE_L1D | PERF_COUNT_HW_CACHE_RESULT_MISS << 16;
#endif
		e.exclude_kernel = 1; e.exclude_hv = 1;
		fd = (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
		printf("GEOM cpu%d: counter %s\n", cpu, fd < 0 ? strerror(errno) : "ok");
		int ways = 0; double m, ns, base = 0;
		for (int k = 1; k <= 20; k++) {
			m = ns = 0; int ok = 1;
			for (int t = 0; t < TRIALS && ok; t++) { ok = pick(line, 0, k, t, (t * 3) & 7, 1024 + 512 * t) == k; if (ok) ring(line, k, &m, &ns); }
			if (!ok) { printf("GEOM cpu%d ways: not enough pages for %d\n", cpu, k); break; }
			if (k == 1) base = ns;
			printf("GEOM cpu%d ways: %2d lines in one set: %.3f refills, %.2f ns per load\n", cpu, k, m, ns);
			if (!ways && (fd >= 0 ? m > 0.05 : ns > 2 * base)) ways = k - 1;
		}
		if (!ways) { printf("GEOM cpu%d: no step up to 20 lines\n", cpu); continue; }
		int bits[2] = { 0, 0 };
		for (int virt = 0; virt < 2; virt++) for (int b = 0; b < 3; b++) {
			m = ns = 0; int ok = 1;
			for (int t = 0; t < TRIALS && ok; t++) {
				const int p = t, v = (t * 3) & 7, off = 1024 + 512 * t;
				ok = pick(line, 0, ways, p, v, off) == ways && pick(line, ways, ways, virt ? p : p ^ 1 << b, virt ? v ^ 1 << b : v, off) == 2 * ways;
				if (ok) ring(line, 2 * ways, &m, &ns);
			}
			const int sel = ok && (fd >= 0 ? m <= 0.05 : ns <= 2 * base); bits[virt] += sel;
			printf("GEOM cpu%d bits: %d + %d lines, %s page-number bit %d differs: %.3f refills, %.2f ns per load -> %s\n", cpu, ways, ways,
				virt ? "virtual " : "physical", b, m, ns, !ok ? "not enough pages" : sel ? "picks the set" : "does not pick the set");
		}
		for (int kb = 8; kb <= 128; kb += kb < 32 ? 8 : kb < 64 ? 16 : 32) {
			m = ns = 0;
			for (int t = 0; t < TRIALS; t++) {
				const int g = rand_r(&seed) % (NPG - kb / 4), n = kb * 16;
				for (int i = 0; i < n; i++) line[i] = buf + (size_t)g * PG + (size_t)i * 64;
				ring(line, n, &m, &ns);
			}
			printf("GEOM cpu%d size: %3d KB: %.3f refills, %.2f ns per load\n", cpu, kb, m, ns);
		}
		const int nb = bits[0] > bits[1] ? bits[0] : bits[1];
		printf("GEOM cpu%d RESULT: L1D %d KB, %d ways of %d KB, set picked by %d physical and %d virtual page-number bit(s)\n", cpu, ways * (4 << nb), ways, 4 << nb, bits[0], bits[1]);
	}
	return 0;
}
