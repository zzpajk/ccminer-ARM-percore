#!/usr/bin/env python3
"""keyplace-report.py CONSOLE_LOG... - tables for phone-perf.sh mode "place" (KEYPLACE, tools/patches/keyplace.patch).

Per process and region: L1 data misses and cycles per hash of every visit, and what the physical pages predict.
The A53's L1 data cache is 32 KB, 4-way, 64-byte lines: 128 sets, picked by physical address bits 6-12. Bits 6-11 are
the page offset, so bit 12, the lowest bit of the page number, puts a page in the lower or the upper half of the sets.
"over" = hot lines (both key copies, hashed buffer, journals) beyond four in a set, summed over all sets.
"""
import re, statistics as st, sys

def lines(maps, name):
    """(set) of every cache line of one buffer"""
    off, ln, pfn = maps[name]
    out = []
    for a in range(off & ~63, off + ln, 64):
        p = pfn[a // 4096]
        out.append(((p & 1) << 6) | (a % 4096) // 64)
    return out

def over(maps, moved, fixed):
    n = [0] * 128
    for name in (moved, fixed, 'buf', 'fixrand', 'fixrandex'):
        for s in lines(maps, name):
            n[s] += 1
    return sum(max(0, x - 4) for x in n)

def corr(x, y):
    mx, my = st.mean(x), st.mean(y)
    sxy = sum((a - mx) * (b - my) for a, b in zip(x, y))
    sxx, syy = sum((a - mx) ** 2 for a in x), sum((b - my) ** 2 for b in y)
    return (sxy / (sxx * syy) ** .5 if sxx and syy else float('nan')), (sxy / sxx if sxx else float('nan'))

procs = []
for f in sys.argv[1:]:
    for l in open(f, errors='replace'):
        m = re.search(r'process (\d+): cpu(\d+), (key|pristine)', l)
        if m:
            procs.append(dict(id=f'{len(procs) + 1}', cpu=m[2], what=m[3], maps={}, seg=[], check='?', moved_pages=False))
        elif not procs: continue
        P = procs[-1]
        m = re.search(r'PAGES (start|end) (\S+) offset=(\d+) len=(\d+) pfn=(\S+)', l)
        if m and m[1] == 'start' and '-' not in m[5]:
            P['maps'][m[2]] = (int(m[3]), int(m[4]), [int(x, 16) for x in m[5].split(',')])
        if m and m[1] == 'end': P['moved_pages'] = True
        if 'KPLACE check PASS' in l: P['check'] = 'PASS'
        if 'KPLACE seg' in l:
            d = dict(x.split('=') for x in l.split('KPLACE seg ')[1].split() if '=' in x)
            P['seg'].append({k: (v if k == 'reg' else float(v)) for k, v in d.items()})
            if 'MULTIPLEXED' in l: P['mux'] = True

for what in ('key', 'pristine'):
    ps = [p for p in procs if p['what'] == what and p['seg']]
    if not ps: continue
    print(f'\n## {what} moved, {len(ps)} processes')
    print('proc cpu check reg | L1 misses/hash per visit | mean | cycles/hash per visit | mean | instr | dTLB | page colours | over')
    X, Y, O, OY, within, between, cyc_within = [], [], [], [], [], [], []
    for p in ps:
        means = []
        for r in 'ABCDE':
            v = [s for s in p['seg'] if s['reg'] == r]
            l1, cy = [s['l1miss'] for s in v], [s['cyc'] for s in v]
            X += l1; Y += cy; within.append(st.pstdev(l1)); cyc_within.append(st.pstdev(cy)); means.append(st.mean(l1))
            col, o = '', ''
            if r in p['maps'] and any(p['maps'][r][2]):
                col = ''.join(str(x & 1) for x in p['maps'][r][2])
                o = over(p['maps'], r, 'pristine' if what == 'key' else 'key'); O.append(o); OY.append(st.mean(l1))
            print(f"{p['id']:>4} {p['cpu']:>3} {p['check']:>5} {r}   | {' '.join(f'{x:6.2f}' for x in l1)} | {st.mean(l1):6.2f} | {' '.join(f'{x:7.1f}' for x in cy)} | {st.mean(cy):7.1f} | "
                  f"{st.mean(s['ins'] for s in v):7.1f} | {st.mean(s['dtlb'] for s in v):5.2f} | {col:4} | {o}")
        between.append(st.pstdev(means))
        fx = 'pristine' if what == 'key' else 'key'
        if fx in p['maps']: print(f"     fixed {fx} colours {''.join(str(x & 1) for x in p['maps'][fx][2])}"
              + (' (some pages moved during the run)' if p['moved_pages'] else '') + (' COUNTERS MULTIPLEXED' if p.get('mux') else ''))
    c, b = corr(X, Y)
    print(f'L1 misses/hash: spread of repeat visits to one region (mean sd) {st.mean(within):.3f}, spread between regions of a process {st.mean(between):.3f}')
    print(f'cycles/hash: spread of repeat visits to one region (mean sd) {st.mean(cyc_within):.2f}')
    print(f'cycles/hash = {st.mean(Y) - b * st.mean(X):.1f} + {b:.2f} x L1 misses/hash, r = {c:.3f}, {len(X)} visits')
    if len(set(O)) > 1:
        c, b = corr(O, OY); print(f'L1 misses/hash against predicted over-full lines: r = {c:.3f}, slope {b:.3f}, {len(O)} regions')
