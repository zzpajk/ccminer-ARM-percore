#!/usr/bin/env python3
"""Writes tests/a53load.c, the Cortex-A53 load / restore micro-test (S8 code plan step 2, 2026-12-26):

    python3 tests/a53load_gen.py > tests/a53load.c

The interleaved variants (a restore spread through a Haraka-like AES block) are easier to generate than to write as
assembler macros, so the C file is generated. Read the header of tests/a53load.c for what each variant measures."""

import re

XR = [8, 9, 10, 11, 12, 13, 14, 15]
PAIRS = [(8, 9), (10, 11), (12, 13), (14, 15), (16, 17), (19, 20), (21, 22), (23, 24)]
DATA = [(16, 17), (19, 20), (21, 22), (23, 24)]
MIX = ["zip1 v4.4s, v0.4s, v1.4s", "zip2 v0.4s, v0.4s, v1.4s", "zip1 v1.4s, v2.4s, v3.4s", "zip2 v2.4s, v2.4s, v3.4s",
       "zip1 v3.4s, v0.4s, v2.4s", "zip2 v0.4s, v0.4s, v2.4s", "zip2 v2.4s, v1.4s, v4.4s", "zip1 v1.4s, v1.4s, v4.4s"]

funcs = []      # name, family, units per loop pass, passes per measurement, restore target, journal field, init, body
macros = []     # assembler macros used by bodies


def add(name, fam, units, niter, body, restore=0, joff=24, init=(), rept=1):
    funcs.append(dict(name=name, fam=fam, units=units * rept, niter=niter, body=body, restore=restore, joff=joff,
                      init=list(init), rept=rept))


def merge(slots, ins):
    """slots (lists of instructions that stay together, e.g. a fused AESE/AESMC pair) with ins[i] placed before slot i"""
    out = []
    for i, s in enumerate(slots):
        out += ins.get(i, [])
        out += s
    return out + ins.get(len(slots), [])


def spread(slots, items, start=0):
    """the slots, with items spread evenly after slots[start:] in order"""
    out = [x for s in slots[:start] for x in s]
    m, n, k = len(slots) - start, len(items), 0
    for i in range(m):
        out += slots[start + i]
        t = (i + 1) * n // m
        out += items[k:t]
        k = t
    return out


# ---- (a) load cost: an issue-bound NEON stream, a latency-bound 2.3-like chain, a load on the chain itself ----
def stream_slots():
    s = [[f"aese v{16 + c}.16b, v0.16b", f"aesmc v{16 + c}.16b, v{16 + c}.16b"] for c in range(8)]
    s += [[f"eor v{16 + c}.16b, v{16 + c}.16b, v1.16b"] for c in range(8)]
    s += [[f"pmull2 v{16 + c}.1q, v{16 + c}.2d, v2.2d"] for c in range(8)]
    return s


def stream_unit(kind):
    ins = {}

    def a(i, s):
        ins.setdefault(i, []).append(s)
    for k in range(8):          # one load (or store) per three slots, into v8..v15 that nothing reads
        p, o = 3 * k, 16 * k
        if kind == 'q':
            a(p, f"ldr q{8 + k}, [x0, #{o}]")
        elif kind == 'pq' and k % 2 == 0:
            a(p, f"ldp q{8 + k}, q{9 + k}, [x0, #{o}]")
        elif kind == 'd':
            a(p, f"ldr d{8 + k}, [x0, #{o}]")
        elif kind == 'x':
            a(p, f"ldr x{XR[k]}, [x0, #{o}]")
        elif kind == 'px':
            a(p, f"ldp x{PAIRS[k][0]}, x{PAIRS[k][1]}, [x0, #{o}]")
        elif kind == 'split':   # ncnn's A53 form: 64-bit vector load, 64-bit integer load, insert
            a(p, f"ldr d{8 + k}, [x0, #{o}]")
            a(p + 1, f"ldr x{XR[k]}, [x0, #{o + 8}]")
        elif kind == 'gpr':     # both halves through integer registers
            a(p, f"ldp x{PAIRS[k][0]}, x{PAIRS[k][1]}, [x0, #{o}]")
        elif kind == 'sq':
            a(p, f"str q{8 + k}, [x0, #{256 + o}]")
        elif kind == 'spx':
            a(p, f"stp x{PAIRS[k][0]}, x{PAIRS[k][1]}, [x0, #{256 + o}]")
        elif kind == 'sd':      # 64-bit vector store
            a(p, f"str d{8 + k}, [x0, #{256 + o}]")
        elif kind == 'sdp' and k % 2 == 0:   # two 64-bit vector stores in one
            a(p, f"stp d{8 + k}, d{9 + k}, [x0, #{256 + o}]")
        elif kind == 'sst':     # a 128-bit value stored in two halves: STR D, then ST1 of the high lane (x8..x15 = addresses)
            a(p, f"str d{8 + k}, [x0, #{256 + o}]")
            a(p + 1, f"st1 {{v{8 + k}.d}}[1], [x{XR[k]}]")
        elif kind == 'sx':      # 64-bit integer store
            a(p, f"str x{XR[k]}, [x0, #{256 + o}]")
        elif kind == 'ldl':     # a 128-bit value loaded as LDR D, then LD1 of the high lane (x8..x15 = addresses)
            a(p, f"ldr d{8 + k}, [x0, #{o}]")
            a(p + 1, f"ld1 {{v{8 + k}.d}}[1], [x{XR[k]}]")
        elif kind == 'pdd' and k % 2 == 0:   # two 64-bit vector loads in one
            a(p, f"ldp d{8 + k}, d{9 + k}, [x0, #{o}]")
    for k in range(8):          # the inserts go after the next group's first load, as in ncnn's listing
        p = 3 * k
        if kind == 'split':
            a(p + 3, f"ins v{8 + k}.d[1], x{XR[k]}")
        elif kind == 'gpr':
            a(p + 2, f"fmov d{8 + k}, x{PAIRS[k][0]}")
            a(p + 3, f"ins v{8 + k}.d[1], x{PAIRS[k][1]}")
    return merge(stream_slots(), ins)


def chain_unit(cons, ld, kind):
    ops = [[f"eor v2.16b, v1.16b, v{cons[0]}.16b"], ["eor v5.16b, v2.16b, v27.16b"], ["dup v3.2d, v5.d[0]"],
           ["pmull2 v3.1q, v5.2d, v3.2d"], ["eor v2.16b, v25.16b, v3.16b"], [f"eor v3.16b, v2.16b, v{cons[1]}.16b"],
           ["eor v1.16b, v1.16b, v2.16b"], ["dup v4.2d, v3.d[0]"], ["pmull2 v3.1q, v3.2d, v4.2d"],
           ["eor v1.16b, v1.16b, v3.16b"]]
    p, q = ld
    ins = {}

    def a(i, s):
        ins.setdefault(i, []).append(s)
    if kind == 'q':
        a(0, f"ldr q{p}, [x0, #32]"); a(0, f"ldr q{q}, [x0, #48]")
    elif kind == 'pq':
        a(0, f"ldp q{p}, q{q}, [x0, #32]")
    elif kind == 'd':
        a(0, f"ldr d{p}, [x0, #32]"); a(0, f"ldr d{q}, [x0, #48]")
    elif kind == 'split':
        a(0, f"ldr d{p}, [x0, #32]"); a(1, "ldr x12, [x0, #40]"); a(2, f"ldr d{q}, [x0, #48]")
        a(3, "ldr x13, [x0, #56]"); a(5, f"ins v{p}.d[1], x12"); a(7, f"ins v{q}.d[1], x13")
    elif kind == 'gpr':
        a(0, "ldp x12, x13, [x0, #32]"); a(1, "ldp x14, x15, [x0, #48]"); a(4, f"fmov d{p}, x12")
        a(5, f"ins v{p}.d[1], x13"); a(6, f"fmov d{q}, x14"); a(7, f"ins v{q}.d[1], x15")
    return merge(ops, ins)


def key_unit(kind):
    ld = {'q': ["ldr q2, [x2, x10]"],
          'split': ["ldr d2, [x2, x10]", "ldr x11, [x28, x10]", "ins v2.d[1], x11"],
          'gpr': ["add x12, x2, x10", "ldp x11, x13, [x12]", "fmov d2, x11", "ins v2.d[1], x13"],
          'd': ["ldr d2, [x2, x10]"]}[kind]
    return ["fmov x9, d1", "and x10, x9, #0x1ff0"] + ld + \
        ["eor v1.16b, v1.16b, v2.16b", "pmull2 v3.1q, v1.2d, v24.2d", "eor v1.16b, v1.16b, v3.16b"]


# ---- (b) restores of 64 positions, (c) the same spread through a Haraka-like block or a 2.3-like round ----
def restore_q(rk, rp):          # the miner's _b4 order: eight positions per batch, loads, then stores
    out = []
    for b in range(8):
        o = 32 * b
        out += [f"ldp w{8 + 2 * j}, w{9 + 2 * j}, [x6, #{o + 8 * j}]" for j in range(4)]
        out += [f"ldr q{24 + j}, [{rp}, x{8 + j}, lsl #4]" for j in range(8)]
        out += [f"str q{24 + j}, [{rk}, x{8 + j}, lsl #4]" for j in range(8)]
    return out


IDX16 = [8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 19, 20, 21, 22, 23, 24]


def restore_q16(rk, rp):        # sixteen positions per batch (a53restore's b16, 258 cycles there)
    out = []
    for b in range(4):
        out += [f"ldp w{IDX16[2 * j]}, w{IDX16[2 * j + 1]}, [x6, #{64 * b + 8 * j}]" for j in range(8)]
        out += [f"ldr q{16 + j}, [{rp}, x{IDX16[j]}, lsl #4]" for j in range(16)]
        out += [f"str q{16 + j}, [{rk}, x{IDX16[j]}, lsl #4]" for j in range(16)]
    return out


def restore_qo(rk, rp):         # batches of eight, the next batch's positions and loads before this batch's stores
    sets = [(IDX16[:8], 16), (IDX16[8:], 24)]

    def head(b):
        r, v = sets[b % 2]
        return [f"ldp w{r[2 * j]}, w{r[2 * j + 1]}, [x6, #{32 * b + 8 * j}]" for j in range(4)] + \
            [f"ldr q{v + j}, [{rp}, x{r[j]}, lsl #4]" for j in range(8)]
    out = head(0)
    for b in range(8):
        r, v = sets[b % 2]
        out += head(b + 1) if b < 7 else []
        out += [f"str q{v + j}, [{rk}, x{r[j]}, lsl #4]" for j in range(8)]
    return out


def journal(b, regs):        # the four positions of batch b
    return [f"ldp w{regs[0]}, w{regs[1]}, [x6, #{16 * b}]", f"ldp w{regs[2]}, w{regs[3]}, [x6, #{16 * b + 8}]"]



# ---- (d) the miner's own restore code against hand-scheduled forms, all reading the miner's 16-bit journal ----
# CB4 / CB16: clang 21.1.8's output for verus_fixkey_pristine_b4 / _b16 (verus/verus_clhash.h at cbf35d1) with the
# phone's flags (-O3 -ffast-math -funroll-loops -finline-functions -march=armv8-a+crypto -mtune=cortex-a53, Android
# target), the same code as the phone's own build (b4 is 996 bytes there too; b16 runs 27 more instructions per hash,
# as job 0231 counted). fixrand at x0, fixrandex at x1, key x2, pristine x3.
CB4 = [
    'ldp x8, x10, [x0]', 'ldp x9, x12, [x1]', 'ubfiz x11, x8, #4, #16', 'lsr x14, x8, #12',
    'and x14, x14, #0xffff0', 'ubfiz x13, x9, #4, #16', 'ldr q0, [x3, x11]', 'lsr x15, x9, #12',
    'ldr q1, [x3, x13]', 'and x15, x15, #0xffff0', 'str q0, [x2, x11]', 'lsr x11, x8, #28',
    'lsr x8, x8, #44', 'and x11, x11, #0xffff0', 'str q1, [x2, x13]', 'lsr x13, x9, #28',
    'and x13, x13, #0xffff0', 'and x8, x8, #0xffff0', 'lsr x9, x9, #44', 'ldr q0, [x3, x14]',
    'and x9, x9, #0xffff0', 'ldr q1, [x3, x15]', 'ldr q2, [x3, x11]', 'ldr q3, [x3, x13]',
    'ldr q4, [x3, x8]', 'ldr q5, [x3, x9]', 'str q0, [x2, x14]', 'lsr x14, x10, #28',
    'str q1, [x2, x15]', 'lsr x15, x12, #28', 'str q2, [x2, x11]', 'lsr x11, x10, #12',
    'str q3, [x2, x13]', 'lsr x13, x12, #12', 'str q4, [x2, x8]', 'ubfiz x8, x10, #4, #16',
    'lsr x10, x10, #44', 'and x11, x11, #0xffff0', 'and x13, x13, #0xffff0', 'and x14, x14, #0xffff0',
    'and x15, x15, #0xffff0', 'and x10, x10, #0xffff0', 'str q5, [x2, x9]', 'ubfiz x9, x12, #4, #16',
    'ldr q0, [x3, x8]', 'lsr x12, x12, #44', 'ldr q1, [x3, x9]', 'and x12, x12, #0xffff0',
    'ldr q2, [x3, x11]', 'ldr q3, [x3, x13]', 'ldr q4, [x3, x14]', 'ldr q5, [x3, x15]',
    'ldr q6, [x3, x10]', 'str q0, [x2, x8]', 'str q1, [x2, x9]', 'str q2, [x2, x11]',
    'str q3, [x2, x13]', 'ldp x8, x11, [x0, #0x10]', 'str q4, [x2, x14]', 'str q5, [x2, x15]',
    'str q6, [x2, x10]', 'ubfiz x13, x8, #4, #16', 'ldp x9, x10, [x1, #0x10]', 'ldr q7, [x3, x12]',
    'ldr q0, [x3, x13]', 'ubfiz x14, x9, #4, #16', 'lsr x15, x9, #12', 'and x15, x15, #0xffff0',
    'ldr q1, [x3, x14]', 'str q7, [x2, x12]', 'lsr x12, x8, #12', 'str q0, [x2, x13]',
    'lsr x13, x8, #28', 'lsr x8, x8, #44', 'and x12, x12, #0xffff0', 'str q1, [x2, x14]',
    'lsr x14, x9, #28', 'and x13, x13, #0xffff0', 'and x14, x14, #0xffff0', 'and x8, x8, #0xffff0',
    'lsr x9, x9, #44', 'and x9, x9, #0xffff0', 'ldr q0, [x3, x12]', 'ldr q2, [x3, x15]',
    'ldr q3, [x3, x13]', 'ldr q1, [x3, x14]', 'ldr q4, [x3, x8]', 'ldr q5, [x3, x9]',
    'str q0, [x2, x12]', 'lsr x12, x11, #12', 'str q2, [x2, x15]', 'lsr x15, x10, #28',
    'str q3, [x2, x13]', 'lsr x13, x10, #12', 'str q1, [x2, x14]', 'lsr x14, x11, #28',
    'str q4, [x2, x8]', 'ubfiz x8, x11, #4, #16', 'lsr x11, x11, #44', 'and x12, x12, #0xffff0',
    'and x13, x13, #0xffff0', 'and x14, x14, #0xffff0', 'and x15, x15, #0xffff0', 'and x11, x11, #0xffff0',
    'str q5, [x2, x9]', 'ubfiz x9, x10, #4, #16', 'ldr q0, [x3, x8]', 'lsr x10, x10, #44',
    'ldr q1, [x3, x9]', 'and x10, x10, #0xffff0', 'ldr q2, [x3, x12]', 'ldr q3, [x3, x13]',
    'ldr q4, [x3, x14]', 'ldr q5, [x3, x15]', 'ldr q6, [x3, x11]', 'str q0, [x2, x8]',
    'str q1, [x2, x9]', 'str q2, [x2, x12]', 'str q3, [x2, x13]', 'ldp x8, x12, [x0, #0x20]',
    'str q4, [x2, x14]', 'str q5, [x2, x15]', 'str q6, [x2, x11]', 'ubfiz x13, x8, #4, #16',
    'ldp x9, x11, [x1, #0x20]', 'ldr q7, [x3, x10]', 'ldr q0, [x3, x13]', 'ubfiz x14, x9, #4, #16',
    'lsr x15, x9, #12', 'and x15, x15, #0xffff0', 'ldr q1, [x3, x14]', 'str q7, [x2, x10]',
    'lsr x10, x8, #12', 'str q0, [x2, x13]', 'lsr x13, x8, #28', 'lsr x8, x8, #44',
    'and x10, x10, #0xffff0', 'str q1, [x2, x14]', 'lsr x14, x9, #28', 'and x13, x13, #0xffff0',
    'and x14, x14, #0xffff0', 'and x8, x8, #0xffff0', 'lsr x9, x9, #44', 'and x9, x9, #0xffff0',
    'ldr q0, [x3, x10]', 'ldr q2, [x3, x15]', 'ldr q3, [x3, x13]', 'ldr q1, [x3, x14]',
    'ldr q4, [x3, x8]', 'ldr q5, [x3, x9]', 'str q0, [x2, x10]', 'lsr x10, x12, #12',
    'str q2, [x2, x15]', 'lsr x15, x11, #28', 'str q3, [x2, x13]', 'lsr x13, x11, #12',
    'str q1, [x2, x14]', 'lsr x14, x12, #28', 'str q4, [x2, x8]', 'ubfiz x8, x12, #4, #16',
    'lsr x12, x12, #44', 'and x10, x10, #0xffff0', 'and x13, x13, #0xffff0', 'and x14, x14, #0xffff0',
    'and x15, x15, #0xffff0', 'and x12, x12, #0xffff0', 'str q5, [x2, x9]', 'ubfiz x9, x11, #4, #16',
    'ldr q0, [x3, x8]', 'lsr x11, x11, #44', 'ldr q1, [x3, x9]', 'and x11, x11, #0xffff0',
    'ldr q2, [x3, x10]', 'ldr q3, [x3, x13]', 'ldr q4, [x3, x14]', 'ldr q5, [x3, x15]',
    'ldr q6, [x3, x12]', 'ldr q7, [x3, x11]', 'str q0, [x2, x8]', 'str q1, [x2, x9]',
    'str q2, [x2, x10]', 'str q3, [x2, x13]', 'str q4, [x2, x14]', 'str q5, [x2, x15]',
    'ldp x8, x10, [x0, #0x30]', 'str q6, [x2, x12]', 'ldp x9, x12, [x1, #0x30]', 'lsr x14, x8, #12',
    'lsr x16, x8, #28', 'str q7, [x2, x11]', 'ubfiz x11, x8, #4, #16', 'lsr x8, x8, #44',
    'and x14, x14, #0xffff0', 'ubfiz x13, x9, #4, #16', 'lsr x15, x9, #12', 'lsr x17, x9, #28',
    'lsr x9, x9, #44', 'and x15, x15, #0xffff0', 'and x16, x16, #0xffff0', 'and x17, x17, #0xffff0',
    'and x8, x8, #0xffff0', 'and x9, x9, #0xffff0', 'ldr q0, [x3, x11]', 'ldr q1, [x3, x13]',
    'ldr q2, [x3, x14]', 'ldr q3, [x3, x15]', 'ldr q4, [x3, x16]', 'ldr q5, [x3, x17]',
    'ldr q6, [x3, x8]', 'ldr q7, [x3, x9]', 'str q0, [x2, x11]', 'lsr x11, x10, #12',
    'str q1, [x2, x13]', 'lsr x13, x12, #12', 'str q2, [x2, x14]', 'lsr x14, x10, #28',
    'str q3, [x2, x15]', 'lsr x15, x12, #28', 'str q4, [x2, x16]', 'and x11, x11, #0xffff0',
    'str q5, [x2, x17]', 'and x13, x13, #0xffff0', 'str q6, [x2, x8]', 'ubfiz x8, x10, #4, #16',
    'str q7, [x2, x9]', 'ubfiz x9, x12, #4, #16', 'lsr x10, x10, #44', 'lsr x12, x12, #44',
    'and x14, x14, #0xffff0', 'and x15, x15, #0xffff0', 'and x10, x10, #0xffff0', 'and x12, x12, #0xffff0',
    'ldr q0, [x3, x8]', 'ldr q1, [x3, x9]', 'ldr q2, [x3, x11]', 'ldr q3, [x3, x13]',
    'ldr q4, [x3, x14]', 'ldr q5, [x3, x15]', 'ldr q6, [x3, x10]', 'ldr q7, [x3, x12]',
    'str q0, [x2, x8]', 'str q1, [x2, x9]', 'str q2, [x2, x11]', 'str q3, [x2, x13]',
    'str q4, [x2, x14]', 'str q5, [x2, x15]', 'str q6, [x2, x10]', 'str q7, [x2, x12]',
]
CB16 = [
    'str x21, [sp, #-0x20]!', 'add x8, x1, #0x8', 'add x9, x0, #0x8', 'mov x10, #-0x2',
    'stp x20, x19, [sp, #0x10]', 'ldp x19, x5, [x9, #-0x8]', 'add x9, x9, #0x10', 'add x10, x10, #0x2',
    'ldp x20, x6, [x8, #-0x8]', 'add x8, x8, #0x10', 'cmp x10, #0x6', 'ubfiz x11, x19, #4, #16',
    'lsr x13, x19, #12', 'lsr x15, x19, #28', 'ubfiz x16, x5, #4, #16', 'ubfiz x12, x20, #4, #16',
    'lsr x14, x20, #12', 'ubfiz x17, x6, #4, #16', 'lsr x0, x5, #12', 'lsr x1, x6, #12',
    'lsr x4, x5, #28', 'lsr x7, x6, #28', 'lsr x5, x5, #44', 'lsr x6, x6, #44',
    'lsr x21, x20, #28', 'lsr x19, x19, #44', 'lsr x20, x20, #44', 'and x13, x13, #0xffff0',
    'and x14, x14, #0xffff0', 'and x15, x15, #0xffff0', 'and x0, x0, #0xffff0', 'and x1, x1, #0xffff0',
    'and x4, x4, #0xffff0', 'and x7, x7, #0xffff0', 'and x5, x5, #0xffff0', 'and x6, x6, #0xffff0',
    'and x21, x21, #0xffff0', 'and x19, x19, #0xffff0', 'and x20, x20, #0xffff0', 'ldr q0, [x3, x16]',
    'ldr q1, [x3, x17]', 'ldr q2, [x3, x11]', 'ldr q3, [x3, x12]', 'ldr q4, [x3, x0]',
    'ldr q5, [x3, x1]', 'ldr q6, [x3, x4]', 'ldr q7, [x3, x7]', 'ldr q16, [x3, x5]',
    'ldr q17, [x3, x6]', 'ldr q18, [x3, x13]', 'ldr q19, [x3, x14]', 'ldr q20, [x3, x15]',
    'ldr q21, [x3, x21]', 'ldr q22, [x3, x19]', 'ldr q23, [x3, x20]', 'str q2, [x2, x11]',
    'str q3, [x2, x12]', 'str q18, [x2, x13]', 'str q19, [x2, x14]', 'str q20, [x2, x15]',
    'str q21, [x2, x21]', 'str q22, [x2, x19]', 'str q23, [x2, x20]', 'str q0, [x2, x16]',
    'str q1, [x2, x17]', 'str q4, [x2, x0]', 'str q5, [x2, x1]', 'str q6, [x2, x4]',
    'str q7, [x2, x7]', 'str q16, [x2, x5]', 'str q17, [x2, x6]', 'b.lo 0x404 <verus_fixkey_pristine_b16+0x14>',
    'ldp x20, x19, [sp, #0x10]', 'ldr x21, [sp], #0x20',
]


def miner_code(lines, remap):
    """the compiled code with its registers moved off the harness's x4-x7 and its loop branch on a local label"""
    out = ["mov x0, x6", "add x1, x6, #64"]
    for i, x in enumerate(lines):
        for a, b in remap.items():
            x = re.sub(r"\b" + a + r"\b", b, x)
        if x.startswith("b.lo "):
            x = "b.lo 2b"
        if remap and i == 5:
            out.append("2:")
        out.append(x)
    return out


MIDX = [8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 19, 20, 21, 22, 23, 24]


def restore_m(n):
    """hand-scheduled restore from the 16-bit journal (fixrand at x6, fixrandex at x6 + 64), n positions per batch:
    the next batch's journal words load in front of this batch's key loads, and each store is followed by the
    extraction of the next batch's position that reuses its index register, so the index work pairs with the stores"""
    nb, nw = 64 // n, n // 4
    words = [0, 1, 25, 26][:nw]

    def wload(b):
        if n == 16:
            return [f"ldp x0, x1, [x6, #{16 * b}]", f"ldp x25, x26, [x6, #{64 + 16 * b}]"]
        return [f"ldr x0, [x6, #{8 * b}]", f"ldr x1, [x6, #{64 + 8 * b}]"]

    def ext(j):
        w, k = words[j // 4], j % 4
        r = MIDX[j]
        return [f"and x{r}, x{w}, #0xffff", f"ubfx x{r}, x{w}, #16, #16", f"ubfx x{r}, x{w}, #32, #16", f"lsr x{r}, x{w}, #48"][k]
    out = wload(0) + [ext(j) for j in range(n)]
    for b in range(nb):
        out += wload(b + 1) if b + 1 < nb else []
        out += [f"ldr q{16 + j}, [x3, x{MIDX[j]}, lsl #4]" for j in range(n)]
        for j in range(n):
            out.append(f"str q{16 + j}, [x2, x{MIDX[j]}, lsl #4]")
            if b + 1 < nb:
                out.append(ext(j))
    return out

# clang 21.1.8's frame around the miner's asm form of restore_m(16) (verus_fixkey_pristine_b16 at the next commit): it
# needs x19-x24 for the positions, words and the four pointers, so it saves three pairs and moves the arguments
CM16_PRO = ["stp x24, x23, [sp, #-0x30]!", "stp x22, x21, [sp, #0x10]", "mov x21, x3", "stp x20, x19, [sp, #0x20]",
            "mov x22, x2", "mov x23, x1", "mov x24, x0"]
CM16_EPI = ["ldp x20, x19, [sp, #0x20]", "ldp x22, x21, [sp, #0x10]", "ldp x24, x23, [sp], #0x30"]


def restore_m16i():
    """restore_m(16) with each journal word loaded into the register of the last position it gives (LDR X), so the
    miner's form needs 20 registers instead of 24 (one saved pair, no argument moves; modelled by one STP / LDP pair).
    The words load right after the store that frees their register, and the unpacking follows two stores later, paired
    with the next group's stores; the last group's unpacking moves into the next batch's loads, after its first twelve"""
    R = MIDX

    def wl(i, b):
        return f"ldr x{R[4 * i + 3]}, [x6, #{(64 if i >= 2 else 0) + 16 * b + 8 * (i % 2)}]"

    def ex(i):
        w = R[4 * i + 3]
        return [f"and x{R[4 * i]}, x{w}, #0xffff", f"ubfx x{R[4 * i + 1]}, x{w}, #16, #16",
                f"ubfx x{R[4 * i + 2]}, x{w}, #32, #16", f"lsr x{w}, x{w}, #48"]
    out = ["stp x19, x20, [sp, #-16]!"] + [wl(i, 0) for i in range(4)] + [x for i in range(4) for x in ex(i)]
    for b in range(4):
        if b == 0:
            out += [f"ldr q{16 + j}, [x3, x{R[j]}, lsl #4]" for j in range(16)]
        else:
            out += [f"ldr q{16 + j}, [x3, x{R[j]}, lsl #4]" for j in range(12)] + ex(3)
            out += [f"ldr q{16 + j}, [x3, x{R[j]}, lsl #4]" for j in range(12, 16)]
        pend = []
        for i in range(4):
            for k in range(4):
                j = 4 * i + k
                out.append(f"str q{16 + j}, [x2, x{R[j]}, lsl #4]")
                if pend:
                    x = pend.pop(0)
                    if x:
                        out.append(x)
            if b < 3:
                out.append(wl(i, b + 1))
                if i < 3:
                    pend += [None, None] + ex(i)
        out += [x for x in pend if x]
    return out + ["ldp x19, x20, [sp], #16"]


def restore_x(rk, rp):          # integer registers: address add, LDP X, address add, STP X; four positions per batch,
    sets = [[8, 9, 10, 11], [25, 26, 27, 28]]   # the next batch's positions loaded one batch ahead
    out = journal(0, sets[0])
    for b in range(16):
        r = sets[b % 2]
        out += [f"add x{12 + j}, {rp}, x{r[j]}, lsl #4" for j in range(4)]
        out += journal(b + 1, sets[(b + 1) % 2]) if b < 15 else []
        out += [f"ldp x{DATA[j][0]}, x{DATA[j][1]}, [x{12 + j}]" for j in range(4)]
        out += [f"add x{12 + j}, {rk}, x{r[j]}, lsl #4" for j in range(4)]
        out += [f"stp x{DATA[j][0]}, x{DATA[j][1]}, [x{12 + j}]" for j in range(4)]
    return out


def restore_x4(rk, rk8, rp, rp8):   # integer, journal of byte offsets: two LDR X and two STR X per position, no adds
    sets = [[8, 9, 10, 11], [25, 26, 29, 30]]   # x1 is the Haraka key base in the h variants
    out = journal(0, sets[0])
    for b in range(16):
        r = sets[b % 2]
        for j in range(4):
            out += [f"ldr x{DATA[j][0]}, [{rp}, x{r[j]}]", f"ldr x{DATA[j][1]}, [{rp8}, x{r[j]}]"]
        out += journal(b + 1, sets[(b + 1) % 2]) if b < 15 else []
        for j in range(4):
            out += [f"str x{DATA[j][0]}, [{rk}, x{r[j]}]", f"str x{DATA[j][1]}, [{rk8}, x{r[j]}]"]
    return out


def haraka_slots(hoist):
    """Haraka512-like block: 5 rounds x 4 blocks x (AESE 0 + AESMC, AESE k + AESMC, EOR k'), the 8-zip mix, round keys
    by LDP Q (x1 = buf + 1024). hoist = None: each round loads its keys; 4: round 4 also loads round 5's (v24..v31);
    3: round 3 loads rounds 3-5 (v16..v31, v6, v7, v9..v14). Returns the slots and the first slot after the last key load."""
    s = [["ldp q0, q1, [x1, #768]"], ["ldp q2, q3, [x1, #800]"]]
    kr = {r: list(range(16, 24)) for r in range(5)}
    first = {None: 99, 4: 3, 3: 2}[hoist]
    if hoist == 4:
        kr[4] = list(range(24, 32))
    if hoist == 3:
        kr[3] = list(range(24, 32))
        kr[4] = [6, 7, 9, 10, 11, 12, 13, 14]
    start = 0
    for r in range(5):
        rounds = [r] if r < first else (list(range(r, 5)) if r == first else [])
        for rr in rounds:
            s += [[f"ldp q{kr[rr][i]}, q{kr[rr][i + 1]}, [x1, #{128 * rr + 16 * i}]"] for i in range(0, 8, 2)]
        if r == first:
            start = len(s)
        k = kr[r]
        s += [[f"aese v{b}.16b, v8.16b", f"aesmc v{b}.16b, v{b}.16b"] for b in range(4)]
        s += [[f"aese v{b}.16b, v{k[2 * b]}.16b", f"aesmc v{b}.16b, v{b}.16b"] for b in range(4)]
        s += [[f"eor v{b}.16b, v{b}.16b, v{k[2 * b + 1]}.16b"] for b in range(4)]
        s += [[x] for x in MIX]
    s += [["ldp q12, q13, [x1, #768]"], ["ldp q14, q15, [x1, #800]"]]   # feed-forward input, loaded again
    s += [[f"eor v{b}.16b, v{b}.16b, v{12 + b}.16b"] for b in range(4)]
    s += [["zip2 v4.2d, v0.2d, v1.2d"], ["zip1 v5.2d, v2.2d, v3.2d"], ["stp q4, q5, [x1, #832]"]]
    return s, start


def proxy_slots():
    """one clhash-like round: selector to the two key positions, two key loads, a PMULL, two key stores, the row
    (LDP Q) and the 2.3 step's chain with its two dependent PMULLs"""
    return [[x] for x in [
        "fmov x9, d1", "and x10, x9, #0x1ff0", "and x11, x25, x9, lsr #28", "ldr q2, [x2, x10]", "ldr q3, [x2, x11]",
        "ldp q5, q4, [x0, #896]", "eor v2.16b, v2.16b, v1.16b", "pmull2 v6.1q, v2.2d, v3.2d", "eor v3.16b, v3.16b, v6.16b",
        "str q3, [x2, x10]", "str q2, [x2, x11]", "eor v2.16b, v2.16b, v5.16b", "eor v5.16b, v3.16b, v2.16b",
        "dup v3.2d, v5.d[0]", "pmull2 v3.1q, v5.2d, v3.2d", "eor v2.16b, v7.16b, v3.16b", "eor v3.16b, v2.16b, v4.16b",
        "eor v1.16b, v1.16b, v2.16b", "dup v4.2d, v3.d[0]", "pmull2 v3.1q, v3.2d, v4.2d", "eor v1.16b, v1.16b, v3.16b"]]


def proxy_row(kind):
    """proxy_slots() with the row's address taken from the selector as the miner does (x12 = buf + 64 * (selector & 3)):
    r0 = the row's two step words by LDP Q where the compiled clhash loads them (after the round's key loads);
    rs = both split (LDR D + LDR X) right after the row address, before the key loads, with each INS just before
    its word's first use; rsl = split where the LDP Q was, INS just before use"""
    sl = [x for s in proxy_slots() for x in s]
    i = sl.index("ldp q5, q4, [x0, #896]")
    head = sl[:3] + ["ubfiz x12, x9, #6, #2", "add x12, x0, x12"]
    rest = sl[3:i] + sl[i + 1:]
    sp = ["ldr d5, [x12, #32]", "ldr x13, [x12, #40]", "ldr d4, [x12, #48]", "ldr x14, [x12, #56]"]

    def ins_at_use(seq):
        out = []
        for x in seq:
            if x == "eor v2.16b, v2.16b, v5.16b":
                out.append("ins v5.d[1], x13")
            if x == "eor v3.16b, v2.16b, v4.16b":
                out.append("ins v4.d[1], x14")
            out.append(x)
        return out
    if kind == 'r0':
        j = rest.index("eor v2.16b, v2.16b, v1.16b")
        return head + rest[:j] + ["ldp q5, q4, [x12, #32]"] + rest[j:]
    if kind == 'rs':
        return head + sp + ins_at_use(rest)
    j = rest.index("eor v2.16b, v2.16b, v1.16b")
    return head + ins_at_use(rest[:j] + sp + rest[j:])


def proxy_restore(kind):       # two positions of the other key per round (journal offset \o), into keyb (x1)
    if kind == 'x4':            # byte-offset journal (jo): 64-bit integer loads and stores only, x26 = keyb + 8, x27 = pristine + 8
        return ["ldp w12, w13, [x6, #\\o]", "ldr x16, [x3, x12]", "ldr x17, [x27, x12]", "ldr x19, [x3, x13]",
                "ldr x20, [x27, x13]", "str x16, [x1, x12]", "str x17, [x26, x12]", "str x19, [x1, x13]", "str x20, [x26, x13]"]
    if kind == 'q':
        return ["ldp w12, w13, [x6, #\\o]", "ldr q24, [x3, x12, lsl #4]", "ldr q25, [x3, x13, lsl #4]",
                "str q24, [x1, x12, lsl #4]", "str q25, [x1, x13, lsl #4]"]
    return ["ldp w12, w13, [x6, #\\o]", "add x14, x3, x12, lsl #4", "add x15, x3, x13, lsl #4", "ldp x16, x17, [x14]",
            "ldp x19, x20, [x15]", "add x14, x1, x12, lsl #4", "add x15, x1, x13, lsl #4", "stp x16, x17, [x14]",
            "stp x19, x20, [x15]"]


CHK = [   # clang 21.1.8's haraka512_keyed for the phone (x0 = out, x1 = in, x2 = rc), without its ret
    'ld1 { v1.2d, v2.2d, v3.2d, v4.2d }, [x1]', 'movi v0.2d, #0', 'ldp q5, q6, [x2]',
    'ldr w9, [x1, #0x34]', 'aese v1.16b, v0.16b', 'aesmc v1.16b, v1.16b', 'aese v2.16b, v0.16b',
    'aesmc v2.16b, v2.16b', 'aese v3.16b, v0.16b', 'aesmc v3.16b, v3.16b', 'aese v4.16b, v0.16b',
    'aesmc v4.16b, v4.16b', 'aese v1.16b, v5.16b', 'aesmc v1.16b, v1.16b', 'ldp q5, q7, [x2, #0x40]',
    'eor v5.16b, v1.16b, v5.16b', 'aese v2.16b, v6.16b', 'aesmc v2.16b, v2.16b', 'ldp q6, q16, [x2, #0x20]',
    'eor v7.16b, v2.16b, v7.16b', 'aese v3.16b, v6.16b', 'aesmc v3.16b, v3.16b', 'ldp q6, q17, [x2, #0x60]',
    'eor v6.16b, v3.16b, v6.16b', 'aese v4.16b, v16.16b', 'aesmc v4.16b, v4.16b', 'uzp2 v16.4s, v5.4s, v6.4s',
    'eor v17.16b, v4.16b, v17.16b', 'trn2 v4.4s, v6.4s, v5.4s', 'zip1 v1.4s, v6.4s, v5.4s',
    'zip2 v2.4s, v5.4s, v6.4s', 'uzp2 v3.4s, v16.4s, v5.4s', 'mov v4.s[2], v17.s[1]', 'mov v1.s[2], v17.s[0]',
    'mov v2.s[2], v7.s[2]', 'mov v3.s[2], v7.s[3]', 'mov v4.s[3], v7.s[1]', 'mov v1.s[3], v7.s[0]',
    'ldp q5, q7, [x2, #0xa0]', 'mov v3.s[3], v17.s[3]', 'mov v2.s[3], v17.s[2]', 'aese v4.16b, v0.16b',
    'aesmc v4.16b, v4.16b', 'aese v1.16b, v0.16b', 'aesmc v1.16b, v1.16b', 'aese v3.16b, v0.16b',
    'aesmc v3.16b, v3.16b', 'aese v2.16b, v0.16b', 'aesmc v2.16b, v2.16b', 'aese v4.16b, v5.16b',
    'aesmc v4.16b, v4.16b', 'ldp q6, q5, [x2, #0x80]', 'aese v2.16b, v7.16b', 'aesmc v2.16b, v2.16b',
    'aese v3.16b, v6.16b', 'aesmc v3.16b, v3.16b', 'ldp q6, q17, [x2, #0xe0]', 'aese v1.16b, v5.16b',
    'aesmc v1.16b, v1.16b', 'eor v6.16b, v4.16b, v6.16b', 'ldp q16, q4, [x2, #0xc0]', 'eor v7.16b, v2.16b, v17.16b',
    'eor v16.16b, v3.16b, v16.16b', 'eor v17.16b, v1.16b, v4.16b', 'uzp2 v5.4s, v16.4s, v6.4s',
    'trn2 v3.4s, v6.4s, v16.4s', 'zip2 v2.4s, v16.4s, v6.4s', 'zip1 v1.4s, v6.4s, v16.4s',
    'uzp2 v4.4s, v5.4s, v16.4s', 'mov v3.s[2], v7.s[1]', 'mov v2.s[2], v17.s[2]', 'mov v1.s[2], v7.s[0]',
    'mov v4.s[2], v17.s[3]', 'mov v3.s[3], v17.s[1]', 'mov v2.s[3], v7.s[2]', 'mov v1.s[3], v17.s[0]',
    'mov v4.s[3], v7.s[3]', 'aese v3.16b, v0.16b', 'aesmc v3.16b, v3.16b', 'ldp q5, q7, [x2, #0x120]',
    'aese v2.16b, v0.16b', 'aesmc v2.16b, v2.16b', 'aese v4.16b, v0.16b', 'aesmc v4.16b, v4.16b',
    'aese v3.16b, v5.16b', 'aesmc v3.16b, v3.16b', 'ldp q6, q5, [x2, #0x100]', 'aese v1.16b, v0.16b',
    'aesmc v1.16b, v1.16b', 'aese v2.16b, v7.16b', 'aesmc v2.16b, v2.16b', 'aese v4.16b, v6.16b',
    'aesmc v4.16b, v4.16b', 'ldp q6, q17, [x2, #0x160]', 'aese v1.16b, v5.16b', 'aesmc v1.16b, v1.16b',
    'eor v6.16b, v3.16b, v6.16b', 'ldp q16, q3, [x2, #0x140]', 'eor v7.16b, v2.16b, v17.16b',
    'eor v4.16b, v4.16b, v16.16b', 'eor v16.16b, v1.16b, v3.16b', 'uzp2 v5.4s, v4.4s, v6.4s',
    'trn2 v2.4s, v6.4s, v4.4s', 'zip2 v3.4s, v4.4s, v6.4s', 'uzp2 v1.4s, v5.4s, v4.4s', 'mov v2.s[2], v7.s[1]',
    'mov v3.s[2], v16.s[2]', 'zip1 v4.4s, v6.4s, v4.4s', 'mov v1.s[2], v16.s[3]', 'mov v2.s[3], v16.s[1]',
    'mov v3.s[3], v7.s[2]', 'mov v4.s[2], v7.s[0]', 'mov v1.s[3], v7.s[3]', 'aese v2.16b, v0.16b',
    'aesmc v2.16b, v2.16b', 'ldp q5, q7, [x2, #0x1a0]', 'aese v3.16b, v0.16b', 'aesmc v3.16b, v3.16b',
    'aese v1.16b, v0.16b', 'aesmc v1.16b, v1.16b', 'aese v2.16b, v5.16b', 'aesmc v2.16b, v2.16b',
    'ldp q6, q5, [x2, #0x180]', 'aese v3.16b, v7.16b', 'aesmc v3.16b, v3.16b', 'mov v4.s[3], v16.s[0]',
    'aese v1.16b, v6.16b', 'aesmc v1.16b, v1.16b', 'ldp q6, q7, [x2, #0x1e0]', 'aese v4.16b, v0.16b',
    'aesmc v4.16b, v4.16b', 'eor v2.16b, v2.16b, v6.16b', 'ldp q16, q6, [x2, #0x1c0]', 'eor v3.16b, v3.16b, v7.16b',
    'eor v1.16b, v1.16b, v16.16b', 'aese v4.16b, v5.16b', 'aesmc v4.16b, v4.16b', 'trn2 v1.4s, v2.4s, v1.4s',
    'eor v2.16b, v4.16b, v6.16b', 'mov v1.s[2], v3.s[1]', 'mov v1.s[3], v2.s[1]', 'aese v1.16b, v0.16b',
    'ldr q0, [x2, #0x220]', 'aesmc v1.16b, v1.16b', 'aese v1.16b, v0.16b', 'ldr q0, [x2, #0x260]',
    'aesmc v1.16b, v1.16b', 'eor v0.16b, v1.16b, v0.16b', 'mov w8, v0.s[2]', 'eor w8, w8, w9', 'str w8, [x0, #0x1c]',
]


def haraka_cc():
    """the compiled haraka512_keyed on the harness's free registers: x10 = out, x11 = in, x12 = rc"""
    out = []
    for x in CHK:
        for a, b in (("x0", "x10"), ("x1", "x11"), ("x2", "x12")):
            x = re.sub(r"\b" + a + r"\b", b, x)
        out.append(x)
    return out


HG = [13, 14, 15, 16, 17, 19, 20, 21]     # integer registers for the high halves of split key loads


def haraka_m(load, where):
    """the same pruned Haraka512 (out word 7 only, as haraka512_keyed computes it) written by hand with the 8-zip mix:
    v0 = 0, v1..v4 = the state, v5..v8 = mix temporaries, round keys in v16..v23 (even rounds) / v24..v31 (odd).
    load: 'pq' LDP Q, 'q' LDR Q, 'split' LDR D + LDR X + INS, 'none' no key loads (the floor);
    where: 'late' = each key just before its first use, 'early' = round r + 1's keys spread through round r"""
    keys = [list(range(8 * r, 8 * r + 8)) for r in range(4)] + [[34, 38]]

    def reg(r, j):
        return (16 if r % 2 == 0 else 24) + j

    def loads(r, js):
        """load instructions for keys js of round r: a list of (instruction, delay) with delay = slots to wait"""
        o = []
        if load == 'none':
            return o
        if load == 'pq' and r < 4:
            for j in js[::2]:
                o.append([f"ldp q{reg(r, j)}, q{reg(r, j + 1)}, [x12, #{16 * keys[r][j]}]"])
        elif load in ('pq', 'q'):
            for j in js:
                o.append([f"ldr q{reg(r, j)}, [x12, #{16 * keys[r][j]}]"])
        else:
            for j in js:
                o.append([f"ldr d{reg(r, j)}, [x12, #{16 * keys[r][j]}]", f"ldr x{HG[j]}, [x12, #{16 * keys[r][j] + 8}]",
                          None, f"ins v{reg(r, j)}.d[1], x{HG[j]}"])
        return o

    def rnd(r):
        if r == 4:
            return [["aese v3.16b, v0.16b", "aesmc v3.16b, v3.16b"], [f"aese v3.16b, v{reg(4, 0)}.16b", "aesmc v3.16b, v3.16b"],
                    [f"eor v3.16b, v3.16b, v{reg(4, 1)}.16b"]]
        sl = [[f"aese v{1 + b}.16b, v0.16b", f"aesmc v{1 + b}.16b, v{1 + b}.16b"] for b in range(4)]
        sl += [[f"aese v{1 + b}.16b, v{reg(r, b)}.16b", f"aesmc v{1 + b}.16b, v{1 + b}.16b"] for b in range(4)]
        sl += [[f"eor v{1 + b}.16b, v{1 + b}.16b, v{reg(r, 4 + b)}.16b"] for b in range(4)]
        if r < 3:
            sl += [[x] for x in MIX4R]
        else:
            sl += [["zip1 v7.4s, v3.4s, v4.4s"], ["zip1 v5.4s, v1.4s, v2.4s"], ["zip2 v3.4s, v7.4s, v5.4s"]]
        return sl

    def place(slots, groups, positions):
        """groups[i] (a list with None = wait one slot) starting before slot positions[i]"""
        ins = {}
        for g, p0 in zip(groups, positions):
            p = p0
            for x in g:
                if x is None:
                    p += 1
                    continue
                ins.setdefault(p, []).append(x)
                if load == 'split':
                    p += 1
        return merge(slots, ins)
    out = ["ld1 {v1.2d, v2.2d, v3.2d, v4.2d}, [x11]", "movi v0.2d, #0", "ldr w9, [x11, #52]"]
    if where == 'early':
        pre = loads(0, list(range(8)))
        out = [x for g in pre for x in g if x is not None] + out if load != 'split' else \
            [g[0] for g in pre] + [g[1] for g in pre] + out + [g[3] for g in pre]
    for r in range(5):
        sl = rnd(r)
        if where == 'late':
            if r < 4:
                gs = loads(r, [0, 1]) + loads(r, [2, 3]) + loads(r, [4, 5]) + loads(r, [6, 7])
                pos = {'pq': [4, 6, 8, 10], 'q': [4, 5, 6, 7, 8, 9, 10, 11], 'split': [0, 1, 2, 3, 4, 5, 6, 7]}.get(load, [])
                if r == 3 and load == 'split':      # the last round has three slots: its two keys load in the last mix
                    gs, pos = gs + loads(4, [0, 1]), pos + [len(sl) - 6, len(sl) - 5]
            else:
                gs = loads(4, [0, 1]) if load != 'split' else []
                pos = [1, 2]
            out += place(sl, gs, pos[:len(gs)])
        else:
            if r < 4:
                gs = loads(r + 1, list(range(8)) if r < 3 else [0, 1])
                n = len(sl)
                pos = [i * (n - 4) // max(1, len(gs)) for i in range(len(gs))]
                out += place(sl, gs, pos)
            else:
                out += [x for s in sl for x in s]
    return out + ["mov w8, v3.s[2]", "eor w8, w8, w9", "str w8, [x10, #28]"]


MIX4R = ["zip1 v5.4s, v1.4s, v2.4s", "zip2 v6.4s, v1.4s, v2.4s", "zip1 v7.4s, v3.4s, v4.4s", "zip2 v8.4s, v3.4s, v4.4s",
         "zip2 v1.4s, v6.4s, v8.4s", "zip1 v2.4s, v7.4s, v5.4s", "zip2 v3.4s, v7.4s, v5.4s", "zip1 v4.4s, v6.4s, v8.4s"]


add("empty", 0, 1, 4000000, [])
for k in ['n0', 'q', 'pq', 'd', 'x', 'px', 'split', 'gpr', 'sq', 'spx']:
    add("s_" + k, 1, 1, 500000, stream_unit(k), rept=4)
for k in ['sd', 'sdp', 'sx']:
    add("s_" + k, 1, 1, 500000, stream_unit(k), rept=4)
add("s_sst", 1, 1, 500000, stream_unit('sst'), rept=4, init=[f"add x{XR[k]}, x0, #{256 + 16 * k + 8}" for k in range(8)])
add("s_ldl", 1, 1, 500000, stream_unit('ldl'), rept=4, init=[f"add x{XR[k]}, x0, #{16 * k + 8}" for k in range(8)])
add("s_pdd", 1, 1, 500000, stream_unit('pdd'), rept=4)
for k in ['n0', 'q', 'pq', 'd', 'split', 'gpr']:
    add("c_" + k, 2, 2, 500000, chain_unit((8, 9), (10, 11), k) + chain_unit((10, 11), (8, 9), k), rept=2)
for k in ['q', 'split', 'gpr', 'd']:
    add("k_" + k, 3, 1, 1000000, key_unit(k), rept=4)
add("r_q", 4, 1, 200000, restore_q("x2", "x3"), restore=1)
add("r_q16", 4, 1, 200000, restore_q16("x2", "x3"), restore=1)
add("r_qo", 4, 1, 200000, restore_qo("x2", "x3"), restore=1)
add("r_x", 4, 1, 200000, restore_x("x2", "x3"), restore=1)
add("r_x4", 4, 1, 200000, restore_x4("x2", "x28", "x3", "x27"), restore=1, joff=32)
add("r_cb4", 4, 1, 200000, miner_code(CB4, {}), restore=1, joff=48)
add("r_cb16", 4, 1, 200000, miner_code(CB16, {"x4": "x22", "x5": "x23", "x6": "x24", "x7": "x29"}), restore=1, joff=48)
add("r_m16", 4, 1, 200000, restore_m(16), restore=1, joff=48)
add("r_m8", 4, 1, 200000, restore_m(8), restore=1, joff=48)
add("r_cm16", 4, 1, 200000, CM16_PRO + restore_m(16) + CM16_EPI, restore=1, joff=48)
add("r_m16i", 4, 1, 200000, restore_m16i(), restore=1, joff=48)
HI = ["add x1, x0, #1024", "movi v8.2d, #0"]
h0, _ = haraka_slots(None)
h4, s4 = haraka_slots(4)
h3, s3 = haraka_slots(3)
add("h", 5, 1, 200000, spread(h0, []), init=HI)
add("h_q", 5, 1, 200000, spread(h0, restore_q("x2", "x3")), restore=1, init=HI)
add("h_x", 5, 1, 200000, spread(h0, restore_x("x2", "x3")), restore=1, init=HI)
add("h_x345", 5, 1, 200000, spread(h3, restore_x("x2", "x3"), s3), restore=1, init=HI)
add("h_x45", 5, 1, 200000, spread(h4, restore_x("x2", "x3"), s4), restore=1, init=HI)
X4 = restore_x4("x2", "x28", "x3", "x27")
add("h_x4", 5, 1, 200000, spread(h0, X4), restore=1, joff=32, init=HI)
add("h_x4345", 5, 1, 200000, spread(h3, X4, s3), restore=1, joff=32, init=HI)
add("h_x445", 5, 1, 200000, spread(h4, X4, s4), restore=1, joff=32, init=HI)
macros.append(("PR_N", [x for s in proxy_slots() for x in s]))
for name, kind in (("PR_Q", 'q'), ("PR_X", 'x'), ("PR_X4", 'x4')):
    items = proxy_restore(kind)
    macros.append((name, items[:1] + spread(proxy_slots(), items[1:], 2)))
OFFS = ",".join(str(8 * r) for r in range(32))
add("p", 6, 1, 40000, [f".irp o, {OFFS}", "PR_N \\o", ".endr"])
add("p_q", 6, 1, 40000, [f".irp o, {OFFS}", "PR_Q \\o", ".endr"], restore=2)
add("p_x", 6, 1, 40000, [f".irp o, {OFFS}", "PR_X \\o", ".endr"], restore=2)
add("p_x4", 6, 1, 40000, [f".irp o, {OFFS}", "PR_X4 \\o", ".endr"], restore=2, joff=32)
for k in ('r0', 'rs', 'rsl'):
    macros.append((f"PR_{k.upper()}", proxy_row(k)))
    add(f"p_{k}", 6, 1, 40000, [f".irp o, {OFFS}", f"PR_{k.upper()} \\o", ".endr"])
HM = ["add x10, x0, #3072", "add x11, x0, #2048", "add x12, x2, #1600"]
add("hm_cc", 7, 1, 200000, haraka_cc(), init=HM)
for ld, wh in (('pq', 'late'), ('pq', 'early'), ('q', 'early'), ('split', 'early'), ('split', 'late'), ('none', 'early')):
    add(f"hm_{ld}{wh[0]}", 7, 1, 200000, haraka_m(ld, wh), init=HM)


def c(line):
    return '"' + line.replace('\\', '\\\\').replace('"', '\\"') + '\\n"'


HEAD = r'''/* a53load CPU...: what does the Cortex-A53 pay for 128-bit loads, and can the key restore hide under NEON work?
 * (S8 code plan step 2, 2026-12-26.) Not part of the miner. GENERATED by tests/a53load_gen.py: change that, not this.
 * tools/phone-perf.sh mode "jump" with sels COMMIT:a53load builds it (clang -O2) and runs it as root on each listed cpu.
 *
 * ncnn's A53 notes (fmla code): a 128-bit vector load cannot dual-issue and holds issue 2 cycles, a 64-bit vector load
 * 1 cycle, a 64-bit integer load pairs with NEON for free, and a 64-bit insert pairs with a 64-bit load. A 2.3 hash on
 * the A53 has ~350 128-bit loads (clhash ~250, restore 64, Haraka 35); nothing in the miner works around them yet.
 * Every line is cycles per unit net of the empty loop, with instructions and L1 data refills per unit:
 *   s_*   stream: 8 chains of AESE+AESMC / EOR / PMULL2 (32 NEON instructions, issue-bound), plus 8 loads or stores of
 *         one form, one per three slots, into registers nothing reads: n0 none, q LDR Q, pq LDP Q (4 x 2), d LDR D,
 *         x LDR X, px LDP X, split LDR D + LDR X + INS (ncnn's form), gpr LDP X + FMOV D + INS, sq STR Q, spx STP X,
 *         sd STR D, sdp STP D (4 x 2), sst a 128-bit value stored as STR D + ST1 of the high lane, sx STR X,
 *         ldl a 128-bit value loaded as LDR D + LD1 of the high lane, pdd LDP D (4 x 2)
 *   c_*   chain: the 2.3 step's latency-bound chain (two dependent PMULL2s, 10 NEON instructions), whose two row
 *         operands come from loads issued one unit earlier (like the row LDP Q at the round head): same forms
 *   k_*   key load on the chain: FMOV X <- acc, AND, load key[index], EOR, PMULL2, EOR; q, split, gpr, d (d is 64 bits
 *         only, the latency floor)
 *   r_*   restore of 64 key positions from the pristine copy: q = the miner's _b4 (LDR Q / STR Q, eight per batch),
 *         q16 = sixteen per batch, qo = batches of eight with the next batch's loads before this batch's stores,
 *         x = integer (ADD + LDP X + ADD + STP X, four per batch), x4 = integer from byte offsets (2 LDR X + 2 STR X)
 *         cb4 / cb16 = the miner's own compiled _b4 / _b16 (clang 21.1.8, the phone's flags) from the miner's 16-bit
 *         journal; m16 / m8 = hand-scheduled from that journal, 16 / 8 per batch, the next batch's journal words
 *         loaded early and its index arithmetic paired with this batch's stores
 *         cm16 = m16 inside the frame clang builds around the miner's asm form of it (three saved pairs, four
 *         argument moves); m16i = m16 with each journal word loaded into its last position's register (20 registers,
 *         one saved pair)
 *   h*    a Haraka512-like block (5 rounds, 40 AESE+AESMC pairs, 32 mix zips, 20 key LDP Q): h alone; h_q / h_x /
 *         h_x4 with the q / x / x4 restore spread through it; h_x345 / h_x45 / h_x4345 / h_x445 the same only after
 *         the last round key is loaded, with rounds 3-5 / 4-5's keys loaded early (the miner's Haraka reads its keys
 *         from the mutated key, so the restore cannot start before its last key load)
 *   p*    a 32-round clhash-like proxy (key loads and stores at indices from the accumulator, the row, the 2.3
 *         chain): p alone, p_q / p_x / p_x4 with two positions of a second key restored per round (plan step 6: restore
 *         the previous nonce's key during this nonce's clhash, two keys used in turn)
 *         p_r0 / p_rs / p_rsl: the same rounds with the row address from the selector (as the miner), the row's two
 *         step words by LDP Q after the key loads (the compiled clhash), split before the key loads, split in place
 *   hm_*  the miner's Haraka512 (haraka512_keyed, the pruned form, once per hash): cc = clang 21's code; by hand with
 *         the 8-zip mix: pq / q / split key loads, l(ate) = just before use, e(arly) = a round ahead; nonee = no key loads
 * Memory: the A53's L1 set depends on physical address bit 12 (keyplace.md), so a run whose pages fall badly measures
 * L1 refills instead (job 0228: ~14 per restore). The buffers are pages picked by their physical frame
 * (/proc/self/pagemap, root): each 8 KB array gets one page of each colour, the 4 KB ones are spread over both.
 * Verdicts against the adoption bar (user, 2026-12-26: a stable gain of 0.1% of the phone counts, about 11.5 cycles
 * per A53 hash: an A53 hash is ~3,670 cycles on CPU3 and the four A53s give ~32% of an S8's hashrate): step 4 (split
 * loads) counts if splitting saves 11.5 cycles over the ~170 128-bit loads per hash that sit off the critical path;
 * steps 5-6 count if the interleaved integer restore saves 11.5 cycles against the block (or rounds) followed by the
 * fastest Q restore alone. Lines from variants with L1 refills are marked: they measure the memory, not the code. */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#if !defined(__aarch64__)
int main(void) { puts("a53load: AArch64 only"); return 1; }
#else
struct ctx { uint8_t *buf, *key; const uint8_t *pri; const uint32_t *jr, *jo; uint8_t *keyb; const uint16_t *j16; };
'''

ASM_PRE = [
    ".text", ".arch_extension crypto",
    # x0 = buf (4 KB), x1 = keyb, x2 = key, x3 = pristine, x4 = journals (16 x 64 positions), x5 = passes,
    # x6 = journal pointer, x7 = end of the journals, x25 = 0x1ff0, x26 = keyb + 8, x27 = pristine + 8, x28 = key + 8
    ".macro AL_HEAD name, joff", ".p2align 6", ".global al_\\name", ".type al_\\name, %function", "al_\\name:",
    "stp x19, x20, [sp, #-176]!", "stp x21, x22, [sp, #16]", "stp x23, x24, [sp, #32]", "stp x25, x26, [sp, #48]",
    "stp x27, x28, [sp, #64]", "stp d8, d9, [sp, #80]", "stp d10, d11, [sp, #96]", "stp d12, d13, [sp, #112]",
    "stp d14, d15, [sp, #128]", "stp x29, x30, [sp, #144]", "mov x5, x1", "ldr x2, [x0, #8]", "ldr x3, [x0, #16]", "ldr x4, [x0, #\\joff]",
    "ldr x1, [x0, #40]", "ldr x0, [x0]", "mov x6, x4", "add x7, x4, #4096", "add x26, x1, #8", "add x27, x3, #8",
    "add x28, x2, #8", "mov x25, #0x1ff0", "add x9, x0, #2560"] + \
    [f"ldp q{2 * i}, q{2 * i + 1}, [x9, #{32 * i}]" for i in range(16)] + [".endm",
    ".macro AL_LOOP", "add x6, x6, #256", "cmp x6, x7", "csel x6, x4, x6, eq", "subs x5, x5, #1", "b.ne 1b", ".endm",
    ".macro AL_TAIL name", "ldp x29, x30, [sp, #144]", "ldp d14, d15, [sp, #128]", "ldp d12, d13, [sp, #112]", "ldp d10, d11, [sp, #96]",
    "ldp d8, d9, [sp, #80]", "ldp x27, x28, [sp, #64]", "ldp x25, x26, [sp, #48]", "ldp x23, x24, [sp, #32]",
    "ldp x21, x22, [sp, #16]", "ldp x19, x20, [sp], #176", "mov x0, #0", "ret", ".size al_\\name, .-al_\\name", ".endm"]

out = [HEAD]
out.append("#define AL_DECL(n) uint64_t al_##n(const struct ctx *c, uint64_t passes);")
names = [f["name"] for f in funcs]
for i in range(0, len(names), 8):
    out.append(" ".join(f"AL_DECL({n})" for n in names[i:i + 8]))
out.append("\n__asm__(")
for line in ASM_PRE:
    out.append(c(line))
for name, lines in macros:
    out.append(c(f".macro {name} o"))
    out += [c(x) for x in lines]
    out.append(c(".endm"))
for f in funcs:
    out.append(f"/* {f['name']} */")
    out.append(c(f"AL_HEAD {f['name']}, {f['joff']}"))
    out += [c(x) for x in f["init"]]
    out += [c(".p2align 6"), c("1:")]
    if f["rept"] > 1:
        out.append(c(f".rept {f['rept']}"))
    out += [c(x) for x in f["body"]]
    if f["rept"] > 1:
        out.append(c(".endr"))
    out += [c("AL_LOOP"), c(f"AL_TAIL {f['name']}")]
out.append(c(".purgem AL_HEAD") + "\n" + c(".purgem AL_LOOP") + "\n" + c(".purgem AL_TAIL"))
for name, _ in macros:
    out.append(c(f".purgem {name}"))
out.append(");\n")
out.append("typedef uint64_t (*alf)(const struct ctx *, uint64_t);")
out.append("struct var { alf f; const char *name; int fam, units, restore; uint64_t passes; };")
out.append("static const struct var V[] = {")
for f in funcs:
    out.append(f"\t{{ al_{f['name']}, \"{f['name']}\", {f['fam']}, {f['units']}, {f['restore']}, {f['niter']} }},")
out.append("};")

MAIN = r'''#define NV ((int)(sizeof(V) / sizeof(V[0])))
#ifndef AL_ROUNDS
#define AL_ROUNDS 8
#endif
enum { ROUNDS = AL_ROUNDS, NJ = 16 };
static int fd[3] = { -1, -1, -1 };
static double cyc[NV][ROUNDS], ins[NV][ROUNDS], l1[NV][ROUNDS], mc[NV], lo[NV], hi[NV], mi[NV], ml[NV];

static int counter(uint32_t type, uint64_t config)
{
	struct perf_event_attr e; memset(&e, 0, sizeof(e));
	e.size = sizeof(e); e.type = type; e.config = config; e.exclude_kernel = 1; e.exclude_hv = 1;
	return (int)syscall(__NR_perf_event_open, &e, 0, -1, -1, 0);
}
static uint64_t rd(int f) { uint64_t v = 0; if (f < 0 || read(f, &v, 8) != 8) return 0; return v; }
enum { NPG = 256 };
static uint8_t *reg; static int col[NPG]; static char used[NPG];
#define COL(p) col[((uint8_t *)(p) - reg) / 4096]
static uint8_t *pick2(int known)   /* two pages in a row, one of each colour */
{
	for (int i = 0; i + 1 < NPG; i++) if (!used[i] && !used[i + 1] && (!known || col[i] != col[i + 1])) { used[i] = used[i + 1] = 1; return reg + 4096 * i; }
	return NULL;
}
static uint8_t *pick1(int known, int c)
{
	for (int i = 0; i < NPG; i++) if (!used[i] && (!known || col[i] == c)) { used[i] = 1; return reg + 4096 * i; }
	return NULL;
}
static int vi(const char *n) { for (int v = 0; v < NV; v++) if (!strcmp(V[v].name, n)) return v; return 0; }
static double C(const char *n) { return mc[vi(n)]; }
/* the adoption bar: 0.1% of an S8 = 11.5 cycles per A53 hash (3,670 cycles on CPU3, the A53s give ~32% of the phone) */
#define BAR 11.5
static double PH(double cycles) { return 100.0 * cycles / 3670.0 * 0.32; }
static const char *L1W(const char *n) { return ml[vi(n)] > 1 ? " (L1 refills: this line measures the memory too)" : ""; }

int main(int argc, char **argv)
{
	struct ctx c; uint8_t *buf, *key, *keyb, *pri; uint32_t *jr, *jo; uint16_t *j16;
	/* pages by physical frame: the A53 L1 set depends on physical bit 12, four 4 KB pages of each colour fit */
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
	key = pick2(known); pri = pick2(known); keyb = pick2(known);
	jr = (uint32_t *)pick1(known, 0); jo = (uint32_t *)pick1(known, 0); buf = pick1(known, 1); j16 = (uint16_t *)pick1(known, 1);
	if (!key || !pri || !keyb || !jr || !jo || !buf || !j16) { puts("a53load: no pages of both colours"); return 1; }
	if (known) printf("a53load: pages by colour (physical bit 12): key %d%d, pristine %d%d, keyb %d%d, journals %d %d %d, buf %d\n",
		COL(key), COL(key + 4096), COL(pri), COL(pri + 4096), COL(keyb), COL(keyb + 4096), COL(jr), COL(jo), COL(j16), COL(buf));
	else puts("a53load: physical frames unknown (no root?): pages in address order, L1 lines may conflict");
	uint64_t s = 0x9e3779b97f4a7c15ull;
	for (int i = 0; i < NJ * 64; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; jr[i] = (uint32_t)(s >> 40) & 511; jo[i] = jr[i] * 16; }
	/* the miner's 16-bit journal of the same positions, 256 bytes per restore: fixrand[32] (the rounds' prand
	 * positions), then fixrandex[32] at byte 64 */
	for (int k = 0; k < NJ; k++) for (int r = 0; r < 32; r++) { j16[128 * k + r] = (uint16_t)jr[64 * k + 2 * r]; j16[128 * k + 32 + r] = (uint16_t)jr[64 * k + 2 * r + 1]; }
	for (int i = 0; i < 4096; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; buf[i] = (uint8_t)(s >> 32); }
	for (int i = 0; i < 8192; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; pri[i] = (uint8_t)(s >> 24); key[i] = pri[i]; keyb[i] = 0; }
	c.buf = buf; c.key = key; c.pri = pri; c.jr = jr; c.jo = jo; c.keyb = keyb; c.j16 = j16;
	/* check: one pass over the 16 journals must leave the restored key equal to the pristine copy at every journal position */
	for (int v = 0; v < NV; v++) {
		if (!V[v].restore) continue;
		uint8_t *t = V[v].restore == 2 ? keyb : key;
		memset(t, 0, 8192); V[v].f(&c, NJ);
		int bad = 0; for (int i = 0; i < NJ * 64; i++) if (memcmp(t + 16 * jr[i], pri + 16 * jr[i], 16)) bad++;
		if (bad) { printf("a53load: %s restored %d positions wrong\n", V[v].name, bad); return 1; }
	}
	memcpy(key, pri, 8192);
	printf("a53load: restore checks passed (%d variants)\n", NV);
	/* check: the hand-written Haraka512 forms give the compiled one's output word (all but the one without key loads) */
	{
		volatile uint32_t *hw = (volatile uint32_t *)(buf + 3072 + 28); uint32_t ref = 0; int nh = 0;
		for (int v = 0; v < NV; v++) {
			if (V[v].fam != 7 || !strcmp(V[v].name, "hm_nonee")) continue;
			*hw = 0; V[v].f(&c, 1);
			if (!strcmp(V[v].name, "hm_cc")) ref = *hw;
			else if (*hw != ref) { printf("a53load: %s gives Haraka512 word %08x, the compiled code %08x\n", V[v].name, *hw, ref); return 1; }
			nh++;
		}
		printf("a53load: Haraka512 checks passed (%d forms, word %08x)\n", nh, ref);
	}
	for (int a = 1; a < argc || a == 1; a++) {
		const int cpu = argc > 1 ? atoi(argv[a]) : -1;
		if (cpu >= 0) { cpu_set_t m; CPU_ZERO(&m); CPU_SET(cpu, &m); if (sched_setaffinity(0, sizeof(m), &m)) { printf("cpu%d: cannot pin (%s)\n", cpu, strerror(errno)); continue; } }
		for (int k = 0; k < 3; k++) if (fd[k] >= 0) { close(fd[k]); fd[k] = -1; }
		fd[0] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES);
		fd[1] = counter(PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS);
		fd[2] = counter(PERF_TYPE_HW_CACHE, PERF_COUNT_HW_CACHE_L1D | (PERF_COUNT_HW_CACHE_OP_READ << 8) | (PERF_COUNT_HW_CACHE_RESULT_MISS << 16));
		printf("a53load cpu%d: counters %s, %d rounds in alternating order\n", cpu, fd[0] >= 0 ? "on" : "OFF", ROUNDS);
		for (int v = 0; v < NV; v++) V[v].f(&c, V[v].passes / 4 + 1);   /* warm up */
		for (int r = 0; r < ROUNDS; r++)
			for (int vv = 0; vv < NV; vv++) {
				const int v = (r & 1) ? NV - 1 - vv : vv;
				const uint64_t c0 = rd(fd[0]), i0 = rd(fd[1]), m0 = rd(fd[2]);
				V[v].f(&c, V[v].passes);
				const uint64_t c1 = rd(fd[0]), i1 = rd(fd[1]), m1 = rd(fd[2]);
				cyc[v][r] = (double)(c1 - c0) / V[v].passes; ins[v][r] = (double)(i1 - i0) / V[v].passes; l1[v][r] = (double)(m1 - m0) / V[v].passes;
			}
		/* per pass of the loop; the empty loop's own pass is subtracted, then divided by the units per pass */
		double e = 0, ei = 0; for (int r = 0; r < ROUNDS; r++) { e += cyc[0][r] / ROUNDS; ei += ins[0][r] / ROUNDS; }
		static const char *const FAM[] = { "loop", "stream", "chain", "keyload", "restore", "haraka", "proxy", "harakam" };
		static const char *const UNIT[] = { "pass", "unit", "unit", "round", "restore", "block", "32 rounds", "hash" };
		for (int v = 0; v < NV; v++) {
			const double u = V[v].units, sub = v ? e : 0, subi = v ? ei : 0;
			mc[v] = mi[v] = ml[v] = 0; lo[v] = 1e30; hi[v] = 0;
			for (int r = 0; r < ROUNDS; r++) {
				const double x = (cyc[v][r] - sub) / u;
				mc[v] += x / ROUNDS; mi[v] += (ins[v][r] - subi) / u / ROUNDS; ml[v] += l1[v][r] / u / ROUNDS;
				if (x < lo[v]) lo[v] = x; if (x > hi[v]) hi[v] = x;
			}
			printf("a53load cpu%d %-7s %-7s %8.1f cycles per %s (%.1f-%.1f), %7.1f instructions, L1d refills %.2f%s\n",
				cpu, FAM[V[v].fam], V[v].name, mc[v], UNIT[V[v].fam], lo[v], hi[v], mi[v], ml[v], ml[v] > 1 ? "  << L1 misses" : "");
		}
		if (fd[0] < 0) { printf("a53load cpu%d: no cycle counter, no verdicts\n", cpu); if (argc <= 1) break; continue; }
		/* (a) cost per 128-bit load (or store), net of the NEON work around it */
		const double s0 = C("s_n0"), c0 = C("c_n0");
		const double sq = (C("s_q") - s0) / 8, spq = (C("s_pq") - s0) / 8, ssp = (C("s_split") - s0) / 8, sgp = (C("s_gpr") - s0) / 8;
		const double cq = (C("c_q") - c0) / 2, cpq = (C("c_pq") - c0) / 2, csp = (C("c_split") - c0) / 2, cgp = (C("c_gpr") - c0) / 2;
		printf("a53load cpu%d LOADS in the NEON stream, cycles each: LDR Q %.2f, LDP Q %.2f per register, split %.2f, gpr %.2f, LDR D %.2f, LDR X %.2f, LDP X %.2f, STR Q %.2f, STP X %.2f\n",
			cpu, sq, spq, ssp, sgp, (C("s_d") - s0) / 8, (C("s_x") - s0) / 8, (C("s_px") - s0) / 8, (C("s_sq") - s0) / 8, (C("s_spx") - s0) / 8);
		printf("a53load cpu%d LOADS beside the 2.3 chain, cycles each: LDR Q %.2f, LDP Q %.2f per register, split %.2f, gpr %.2f, LDR D %.2f\n",
			cpu, cq, cpq, csp, cgp, (C("c_d") - c0) / 2);
		printf("a53load cpu%d KEY LOAD on the chain, cycles per round against LDR Q: split %+.2f, gpr %+.2f, 64-bit only %+.2f\n",
			cpu, C("k_split") - C("k_q"), C("k_gpr") - C("k_q"), C("k_d") - C("k_q"));
		const double bs = sq < spq ? sq : spq, bc = cq < cpq ? cq : cpq;
		const double gs = bs - (ssp < sgp ? ssp : sgp), gc = bc - (csp < cgp ? csp : cgp), g = gs > gc ? gs : gc;
		printf("a53load cpu%d STEP 4 (split loads off the critical path): saves %.2f cycles per 128-bit load in the stream, %.2f beside the chain, ~%.0f cycles per hash (%.2f%% of the phone) for 170 loads: %s\n",
			cpu, gs, gc, 170 * g, PH(170 * g), 170 * g >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)");
		/* (b), (c) restores alone and spread through other work */
		const double rq = C("r_q"), rx = C("r_x"), h = C("h"), p = C("p");
		const double rqb = C("r_q16") < C("r_qo") ? C("r_q16") : C("r_qo"), rqbest = rqb < rq ? rqb : rq;
		printf("a53load cpu%d RESTORE of 64 positions alone: Q _b4 (the miner's) %.1f, Q 16 per batch %.1f, Q overlapped %.1f, integer LDP / STP %.1f, integer from byte offsets %.1f cycles\n",
			cpu, rq, C("r_q16"), C("r_qo"), rx, C("r_x4"));
		printf("a53load cpu%d RESTORE BATCHES: the faster of 16 per batch / overlapped saves %.1f cycles per hash against _b4 (%.2f%% of the phone): %s\n",
			cpu, rq - rqb, PH(rq - rqb), rq - rqb >= BAR ? "CANDIDATE for the miner (at least 11.5 cycles)" : "under 11.5 cycles");
		printf("a53load cpu%d STORES in the NEON stream, cycles each: STR Q %.2f, STR D %.2f, STP D %.2f per register, split (STR D + ST1 lane) %.2f, STR X %.2f, STP X %.2f\n",
			cpu, (C("s_sq") - s0) / 8, (C("s_sd") - s0) / 8, (C("s_sdp") - s0) / 8, (C("s_sst") - s0) / 8, (C("s_sx") - s0) / 8, (C("s_spx") - s0) / 8);
		printf("a53load cpu%d LOADS, other 128-bit forms in the NEON stream, cycles each: LDR D + LD1 lane %.2f, LDP D %.2f per register (LDR Q %.2f, split %.2f)\n",
			cpu, (C("s_ldl") - s0) / 8, (C("s_pdd") - s0) / 8, (C("s_q") - s0) / 8, (C("s_split") - s0) / 8);
		const double gst = (C("s_sq") - C("s_sst")) / 8;
		printf("a53load cpu%d KEY STORES (the clhash's 64 per hash) as STR D + ST1 lane: saves %.2f cycles each in the stream, ~%.0f cycles per hash (%.2f%% of the phone): %s\n",
			cpu, gst, 64 * gst, PH(64 * gst), 64 * gst >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)");
		/* (d) the miner's own code: the hand-scheduled forms against the compiled _b4 */
		const double cb4 = C("r_cb4"), mb = C("r_m16") < C("r_m8") ? C("r_m16") : C("r_m8");
		printf("a53load cpu%d RESTORE, the miner's code: compiled _b4 %.1f, compiled _b16 %.1f (%+.1f; the miner measured +10.8 per hash, job 0231), hand-scheduled 16 per batch %.1f, 8 per batch %.1f cycles\n",
			cpu, cb4, C("r_cb16"), C("r_cb16") - cb4, C("r_m16"), C("r_m8"));
		printf("a53load cpu%d RESTORE with the miner's call frame: m16 in clang's frame %.1f, m16 with in-place journal words %.1f, m8 (no saved registers) %.1f cycles\n",
			cpu, C("r_cm16"), C("r_m16i"), C("r_m8"));
		printf("a53load cpu%d RESTORE, hand-scheduled (best: %s) saves %.1f cycles per hash against the compiled _b4 (%.2f%% of the phone): %s%s\n",
			cpu, C("r_m16") < C("r_m8") ? "16 per batch" : "8 per batch", cb4 - mb, PH(cb4 - mb), cb4 - mb >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)",
			L1W(C("r_m16") < C("r_m8") ? "r_m16" : "r_m8"));
		const char *const HV[] = { "h_q", "h_x", "h_x345", "h_x45", "h_x4", "h_x4345", "h_x445", "p_q", "p_x", "p_x4" };
		for (int k = 0; k < 10; k++) {
			const double base = HV[k][0] == 'h' ? h : p, add = C(HV[k]) - base;
			const double own = strstr(HV[k], "x4") ? C("r_x4") : strstr(HV[k], "_q") ? rq : rx;
			printf("a53load cpu%d SPREAD %-7s costs %6.1f cycles = %5.1f%% of its own restore; saves %+.1f cycles per hash against %s then Q _b4, %+.1f against the fastest Q restore\n",
				cpu, HV[k], add, 100 * add / own, base + rq - C(HV[k]), HV[k][0] == 'h' ? "the block" : "the rounds", base + rqbest - C(HV[k]));
		}
		/* implementable forms only: the restore after Haraka's last key load; the best of the integer forms */
		const char *const F5[] = { "h_x345", "h_x45", "h_x4345", "h_x445" }, *const F6[] = { "p_x", "p_x4" };
		int b5 = 0, b6 = 0; for (int k = 1; k < 4; k++) if (C(F5[k]) < C(F5[b5])) b5 = k; if (C(F6[1]) < C(F6[0])) b6 = 1;
		const double g5 = h + rqbest - C(F5[b5]), g6 = p + rqbest - C(F6[b6]);
		printf("a53load cpu%d STEP 5 (integer restore inside Haraka after its last key load, best form %s): saves %.1f cycles per hash against the fastest Q restore (%.2f%% of the phone): %s%s\n",
			cpu, F5[b5], g5, PH(g5), g5 >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)", L1W(F5[b5]));
		printf("a53load cpu%d STEP 6 proxy (integer restore of the other key, two positions per round, best form %s): saves %.1f cycles per hash (%.2f%% of the phone, L1 refills %.2f vs %.2f per hash): %s\n",
			cpu, F6[b6], g6, PH(g6), ml[vi(F6[b6])], ml[vi("p")], g6 >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)");
		/* (e) the 2.3 row's two step words split (LDR D + LDR X + INS) in a clhash-like round, against LDP Q */
		const double pr0 = C("p_r0"), prb = C("p_rs") < C("p_rsl") ? C("p_rs") : C("p_rsl");
		printf("a53load cpu%d ROW SPLIT (32 rounds, the row address from the selector): LDP Q after the key loads %.1f, split before the key loads %.1f, split where the LDP Q was %.1f; best saves %.1f cycles per hash (%.2f%% of the phone): %s\n",
			cpu, pr0, C("p_rs"), C("p_rsl"), pr0 - prb, PH(pr0 - prb), pr0 - prb >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)");
		/* (f) the miner's Haraka512 (haraka512_keyed, once per hash): compiled, and hand-written with the 8-zip mix */
		const double hcc = C("hm_cc");
		printf("a53load cpu%d HARAKA512 (the miner's, per hash): compiled %.1f; hand-written with the zip mix: LDP Q keys late %.1f, early %.1f, LDR Q early %.1f, split early %.1f, split late %.1f, no key loads %.1f cycles\n",
			cpu, hcc, C("hm_pql"), C("hm_pqe"), C("hm_qe"), C("hm_splite"), C("hm_splitl"), C("hm_nonee"));
		const char *const HF[] = { "hm_pql", "hm_pqe", "hm_qe", "hm_splite", "hm_splitl" };
		int hb = 0; for (int k = 1; k < 5; k++) if (C(HF[k]) < C(HF[hb])) hb = k;
		const double gh = hcc - C(HF[hb]), gsk = C("hm_pqe") - C("hm_splite");
		printf("a53load cpu%d HARAKA512 best hand-written form %s saves %.1f cycles per hash against the compiled one (%.2f%% of the phone): %s; split keys alone (early LDP Q -> early split) %+.1f, all key loads cost %.1f\n",
			cpu, HF[hb], gh, PH(gh), gh >= BAR ? "KEEP (at least 11.5 cycles)" : "DROP (under 11.5 cycles)", gsk, C("hm_pqe") - C("hm_nonee"));
		if (argc <= 1) break;
	}
	return 0;
}
#endif
'''
out.append(MAIN)
print("\n".join(out))
