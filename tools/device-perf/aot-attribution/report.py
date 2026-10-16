#!/usr/bin/env python3
"""report.py OUT_DIR [TOP]: AOT region bytes per guest instruction form.

Bytes per instruction = (region body size - NOP baseline) / repeats, averaged
over a form's samples; total = that times the form's static occurrences in
the regions file. Region-level code (entries, block ends, exits) is not in
the total: compare with the real aotRegionBody sizes of a build to see it."""
import collections, os, re, sys

out = sys.argv[1]; top = int(sys.argv[2]) if len(sys.argv) > 2 else 40
syms = [(int(l.split()[0], 16), l.split()[2]) for l in open(os.path.join(out, 'syms.txt')) if len(l.split()) >= 3]
bodies = sorted((int(re.search(r'struct_(\d+)', n).group(1)), b - a)
                for (a, n), (b, _) in zip(syms, syms[1:]) if 'aotRegionBody' in n)
sizes = [s for _, s in bodies]
base = sizes[0]; sizes = sizes[2:]
meta = [l.split(' ', 3) for l in open(os.path.join(out, 'meta.txt')).read().strip().split('\n')]
assert len(meta) == len(sizes), 'region bodies do not match meta.txt (%d vs %d)' % (len(sizes), len(meta))
per = collections.defaultdict(list)
for (el, w, k, f), sz in zip(meta, sizes): per[(el, f)].append((sz - base) / int(k))
occ = {}
for l in open(os.path.join(out, 'form-occ.txt')):
    el, c, f = l.rstrip('\n').split('\t'); occ[(el, f)] = int(c)
rows = sorted(((sum(v) / len(v) * occ[key], sum(v) / len(v), occ[key], key) for key, v in per.items()), reverse=True)
tot = sum(r[0] for r in rows); n = sum(occ.values())
print('NOP baseline %d B; %.2f MB over %d instructions (%.1f B each)' % (base, tot / 1e6, n, tot / n))
acc = 0
for t, avg, c, (el, f) in rows[:top]:
    acc += t
    print('%7.0fKB %5.1f%% cum %5.1f%% %6.0f B  n=%6d  el%s %s' % (t / 1024, 100 * t / tot, 100 * acc / tot, avg, c, el, f))
