#!/usr/bin/env python3
# ab-compare.py BASE.tsv OTHER.tsv...: median per benchmark, change vs BASE.
import sys, statistics, collections
def load(p):
    d = collections.defaultdict(list)
    for l in open(p):
        r, n, v = l.split("\t"); d[n].append(float(v))
    return d
base = load(sys.argv[1]); others = [load(p) for p in sys.argv[2:]]
names = [n for n in base if not n.endswith("sink")]
print(f"{'benchmark':24s} {'base':>8s} " + " ".join(f"{p.split('/')[-1][:-4][:14]:>16s}" for p in sys.argv[2:]))
tb = [0] + [0] * len(others)
for n in names:
    b = statistics.median(base[n]); row = f"{n:24s} {b:8.0f} "
    for i, o in enumerate(others):
        if n in o:
            m = statistics.median(o[n]); row += f" {m:8.0f} ({(m - b) * 100 / b:+5.1f}%)"
    print(row)
