#!/usr/bin/env python3
# ccprof.py TRACE: CPU Counters (CPU Bottlenecks mode) totals for tinyarm.
import sys, subprocess, collections, re
import xml.etree.ElementTree as ET
def table(schema):
    x = subprocess.run(['xcrun','xctrace','export','--input',sys.argv[1],'--xpath',f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]'],capture_output=True,text=True).stdout
    root = ET.fromstring(x); ids = {}
    for e in root.iter():
        if e.get('id'): ids[e.get('id')] = e
    res = lambda e: ids[e.get('ref')] if e is not None and e.get('ref') else e
    return root, res
root, res = table('MetricAggregationForProcess')
ints = collections.Counter(); dbl = collections.defaultdict(list)
for row in root.iter('row'):
    cells = [res(c) for c in row]
    proc = next((c.get('fmt') for c in cells if c.tag == 'process'), '')
    if 'tinyarm' not in proc: continue
    name = cells[-2].get('fmt') if cells[-2].tag == 'string' else None
    for c in cells:
        if c.tag == 'string': name = c.get('fmt')
    vi = next((int(c.text) for c in cells if c.tag == 'uint64'), 0)
    vd = next((float(c.text) for c in cells if c.tag == 'fixed-decimal'), 0.0)
    ints[name] += vi; dbl[name].append(vd)
print("metric totals (tinyarm):")
for k, v in ints.most_common(): print(f"  {k:40s} int={v:>16,d}  mean_double={sum(dbl[k])/max(1,len(dbl[k])):.4f}")
root, res = table('RemarksByThread')
rem = collections.Counter(); dur = collections.Counter()
for row in root.iter('row'):
    cells = [res(c) for c in row]
    name = next((c.get('fmt') for c in cells if c.tag == 'recount-remark-name'), '?')
    d = next((int(c.text) for c in cells if c.tag == 'duration'), 0)
    rem[name] += 1; dur[name] += d
print("remarks (count, total duration ms):")
for k, v in rem.most_common(): print(f"  {k:45s} {v:7d} {dur[k]/1e6:10.1f}")
