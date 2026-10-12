#!/usr/bin/env python3
"""Shrinks inconsistent instruction streams to the instructions that matter.

Runs where both runners are (the AArch64 host): for each stream whose
hardware and emulator results differ (by compare.py's categories), it
repeatedly drops single instructions, reruns every candidate on both, and
keeps the shortest one that still differs in the same way, until no
instruction can go. All candidates of a round run in one batch.

usage: minimize.py <encodings.json> <streams.bin> <hw.results> <emu.results>
                   <out-dir> [--engine reference|interpreter|threaded]
                   [--per-group N] [--objdump PATH]
Writes <out-dir>/minimized.json and <out-dir>/minimized.md.
"""
import argparse
import collections
import json
import mmap
import os
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import compare  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ALLOWED = compare.ALLOWED


def read_streams(path):
    """(nstates, states bytes, ncases, words(i), state(i)) of a stream case
    file, words read on demand from a mapping."""
    f = open(path, "rb")
    data = mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ)
    assert data[:8] == b"ISADIFF2", "needs a stream case file"
    nstates, ncases = struct.unpack_from("<II", data, 8)
    states = data[16:16 + nstates * 784]
    cases_at = 16 + nstates * 784
    pool_at = cases_at + ncases * 12 + 4

    def words(i):
        _, _, n, offset = struct.unpack_from("<IHHI", data, cases_at + i * 12)
        return list(struct.unpack_from(f"<{n}I", data, pool_at + offset * 4))

    def state(i):
        return struct.unpack_from("<IHHI", data, cases_at + i * 12)[1]

    return nstates, states, ncases, words, state


def write_streams(path, nstates, states, streams):
    pool = []
    with open(path, "wb") as f:
        f.write(b"ISADIFF2" + struct.pack("<II", nstates, len(streams)))
        f.write(states)
        for words, state in streams:
            f.write(struct.pack("<IHHI", words[0], state, len(words), len(pool)))
            pool.extend(words)
        f.write(struct.pack("<I", len(pool)))
        f.write(struct.pack(f"<{len(pool)}I", *pool))


def run_both(case_file, engine, tmp):
    hw = os.path.join(tmp, "hw.results")
    emu = os.path.join(tmp, "emu.results")
    subprocess.run([os.path.join(HERE, "hwrun"), case_file, hw], check=True, capture_output=True)
    subprocess.run([os.path.join(HERE, "isa-diff-runner"), case_file, emu, "--engine", engine], check=True,
                   capture_output=True)
    return open(hw, "rb").read(), open(emu, "rb").read()


def category(hw, emu, i, words):
    hb = hw[i * 848:(i + 1) * 848]
    tb = emu[i * 848:(i + 1) * 848]
    if hb == tb:
        return None
    h, t = compare.parse(hw, i), compare.parse(emu, i)
    cat, _ = compare.classify_stream(h, t, words)
    return None if cat in ALLOWED else cat


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("encodings")
    ap.add_argument("streams")
    ap.add_argument("hw")
    ap.add_argument("emu")
    ap.add_argument("out")
    ap.add_argument("--engine", default="reference")
    ap.add_argument("--per-group", type=int, default=20)
    ap.add_argument("--objdump", default="objdump")
    args = ap.parse_args()

    encs = [e for e in json.load(open(args.encodings)) if e["instr_class"] in compare.A64_CLASSES]
    compare.G["encs"] = encs
    compare.G["decoder"] = compare.Decoder(encs)
    nstates, states, ncases, stream_words, stream_state = read_streams(args.streams)
    fh, fe = open(args.hw, "rb"), open(args.emu, "rb")
    hw = mmap.mmap(fh.fileno(), 0, prot=mmap.PROT_READ)
    emu = mmap.mmap(fe.fileno(), 0, prot=mmap.PROT_READ)

    # Pick up to --per-group inconsistent streams per category.
    picked = []
    per = collections.Counter()
    for i in range(ncases):
        if hw[i * 848:(i + 1) * 848] == emu[i * 848:(i + 1) * 848]:
            continue
        words = stream_words(i)
        cat = category(hw, emu, i, words)
        if cat and per[cat] < args.per_group:
            per[cat] += 1
            picked.append({"case": i, "category": cat, "words": words, "state": stream_state(i)})
    print(f"minimizing {len(picked)} streams: {dict(per)}", file=sys.stderr)

    active = list(range(len(picked)))
    rounds = 0
    with tempfile.TemporaryDirectory() as tmp:
        case_file = os.path.join(tmp, "cases.bin")
        while active:
            rounds += 1
            batch, owner = [], []
            for k in active:
                words = picked[k]["words"]
                for j in range(len(words)):
                    if len(words) > 1:
                        batch.append((words[:j] + words[j + 1:], picked[k]["state"]))
                        owner.append(k)
            if not batch:
                break
            write_streams(case_file, nstates, states, batch)
            bhw, bemu = run_both(case_file, args.engine, tmp)
            shrunk = set()
            for i, k in enumerate(owner):
                if k in shrunk:
                    continue
                if category(bhw, bemu, i, batch[i][0]) == picked[k]["category"]:
                    picked[k]["words"] = batch[i][0]
                    picked[k]["result"] = (compare.parse(bhw, i), compare.parse(bemu, i))
                    shrunk.add(k)
            active = sorted(shrunk)
            print(f"round {rounds}: {len(batch)} candidates, {len(active)} streams shrank", file=sys.stderr)

        # Results of the final streams.
        write_streams(case_file, nstates, states, [(p["words"], p["state"]) for p in picked])
        bhw, bemu = run_both(case_file, args.engine, tmp)
    all_words = [w for p in picked for w in p["words"]]
    dis = compare.disassemble(all_words, args.objdump)
    out = []
    seen = collections.Counter()
    for i, p in enumerate(picked):
        h, t = compare.parse(bhw, i), compare.parse(bemu, i)
        key = (p["category"], tuple(dis.get(w, "?").split()[0] if dis.get(w) else "?" for w in p["words"]))
        seen[key] += 1
        if seen[key] > 1:
            continue
        out.append({
            "case": p["case"], "category": p["category"], "state": p["state"],
            "stream": [f"0x{w:08x} {dis.get(w, '')}" for w in p["words"]],
            "hw": compare.summary(h), "tinyarm": compare.summary(t),
            "diffs": [f"{n}: hw={compare.fmt(a)} tinyarm={compare.fmt(b)}" for _, n, a, b in compare.diff_fields(h, t)][:8],
        })
    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, "minimized.json"), "w") as f:
        json.dump(out, f, indent=1)
    with open(os.path.join(args.out, "minimized.md"), "w") as f:
        f.write(f"# Minimized inconsistent streams ({args.engine})\n\n")
        for o in sorted(out, key=lambda o: (o["category"], len(o["stream"]))):
            f.write(f"## {o['category']} (case {o['case']}, state s{o['state']})\n\n```\n" + "\n".join(o["stream"]) +
                    f"\n```\n\nhw {o['hw']['sig']}@{o['hw']['pc']} addr {o['hw']['addr']}, tinyarm "
                    f"{o['tinyarm']['sig']}@{o['tinyarm']['pc']} addr {o['tinyarm']['addr']}\n\n" +
                    "".join(f"- {d}\n" for d in o["diffs"]) + "\n")
    print(f"{len(out)} distinct minimized streams -> {args.out}/minimized.md", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
