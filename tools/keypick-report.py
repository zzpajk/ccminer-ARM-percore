#!/usr/bin/env python3
"""keypick-report.py CONSOLE_LOG...   (phone-perf.sh mode "picks", a miner built with tools/patches/keypick-log.patch)

The patched miner times every candidate place (0 = the stack, 1..N = blocks) in 12 rounds. Per start and worker this
replays the miner's own choice, the lowest of the first R rounds over the stack and the first K blocks, and judges the
chosen place by the OTHER rounds (7-12), so that the choice cannot flatter itself. Everything is compared inside one
worker of one start: the benchmark hands every thread another block header, in the order the threads come, and headers
differ by up to 1.5% in speed, so times of different starts do not compare. One more L1 miss per hash costs about 5 ns.
"""
import random, re, sys
from collections import defaultdict

BAD = 5.0      # ns per hash: chosen place this much slower than the worker's best place = a missed good place

def load(paths):
    out = []
    for f in paths:
        start = None
        for line in open(f, errors='replace'):
            m = re.match(r'START (\d+) k(\d+) ', line)
            if m:
                start = (f, int(m[1])); w = {}; out.append((start, int(m[2]), w)); continue
            m = re.match(r'KEYPROBE (\d+) (\d+) (\d+):((?: \d+)+)', line)
            if m and start:
                w.setdefault((int(m[1]), int(m[2])), {})[int(m[3])] = [int(x) / 10 for x in m[4].split()]
    return out

def boot(vals, n=2000):
    """95% interval of the mean; vals = one list per start (workers of one start are not independent)"""
    rnd = random.Random(1); s = [(sum(v), len(v)) for v in vals]; r = []
    for _ in range(n):
        p = [s[rnd.randrange(len(s))] for _ in s]; r.append(sum(a for a, _ in p) / sum(b for _, b in p))
    r.sort(); return r[int(n * .025)], r[int(n * .975)]

def main():
    starts = [(s, n, w) for s, n, w in load(sys.argv[1:]) if w]
    if not starts: sys.exit('no KEYPROBE lines')
    nmax = min(n for _, n, _ in starts)
    rows = []                                     # (start, cpu, {place: rounds})
    for s, n, w in starts:
        for (_, cpu), pl in w.items():
            if len(pl) == n + 1 and all(len(v) == 12 for v in pl.values()): rows.append((s, cpu, pl))
    late = lambda v: min(v[6:])
    pick = lambda pl, k, r: min(range(k + 1), key=lambda i: min(pl[i][:r]))
    n = len(rows)
    print(f'{len(starts)} starts, {n} workers with a full probe, {nmax} blocks each')
    print('\nblocks rounds  probe s   slower than 12 blocks, 6 rounds (95%)   missed a place 5+ ns better   worst miss')
    base = 12 if nmax >= 12 else nmax
    for k, rd in [(0, 6)] + [(k, r) for r in (6, 3, 2, 1) for k in (4, 8, 12, 16) if k <= nmax]:
        per = defaultdict(list); miss = 0; worst = 0
        for s, cpu, pl in rows:
            c = pick(pl, k, rd); per[s].append(100 * (late(pl[c]) / late(pl[pick(pl, base, 6)]) - 1))
            m = min(pl[c]) - min(min(v) for v in pl.values()); miss += m >= BAD; worst = max(worst, m / min(pl[c]) * 100)
        v = list(per.values()); lo, hi = boot(v)
        secs = sum(sum(sum(pl[i][:rd]) for i in range(k + 1)) for _, _, pl in rows) / n * 16384e-9 if k else 0
        print(f'{k:4d} {rd:6d} {secs:8.2f}   {sum(map(sum, v)) / n:+.4f}% ({lo:+.4f} to {hi:+.4f}) {miss:19d} = {100 * miss / n:4.1f}% {worst:18.2f}%')

main()
