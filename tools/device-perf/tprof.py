#!/usr/bin/env python3
"""tprof.py TRACE [--top N] [--thread SUBSTR] [--callers FUNC]
Summarizes an xctrace Time Profiler recording of tinyarm (device or Mac):
per-thread running time, leaf functions, and tinyarm categories."""
import sys, subprocess, re, collections, argparse
import xml.etree.ElementTree as ET

ap = argparse.ArgumentParser()
ap.add_argument("trace"); ap.add_argument("--top", type=int, default=40)
ap.add_argument("--thread", default=None); ap.add_argument("--callers", default=None)
ap.add_argument("--binary", default=None, help="unstripped binary or dSYM DWARF file to resolve unsymbolicated frames")
ap.add_argument("--incl", default="fillDecodedBlock,decodedBlockFor,revalidateDecodedBlock,invalidateDecodedForStore,isUnallocated,threadedNextBlock,runDecodedBlockHot,translateAddress,aotEntry,aotRegion")
a = ap.parse_args()
xml = subprocess.run(["xcrun", "xctrace", "export", "--input", a.trace, "--xpath",
    '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'], capture_output=True, text=True).stdout
root = ET.fromstring(xml)
ids = {}
def resolve(e):
    r = e.get("ref")
    return ids[r] if r else e
def walk(e):
    if e.get("id"): ids[e.get("id")] = e
    for c in e: walk(c)
walk(root)

resolve_addr = None
if a.binary:
    import bisect
    nm = subprocess.run(["nm", "-n", a.binary], capture_output=True, text=True).stdout.split("\n")
    syms = [(int(l.split()[0], 16), l.split()[2].lstrip("_")) for l in nm if len(l.split()) >= 3 and l.split()[1] in "tT"]
    saddrs = [x for x, _ in syms]; byname = {n: x for x, n in syms}
    slides = collections.Counter()
    for f in root.iter("frame"):
        n, ad = f.get("name"), f.get("addr")
        if n in byname and ad: slides[((int(ad, 16) - byname[n]) // 0x4000) * 0x4000] += 1
    if slides:
        slide = slides.most_common(1)[0][0]
        # Only map addresses into the supplied binary's code range. A global
        # slide without this check attributes kernel frames and other images to
        # arbitrary functions in this binary, including bogus recursive callers.
        lo = saddrs[0] - 0x1000
        hi = saddrs[-1] + 0x1000
        def resolve_addr(ad):
            pc = int(ad, 16) - slide
            if pc < lo or pc > hi: return ad
            i = bisect.bisect_right(saddrs, pc) - 1
            return syms[i][1] if i >= 0 else ad

def category(f):
    if f.startswith("0x"): return "unsymbolicated"
    if "aotRegion" in f or "aotEntry" in f: return "aot code"
    if "threadedUserHandler" in f or "threadedGeneralHandler" in f or re.search(r"Cpu\.exec\w*Decoded|executeDecoded", f): return "interp handlers"
    if "threadedNextBlock" in f or "threadedDone" in f or "runDecodedBlock" in f or "runForWithHooks" in f or "decodedBlockValid" in f: return "dispatch"
    if "decodedBlockFor" in f or "pageCacheTag" in f: return "block lookup"
    if "isUnallocated" in f or "aarch64_unallocated" in f or "fillDecodedBlock" in f or "decodeInsnPayload" in f or "classifyDecoded" in f or "revalidate" in f or "fetchCodeWord" in f: return "decode"
    if "invalidateDecodedForStore" in f: return "code-write tracking"
    if "translateAddress" in f or "Walk" in f or "tlb" in f.lower() or "physicalPagePtr" in f: return "mmu"
    if re.match(r"aarch64_cpu\.Cpu\.(exec|load|store|vector)", f): return "generic exec"
    if f.startswith(("aarch64_cpu", "memory.", "virtio", "devices", "gicv3", "smp.", "hostwake", "ninep", "simd", "aarch64_fp")): return "helpers: " + f.split("__")[0][:50]
    return "host: " + f[:60]

incl = collections.Counter(); unsym_parent = collections.Counter()
threads = collections.Counter(); leaf = collections.Counter(); cat = collections.Counter(); callers = collections.Counter()
for row in root.iter("row"):
    th = resolve(row.find("thread")); st = resolve(row.find("thread-state"))
    if st is None or st.get("fmt") != "Running": continue
    w = int(resolve(row.find("weight")).text) / 1e6
    tname = re.sub(r"\(0x[0-9a-f]+\)", "", th.get("fmt") or "?")
    threads[tname] += w
    if a.thread and a.thread not in tname: continue
    bt = row.find("tagged-backtrace")
    if bt is None: bt = row.find("backtrace")
    if bt is None: continue
    bt = resolve(bt)
    frames = [resolve(f).get("name") for f in bt.findall("frame")]
    if resolve_addr: frames = [resolve_addr(f) if f.startswith("0x") else f for f in frames]
    if not frames: continue
    leaf[frames[0]] += w; cat[category(frames[0])] += w
    seen = set()
    for f in frames:
        for k in a.incl.split(","):
            if k in f and k not in seen: incl[k] += w; seen.add(k)
    if frames[0].startswith("0x"):
        named = next((f for f in frames if not f.startswith("0x")), "?")
        unsym_parent[named] += w
    if a.callers and a.callers in frames[0] and len(frames) > 1: callers[frames[1]] += w
tot = sum(leaf.values())
print("threads (running ms):")
for k, v in threads.most_common(12): print(f"  {v:9.0f} {k}")
print(f"\ncategories ({tot:.0f} ms):")
for k, v in cat.most_common(20): print(f"  {v*100/tot:5.1f}% {k}")
print("\nleaf functions:")
for k, v in leaf.most_common(a.top): print(f"  {v*100/tot:5.1f}% {k[:110]}")
print("\ninclusive:")
for k, v in incl.most_common(): print(f"  {v*100/tot:5.1f}% {k}")
print("\nfirst named frame above unsymbolicated leaves:")
for k, v in unsym_parent.most_common(8): print(f"  {v*100/tot:5.1f}% {k[:110]}")
if a.callers:
    print(f"\ncallers of {a.callers}:")
    for k, v in callers.most_common(20): print(f"  {v*100/tot:5.1f}% {k[:110]}")
