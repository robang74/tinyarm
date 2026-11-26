#!/usr/bin/env python3
"""Per-loop comparisons from identical dispatch_bench guest executions."""

import argparse
import collections
import json
import re
import statistics
from pathlib import Path

MODES = ("alu", "mem", "branch", "call")
RESULT_RE = re.compile(
    r"DISPATCH_BENCH\s+name=(alu|mem|branch|call)\s+insns=(\d+)\s+ns=(\d+)\s+mips=(\d+)"
)
HASH_RE = re.compile(r"DISPATCH_BINARY_SHA256\s+([0-9a-f]{64})")


def analyze(entries):
    """entries is an ordered [(engine, raw-log-text), ...] list."""
    samples = collections.OrderedDict(
        (engine, collections.defaultdict(list)) for engine, _ in entries
    )
    if len(samples) < 2:
        raise ValueError("need at least two engines for comparison")
    hashes = set()
    for engine, text in entries:
        local_hashes = set(HASH_RE.findall(text))
        if not local_hashes:
            raise ValueError(f"{engine}: missing shared ELF hash")
        if len(local_hashes) != 1:
            raise ValueError(f"{engine}: conflicting guest hashes")
        hashes.update(local_hashes)
        for line in text.splitlines():
            if not line.startswith("SWIPTERM_RESULT "):
                continue
            record = json.loads(line[len("SWIPTERM_RESULT "):].strip())
            if any(record.get(field) is not False for field in ("jitPrepared", "jitEnabled", "jitActive")):
                raise ValueError(f"{engine}: SwiptermKit JIT was not explicitly disabled")
        for match in RESULT_RE.finditer(text):
            kind, instructions, ns, _ = match.groups()
            instructions, ns = int(instructions), int(ns)
            if instructions <= 0 or ns <= 0:
                raise ValueError(f"{engine}/{kind}: invalid instruction or timing count")
            samples[engine][kind].append((ns, instructions))
    if len(hashes) != 1:
        raise ValueError(f"ELF hashes differ across engines: {sorted(hashes)}")
    result = {"hash": next(iter(hashes)), "engines": []}
    for engine, by_mode in samples.items():
        row = {"engine": engine, "modes": {}}
        for mode in MODES:
            observations = by_mode.get(mode, [])
            if not observations:
                raise ValueError(f"{engine}: missing {mode} samples")
            instruction_counts = {instructions for _, instructions in observations}
            if len(instruction_counts) != 1:
                raise ValueError(f"{engine}/{mode}: different instruction counts across runs")
            median_ns = statistics.median(ns for ns, _ in observations)
            row["modes"][mode] = {
                "median_ns": median_ns,
                "instructions": next(iter(instruction_counts)),
                "samples": len(observations),
            }
        result["engines"].append(row)
    for row in result["engines"]:
        for mode in MODES:
            if row is not result["engines"][0] and row["modes"][mode]["instructions"] != result["engines"][0]["modes"][mode]["instructions"]:
                raise ValueError(f"{row['engine']}/{mode}: different instruction counts across engines")
            denominator = result["engines"][0]["modes"][mode]["median_ns"]
            row["modes"][mode]["relative_percent"] = (
                row["modes"][mode]["median_ns"] / denominator - 1
            ) * 100
    return result


def print_report(result):
    print(f"shared ELF sha256: {result['hash']}")
    engines = result["engines"]
    print("mode".ljust(10) + "".join(e["engine"].rjust(18) for e in engines))
    print("-" * (10 + len(engines) * 18))
    for mode in MODES:
        cells = []
        for entry in engines:
            record = entry["modes"][mode]
            seconds = record["median_ns"] / 1_000_000_000
            cells.append(f"{seconds:.3f}s ({record['samples']}x)".rjust(18))
        print(mode.ljust(10) + "".join(cells))
    for entry in engines[1:]:
        print(f"Time vs {engines[0]['engine']} ({entry['engine']} / baseline): " + "  ".join(
            f"{mode}: {entry['modes'][mode]['relative_percent']:+.1f}%"
            for mode in MODES
        ))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("result_dir", type=Path)
    args = parser.parse_args()
    entries = []
    for path in sorted(args.result_dir.glob("*.log"), key=lambda p: int(p.name.split("-", 1)[0]) if p.name[:1].isdigit() else 0):
        match = re.fullmatch(r"(\d+)-(.+)\.log", path.name)
        if match:
            entries.append((match.group(2), path.read_text(errors="replace")))
    try:
        print_report(analyze(entries))
    except (OSError, ValueError, json.JSONDecodeError) as error:
        parser.exit(1, f"micro-report: {error}\n")


if __name__ == "__main__":
    main()
