#!/usr/bin/env python3
"""Compare execution profiles with the blocks in an existing AOT region list.

Matching uses exception level and exact block words, not guest addresses. Region
files do not retain per-entry dispatch class; the reported share is therefore a
candidate-pattern upper bound, not exactly executable AOT coverage. It is not
proof that AOT executed for that fraction of wall time. No region list or profile
is modified by this tool.
"""

import argparse
import json
import re
from pathlib import Path


REGION_RE = re.compile(
    r"\{\s*\.el\s*=\s*(\d+),\s*\.words\s*=\s*&\.\{(.*?)\},\s*"
    r"\.entries\s*=\s*&\.\{(.*?)\}\s*\},?",
    re.DOTALL,
)


def region_blocks(text):
    """Return {(el, exact words), ...}, keeping the profiler's entry boundaries."""
    result = set()
    for match in REGION_RE.finditer(text):
        el = int(match.group(1))
        words = tuple(int(part.strip(), 16) for part in match.group(2).split(",") if part.strip())
        if not words:
            raise ValueError("AOT region has no instruction words")
        offsets = [int(part) for part in re.findall(r"\d+", match.group(3))]
        if not offsets:
            offsets = [0]
        if offsets[0] != 0 or offsets != sorted(set(offsets)) or offsets[-1] >= len(words):
            raise ValueError(f"invalid AOT block offsets {offsets} for {len(words)} words")
        for index, start in enumerate(offsets):
            stop = offsets[index + 1] if index + 1 < len(offsets) else len(words)
            result.add((el, words[start:stop]))
    if not result:
        raise ValueError("no AOT region blocks found")
    return result


def profile_coverage(profile_texts, regions_text):
    covered = region_blocks(regions_text)
    total = 0
    matched = 0
    seen = set()
    uncovered = {}
    for text in profile_texts:
        for line_number, line in enumerate(text.splitlines(), 1):
            if not line or line.startswith("#"):
                continue
            fields = line.split()
            try:
                count = int(fields[0], 10)
                el = int(fields[1], 10)
                length = int(fields[3], 10)
                if count <= 0 or length <= 0 or len(fields) != 5 + length:
                    raise ValueError("invalid count, length, or instruction fields")
                pc = int(fields[4], 16)
                words = tuple(int(word, 16) for word in fields[5:])
            except (ValueError, IndexError) as error:
                raise ValueError(f"invalid profile line {line_number}: {line}") from error
            key = (el, words)
            executions = count * length
            total += executions
            seen.add(key)
            if key in covered:
                matched += executions
            else:
                entry = uncovered.setdefault(key, {
                    "instructions": 0,
                    "el": el,
                    "example_pc": f"{pc:x}",
                    "words": [f"0x{word:08x}" for word in words],
                })
                entry["instructions"] += executions
    if total == 0:
        raise ValueError("profile has no executed instructions")
    top = sorted(uncovered.values(), key=lambda block: block["instructions"], reverse=True)
    for block in top:
        block["instruction_percent"] = block["instructions"] * 100.0 / total
    matched_blocks = len(seen & covered)
    return {
        "instructions": {
            "total": total,
            "matched": matched,
            "coverage_percent": matched * 100.0 / total,
        },
        "blocks": {
            "total": len(seen),
            "matched": matched_blocks,
            "coverage_percent": matched_blocks * 100.0 / len(seen),
        },
        "uncovered": uncovered,
        "top_uncovered": top,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", nargs="+", type=Path, help="TINYARM_AOT_PROFILE output(s)")
    parser.add_argument("--regions", required=True, type=Path, help="existing generated regions.zig")
    parser.add_argument("--top", type=int, default=8, help="number of hot uncovered blocks to print")
    parser.add_argument("--json", dest="json_path", type=Path, help="also write the complete report as JSON")
    args = parser.parse_args()
    if args.top < 0:
        parser.error("--top must be nonnegative")
    try:
        result = profile_coverage([path.read_text() for path in args.profile], args.regions.read_text())
    except (OSError, ValueError) as error:
        parser.exit(1, f"coverage: {error}\n")
    payload = {key: value for key, value in result.items() if key != "uncovered"}
    payload["profiles"] = [str(path) for path in args.profile]
    payload["regions"] = str(args.regions)
    instructions = payload["instructions"]
    blocks = payload["blocks"]
    print("Static AOT block-pattern coverage (not a wall-time or AOT-hit claim):")
    print(
        f"  Instructions: {instructions['coverage_percent']:.1f}% "
        f"({instructions['matched']:,} / {instructions['total']:,})"
    )
    print(
        f"  Distinct blocks: {blocks['coverage_percent']:.1f}% "
        f"({blocks['matched']:,} / {blocks['total']:,})"
    )
    if args.top and payload["top_uncovered"]:
        print(f"Top {min(args.top, len(payload['top_uncovered']))} uncovered blocks:")
        for block in payload["top_uncovered"][:args.top]:
            print(
                f"  {block['instruction_percent']:5.2f}% | EL{block['el']} | pc={block['example_pc']} | "
                + " ".join(block["words"])
            )
    if args.json_path:
        args.json_path.parent.mkdir(parents=True, exist_ok=True)
        args.json_path.write_text(json.dumps(payload, indent=2) + "\n")


if __name__ == "__main__":
    main()
