#!/usr/bin/env python3
"""Tables for run.sh's numbered engine logs, using VibeDuo's WL protocol."""
import collections
import json
import os
import re
import statistics
import sys

def check_artifact(path, expected):
    counts = collections.Counter()
    failures = []
    with open(path, errors="replace") as handle:
        for raw in handle:
            match = re.match(r"WL (\S+) rc=(\d+) secs=([\d.]+)\s*$", raw.rstrip("\r\n"))
            if match and match.group(1) in expected:
                counts[match.group(1)] += 1
                if int(match.group(2)) != 0:
                    failures.append(raw.rstrip("\r\n"))
    missing = sorted(set(expected) - set(counts))
    if failures or missing:
        for failure in failures:
            print(f"{path}: invalid step: {failure}", file=sys.stderr)
        if missing:
            print(f"{path}: missing steps: {', '.join(missing)}", file=sys.stderr)
        raise SystemExit(1)
    print(f"{path}: validated {len(counts)} expected steps, all rc=0")


if len(sys.argv) >= 3 and sys.argv[1] == "--check":
    if len(sys.argv) < 4:
        raise SystemExit("usage: report.py --check LOG EXPECTED_WL_STEP...")
    check_artifact(sys.argv[2], sys.argv[3:])
    sys.exit(0)

out = sys.argv[1]
runs = collections.defaultdict(lambda: collections.defaultdict(list))
variants = []
metadata = {}
for filename in sorted(os.listdir(out), key=lambda name: int(name.split("-", 1)[0]) if name[:1].isdigit() else 0):
    match = re.fullmatch(r"(\d+)-(.+)\.log", filename)
    if not match:
        continue
    index, variant = match.groups()
    if variant not in variants:
        variants.append(variant)
    seen = collections.Counter()
    records = []
    with open(os.path.join(out, filename), errors="replace") as handle:
        for raw in handle:
            line = raw.rstrip("\r\n")
            workload = re.match(r"WL (\S+) rc=(\d+) secs=([\d.]+)", line)
            if workload:
                name, rc, seconds = workload.groups()
                seen[name] += 1
                step = name if seen[name] == 1 else f"{name}#{seen[name]}"
                runs[step][variant].append((int(rc), float(seconds)))
            for prefix in ("TINYARM_RESULT ", "SWIPTERM_RESULT "):
                if line.startswith(prefix):
                    records.append((prefix.strip(), json.loads(line[len(prefix):])))
    entries = []
    for kind, record in records:
        entries.append({
            "kind": kind,
            "device": record.get("device"),
            "osVersion": record.get("osVersion"),
            "thermalStart": record.get("thermalStart"),
            "thermalEnd": record.get("thermalEnd"),
            "wallSeconds": record.get("wallSeconds"),
            "exitStatus": record.get("exitStatus"),
            "cores": record.get("cores", record.get("coreCount")),
            "kernelRelease": record.get("kernelRelease"),
            "jitPrepared": record.get("jitPrepared"),
            "jitEnabled": record.get("jitEnabled"),
            "jitActive": record.get("jitActive"),
        })
        if kind == "SWIPTERM_RESULT" and (record.get("jitEnabled") is not False or record.get("jitActive") is not False):
            raise SystemExit(f"{filename}: SwiptermKit was not explicitly in interpreter-only mode")
    metadata[str(index) + "-" + variant] = entries
with open(os.path.join(out, "metadata.json"), "w") as handle:
    json.dump(metadata, handle, indent=2, sort_keys=True)

print("step".ljust(30) + "".join(v.rjust(20) for v in variants) + ("%16s" % "B time vs A" if len(variants) == 2 else ""))
print("-" * (30 + 20 * len(variants) + (16 if len(variants) == 2 else 0)))
missing = False
for step, by_variant in runs.items():
    rcs = collections.Counter(rc for values in by_variant.values() for rc, _ in values)
    expected_rc = max(rcs, key=lambda rc: (rcs[rc], rc == 0))
    cells = []
    medians = []
    for variant in variants:
        values = by_variant.get(variant, [])
        accepted = [seconds for rc, seconds in values if rc == expected_rc]
        failed = len(values) - len(accepted) + (1 if not values else 0)
        median = statistics.median(accepted) if accepted else None
        medians.append(median)
        text = "-" if median is None else f"{median:.2f}"
        if failed:
            text += f" ({failed} failed)"
            missing = True
        cells.append(text.rjust(20))
    label = step if expected_rc == 0 else f"{step} (rc {expected_rc})"
    row = label.ljust(30) + "".join(cells)
    if len(medians) == 2 and all(value is not None and value > 0 for value in medians):
        row += "%15.1f%%" % ((medians[1] - medians[0]) * 100 / medians[0])
    print(row)
if missing:
    print("warning: missing or non-prevailing result codes; inspect raw logs", file=sys.stderr)
    raise SystemExit(1)
