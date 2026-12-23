#!/usr/bin/env python3
"""kalign-report.py CONSOLE_LOG... - table for phone-perf.sh mode "place", sel align (KALIGN, tools/patches/keyplace.patch).

Every process runs the same machine code at 19 placements on the same work, there and back. Per placement: the mean over
processes, and the difference to placement B (all four functions copied, at their linked offsets) inside each process,
with its standard error over the processes. "noise" = how far the two visits of one placement in one process differ.
"""
import math, re, statistics as st, sys

names, procs = {}, []
for f in sys.argv[1:]:
    for l in open(f, errors='replace'):
        if re.search(r'process \d+: cpu\d+, align', l): procs.append(dict(seg={}, ok=False, mux=False, fn=[]))
        elif not procs: continue
        P = procs[-1]
        if m := re.search(r'KPLACE align fn (\S+) size=(\d+) linked=\S+ mod64=(\d+)', l): P['fn'].append(f'{m[1]} {m[2]} B at {m[3]} mod 64')
        if m := re.search(r'KPLACE align reg=(\S) (\S+)', l): names[m[1]] = m[2]
        if 'KPLACE check PASS' in l: P['ok'] = True
        if 'KPLACE seg' in l:
            d = dict(x.split('=') for x in l.split('KPLACE seg ')[1].split() if '=' in x)
            P['seg'].setdefault(d['reg'], []).append({k: float(v) for k, v in d.items() if k != 'reg'})
            P['mux'] |= 'MULTIPLEXED' in l
good = [p for p in procs if p['ok'] and len(p['seg']) == len(names) and len({len(v) for v in p['seg'].values()}) == 1]
if not good: sys.exit('no complete align process found')
print(f"{len(procs)} processes, {len(good)} complete with identical hashes{', COUNTERS MULTIPLEXED' if any(p['mux'] for p in good) else ''}; linked: {'; '.join(good[0]['fn'])}")
val = lambda p, r, k: st.mean(s[k] for s in p['seg'][r])
def diff(r, k):
    d = [val(p, r, k) - val(p, 'B', k) for p in good]
    return st.mean(d), (st.stdev(d) / math.sqrt(len(d)) if len(d) > 1 else float('nan')), d
print(f"{'placement':14} {'cycles':>8} {'diff':>7} {'SE':>5} {'%':>6} {'min':>6} {'max':>6} | {'kH/s/cpu-s':>10} {'instr':>7} {'L1D miss':>8} {'L1I miss':>8} {'br miss':>8} {'d br':>6} {'IQ empty':>8} {'d IQ':>6} {'interlock':>9}")
for r, n in names.items():
    m, se, d = diff(r, 'cyc'); a = lambda k: st.mean(val(p, r, k) for p in good)
    print(f"{r} {n:12} {a('cyc'):8.1f} {m:+7.1f} {se:5.1f} {100 * m / (st.mean(val(p, 'B', 'cyc') for p in good) or 1):+6.2f} {min(d):+6.1f} {max(d):+6.1f} | {a('khscpu'):10.2f} {a('ins'):7.1f} "
          f"{a('l1miss'):8.3f} {a('l1imiss'):8.4f} {a('brmiss'):8.3f} {diff(r, 'brmiss')[0]:+6.2f} {a('iqempty'):8.1f} {diff(r, 'iqempty')[0]:+6.1f} {a('intlock'):9.1f}")
rep = [st.pstdev(s['cyc'] for s in p['seg'][r]) for p in good for r in names]
print(f"noise: the visits of one placement in one process differ by {st.mean(rep):.2f} cycles/hash (mean sd), worst {max(rep):.1f}")
print('per process, cycles/hash of B and L1D misses/hash:', ' '.join(f"{val(p, 'B', 'cyc'):.0f}/{val(p, 'B', 'l1miss'):.1f}" for p in good))
