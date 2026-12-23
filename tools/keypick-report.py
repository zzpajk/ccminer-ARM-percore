#!/usr/bin/env python3
"""keypick-report.py CONSOLE_LOG...   (phone-perf.sh mode "picks", a miner built with tools/patches/keypick-log.patch)

The patched miner times every candidate place (0 = the stack, 1..N = blocks) in 12 rounds. Per start and worker this
replays the miner's own choice, the lowest of the first R rounds over the stack and the first K blocks, and judges the
chosen place by the OTHER rounds (7-12), so that the choice cannot flatter itself. Reference = the same worker's best
place of all, judged the same way. "clean" = within CLEAN ns of the CPU's own floor (its 5th percentile over all starts):
one more L1 miss per hash costs about 5 ns.
"""
import random, re, sys
from collections import defaultdict

CLEAN = 3.0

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
    floor = {}
    for cpu in sorted({r[1] for r in rows}):
        a = sorted(late(v) for r in rows if r[1] == cpu for v in r[2].values()); floor[cpu] = a[len(a) // 20]
    print(f'{len(starts)} starts, {len(rows)} workers with a full probe, {nmax} blocks each; floor per CPU (ns/hash): '
          + ', '.join(f'cpu{c} {f:.1f}' for c, f in floor.items()))
    print('single places: ' + '; '.join(f'{nm} clean {100 * sum(late(v) - floor[r[1]] <= CLEAN for r in rows for i, v in r[2].items() if (i > 0) == b) / sum(1 for r in rows for i in r[2] if (i > 0) == b):.0f}%'
          for nm, b in (('stack', False), ('blocks', True))))
    print('\nblocks rounds  startup s  not clean  mean loss vs floor (95%)      loss vs best place   worst')
    for k, rd in [(0, 6)] + [(k, r) for r in (6, 4, 3, 2) for k in (4, 8, 12, 16) if k <= nmax]:
        per = defaultdict(list); best = []; bad = 0; worst = 0
        for s, cpu, pl in rows:
            c = min(range(k + 1), key=lambda i: min(pl[i][:rd])); q = late(pl[c]); x = 100 * (q / floor[cpu] - 1)
            per[s].append(x); worst = max(worst, x); bad += q - floor[cpu] > CLEAN
            best.append(100 * (q / min(late(v) for v in pl.values()) - 1))
        n = len(rows); v = list(per.values()); lo, hi = boot(v)
        secs = sum(sum(sum(pl[i][:rd]) for i in range(k + 1)) for _, _, pl in rows) / n * 16384e-9 if k else 0
        print(f'{k:4d} {rd:6d} {secs:10.2f} {bad:5d} = {100 * bad / n:4.1f}%  {sum(map(sum, v)) / n:+.3f}% ({lo:+.3f} to {hi:+.3f})   {sum(best) / n:+.3f}%  {worst:+10.2f}%')
    # paired: same start, same worker, same rounds
    print('\npaired difference in speed lost, 6 rounds:')
    for a, b in ((4, 12), (8, 12), (4, 8), (12, 16)):
        if max(a, b) > nmax: continue
        per = defaultdict(list)
        for s, cpu, pl in rows:
            g = lambda k: late(pl[min(range(k + 1), key=lambda i: min(pl[i][:6]))])
            per[s].append(100 * (g(a) / g(b) - 1))
        v = list(per.values()); lo, hi = boot(v); n = sum(map(len, v))
        print(f'  {a:2d} blocks against {b:2d}: {sum(map(sum, v)) / n:+.3f}% (95% {lo:+.3f} to {hi:+.3f}); more than 0.1% slower in {sum(x > .1 for y in v for x in y)} of {n}')
    # are bad candidates clustered in one worker's set (then more of them help less than chance says)?
    p = sum(late(v) - floor[r[1]] <= CLEAN for r in rows for i, v in r[2].items() if i) / sum(len(r[2]) - 1 for r in rows)
    print('\nworkers without any clean block among the first K, found / expected if blocks were independent:')
    for k in (1, 2, 4, 8, 12, 16):
        if k <= nmax: print(f'  {k:2d}: {sum(all(late(r[2][i]) - floor[r[1]] > CLEAN for i in range(1, k + 1)) for r in rows)} / {len(rows) * (1 - p) ** k:.1f}')
    print('\nworkers whose 12-block choice is not clean (cpu, start: chosen, best place, clean places):')
    for s, cpu, pl in rows:
        if nmax < 12: break
        c = min(range(13), key=lambda i: min(pl[i][:6])); f = floor[cpu]
        if late(pl[c]) - f > CLEAN:
            b = min(pl, key=lambda i: late(pl[i]))
            print(f'  cpu{cpu} start {s[1]}: place {c} +{late(pl[c]) - f:.1f} ns, best {b} +{late(pl[b]) - f:.1f} ns, {sum(late(v) - f <= CLEAN for v in pl.values())} of {len(pl)} clean')

main()
