#!/usr/bin/env python3
"""m2place-report.py CONSOLE_LOG... - tables for phone-perf.sh mode "place", sel lanes (tools/patches/keyplace.patch).

Two-lane code (S8 Mongoose M2), 12 places per process: A = the stack, B-G = the same page offsets on other physical pages,
H-L = everything packed back to back in seven pages. Every segment hashes the same work, so visits compare directly.
Question: does speed depend on the place (spread between places against the spread of repeat visits), and what would the
fastest place of a process win over the stack?
"""
import re, statistics as st, sys

GROUPS = (('stack', 'A'), ('same offsets', 'BCDEFG'), ('packed', 'HIJKL'))
procs = []
for f in sys.argv[1:]:
    for l in open(f, errors='replace'):
        m = re.search(r'process (\d+): cpu(\d+), lanes', l)
        if m: procs.append(dict(id=f'{len(procs) + 1}', cpu=m[2], maps={}, seg=[], check='?', moved=False, mux=False)); continue
        if re.search(r'process \d+: cpu', l): procs.append(dict(seg=[], maps={}, skip=True))
        if not procs or procs[-1].get('skip'): continue
        P = procs[-1]
        m = re.search(r'PAGES (start|end) (\S+) offset=(\d+) len=(\d+) pfn=(\S+)', l)
        if m and m[1] == 'start' and '-' not in m[5]: P['maps'][m[2]] = (int(m[3]), [int(x, 16) for x in m[5].split(',')])
        if m and m[1] == 'end': P['moved'] = True
        if 'KPLACE check PASS' in l: P['check'] = 'PASS'
        if 'KPLACE seg' in l:
            d = dict(x.split('=') for x in l.split('KPLACE seg ')[1].split() if '=' in x)
            P['seg'].append({k: (v if k == 'reg' else float(v)) for k, v in d.items()})
            P['mux'] |= 'MULTIPLEXED' in l
procs = [p for p in procs if p['seg'] and not p.get('skip')]

def anova(ps, key, regs):
    """spread of repeat visits (sd), and spread between places of one process after removing it (sd), F ratio"""
    sw = nw = sb = nb = 0.0; n = None
    for p in ps:
        g = [[s[key] for s in p['seg'] if s['reg'] == r] for r in regs]; g = [x for x in g if len(x) > 1]
        if len(g) < 2: continue
        n = len(g[0]); m = [st.mean(x) for x in g]; gm = st.mean(m)
        sw += sum((v - a) ** 2 for x, a in zip(g, m) for v in x); nw += sum(len(x) - 1 for x in g)
        sb += n * sum((a - gm) ** 2 for a in m); nb += len(g) - 1
    if not nb or not nw: return None
    mw, mb = sw / nw, sb / nb
    return mw ** .5, max(0.0, (mb - mw) / n) ** .5, (mb / mw if mw else float('inf')), int(nb), int(nw)

def fit(x, y):
    mx, my = st.mean(x), st.mean(y); sxx = sum((a - mx) ** 2 for a in x); syy = sum((b - my) ** 2 for b in y)
    sxy = sum((a - mx) * (b - my) for a, b in zip(x, y))
    return (sxy / (sxx * syy) ** .5, sxy / sxx) if sxx and syy else (float('nan'),) * 2

COLS = ('cyc', 'l1miss', 'l1imiss', 'l2miss', 'dtlb', 'brmiss', 'ins')
print('proc cpu check place |' + ' | '.join(f'{c:>8}' for c in COLS) + ' | cycles per visit')
for p in procs:
    p['mean'] = {}
    for r in sorted({s['reg'] for s in p['seg']}):
        v = [s for s in p['seg'] if s['reg'] == r]; p['mean'][r] = {c: st.mean(s[c] for s in v) for c in COLS}
        print(f"{p['id']:>4} {p['cpu']:>3} {p['check']:>5} {r:>5} |" + ' | '.join(f'{p["mean"][r][c]:8.3f}' for c in COLS) + ' | ' + ' '.join(f"{s['cyc']:.1f}" for s in v))
    if p['mux'] or p['moved']: print('     ' + ('COUNTERS MULTIPLEXED ' if p['mux'] else '') + ('some pages moved during the run' if p['moved'] else ''))

for cpu in sorted({p['cpu'] for p in procs}):
    ps = [p for p in procs if p['cpu'] == cpu]
    print(f'\n## cpu{cpu}: {len(ps)} processes, {sum(len(p["seg"]) for p in ps)} visits, checks {sum(p["check"] == "PASS" for p in ps)} PASS, mean clock {st.mean(s["mhz"] for p in ps for s in p["seg"]):.0f} MHz')
    print('group         places |' + ' | '.join(f'{c:>8}' for c in COLS) + ' | sd between places, cycles')
    for name, regs in GROUPS:
        v = [p['mean'][r] for p in ps for r in regs if r in p['mean']]
        print(f'{name:<13} {len(v):>6} |' + ' | '.join(f'{st.mean(x[c] for x in v):8.3f}' for c in COLS) + f" | {st.stdev(x['cyc'] for x in v) if len(v) > 1 else 0:.2f}")
    for key in ('cyc', 'l1miss', 'l1imiss', 'l2miss'):
        for name, regs in (('all places', 'ABCDEFGHIJKL'),) + GROUPS[1:]:
            a = anova(ps, key, regs)
            if a: print(f'{key:>8}, {name:<12}: repeat visits sd {a[0]:.3f}, between places of a process sd {a[1]:.3f}, F({a[3]},{a[4]}) = {a[2]:.2f}')
    # the honest value of picking: choose on the first half of the visits, score on the second half
    gain, best, worst = [], [], []
    for p in ps:
        h = {r: [s['cyc'] for s in p['seg'] if s['reg'] == r] for r in p['mean']}; n = min(len(x) for x in h.values()) // 2
        if not n: continue
        b = min(h, key=lambda r: st.mean(h[r][:n])); gain.append(st.mean(h['A'][n:]) - st.mean(h[b][n:]))
        c = {r: p['mean'][r]['cyc'] for r in p['mean']}; best.append(c['A'] - min(c.values())); worst.append(max(c.values()) - c['A'])
    if gain:
        cy = st.mean(p['mean']['A']['cyc'] for p in ps)
        se = st.stdev(gain) / len(gain) ** .5 if len(gain) > 1 else float('nan')
        print(f'picking the fastest place on the first half of the visits, scored on the second: {st.mean(gain):+.2f} cycles/hash against the stack ({100 * st.mean(gain) / cy:+.3f}%), standard error {se:.2f}')
        print(f'best place seen (same visits, so biased upwards) {st.mean(best):.2f} cycles faster than the stack, worst place {st.mean(worst):.2f} slower')
    # thresholds set before the data was read (2026-12-23), on the places with the same page offsets as the stack (A-G):
    # stop = under 0.15% and under 0.3 L1 misses/hash apart in every process; continue = 0.3% or more, with misses to match
    print('largest difference between places of one process:')
    for name, regs in (('same page offsets A-G', 'ABCDEFG'), ('packed H-L', 'HIJKL'), ('all places', 'ABCDEFGHIJKL')):
        dc, dm = [], []
        for p in ps:
            v = [p['mean'][r] for r in regs if r in p['mean']]
            if len(v) < 2 or not min(x['cyc'] for x in v): continue
            dc.append(100 * (max(x['cyc'] for x in v) / min(x['cyc'] for x in v) - 1)); dm.append(max(x['l1miss'] for x in v) - min(x['l1miss'] for x in v))
        if dc: print(f"  {name:<22} cycles {' '.join(f'{x:.3f}%' for x in dc)} | L1 misses {' '.join(f'{x:.2f}' for x in dm)} -> "
            + ('STOP' if max(dc) < .15 and max(dm) < .3 else 'CONTINUE' if min(dc) >= .3 and min(dm) >= .3 else 'BETWEEN'))
    X = [x[r]['l1miss'] for p in ps for x in (p['mean'],) for r in x]; Y = [x[r]['cyc'] for p in ps for x in (p['mean'],) for r in x]
    c, b = fit(X, Y); print(f'cycles/hash against L1 data misses/hash over places: slope {b:.2f}, r = {c:.3f}, misses {min(X):.2f}-{max(X):.2f}, cycles {min(Y):.1f}-{max(Y):.1f}')
    A = [p['mean']['A']['cyc'] for p in ps]
    if len(A) > 1: print(f'stack place over fresh processes: {min(A):.1f}-{max(A):.1f} cycles/hash, sd {st.stdev(A):.2f}')
    # which physical page bit tells the same-offset places apart? mean |difference| of L1 misses over pairs of places
    for bits, label in ((1, 'bit 0'), (3, 'bits 0-1'), (31, 'bits 0-4 (L2 colour, 2 MB 16-way)')):
        same, diff = [], []
        for p in ps:
            col = {r: tuple(x & bits for t in ('key0', 'key1', 'pristine') for x in p['maps'].get(f'{r}.{t}', (0, []))[1]) for r in 'BCDEFG'}
            rs = [r for r in 'BCDEFG' if col[r] and r in p['mean']]
            for i, a in enumerate(rs):
                for z in rs[i + 1:]: (same if col[a] == col[z] else diff).append(abs(p['mean'][a]['cyc'] - p['mean'][z]['cyc']))
        if same and diff: print(f'same-offset pairs, page number {label} equal on all pages: {len(same)} pairs, mean cycle difference {st.mean(same):.2f}; different: {len(diff)} pairs, {st.mean(diff):.2f}')
