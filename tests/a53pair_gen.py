#!/usr/bin/env python3
"""Writes tests/a53pair.c, the Cortex-A53 two-lane interleave micro-test (S8 A53 pass, 2026-12-26):

    python3 tests/a53pair_gen.py > tests/a53pair.c

Question: the S8's in-order A53 runs our one-lane 2.3 clhash at about 0.7 instructions per cycle, because each round
waits on the one before it. Would two nonces whose rounds are interleaved in one instruction stream (a "fused pair"
dispatch for the A53) fill those waits? llvm-mca with clang's A55 model says 22-27% fewer cycles per nonce-round.
This test measures it on the phone with the miner's own round code: two round bodies of the rows-in-registers form
with the A55 schedule (clang 21.1.8, the phone's flags, the form 252622536), copied below as compiled, with their
round end (the 2.3 step, the next selector, the key loads and the jump-table load; only the jump itself is left out).
Lane B is the same code with other registers and its own key. Variants, per round body:
  one   lane A alone, 32 rounds per pass
  seq   lane A's round, then lane B's round (no interleave)
  int   lane A and lane B one instruction (or fused AESE+AESMC pair) at a time
  rot   the same with lane B half a round out of step (its second half of one round beside lane A's first half)
The case jump is not in the loop (all rounds run the same body), so the jump mispredict a fused dispatch would also
save (one jump per round pair instead of two, ~7-10 cycles each) comes on top of what this test shows."""

import json, re, sys

# the two bodies (lane A registers), from verus_rr_clhash<236500680> of piece 7 with the A55 schedule (build 98fb4ac)
SHORT = """eor v22.16b, v2.16b, v19.16b
cmp x1, x0
dup v23.2d, v22.d[0]
strh w1, [x10, x8, lsl #1]
eor v24.16b, v3.16b, v21.16b
strh w0, [x11, x8, lsl #1]
pmull2 v22.1q, v22.2d, v23.2d
dup v23.2d, v24.d[0]
pmull2 v23.1q, v24.2d, v23.2d
eor v20.16b, v20.16b, v22.16b
sqrdmulh v22.8h, v20.8h, v19.8h
eor v20.16b, v20.16b, v23.16b
sqrdmulh v23.8h, v20.8h, v21.8h
eor v19.16b, v19.16b, v22.16b
str q19, [x9, x1, lsl #4]
eor v19.16b, v19.16b, v6.16b
eor v21.16b, v21.16b, v23.16b
str q21, [x9, x0, lsl #4]
eor v19.16b, v21.16b, v19.16b
dup v21.2d, v19.d[0]
cmp x8, #0x1f
pmull2 v19.1q, v19.2d, v21.2d
eor v19.16b, v18.16b, v19.16b
eor v21.16b, v19.16b, v7.16b
dup v22.2d, v21.d[0]
eor v19.16b, v20.16b, v19.16b
pmull2 v21.1q, v21.2d, v22.2d
eor v20.16b, v19.16b, v21.16b
TAIL"""
AES = """add x2, x9, x1, lsl #4
cmp x1, x0
movi v22.2d, #0000000000000000
strh w1, [x10, x8, lsl #1]
mov v26.16b, v3.16b
strh w0, [x11, x8, lsl #1]
ldp q25, q23, [x2, #0x10]
mov v24.16b, v2.16b
aese v24.16b, v22.16b
aesmc v24.16b, v24.16b
ldp q27, q28, [x2, #0x30]
aese v26.16b, v22.16b
aesmc v26.16b, v26.16b
aese v24.16b, v25.16b
aesmc v24.16b, v24.16b
ldp q29, q25, [x2, #0x50]
aese v26.16b, v21.16b
aesmc v26.16b, v26.16b
eor v24.16b, v27.16b, v24.16b
eor v23.16b, v23.16b, v26.16b
zip1 v26.4s, v23.4s, v24.4s
zip2 v23.4s, v23.4s, v24.4s
ldp q24, q27, [x2, #0x70]
aese v26.16b, v22.16b
aesmc v26.16b, v26.16b
aese v23.16b, v22.16b
aesmc v23.16b, v23.16b
aese v26.16b, v28.16b
aesmc v26.16b, v26.16b
aese v23.16b, v29.16b
aesmc v23.16b, v23.16b
eor v25.16b, v25.16b, v26.16b
eor v23.16b, v24.16b, v23.16b
zip1 v26.4s, v25.4s, v23.4s
zip2 v23.4s, v25.4s, v23.4s
ldr q25, [x2, #0x90]
ldp q28, q24, [x2, #0xa0]
aese v26.16b, v22.16b
aesmc v26.16b, v26.16b
aese v23.16b, v22.16b
aesmc v23.16b, v23.16b
aese v26.16b, v27.16b
aesmc v26.16b, v26.16b
aese v23.16b, v25.16b
aesmc v23.16b, v23.16b
eor v22.16b, v24.16b, v23.16b
eor v23.16b, v28.16b, v26.16b
zip2 v24.4s, v23.4s, v22.4s
zip1 v22.4s, v23.4s, v22.4s
eor v22.16b, v22.16b, v24.16b
eor v20.16b, v20.16b, v22.16b
sqrdmulh v22.8h, v20.8h, v21.8h
eor v21.16b, v21.16b, v22.16b
str q21, [x9, x0, lsl #4]
str q19, [x2]
eor v19.16b, v19.16b, v4.16b
eor v19.16b, v21.16b, v19.16b
dup v21.2d, v19.d[0]
cmp x8, #0x1f
pmull2 v19.1q, v19.2d, v21.2d
eor v19.16b, v18.16b, v19.16b
eor v21.16b, v19.16b, v5.16b
dup v22.2d, v21.d[0]
eor v19.16b, v20.16b, v19.16b
pmull2 v21.1q, v21.2d, v22.2d
eor v20.16b, v19.16b, v21.16b
TAIL"""
# the round end of the form (verus_rr_tail with the round constant and the key positions), the jump left out
TAIL = """fmov x2, d20
add x6, x8, #0x2
add x8, x8, #0x1
lsr x4, x2, #56
ubfx x1, x2, #5, #9
ubfx x0, x2, #32, #9
mov v18.d[0], x6
bfxil x4, x2, #0, #5
ubfiz x3, x2, #6, #2
ldr q21, [x9, x1, lsl #4]
ldr x7, [x12, x4, lsl #3]
ldr q19, [x9, x0, lsl #4]"""

XB = {0: 13, 1: 14, 2: 15, 3: 16, 4: 17, 6: 19, 7: 20, 8: 21, 9: 22, 10: 23, 11: 24, 12: 25}
VB = {"short": {2: 8, 3: 9, 6: 10, 7: 11, 18: 25, 19: 26, 20: 27, 21: 28, 22: 29, 23: 30, 24: 31},
      "aes": {2: 6, 3: 7, 4: 8, 5: 9, 18: 10, 19: 11, 20: 12, 21: 13, 22: 14, 23: 15, 24: 16, 25: 17, 26: 0, 27: 1,
              28: 30, 29: 31}}
# per body: the registers each lane needs set up: rows (4), round constant, acc, the two keys (and their positions)
SETUP = {"short": dict(rows=[2, 3, 6, 7], rc=18, acc=20, ky=19, kx=21),
         "aes": dict(rows=[2, 3, 4, 5], rc=18, acc=20, ky=19, kx=21)}


def body(kind):
    return [x for x in (SHORT if kind == "short" else AES).replace("TAIL", TAIL).split("\n")]


def lane_b(lines, kind):
    vm = VB[kind]

    def rv(m): return m.group(1) + str(vm.get(int(m.group(2)), int(m.group(2))))

    def rx(m): return m.group(1) + str(XB.get(int(m.group(2)), int(m.group(2))))
    out = []
    for x in lines:
        x = re.sub(r"\b([vqd])(\d+)\b", rv, x)
        out.append(re.sub(r"\b([xw])(\d+)\b", rx, x))
    return out


def slots(lines):
    """an AESE and the AESMC after it stay together (the A53 fuses the pair)"""
    s = []
    for x in lines:
        if x.startswith("aesmc") and s and s[-1][-1].startswith("aese"):
            s[-1].append(x)
        else:
            s.append([x])
    return s


def interleave(a, b, rot=False):
    sa, sb, out = slots(a), slots(b), []
    if rot: sb = sb[len(sb) // 2:] + sb[:len(sb) // 2]   # lane B half a round out of step with lane A
    for i in range(max(len(sa), len(sb))):
        if i < len(sa): out += sa[i]
        if i < len(sb): out += sb[i]
    return out


def setup(kind, lanes):
    """registers from the context (x27): key / journal / table pointers, rows, round constant, acc, first keys"""
    st = SETUP[kind]
    out = ["ldr x9, [x27, #0]", "ldr x10, [x27, #8]", "ldr x11, [x27, #16]", "ldr x12, [x27, #24]",
           "ldr x28, [x27, #56]"]
    for k, r in enumerate(st["rows"]):
        out.append(f"ldr q{r}, [x28, #{16 * k}]")
    out += [f"ldr q{st['rc']}, [x28, #64]", f"ldr q{st['acc']}, [x28, #80]", "mov x1, #0", "mov x0, #1", "mov x2, x9",
            f"ldr q{st['kx']}, [x9]", f"ldr q{st['ky']}, [x9, #16]"]
    if lanes == 2:
        vm = VB[kind]
        out += ["ldr x22, [x27, #32]", "ldr x23, [x27, #40]", "ldr x24, [x27, #48]", "mov x25, x12"]
        for k, r in enumerate(st["rows"]):
            out.append(f"ldr q{vm[r]}, [x28, #{16 * k + 128}]")
        out += [f"ldr q{vm[st['rc']]}, [x28, #64]", f"ldr q{vm[st['acc']]}, [x28, #96]", "mov x14, #0", "mov x13, #1",
                "mov x15, x22",   # lane B half a round out of step starts with the second half, which reads its prand address
                f"ldr q{vm[st['kx']]}, [x22]", f"ldr q{vm[st['ky']]}, [x22, #16]"]
    return out


def func(name, kind, mode):
    """mode: empty, one, seq, int. One pass = 32 rounds of each lane (one simulated hash per lane)."""
    if mode == "empty":
        rnd = []
    else:
        a = body(kind)
        if mode == "one": rnd = a
        elif mode == "seq": rnd = a + lane_b(a, kind)
        else: rnd = interleave(a, lane_b(a, kind), mode == "rot")
    lanes = 2 if mode in ("seq", "int", "rot") else 1
    asm = [".arch_extension crypto"] + setup(kind, lanes) + ["ldr x28, [x27, #64]", "1:", "mov x8, #0", "mov x21, #0", "mov x26, #32", "2:"]
    asm += rnd + ["subs x26, x26, #1", "b.ne 2b", "subs x28, x28, #1", "b.ne 1b"]
    s = "\\n\\t".join(asm)
    clob = ", ".join(f'"x{r}"' for r in list(range(0, 18)) + list(range(19, 27)) + [28]) + ", " + \
        ", ".join(f'"v{r}"' for r in range(32)) + ', "cc", "memory"'
    return f"""static void {name}(struct ctx *c)
{{
	register struct ctx *cr __asm__("x27") = c;
	__asm__ volatile("{s}"
		: : "r"(cr) : {clob});
}}"""


VARS = [(f"{k}_{m}", k, m) for k in ("short", "aes") for m in ("empty", "one", "seq", "int", "rot")]
# lane-rounds per pass
UNITS = {"empty": 32, "one": 32, "seq": 64, "int": 64, "rot": 64}

print(r'''/* a53pair CPU...: do two interleaved nonces fill the in-order A53's waits in our 2.3 rounds? GENERATED by
 * tests/a53pair_gen.py: change that, not this. Not part of the miner. tools/phone-perf.sh mode "jump" with sels
 * COMMIT:a53pair builds it (clang -O2) and runs it as root on each listed cpu.
 *
 * Both round bodies are the miner's own code (the rows-in-registers form 252622536, clang 21 with the Cortex-A55
 * schedule): "short" = a straight-line case body, "aes" = case 0x10 (12 AES rounds); each with its 2.3 step and round
 * end, without the case jump. Per body: one = lane A alone, seq = lane A's round then lane B's, int = the two rounds
 * interleaved one instruction (or fused AESE+AESMC pair) at a time, rot = the same with lane B half a round out of
 * step. Cycles per lane-round, net of the empty loop.
 * The keys are pages picked by physical colour (bit 12, the A53's L1 set), so both lanes' keys fit the L1. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <linux/perf_event.h>
#if !defined(__aarch64__)
int main(void) { puts("a53pair: AArch64 only"); return 1; }
#else
struct ctx { void *keya, *ja, *jxa, *tab, *keyb, *jb, *jxb, *rows; long n; };
''')
for name, k, m in VARS:
    print(func(name, k, m))
print("static const struct { const char *name; void (*f)(struct ctx *); int units; } V[] = {")
for name, k, m in VARS:
    print(f'\t{{ "{name}", {name}, {UNITS[m]} }},')
print("};")
print(r'''enum { NV = sizeof(V) / sizeof(V[0]), ROUNDS = 8, PASSES = 20000 };
static int fd[3] = { -1, -1, -1 };
static int counter(uint32_t type, uint64_t config)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }
enum { NPG = 64 };
static uint8_t *reg; static int col[NPG]; static char used[NPG];
static uint8_t *pick(int known, int c)
{
	for (int i = 0; i < NPG; i++) if (!used[i] && (!known || col[i] == c)) { used[i] = 1; return reg + 4096 * i; }
	return NULL;
}
static uint8_t *key3(int known)   /* 8 KB + 256 bytes: three pages in a row, the first two of different colours */
{
	for (int i = 0; i + 2 < NPG; i++) if (!used[i] && !used[i + 1] && !used[i + 2] && (!known || col[i] != col[i + 1])) { used[i] = used[i + 1] = used[i + 2] = 1; return reg + 4096 * i; }
	return NULL;
}
static double cyc[NV][ROUNDS], ins[NV][ROUNDS], l1[NV][ROUNDS];
int main(int argc, char **argv)
{
	reg = mmap(NULL, NPG * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (reg == MAP_FAILED) return 1;
	for (int i = 0; i < NPG; i++) reg[4096 * i] = 1;
	int known = 1; const int pm = open("/proc/self/pagemap", O_RDONLY);
	for (int i = 0; i < NPG; i++) {
		uint64_t e = 0; col[i] = -1;
		if (pm >= 0 && pread(pm, &e, 8, (off_t)((uintptr_t)(reg + 4096 * i) / 4096) * 8) == 8 && (e >> 63) && (e & ((1ull << 55) - 1))) col[i] = (int)(e & 1);
		else known = 0;
	}
	if (pm >= 0) close(pm);
	struct ctx c;
	uint8_t *ka = key3(known), *kb = key3(known), *t = pick(known, 0), *j = pick(known, 1);
	if (!ka || !kb || !t || !j) { puts("a53pair: not enough pages of both colours"); return 1; }
	c.keya = ka; c.keyb = kb; c.tab = t; c.ja = j; c.jxa = j + 64; c.jb = j + 128; c.jxb = j + 192; c.rows = j + 1024;
	uint64_t s = 0x9e3779b97f4a7c15ull;
	for (int i = 0; i < 3 * 4096; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; ka[i] = (uint8_t)(s >> 24); kb[i] = (uint8_t)(s >> 32); }
	for (int i = 0; i < 4096; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; t[i] = (uint8_t)(s >> 40); }
	uint64_t *rw = (uint64_t *)c.rows;
	for (int i = 0; i < 24; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; rw[i] = s; }
	rw[8] = 1; rw[9] = ~0ull;   /* the round constant: low word i + 1, high word all ones */
	if (known) printf("a53pair: pages by colour (physical bit 12): key A %d%d, key B %d%d, table %d, journals %d\n",
		col[(ka - reg) / 4096], col[(ka - reg) / 4096 + 1], col[(kb - reg) / 4096], col[(kb - reg) / 4096 + 1], col[(t - reg) / 4096], col[(j - reg) / 4096]);
	else puts("a53pair: physical frames unknown (no root?): pages in address order");
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 3; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS);
		fd[2] = counter(PERF_TYPE_HW_CACHE, PERF_COUNT_HW_CACHE_L1D | (PERF_COUNT_HW_CACHE_OP_READ << 8) | (PERF_COUNT_HW_CACHE_RESULT_MISS << 16));
		printf("a53pair cpu%d: counters %s, %d rounds of %d passes in alternating order\n", cpu, fd[0] >= 0 ? "on" : "OFF", ROUNDS, PASSES);
		c.n = PASSES / 8; for (int v = 0; v < NV; v++) V[v].f(&c);   /* warm up */
		c.n = PASSES;
		for (int r = 0; r < ROUNDS; r++)
			for (int vv = 0; vv < NV; vv++) {
				const int v = (r & 1) ? NV - 1 - vv : vv;
				const uint64_t c0 = rd(fd[0]), i0 = rd(fd[1]), m0 = rd(fd[2]);
				V[v].f(&c);
				const uint64_t c1 = rd(fd[0]), i1 = rd(fd[1]), m1 = rd(fd[2]);
				cyc[v][r] = (double)(c1 - c0) / PASSES; ins[v][r] = (double)(i1 - i0) / PASSES; l1[v][r] = (double)(m1 - m0) / PASSES;
			}
		double mc[NV], mi[NV], ml[NV], lo[NV], hi[NV];
		for (int v = 0; v < NV; v++) {
			const int e = (v / 5) * 5;   /* the empty loop of the same body (same setup) */
			mc[v] = mi[v] = ml[v] = 0; lo[v] = 1e30; hi[v] = 0;
			for (int r = 0; r < ROUNDS; r++) {
				const double x = (cyc[v][r] - (v == e ? 0 : cyc[e][r])) / V[v].units;
				mc[v] += x / ROUNDS; mi[v] += (ins[v][r] - (v == e ? 0 : ins[e][r])) / V[v].units / ROUNDS; ml[v] += l1[v][r] / V[v].units / ROUNDS;
				if (x < lo[v]) lo[v] = x; if (x > hi[v]) hi[v] = x;
			}
		}
		for (int v = 0; v < NV; v++)
			printf("  %-11s %8.2f cycles per lane-round (%.2f - %.2f), %6.2f instr, IPC %.2f, L1 refills %.3f\n", V[v].name, mc[v], lo[v], hi[v], mi[v], mc[v] > 0 ? mi[v] / mc[v] : 0, ml[v]);
		for (int b = 0; b < NV; b += 5)
			printf("a53pair cpu%d %s: one lane %.2f, two in sequence %.2f, interleaved %.2f, out of step %.2f cycles per lane-round: %+.1f%% / %+.1f%% vs one lane\n",
				cpu, V[b + 1].name, mc[b + 1], mc[b + 2], mc[b + 3], mc[b + 4], 100.0 * (mc[b + 3] / mc[b + 1] - 1), 100.0 * (mc[b + 4] / mc[b + 1] - 1));
	}
	return 0;
}
#endif''')
