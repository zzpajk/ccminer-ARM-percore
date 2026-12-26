#!/usr/bin/env python3
"""Writes tests/a53fuse.c, the realistic Cortex-A53 two-lane dispatch micro-test (S8 A53 pass, 2026-12-26):

    python3 tests/a53fuse_gen.py > tests/a53fuse.c

tests/a53pair showed that two interleaved 2.3 rounds run 16-18% faster per round on the S8's A53 (8-12% for AES
rounds), but straight-line: the same body every round, no case jump. This test adds what a real two-lane form
would face: the case of every round comes from the data (the accumulator, as in the miner), each round ends in the
computed jump of the miner's tail, and both lanes' keys are live in the L1. The round bodies are the miner's own
(the six straight-line case bodies 0x00, 0x04, 0x08, 0x0c, 0x10, 0x1c of verus_rr_clhash<236500680>, i.e. the form
252622536, clang 21 with the Cortex-A55 schedule, rows choice 0), copied below as compiled. The chain cases 0x14 /
0x18 are not here: their rounds run the 0x00 / 0x04 bodies instead (so 6 of 8 rounds are short, 1 is 0x0c with its
divide and its coin-toss branch, 1 is AES). Variants, one pass = 32 rounds of each lane (rest1 / rest2: no rounds):
  one    lane A alone: the bodies, the tail and the 256-entry jump table exactly as compiled
  seq    lanes A and B in turn, each with its own jump (A's tail jumps to B's next body and back)
  pair   one jump per round pair to a body for the pair of cases (6 x 6 = 36), lane A's then lane B's code in it
  fused  the same 36 pair bodies with the two lanes interleaved one instruction (or AESE+AESMC pair) at a time
  oner, fusedr   one and fused with each lane's rows loaded from memory at every round end: a real two-lane form has
         no room for both lanes' rows in registers (the one-lane form holds 10 vectors of them, for its 4 row choices)
  onem, fusedm   the same rows loaded inside the bodies instead, where a compiler puts them (words 0 / 1 at the top,
         words 2 / 3 before the 2.3 step); onem is close to the miner's rows-from-memory form 263296
  onex, onex2    one with the case-table index in one instruction (AND with a rotated register) and the table in that
         order; onex2 also loads the jump target before the first key; onex3 / onex4 set the AND's constant every round
         (as clang does in the miner), after / before the selector move
Each pass is one hash: it starts with a nonce (the pass counter times a constant into each lane's accumulator) and
ends with the key restore (the 64 entries it wrote back from the pristine key, which both lanes share, as in the
miner); without both the cases fell into a short cycle after a few hundred passes, which the A53's branch predictor
learned. rest1 / rest2 time that pass overhead alone, and the summary gives the rounds net of it.
Lane B is the same code with other registers and its own key and journals; the round counter and round constant are
shared in pair / fused. The pair index uses the 3 case bits of each lane only (a miner form would also need the
rows choice, and the chains), so pair / fused are an upper bound for that design; seq shows what two live keys cost.
Not part of the miner. tools/phone-perf.sh mode "jump" with sels COMMIT:a53fuse builds it (clang -O2) and runs it as
root on each listed cpu. Each variant computes exactly what lane A (and, run on lane B's state, lane B) computes in
the one-lane code: the same journals after any number of passes, and every key back to the pristine key (checked
under qemu when written)."""

import re

# from verus_rr_clhash<236500680> (piece 7, build 98fb4ac): address, instruction; each body runs to its "br x7",
# followed by its fixup for the rare case p == q (both key positions of a round equal)
BODIES = """
BODY 0
3fa4 eor v22.16b, v3.16b, v19.16b
3fa8 cmp x1, x0
3fac dup v23.2d, v22.d[0]
3fb0 strh w1, [x10, x8, lsl #1]
3fb4 eor v24.16b, v2.16b, v21.16b
3fb8 strh w0, [x11, x8, lsl #1]
3fbc pmull2 v22.1q, v22.2d, v23.2d
3fc0 dup v23.2d, v24.d[0]
3fc4 pmull2 v23.1q, v24.2d, v23.2d
3fc8 eor v20.16b, v20.16b, v22.16b
3fcc sqrdmulh v22.8h, v20.8h, v19.8h
3fd0 eor v20.16b, v20.16b, v23.16b
3fd4 sqrdmulh v23.8h, v20.8h, v21.8h
3fd8 eor v19.16b, v19.16b, v22.16b
3fdc str q19, [x9, x1, lsl #4]
3fe0 eor v21.16b, v21.16b, v23.16b
3fe4 str q21, [x9, x0, lsl #4]
3fe8 b.eq 0x4050
3fec eor v19.16b, v19.16b, v4.16b
3ff0 eor v19.16b, v21.16b, v19.16b
3ff4 dup v21.2d, v19.d[0]
3ff8 cmp x8, #0x1f
3ffc pmull2 v19.1q, v19.2d, v21.2d
4000 eor v19.16b, v18.16b, v19.16b
4004 eor v21.16b, v19.16b, v5.16b
4008 dup v22.2d, v21.d[0]
400c eor v19.16b, v20.16b, v19.16b
4010 pmull2 v21.1q, v21.2d, v22.2d
4014 eor v20.16b, v19.16b, v21.16b
4018 b.eq 0x7c78
401c fmov x2, d20
4020 add x6, x8, #0x2
4024 add x8, x8, #0x1
4028 lsr x4, x2, #56
402c ubfx x1, x2, #5, #9
4030 ubfx x0, x2, #32, #9
4034 mov v18.d[0], x6
4038 bfxil x4, x2, #0, #5
403c ubfiz x3, x2, #6, #2
4040 ldr q21, [x9, x1, lsl #4]
4044 ldr x7, [x12, x4, lsl #3]
4048 ldr q19, [x9, x0, lsl #4]
404c br x7
4050 mov v19.16b, v4.16b
4054 b 0x3ff4
BODY 1
4284 fmov d22, x17
4288 cmp x1, x0
428c eor v23.16b, v2.16b, v21.16b
4290 strh w1, [x10, x8, lsl #1]
4294 dup v24.2d, v23.d[0]
4298 strh w0, [x11, x8, lsl #1]
429c pmull v22.1q, v22.1d, v2.1d
42a0 pmull2 v23.1q, v23.2d, v24.2d
42a4 eor v20.16b, v20.16b, v22.16b
42a8 eor v22.16b, v3.16b, v19.16b
42ac eor v20.16b, v20.16b, v23.16b
42b0 sqrdmulh v23.8h, v20.8h, v21.8h
42b4 eor v20.16b, v22.16b, v20.16b
42b8 sqrdmulh v22.8h, v20.8h, v19.8h
42bc eor v21.16b, v21.16b, v23.16b
42c0 str q21, [x9, x0, lsl #4]
42c4 eor v21.16b, v21.16b, v4.16b
42c8 eor v19.16b, v19.16b, v22.16b
42cc str q19, [x9, x1, lsl #4]
42d0 eor v19.16b, v19.16b, v21.16b
42d4 b.eq 0x4334
42d8 dup v21.2d, v19.d[0]
42dc cmp x8, #0x1f
42e0 pmull2 v19.1q, v19.2d, v21.2d
42e4 eor v19.16b, v18.16b, v19.16b
42e8 eor v21.16b, v19.16b, v5.16b
42ec dup v22.2d, v21.d[0]
42f0 eor v19.16b, v20.16b, v19.16b
42f4 pmull2 v21.1q, v21.2d, v22.2d
42f8 eor v20.16b, v19.16b, v21.16b
42fc b.eq 0x7c78
4300 fmov x2, d20
4304 add x6, x8, #0x2
4308 add x8, x8, #0x1
430c lsr x4, x2, #56
4310 ubfx x1, x2, #5, #9
4314 ubfx x0, x2, #32, #9
4318 mov v18.d[0], x6
431c bfxil x4, x2, #0, #5
4320 ubfiz x3, x2, #6, #2
4324 ldr q21, [x9, x1, lsl #4]
4328 ldr x7, [x12, x4, lsl #3]
432c ldr q19, [x9, x0, lsl #4]
4330 br x7
4334 mov v19.16b, v4.16b
4338 b 0x42d8
BODY 2
4580 eor v22.16b, v3.16b, v21.16b
4584 cmp x1, x0
4588 fmov d23, x16
458c strh w1, [x10, x8, lsl #1]
4590 dup v24.2d, v22.d[0]
4594 strh w0, [x11, x8, lsl #1]
4598 pmull2 v22.1q, v22.2d, v24.2d
459c pmull v23.1q, v23.1d, v3.1d
45a0 eor v24.16b, v19.16b, v2.16b
45a4 eor v20.16b, v24.16b, v20.16b
45a8 eor v22.16b, v23.16b, v22.16b
45ac sqrdmulh v23.8h, v20.8h, v19.8h
45b0 eor v20.16b, v20.16b, v22.16b
45b4 sqrdmulh v22.8h, v20.8h, v21.8h
45b8 eor v19.16b, v19.16b, v23.16b
45bc str q19, [x9, x1, lsl #4]
45c0 eor v19.16b, v19.16b, v4.16b
45c4 eor v21.16b, v21.16b, v22.16b
45c8 str q21, [x9, x0, lsl #4]
45cc eor v19.16b, v21.16b, v19.16b
45d0 b.eq 0x4630
45d4 dup v21.2d, v19.d[0]
45d8 cmp x8, #0x1f
45dc pmull2 v19.1q, v19.2d, v21.2d
45e0 eor v19.16b, v18.16b, v19.16b
45e4 eor v21.16b, v19.16b, v5.16b
45e8 dup v22.2d, v21.d[0]
45ec eor v19.16b, v20.16b, v19.16b
45f0 pmull2 v21.1q, v21.2d, v22.2d
45f4 eor v20.16b, v19.16b, v21.16b
45f8 b.eq 0x7c78
45fc fmov x2, d20
4600 add x6, x8, #0x2
4604 add x8, x8, #0x1
4608 lsr x4, x2, #56
460c ubfx x1, x2, #5, #9
4610 ubfx x0, x2, #32, #9
4614 mov v18.d[0], x6
4618 bfxil x4, x2, #0, #5
461c ubfiz x3, x2, #6, #2
4620 ldr q21, [x9, x1, lsl #4]
4624 ldr x7, [x12, x4, lsl #3]
4628 ldr q19, [x9, x0, lsl #4]
462c br x7
4630 mov v19.16b, v4.16b
4634 b 0x45d4
BODY 3
4880 eor v22.16b, v21.16b, v3.16b
4884 sxtw x2, w2
4888 eor v20.16b, v22.16b, v20.16b
488c strh w1, [x10, x8, lsl #1]
4890 fmov x3, d20
4894 strh w0, [x11, x8, lsl #1]
4898 movi v22.2d, #0000000000000000
489c sdiv x4, x3, x2
48a0 msub w2, w4, w2, w3
48a4 mov v22.s[0], w2
48a8 eor v20.16b, v20.16b, v22.16b
48ac sqrdmulh v22.8h, v20.8h, v21.8h
48b0 eor v21.16b, v21.16b, v22.16b
48b4 tbnz w3, #0x0, 0x48c0
48b8 eor v20.16b, v20.16b, v2.16b
48bc b 0x48e4
48c0 eor v22.16b, v2.16b, v19.16b
48c4 fmov d23, x17
48c8 dup v24.2d, v22.d[0]
48cc pmull2 v22.1q, v22.2d, v24.2d
48d0 pmull v23.1q, v23.1d, v2.1d
48d4 eor v22.16b, v23.16b, v22.16b
48d8 eor v20.16b, v20.16b, v22.16b
48dc sqrdmulh v22.8h, v20.8h, v19.8h
48e0 eor v19.16b, v19.16b, v22.16b
48e4 str q21, [x9, x0, lsl #4]
48e8 cmp x1, x0
48ec eor v21.16b, v21.16b, v4.16b
48f0 str q19, [x9, x1, lsl #4]
48f4 eor v19.16b, v19.16b, v21.16b
48f8 b.eq 0x4958
48fc dup v21.2d, v19.d[0]
4900 cmp x8, #0x1f
4904 pmull2 v19.1q, v19.2d, v21.2d
4908 eor v19.16b, v18.16b, v19.16b
490c eor v21.16b, v19.16b, v5.16b
4910 dup v22.2d, v21.d[0]
4914 eor v19.16b, v20.16b, v19.16b
4918 pmull2 v21.1q, v21.2d, v22.2d
491c eor v20.16b, v19.16b, v21.16b
4920 b.eq 0x7c78
4924 fmov x2, d20
4928 add x6, x8, #0x2
492c add x8, x8, #0x1
4930 lsr x4, x2, #56
4934 ubfx x1, x2, #5, #9
4938 ubfx x0, x2, #32, #9
493c mov v18.d[0], x6
4940 bfxil x4, x2, #0, #5
4944 ubfiz x3, x2, #6, #2
4948 ldr q21, [x9, x1, lsl #4]
494c ldr x7, [x12, x4, lsl #3]
4950 ldr q19, [x9, x0, lsl #4]
4954 br x7
4958 mov v19.16b, v4.16b
495c b 0x48fc
BODY 4
4c00 add x2, x9, x1, lsl #4
4c04 cmp x1, x0
4c08 movi v22.2d, #0000000000000000
4c0c strh w1, [x10, x8, lsl #1]
4c10 mov v26.16b, v3.16b
4c14 strh w0, [x11, x8, lsl #1]
4c18 ldp q25, q23, [x2, #0x10]
4c1c mov v24.16b, v2.16b
4c20 aese v24.16b, v22.16b
4c24 aesmc v24.16b, v24.16b
4c28 ldp q27, q28, [x2, #0x30]
4c2c aese v26.16b, v22.16b
4c30 aesmc v26.16b, v26.16b
4c34 aese v24.16b, v25.16b
4c38 aesmc v24.16b, v24.16b
4c3c ldp q29, q25, [x2, #0x50]
4c40 aese v26.16b, v21.16b
4c44 aesmc v26.16b, v26.16b
4c48 eor v24.16b, v27.16b, v24.16b
4c4c eor v23.16b, v23.16b, v26.16b
4c50 zip1 v26.4s, v23.4s, v24.4s
4c54 zip2 v23.4s, v23.4s, v24.4s
4c58 ldp q24, q27, [x2, #0x70]
4c5c aese v26.16b, v22.16b
4c60 aesmc v26.16b, v26.16b
4c64 aese v23.16b, v22.16b
4c68 aesmc v23.16b, v23.16b
4c6c aese v26.16b, v28.16b
4c70 aesmc v26.16b, v26.16b
4c74 aese v23.16b, v29.16b
4c78 aesmc v23.16b, v23.16b
4c7c eor v25.16b, v25.16b, v26.16b
4c80 eor v23.16b, v24.16b, v23.16b
4c84 zip1 v26.4s, v25.4s, v23.4s
4c88 zip2 v23.4s, v25.4s, v23.4s
4c8c ldr q25, [x2, #0x90]
4c90 ldp q28, q24, [x2, #0xa0]
4c94 aese v26.16b, v22.16b
4c98 aesmc v26.16b, v26.16b
4c9c aese v23.16b, v22.16b
4ca0 aesmc v23.16b, v23.16b
4ca4 aese v26.16b, v27.16b
4ca8 aesmc v26.16b, v26.16b
4cac aese v23.16b, v25.16b
4cb0 aesmc v23.16b, v23.16b
4cb4 eor v22.16b, v24.16b, v23.16b
4cb8 eor v23.16b, v28.16b, v26.16b
4cbc zip2 v24.4s, v23.4s, v22.4s
4cc0 zip1 v22.4s, v23.4s, v22.4s
4cc4 eor v22.16b, v22.16b, v24.16b
4cc8 eor v20.16b, v20.16b, v22.16b
4ccc sqrdmulh v22.8h, v20.8h, v21.8h
4cd0 eor v21.16b, v21.16b, v22.16b
4cd4 str q21, [x9, x0, lsl #4]
4cd8 str q19, [x2]
4cdc eor v19.16b, v19.16b, v4.16b
4ce0 eor v19.16b, v21.16b, v19.16b
4ce4 b.eq 0x4d44
4ce8 dup v21.2d, v19.d[0]
4cec cmp x8, #0x1f
4cf0 pmull2 v19.1q, v19.2d, v21.2d
4cf4 eor v19.16b, v18.16b, v19.16b
4cf8 eor v21.16b, v19.16b, v5.16b
4cfc dup v22.2d, v21.d[0]
4d00 eor v19.16b, v20.16b, v19.16b
4d04 pmull2 v21.1q, v21.2d, v22.2d
4d08 eor v20.16b, v19.16b, v21.16b
4d0c b.eq 0x7c78
4d10 fmov x2, d20
4d14 add x6, x8, #0x2
4d18 add x8, x8, #0x1
4d1c lsr x4, x2, #56
4d20 ubfx x1, x2, #5, #9
4d24 ubfx x0, x2, #32, #9
4d28 mov v18.d[0], x6
4d2c bfxil x4, x2, #0, #5
4d30 ubfiz x3, x2, #6, #2
4d34 ldr q21, [x9, x1, lsl #4]
4d38 ldr x7, [x12, x4, lsl #3]
4d3c ldr q19, [x9, x0, lsl #4]
4d40 br x7
4d44 mov v19.16b, v4.16b
4d48 b 0x4ce8
BODY 7
5140 eor v22.16b, v2.16b, v19.16b
5144 cmp x1, x0
5148 dup v23.2d, v22.d[0]
514c strh w1, [x10, x8, lsl #1]
5150 strh w0, [x11, x8, lsl #1]
5154 pmull2 v22.1q, v22.2d, v23.2d
5158 eor v23.16b, v3.16b, v21.16b
515c eor v20.16b, v20.16b, v22.16b
5160 sqrdmulh v22.8h, v20.8h, v19.8h
5164 eor v20.16b, v23.16b, v20.16b
5168 sqrdmulh v23.8h, v20.8h, v21.8h
516c eor v19.16b, v19.16b, v22.16b
5170 str q19, [x9, x1, lsl #4]
5174 eor v19.16b, v19.16b, v4.16b
5178 eor v21.16b, v21.16b, v23.16b
517c str q21, [x9, x0, lsl #4]
5180 eor v19.16b, v21.16b, v19.16b
5184 b.eq 0x51e4
5188 dup v21.2d, v19.d[0]
518c cmp x8, #0x1f
5190 pmull2 v19.1q, v19.2d, v21.2d
5194 eor v19.16b, v18.16b, v19.16b
5198 eor v21.16b, v19.16b, v5.16b
519c dup v22.2d, v21.d[0]
51a0 eor v19.16b, v20.16b, v19.16b
51a4 pmull2 v21.1q, v21.2d, v22.2d
51a8 eor v20.16b, v19.16b, v21.16b
51ac b.eq 0x7c78
51b0 fmov x2, d20
51b4 add x6, x8, #0x2
51b8 add x8, x8, #0x1
51bc lsr x4, x2, #56
51c0 ubfx x1, x2, #5, #9
51c4 ubfx x0, x2, #32, #9
51c8 mov v18.d[0], x6
51cc bfxil x4, x2, #0, #5
51d0 ubfiz x3, x2, #6, #2
51d4 ldr q21, [x9, x1, lsl #4]
51d8 ldr x7, [x12, x4, lsl #3]
51dc ldr q19, [x9, x0, lsl #4]
51e0 br x7
51e4 mov v19.16b, v4.16b
51e8 b 0x5188
"""
DONE = 0x7c78   # the function's exit after round 31 (b.eq on cmp x8, #0x1f)
CASEMAP = {0: 0, 1: 1, 2: 2, 3: 3, 4: 4, 5: 0, 6: 1, 7: 7}   # chain cases run the 0x00 / 0x04 bodies
KINDS = (0, 1, 2, 3, 4, 7)

# lane B registers. seq: everything of its own; pair / fused: round counter x8, x6 and the round constant v18 shared
XB = {0: 13, 1: 14, 2: 15, 3: 19, 4: 20, 6: 21, 7: 22, 8: 23, 9: 24, 10: 25, 11: 26, 12: 27, 16: 30, 17: 5}
VB = {2: 0, 3: 1, 4: 6, 5: 7, 18: 8, 19: 9, 20: 10, 21: 11, 22: 12, 23: 13, 24: 14, 25: 15, 26: 16, 27: 17, 28: 30, 29: 31}
XBF = dict(XB); XBF.update({6: 6, 8: 8, 12: 12}); del XBF[7]
VBF = dict(VB); VBF[18] = 18


def parse():
    bodies, cur = {}, None
    for line in BODIES.strip().split("\n"):
        if line.startswith("BODY "):
            cur = int(line[5:]); bodies[cur] = []; continue
        a, x = line.split(" ", 1)
        bodies[cur].append((int(a, 16), x))
    return bodies


B = parse()


def target(x):
    m = re.search(r"0x([0-9a-f]+)$", x)
    return int(m.group(1), 16) if m and re.match(r"(b\.|b |tbn?z|cbn?z)", x) else None


def rename(x, xm, vm):
    x = re.sub(r"\b([vqd])(\d+)\b", lambda m: m.group(1) + str(vm.get(int(m.group(2)), int(m.group(2)))), x)
    return re.sub(r"\b([xw])(\d+)\b", lambda m: m.group(1) + str(xm.get(int(m.group(2)), int(m.group(2)))), x)


def exact(case, pfx, done, brto=None, xm=None, vm=None, ml=False):
    """the body as compiled, branch targets as labels; brto replaces the final br register; done = exit label;
    ml: the rows loaded inside the body, as with the rows in memory (RMA at its top, RMA2 before the first use of
    row words 2 / 3 or the branch to the p == q fixup, which reads row word 2)"""
    body = B[case]; xm = xm or {}; vm = vm or {}
    tg = set(t for _, x in body for t in [target(x)] if t is not None and t != DONE)
    out = [f"{pfx}:"]
    for a, x in body:
        if a in tg: out.append(f"{pfx}_{a:x}:")
        t = target(x)
        if t is not None:
            x = x[:x.rindex("0x")] + (done if t == DONE else f"{pfx}_{t:x}")
        x = rename(x, xm, vm)
        if x.startswith("br ") and brto: x = "br " + brto
        out.append(x)
    if ml:
        ibr = next(i for i, (a, x) in enumerate(body) if x.startswith("br "))
        fixl = f"b.eq {pfx}_{body[ibr + 1][0]:x}"
        k = next(i for i, x in enumerate(out) if re.search(r"\bv[45]\.", x) or x == fixl)
        out = out[:1] + RMA + out[1:k] + [RMA2] + out[k:]
    return out


TAIL0 = ["fmov x2, d20", "lsr x4, x2, #56", "ubfx x1, x2, #5, #9", "ubfx x0, x2, #32, #9", "bfxil x4, x2, #0, #5",
         "ubfiz x3, x2, #6, #2", "ldr q21, [x9, x1, lsl #4]", "ldr x7, [x12, x4, lsl #3]", "ldr q19, [x9, x0, lsl #4]"]


class Lane:
    """one body cut for a pair body: units before / after the 0x0c coin-toss block, that block, the p == q fixup"""
    def __init__(self, case, pfx, xm, vm):
        body = B[case]
        n = len(body)
        ibr = next(i for i, (a, x) in enumerate(body) if x.startswith("br "))
        idone = next(i for i, (a, x) in enumerate(body) if target(x) == DONE)
        main, extra = body[:idone], body[ibr + 1:]   # the tail (after the round-end b.eq) is replaced by the pair's
        fixa = extra[0][0]; back = target(extra[1][1])
        ibeq = next(i for i, (a, x) in enumerate(main) if target(x) == fixa)
        iskip = [i for i, (a, x) in enumerate(main) if main[ibeq][0] < a < back]
        units, block, post, cut = [], [], [], None
        tb = [i for i, (a, x) in enumerate(main) if x.startswith("tbnz")]
        L = lambda a: f"{pfx}_{a:x}"
        i = 0
        while i < len(main):
            a, x = main[i]
            if x in ("cmp x1, x0", "cmp x8, #0x1f") or i in iskip:
                i += 1; continue
            if i == ibeq:
                units.append(["cmp x1, x0", f"b.eq {pfx}_fix"] + [main[k][1] for k in iskip] + [f"{pfx}_back:"])
                i += 1; continue
            if tb and i == tb[0]:
                l1 = target(x); j = next(k for k in range(i, len(main)) if main[k][1].startswith("b "))
                l2 = target(main[j][1])
                blk = [x[:x.rindex("0x")] + L(l1)]
                for k in range(i + 1, len(main)):
                    ak, xk = main[k]
                    if ak == l2: break
                    if ak == l1: blk.append(L(l1) + ":")
                    blk.append(xk[:xk.rindex("0x")] + L(l2) if target(xk) is not None else xk)
                blk.append(L(l2) + ":")
                block = blk; cut = len(units)
                i = k; continue
            if x.startswith("aesmc") and units and units[-1][-1].startswith("aese"):
                units[-1].append(x)
            else:
                units.append([x])
            i += 1
        ren = lambda u: [rename(y, xm, vm) for y in u]
        self.pre = [ren(u) for u in (units if cut is None else units[:cut])]
        self.post = [ren(u) for u in ([] if cut is None else units[cut:])]
        self.block = ren(block)
        self.fix = [f"{pfx}_fix:", rename("mov v19.16b, v4.16b", xm, vm), f"b {pfx}_back"]
        self.pfx = pfx

    def rows_in_body(self, top, mid, words23):
        """the rows loaded inside the body (fusedm): top as the first units, mid before the first unit that reads row
        words 2 / 3 or branches to the p == q fixup (which reads row word 2)"""
        uses = lambda u: any(re.search(words23, y) or y == f"b.eq {self.pfx}_fix" for y in u)
        self.pre = [[x] for x in top] + self.pre
        k = next((i for i, u in enumerate(self.pre) if uses(u)), None)
        if k is not None: self.pre.insert(k, [mid]); return
        if self.block and uses(self.block): self.pre.append([mid]); return
        k = next(i for i, u in enumerate(self.post) if uses(u))
        self.post.insert(k, [mid])


def merge(ua, ub, inter):
    if not inter: return [y for u in ua + ub for y in u]
    out = []
    for i in range(max(len(ua), len(ub))):
        if i < len(ua): out += ua[i]
        if i < len(ub): out += ub[i]
    return out


def pair_core(A, Bl, inter):
    if not inter: return [y for u in A.pre for y in u] + A.block + [y for u in A.post for y in u] + \
        [y for u in Bl.pre for y in u] + Bl.block + [y for u in Bl.post for y in u]
    if not A.block and not Bl.block: return merge(A.pre, Bl.pre, inter)
    if A.block and Bl.block: return merge(A.pre, Bl.pre, inter) + A.block + Bl.block + merge(A.post, Bl.post, inter)
    X, Y = (A, Bl) if A.block else (Bl, A)
    k = round(len(Y.pre) * len(X.pre) / max(1, len(X.pre) + len(X.post)))
    y1, y2 = Y.pre[:k], Y.pre[k:]
    if X is A: return merge(X.pre, y1, inter) + X.block + merge(X.post, y2, inter)
    return merge(y1, X.pre, inter) + X.block + merge(y2, X.post, inter)


# the pair's round end: both lanes' next selector, key positions and first keys; shared round counter and constant;
# the pair index = 8 * lane A's case + lane B's case
PTAIL = ["fmov x2, d20", "fmov x15, d10", "add x6, x8, #0x2", "add x8, x8, #0x1", "ubfx x1, x2, #5, #9",
         "ubfx x14, x15, #5, #9", "ubfx x0, x2, #32, #9", "ubfx x13, x15, #32, #9", "mov v18.d[0], x6",
         "ubfx x4, x2, #2, #3", "ubfx x20, x15, #2, #3", "ubfiz x3, x2, #6, #2", "ubfiz x19, x15, #6, #2",
         "add x4, x20, x4, lsl #3", "ldr q21, [x9, x1, lsl #4]", "ldr q11, [x24, x14, lsl #4]",
         "ldr x7, [x12, x4, lsl #3]", "ldr q19, [x9, x0, lsl #4]", "ldr q9, [x24, x13, lsl #4]", "br x7"]
SHARED = ("add x6, x8, #0x2", "add x8, x8, #0x1", "mov v18.d[0], x6")


# each pass starts like a new hash: its accumulator gets the pass counter times a constant (without that the cases
# fall into a short cycle after a few hundred passes, which the A53's branch predictor learns)
NONCE1 = ["movz x4, #0x7c15", "movk x4, #0x7f4a, lsl #16", "movk x4, #0x79b9, lsl #32", "movk x4, #0x9e37, lsl #48",
          "mul x4, x4, x28", "fmov d23, x4", "eor v20.16b, v20.16b, v23.16b"]
NONCE2 = NONCE1 + ["eor v10.16b, v10.16b, v23.16b"]


def restore(p, lanes):
    """after the pass, like the miner after each hash: the 64 key entries the pass wrote (p and q of each round, from the
    journals) back from the pristine key, which lies 12 KB after key A (and 12 KB before key B)"""
    out = []
    for ln, (k, j0, j1, op) in enumerate([("x9", "x10", "x11", "add"), ("x24", "x25", "x26", "sub")][:lanes]):
        out += [f"{op} x0, {k}, #3, lsl #12", "mov x1, #0", f"{p}_r{ln}:", f"ldrh w2, [{j0}, x1, lsl #1]",
                f"ldrh w3, [{j1}, x1, lsl #1]", "ldr q19, [x0, x2, lsl #4]", "ldr q21, [x0, x3, lsl #4]",
                f"str q19, [{k}, x2, lsl #4]", f"str q21, [{k}, x3, lsl #4]", "add x1, x1, #1", "cmp x1, #32", f"b.ne {p}_r{ln}"]
    return out


def setup(lanes, own_b, rl=False):
    """registers from the context (x27): ctx = keya, ja, jxa, keyb, jb, jxb, rows, n. rl: the row tables (x21)"""
    out = ["ldr x9, [x27, #0]", "ldr x10, [x27, #8]", "ldr x11, [x27, #16]", "ldr x13, [x27, #48]",
           "ldp q2, q3, [x13, #0]", "ldp q4, q5, [x13, #32]", "ldr q18, [x13, #64]", "ldr q20, [x13, #80]",
           "mov x16, v3.d[1]", "mov x17, v2.d[1]", "ldr x28, [x27, #56]"]
    if lanes == 2:
        out += ["ldr x24, [x27, #24]", "ldr x25, [x27, #32]", "ldr x26, [x27, #40]",
                "ldp q0, q1, [x13, #128]", "ldp q6, q7, [x13, #160]", "ldr q10, [x13, #96]",
                "mov x30, v1.d[1]", "mov x5, v0.d[1]"]
        if own_b: out += ["ldr q8, [x13, #64]"]
    if rl:   # each lane's four rows in memory, 64 bytes each, all four the row-0 values (so the results stay those of one)
        out += ["mov x21, x13"]
        for k in range(4):
            out += [f"stp q2, q3, [x21, #{256 + 64 * k}]", f"stp q4, q5, [x21, #{288 + 64 * k}]"]
            if lanes == 2: out += [f"stp q0, q1, [x21, #{512 + 64 * k}]", f"stp q6, q7, [x21, #{544 + 64 * k}]"]
    return out


# rows from memory (oner / fusedr): at each round end, once the next round's row offset (selector & 3) * 64 is known,
# the lane's row address; just before the jump, the four row words (two LDP Q) and the two integer copies the bodies
# use (x16 / x17: the high words of rows 1 / 0). A real two-lane form has no room for both lanes' rows in registers
# (the one-lane form keeps 10 vectors of rows for its 4 row choices, and its bodies exist once per row choice).
RLA = ["ldp q2, q3, [x22, #256]", "ldp q4, q5, [x22, #288]", "ldr x17, [x22, #264]", "ldr x16, [x22, #280]"]
RLB = ["ldp q0, q1, [x23, #512]", "ldp q6, q7, [x23, #544]", "ldr x5, [x23, #520]", "ldr x30, [x23, #536]"]
# rows from memory loaded inside the bodies instead (onem / fusedm), where a compiler puts them: row words 0 / 1 and
# the integer copies at the top of the lane's code, row words 2 / 3 before the 2.3 step (their first use)
RMA = ["ldp q2, q3, [x22, #256]", "ldr x17, [x22, #264]", "ldr x16, [x22, #280]"]
RMA2 = "ldp q4, q5, [x22, #288]"
RMB = ["ldp q0, q1, [x23, #512]", "ldr x5, [x23, #520]", "ldr x30, [x23, #536]"]
RMB2 = "ldp q6, q7, [x23, #544]"


# the case-table index in one instruction (onex / onex2): today's round end builds it as sel[4:0] | sel[63:61] << 5
# with LSR then BFXIL (the BFXIL waits ~2 cycles for the LSR, the table load ~3 for the BFXIL); AND with a rotated
# register gives sel[63:61] | sel[4:0] << 3 in one step (x14 = 255), with the 256-entry table in that order. onex2
# also sends the table load out before the first key load.
def rotated_index(asm, early, mov=None):
    """mov: the constant set every round, as a compiler does with too few registers: "before" the selector move or
    "after" it, in its shadow (onex4 / onex3)"""
    out = []
    for x in asm:
        if x == "fmov x2, d20" and mov == "before": out.append("mov x14, #255")
        if x == "fmov x2, d20" and mov == "after": out += [x, "mov x14, #255"]; continue
        if x == "lsr x4, x2, #56": x = "and x4, x14, x2, ror #61"
        if x == "bfxil x4, x2, #0, #5": continue
        if early and x == "ldr x7, [x12, x4, lsl #3]": continue
        if early and x == "ldr q21, [x9, x1, lsl #4]": out.append("ldr x7, [x12, x4, lsl #3]")
        out.append(x)
    return out


def rows_from_memory(asm, lanes, at_jump=True):
    out = []
    for x in asm:
        if x == "br x7" and at_jump: out += RLA if lanes == 1 else [y for ab in zip(RLA, RLB) for y in ab]
        out.append(x)
        if lanes == 1 and x == "ubfiz x3, x2, #6, #2": out.append("add x22, x21, x3")
        if lanes == 2 and x == "ubfiz x19, x15, #6, #2": out += ["add x22, x21, x3", "add x23, x21, x19"]
    return out


def func(name, mode):
    p = name
    asm = [".arch_extension crypto"]
    rl, ml = mode in ("oner", "fusedr"), mode in ("onem", "fusedm")
    rx = {"onex": 1, "onex2": 2, "onex3": 3, "onex4": 4}.get(mode, 0)
    if rl or ml: mode = mode[:-1]
    if rx: mode = "one"
    lanes = 1 if mode in ("one", "rest1") else 2
    tabs = []
    if mode in ("rest1", "rest2"):   # the pass without its rounds: the nonce and the restore only
        asm += setup(lanes, False) + [f"{p}_pass:"] + (NONCE1 if lanes == 1 else NONCE2) + [f"b {p}_done"]
    elif mode == "one":
        asm += setup(1, False, rl or ml) + [f"adrp x12, {p}_tab", f"add x12, x12, :lo12:{p}_tab",
                                  f"{p}_pass:"] + NONCE1 + ["mov x8, #0", "mov x6, #1", "mov v18.d[0], x6"] + TAIL0 + ["br x7"]
        for c in KINDS: asm += exact(c, f"{p}_c{c}", f"{p}_done", ml=ml)
        tabs = [(f"{p}_tab", [f"{p}_c{CASEMAP[(i >> 2) & 7]}" for i in range(256)])]
        if rx:
            asm = rotated_index(asm, rx == 2, {3: "after", 4: "before"}.get(rx))
            asm.insert(asm.index(f"{p}_pass:"), "mov x14, #255")
            tabs = [(f"{p}_tab", [f"{p}_c{CASEMAP[(i >> 5) & 7]}" for i in range(256)])]
    elif mode == "seq":
        tb = [rename(x, XB, VB) for x in TAIL0]
        asm += setup(2, True) + [f"adrp x12, {p}_taba", f"add x12, x12, :lo12:{p}_taba",
                                 f"adrp x27, {p}_tabb", f"add x27, x27, :lo12:{p}_tabb",
                                 f"{p}_pass:"] + NONCE2 + ["mov x8, #0", "mov x23, #0", "mov x6, #1", "mov v18.d[0], x6",
                                 "mov x21, #1", "mov v8.d[0], x21"] + TAIL0 + tb + ["br x7"]
        for c in KINDS: asm += exact(c, f"{p}_a{c}", f"{p}_a{c}_nd", brto="x22") 
        for c in KINDS: asm += exact(c, f"{p}_b{c}", f"{p}_done", brto="x7", xm=XB, vm=VB)
        # lane A goes on after its round 31 (lane B's round 31 ends the pass): its exit branch goes to the next line
        fixed = []
        for x in asm:
            m = re.match(r"b\.eq (" + p + r"_a\d_nd)$", x)
            fixed += [x, m.group(1) + ":"] if m else [x]
        asm = fixed
        tabs = [(f"{p}_taba", [f"{p}_a{CASEMAP[(i >> 2) & 7]}" for i in range(256)]),
                (f"{p}_tabb", [f"{p}_b{CASEMAP[(i >> 2) & 7]}" for i in range(256)])]
    else:
        inter = mode == "fused"
        asm += setup(2, False, rl or ml) + [f"adrp x12, {p}_tab", f"add x12, x12, :lo12:{p}_tab",
                                  f"{p}_pass:"] + NONCE2 + ["mov x8, #0", "mov x6, #1", "mov v18.d[0], x6"] + \
            [x for x in PTAIL if x not in SHARED]
        for ca in KINDS:
            for cb in KINDS:
                la, lb = Lane(ca, f"{p}_{ca}{cb}a", {}, {}), Lane(cb, f"{p}_{ca}{cb}b", XBF, VBF)
                if ml: la.rows_in_body(RMA, RMA2, r"\bv[45]\."); lb.rows_in_body(RMB, RMB2, r"\bv[67]\.")
                asm += [f"{p}_{ca}{cb}:"] + pair_core(la, lb, inter) + ["cmp x8, #0x1f", f"b.eq {p}_done"] + PTAIL + la.fix + lb.fix
        tabs = [(f"{p}_tab", [f"{p}_{CASEMAP[i >> 3]}{CASEMAP[i & 7]}" for i in range(64)])]
    if rl or ml: asm = rows_from_memory(asm, lanes, at_jump=rl)
    asm += [f"{p}_done:"] + restore(p, lanes) + ["subs x28, x28, #1", f"b.ne {p}_pass"]
    for t, ents in tabs:
        asm += ['.pushsection .data.rel.ro, \\"aw\\"', ".balign 8", f"{t}:"] + [f".quad {e}" for e in ents] + [".popsection"]
    n = sum(1 for x in asm if not x.endswith(":") and not x.startswith("."))
    s = "\\n\\t".join(asm)
    clob = ", ".join(f'"x{r}"' for r in list(range(0, 18)) + list(range(19, 27)) + [28, 30]) + ", " + \
        ", ".join(f'"v{r}"' for r in range(32)) + ', "cc", "memory"'
    return n, f"""__attribute__((noinline)) static void {name}(struct ctx *c)
{{
	register struct ctx *cr __asm__("x27") = c;
	__asm__ volatile("{s}"
		: "+r"(cr) : : {clob});
}}"""


VARS = ["rest1", "rest2", "one", "oner", "onem", "seq", "pair", "fused", "fusedr", "fusedm", "onex", "onex2", "onex3", "onex4"]
UNITS = {"rest1": 32, "rest2": 64, "one": 32, "oner": 32, "onem": 32, "seq": 64, "pair": 64, "fused": 64, "fusedr": 64,
         "fusedm": 64, "onex": 32, "onex2": 32, "onex3": 32, "onex4": 32}


out = []
sizes = {}
for v in VARS:
    n, f = func(v, v)
    sizes[v] = n
    out.append(f)

print(r"""/* a53fuse CPU...: would a two-lane dispatch with pair bodies speed up our 2.3 rounds on the in-order A53, with the
 * case jump, data-driven cases and two live keys? GENERATED by tests/a53fuse_gen.py: change that, not this. Not part
 * of the miner. tools/phone-perf.sh mode "jump" with sels COMMIT:a53fuse builds it (clang -O2) and runs it as root on
 * each listed cpu. The round bodies are the miner's own code (the form 252622536, clang 21 with the Cortex-A55
 * schedule): one = lane A alone as compiled; seq = two lanes in turn, a jump per round each; pair = one jump per
 * round pair to a body for both cases, lane A's code then lane B's; fused = the same with both lanes interleaved;
 * oner / fusedr = one / fused with the rows loaded from memory every round, as a real two-lane form would need.
 * Cycles per lane-round. The keys are pages picked by physical colour (bit 12, the A53's L1 set). */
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
int main(void) { puts("a53fuse: AArch64 only"); return 1; }
#else
struct ctx { void *keya, *ja, *jxa, *keyb, *jb, *jxb, *rows; long n; };""")
for f in out:
    print(f)
print("static const struct { const char *name; void (*f)(struct ctx *); int units, instr; } V[] = {")
for v in VARS:
    print(f'\t{{ "{v}", {v}, {UNITS[v]}, {sizes[v]} }},')
print("};")
print("enum { " + ", ".join(f"I_{v.upper()} = {i}" for i, v in enumerate(VARS)) + " };")
print(r"""enum { NV = sizeof(V) / sizeof(V[0]), ROUNDS = 8, PASSES = 20000, NC = 4 };
static int fd[NC] = { -1, -1, -1, -1 };
static int counter(uint32_t type, uint64_t config)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }
enum { NPG = 128 };
static uint8_t *reg; static int col[NPG]; static char used[NPG];
static uint8_t *pick(int known, int c)
{
	for (int i = 0; i < NPG; i++) if (!used[i] && (!known || col[i] == c)) { used[i] = 1; return reg + 4096 * i; }
	return NULL;
}
static uint8_t *key9(int known)   /* key A, the pristine key, key B (8 KB + 256 bytes each): nine pages in a row, the
                                      first two of each three of different colours, so each key covers every L1 set */
{
	for (int i = 0; i + 8 < NPG; i++) {
		int ok = 1;
		for (int k = 0; k < 9; k++) if (used[i + k]) ok = 0;
		if (ok && known) for (int k = 0; k < 9; k += 3) if (col[i + k] == col[i + k + 1]) ok = 0;
		if (ok) { for (int k = 0; k < 9; k++) used[i + k] = 1; return reg + 4096 * i; }
	}
	return NULL;
}
static double val[NC][NV][ROUNDS];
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
	uint8_t *ka = key9(known), *j = pick(known, 1);
	if (!ka || !j) { puts("a53fuse: not enough pages of both colours"); return 1; }
	uint8_t *pk = ka + 3 * 4096, *kb = ka + 6 * 4096;
	c.keya = ka; c.keyb = kb; c.ja = j; c.jxa = j + 64; c.jb = j + 128; c.jxb = j + 192; c.rows = j + 1024;
	uint64_t s = 0x9e3779b97f4a7c15ull;
	for (int i = 0; i < 3 * 4096; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; pk[i] = (uint8_t)(s >> 24); }
	memcpy(ka, pk, 3 * 4096); memcpy(kb, pk, 3 * 4096);   /* both lanes hash with the same key, as in the miner */
	uint64_t *rw = (uint64_t *)c.rows;
	for (int i = 0; i < 24; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; rw[i] = s; }
	rw[8] = 1; rw[9] = ~0ull;   /* the round constant: low word set each round, high word all ones */
	if (known) printf("a53fuse: pages by colour (physical bit 12): key A %d%d, pristine key %d%d, key B %d%d, journals %d\n",
		col[(ka - reg) / 4096], col[(ka - reg) / 4096 + 1], col[(pk - reg) / 4096], col[(pk - reg) / 4096 + 1],
		col[(kb - reg) / 4096], col[(kb - reg) / 4096 + 1], col[(j - reg) / 4096]);
	else puts("a53fuse: physical frames unknown (no root?): pages in address order");
	printf("a53fuse: code per variant (instructions):");
	for (int v = 0; v < NV; v++) printf(" %s %d", V[v].name, V[v].instr);
	printf("\n");
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < NC; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS);
		fd[2] = counter(PERF_TYPE_HW_CACHE, PERF_COUNT_HW_CACHE_L1D | (PERF_COUNT_HW_CACHE_OP_READ << 8) | (PERF_COUNT_HW_CACHE_RESULT_MISS << 16));
		fd[3] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES);
		printf("a53fuse cpu%d: counters %s, %d rounds of %d passes in alternating order\n", cpu, fd[0] >= 0 ? "on" : "OFF", ROUNDS, PASSES);
		c.n = PASSES / 8; for (int v = 0; v < NV; v++) V[v].f(&c);   /* warm up */
		c.n = PASSES;
		for (int r = 0; r < ROUNDS; r++)
			for (int vv = 0; vv < NV; vv++) {
				const int v = (r & 1) ? NV - 1 - vv : vv;
				uint64_t x0[NC], x1[NC];
				for (int k = 0; k < NC; k++) x0[k] = rd(fd[k]);
				V[v].f(&c);
				for (int k = 0; k < NC; k++) x1[k] = rd(fd[k]);
				for (int k = 0; k < NC; k++) val[k][v][r] = (double)(x1[k] - x0[k]) / PASSES / V[v].units;
			}
		double m[NC][NV], lo[NV], hi[NV];
		for (int v = 0; v < NV; v++) {
			lo[v] = 1e30; hi[v] = 0;
			for (int k = 0; k < NC; k++) { m[k][v] = 0; for (int r = 0; r < ROUNDS; r++) m[k][v] += val[k][v][r] / ROUNDS; }
			for (int r = 0; r < ROUNDS; r++) { if (val[0][v][r] < lo[v]) lo[v] = val[0][v][r]; if (val[0][v][r] > hi[v]) hi[v] = val[0][v][r]; }
			printf("  %-6s %8.2f cycles per lane-round (%.2f - %.2f), %6.2f instr, IPC %.2f, L1 refills %.3f, branch misses %.3f\n",
				V[v].name, m[0][v], lo[v], hi[v], m[1][v], m[0][v] > 0 ? m[1][v] / m[0][v] : 0, m[2][v], m[3][v]);
		}
		/* net of the pass overhead (nonce and key restore): rest1 for one lane, rest2 for two */
		const double r1 = m[0][I_REST1], r2 = m[0][I_REST2], one = m[0][I_ONE] - r1, sq = m[0][I_SEQ] - r2,
			pr = m[0][I_PAIR] - r2, fu = m[0][I_FUSED] - r2, oner = m[0][I_ONER] - r1, fur = m[0][I_FUSEDR] - r2,
			onem = m[0][I_ONEM] - r1, fum = m[0][I_FUSEDM] - r2, ox = m[0][I_ONEX] - r1, ox2 = m[0][I_ONEX2] - r1,
			ox3 = m[0][I_ONEX3] - r1, ox4 = m[0][I_ONEX4] - r1;
		printf("a53fuse cpu%d: rounds only (net of the restore): one lane %.2f, two lanes in turn %.2f, pair jump %.2f, fused pair %.2f cycles per lane-round: %+.1f%% / %+.1f%% / %+.1f%% vs one lane\n",
			cpu, one, sq, pr, fu, 100.0 * (sq / one - 1), 100.0 * (pr / one - 1), 100.0 * (fu / one - 1));
		printf("a53fuse cpu%d: rows loaded every round (net of the restore): one lane %.2f (%+.2f), fused pair %.2f (%+.2f): the fused pair with its rows from memory %+.1f%% vs one lane with its rows in registers\n",
			cpu, oner, oner - one, fur, fur - fu, 100.0 * (fur / one - 1));
		printf("a53fuse cpu%d: rows loaded in the bodies (net of the restore): one lane %.2f (%+.2f), fused pair %.2f (%+.2f): the fused pair with its rows from memory %+.1f%% vs one lane with its rows in registers\n",
			cpu, onem, onem - one, fum, fum - fu, 100.0 * (fum / one - 1));
		printf("a53fuse cpu%d: case-table index in one instruction (net of the restore): one lane %.2f (%+.2f), with the table load first %.2f (%+.2f), with its constant set every round after the selector move %.2f (%+.2f) or before it %.2f (%+.2f) cycles per round\n",
			cpu, ox, ox - one, ox2, ox2 - one, ox3, ox3 - one, ox4, ox4 - one);
		printf("a53fuse cpu%d: with the restore: one lane %.2f, fused pair %.2f (%+.1f%%), with its rows loaded at the round end %.2f (%+.1f%%) or in the bodies %.2f (%+.1f%%) cycles per lane-round\n",
			cpu, m[0][I_ONE], m[0][I_FUSED], 100.0 * (m[0][I_FUSED] / m[0][I_ONE] - 1), m[0][I_FUSEDR], 100.0 * (m[0][I_FUSEDR] / m[0][I_ONE] - 1),
			m[0][I_FUSEDM], 100.0 * (m[0][I_FUSEDM] / m[0][I_ONE] - 1));
	}
	return 0;
}
#endif""")
