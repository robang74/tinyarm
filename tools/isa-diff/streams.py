#!/usr/bin/env python3
"""Generates instruction-stream cases (case file version 2) for isa-diff.

The single-instruction sweep (gen.py) checks every encoding's result from a
fixed state. Streams check what happens between instructions: values,
flags and FPCR flowing from one instruction to the next, loads and stores
through registers that earlier instructions computed, exclusive monitors,
forward branches, and, on tinyarm, the block-level engines (decoded blocks,
threaded code, block chaining) that run several instructions at a time.

Each stream is 2-48 instruction words drawn from the A64 encodings the
emulator implements (ARMv8.0 plus the advertised CRC32, LSE, AES, SHA1/SHA2/SHA512/SHA3 and JSCVT
extensions), every word one the decode pseudocode accepts (asl.py: neither
UNDEFINED nor CONSTRAINED UNPREDICTABLE). The register fields are
constrained so that most streams keep going:

- x24-x27 and SP point into the data region and are only used as bases,
  never as destinations; x9-x11 hold small indexes and are never written;
- loads and stores take their base from those registers, register offsets
  from the index registers, and small immediate offsets;
- branches are B, BL, B.cond, CBZ/CBNZ and TBZ/TBNZ with forward targets
  inside the stream or just past its end (no loops); BR/BLR/RET, exception
  generation and system instructions other than NZCV/FPCR/FPSR/TPIDR_EL0
  accesses, barriers, hints and DC ZVA are left out.

A stream ends at the first exception (normally the UDF after it), so
faults still compare. Every stream runs from one of several states (data
pointers as above; other registers random, edge values or small; FPCR
default in most, a mix of rounding modes, FZ and DN in some).

usage: streams.py <encodings.json> <out.bin> [--streams N] [--seed S]
Writes <out.bin> and <out.bin>.meta.json.
"""
import argparse
import json
import os
import random
import re
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import asl  # noqa: E402
import gen  # noqa: E402

A64_CLASSES = ("general", "float", "fpsimd", "advsimd", "system")
FEATURES = {
    "ARMv8.0", "FEAT_LSE", "FEAT_CRC32", "FEAT_AES", "FEAT_SHA1", "FEAT_SHA256", "FEAT_SHA512", "FEAT_SHA3",
    "FEAT_JSCVT", "FEAT_RDM", "FEAT_DotProd", "FEAT_FCMA", "FEAT_LRCPC", "FEAT_LRCPC2", "FEAT_FlagM",
    "FEAT_FlagM2", "FEAT_FRINTTS", "FEAT_SB",
}
POINTERS = (24, 25, 26, 27)
INDEXES = (9, 10, 11)
PROTECTED = set(POINTERS) | set(INDEXES)
FREE = [r for r in range(31) if r not in PROTECTED]
MEMORY = re.compile(r"ldst|memop|comswap|asisdls|loadlit|ldapstl")
BRANCH_FILES = {"b_cond.xml": "imm19", "b_uncond.xml": "imm26", "bl.xml": "imm26", "cbz.xml": "imm19",
                "cbnz.xml": "imm19", "tbz.xml": "imm14", "tbnz.xml": "imm14"}
EXCLUDED_FILES = {"blr.xml", "br.xml", "ret.xml", "brk.xml", "dcps1.xml", "dcps2.xml", "dcps3.xml", "drps.xml",
                  "eret.xml", "hlt.xml", "hvc.xml", "smc.xml", "svc.xml", "sys.xml", "sysl.xml", "udf_perm_undef.xml",
                  "mrs.xml", "msr_reg.xml", "msr_imm.xml", "wfe.xml", "wfi.xml"}
# System register accesses EL0 may make (MRS/MSR Xt, <reg>): NZCV, DIT, TPIDR_EL0,
# and writes of FPCR and FPSR. Reads of those two would differ for reasons
# outside the instructions: tinyarm does not accumulate FPSR's exception
# flags, and the hardware keeps FPCR bits (FZ16, AArch32 Len/Stride) that an
# ARMv8.0 CPU without AArch32 has RES0.
SYSREG_WORDS = [0xd53b4200, 0xd51b4200, 0xd53b42a0, 0xd51b42a0, 0xd51b4400, 0xd51b4420, 0xd53bd040, 0xd51bd040]


def field_value(enc, f, rng, memory):
    name, width = f["name"], f["width"]
    if gen.REG_NAMES.match(name) and width == 5:
        if memory and name in ("Rn", "Xn"):
            return rng.choice(POINTERS + (31,))
        if memory and name in ("Rm", "Xm"):
            return rng.choice(INDEXES)
        if name in ("Rd", "Rt", "Rt2", "Rs", "Xd", "Xt", "Xt2"):
            return rng.choice(FREE + [31])
        return rng.randrange(32)
    if memory and name.startswith("imm") or memory and name in ("simm7",):
        # Small offsets either way (two's complement in the field).
        magnitude = rng.choice((0, 1, 2, 3, 4, 8, 16, 31))
        if name == "imm12":
            return magnitude
        value = magnitude if rng.random() < 0.6 else (1 << width) - magnitude
        return value & ((1 << width) - 1)
    return rng.getrandbits(width)


def place(enc, values, base):
    word = base
    for f, v in zip(enc["fields"], values):
        lo = f["hi"] - f["width"] + 1
        word |= (v & ((1 << f["width"]) - 1)) << lo
    return word


def is_wait(word):
    """WFE/WFI in the hint space: how long they wait, and whether an
    interrupt meanwhile clears the exclusive monitor, depends on the host."""
    return (word & 0xffff_f01f) == 0xd503_201f and ((word >> 5) & 0x7f) in (2, 3)


def make_word(enc, rng, tries=40):
    memory = bool(MEMORY.search(enc["name"]))
    base = enc["value"] | enc["sb_value"]
    for _ in range(tries):
        values = [field_value(enc, f, rng, memory) for f in enc["fields"]]
        word = place(enc, values, base)
        if not gen.matches(enc, word):
            continue
        if asl.evaluate(enc["decode"], asl.word_fields(enc, word)) != "OK" or is_wait(word):
            continue
        return word
    return None


def set_field(enc, word, name, value):
    for f in enc["fields"]:
        if f["name"] == name:
            lo = f["hi"] - f["width"] + 1
            mask = ((1 << f["width"]) - 1) << lo
            return (word & ~mask) | ((value << lo) & mask)
    return word


def make_states(rng):
    states = []
    for k in range(48):
        r = random.Random(rng.getrandbits(32))
        x = []
        for i in range(31):
            if i in POINTERS:
                if k % 4 == 0 and i == POINTERS[0]:
                    # Cross-page boundary pointer (tests SoftTLB cross-page slow path)
                    x.append(gen.DATA_VA + 0xFFC)
                elif k % 4 == 0 and i == POINTERS[1]:
                    x.append(gen.DATA_VA + 0xFF8)
                else:
                    x.append(gen.DATA_MID + (POINTERS.index(i) - 2) * 0x200)
            elif i in INDEXES:
                x.append(r.randrange(8))
            else:
                x.append(r.choice([r.getrandbits(64), r.choice(gen.INT64_EDGES), r.randrange(64), r.randrange(-64, 64)]))
        fpcr = 0 if k % 4 else r.choice([1 << 22, 2 << 22, 3 << 22, 1 << 24, 1 << 25, (1 << 25) | (1 << 24) | (3 << 22)])
        sp = gen.DATA_MID + r.choice([-0x300, -0x100, 0x100, 0x300])
        nzcv = r.getrandbits(4) << 28
        _, (_, _, _, _, v) = gen.make_states(random.Random(k))[k % 5]
        states.append((f"s{k}", (x, sp, nzcv, fpcr, v)))
    return states


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("encodings")
    ap.add_argument("out")
    ap.add_argument("--streams", type=int, default=1_000_000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--max-len", type=int, default=48)
    ap.add_argument("--exclude-features", default="", help="comma-separated feature names to omit (e.g. for an ARMv8.4 host)")
    args = ap.parse_args()
    rng = random.Random(args.seed)
    excluded_features = {s.strip() for s in args.exclude_features.split(",") if s.strip()}
    active_features = FEATURES - excluded_features
    encs = [e for e in json.load(open(args.encodings))
            if e["instr_class"] in A64_CLASSES and e["feature"] in active_features and e["file"] not in EXCLUDED_FILES]
    branches = [e for e in encs if e["file"] in BRANCH_FILES]
    memory = [e for e in encs if MEMORY.search(e["name"]) and e["file"] not in BRANCH_FILES]
    other = [e for e in encs if e not in branches and e not in memory]
    print(f"{len(encs)} encodings: {len(memory)} memory, {len(branches)} branch, {len(other)} other", file=sys.stderr)

    # A pool of valid words per encoding, so streams draw quickly.
    pools = {}
    for e in encs:
        erng = random.Random(f"{args.seed}:{e['name']}")
        words = [w for w in (make_word(e, erng) for _ in range(64)) if w is not None]
        if words:
            pools[e["name"]] = (e, words)
    memory = [e for e in memory if e["name"] in pools]
    branches = [e for e in branches if e["name"] in pools]
    other = [e for e in other if e["name"] in pools]

    states = make_states(rng)
    cases = []
    pool_words = []
    for _ in range(args.streams):
        length = min(args.max_len, max(2, int(rng.expovariate(1 / 12))))
        words = []
        branch_patches = []  # (idx, enc, field, disp)
        ret_indices = set()
        i = 0
        while i < length:
            roll = rng.random()
            # Explicit structured idioms for fast-engine fusion, RAS, indirect
            # branches, PRFM (all forms), and cache-maintenance ops.
            if roll < 0.04 and i + 3 <= length:
                kind = rng.randrange(5)
                if kind == 0:
                    # BL +2; B +2; RET  (exercises 16-entry RAS push + pop without looping)
                    words.extend([0x94000002, 0x14000002, 0xd65f03c0])
                    ret_indices.add(i + 2)
                    i += 3
                    continue
                elif kind == 1:
                    # ADR xT, +disp; BR xT (forward indirect branch inside stream)
                    reg = rng.choice(FREE)
                    disp = rng.randint(2, length - i) * 4
                    adr = 0x10000000 | ((disp & 3) << 29) | (((disp >> 2) & 0x7ffff) << 5) | reg
                    br = 0xd61f0000 | (reg << 5)
                    branch_patches.append((i, None, "adr", disp // 4))
                    words.extend([adr, br])
                    ret_indices.add(i + 1)
                    i += 2
                    continue
                elif kind == 2:
                    # Fusible SUBS/ANDS + B.cond (optionally preceded by a branch targeting the B.cond!)
                    rd = rng.choice(FREE + [31])
                    rn = rng.choice(FREE)
                    imm = rng.randrange(0, 64)
                    cond = rng.randrange(16)
                    disp = rng.randint(1, max(1, length - (i + 1)))
                    if rng.random() < 0.5:
                        op1 = (0xf1000000 if rng.random() < 0.5 else 0x71000000) | (imm << 10) | (rn << 5) | rd
                    else:
                        rm = rng.choice(FREE)
                        op1 = (0xeb000000 if rng.random() < 0.5 else 0x6b000000) | (rm << 16) | (rn << 5) | rd
                    bcond = 0x54000000 | ((disp & 0x7ffff) << 5) | cond
                    if i + 3 <= length and rng.random() < 0.4:
                        # Branch targeting the SECOND insn of the fusible pair (must suppress fusion!)
                        branch_patches.append((i + 2, None, "bcond", disp))
                        words.extend([0x54000040 | rng.randrange(16), op1, bcond])
                        i += 3
                    else:
                        branch_patches.append((i + 1, None, "bcond", disp))
                        words.extend([op1, bcond])
                        i += 2
                    continue
                elif kind == 3:
                    # Fusible ADRP + ADD / ADRP + LDR from the mapped code page
                    reg = rng.choice(FREE)
                    dst = rng.choice(FREE)
                    adrp = 0x90000000 | reg  # page offset 0 -> CODE_VA
                    off = rng.choice((0, 4, 8, 16, 64, 0x800))
                    if rng.random() < 0.5:
                        op2 = 0x91000000 | ((off & 0xfff) << 10) | (reg << 5) | dst
                    else:
                        op2 = (0xf9400000 if rng.random() < 0.5 else 0xb9400000) | (((off >> 3) & 0xfff) << 10) | (reg << 5) | dst
                    words.extend([adrp, op2])
                    i += 2
                    continue
                else:
                    # PRFM (imm / unscaled / reg) + DC CVAC / CVAP / CVADP / IC IVAU (all valid on POINTERS)
                    base = rng.choice(POINTERS)
                    idxr = rng.choice(INDEXES)
                    prfop = rng.choice((0, 1, 2, 16, 17, 18))
                    choice = rng.randrange(7)
                    if choice == 0:
                        w = 0xf9800000 | (rng.randrange(16) << 10) | (base << 5) | prfop  # PRFM imm
                    elif choice == 1:
                        w = 0xf8800000 | (rng.randrange(16) << 12) | (base << 5) | prfop  # PRFUM
                    elif choice == 2:
                        opt = rng.choice((2, 3, 6, 7))
                        w = 0xf8a00800 | (idxr << 16) | (opt << 13) | (rng.randrange(2) << 12) | (base << 5) | prfop  # PRFM reg
                    elif choice == 3:
                        w = 0xd50b7a20 | base  # DC CVAC
                    elif choice == 4:
                        w = 0xd50b7c20 | base  # DC CVAP
                    elif choice == 5:
                        w = 0xd50b7d20 | base  # DC CVADP
                    else:
                        w = 0xd50b7520 | base  # IC IVAU
                    words.append(w)
                    i += 1
                    continue
            if roll < 0.10:
                e, ws = pools[rng.choice(branches)["name"]]
                word = rng.choice(ws)
                field = BRANCH_FILES[e["file"]]
                disp = rng.randint(1, length - i)
                word = set_field(e, word, field, disp)
                branch_patches.append((i, e, field, disp))
            elif roll < 0.12:
                word = rng.choice(SYSREG_WORDS) | rng.choice(FREE)
            elif roll < 0.42:
                e, ws = pools[rng.choice(memory)["name"]]
                word = rng.choice(ws)
            else:
                e, ws = pools[rng.choice(other)["name"]]
                word = rng.choice(ws)
            words.append(word)
            i += 1
        # Keep streams acyclic: never let an earlier branch jump directly onto
        # a RET slot (whose x30 might hold an earlier BL return address).
        if ret_indices:
            for bidx, benc, bfield, bdisp in branch_patches:
                if (bidx + bdisp) in ret_indices:
                    ndisp = bdisp + 1
                    if benc is not None:
                        words[bidx] = set_field(benc, words[bidx], bfield, ndisp)
                    elif bfield == "bcond":
                        words[bidx] = (words[bidx] & 0xff00001f) | ((ndisp & 0x7ffff) << 5)
                    elif bfield == "adr":
                        b = ndisp * 4
                        reg = words[bidx] & 31
                        words[bidx] = 0x10000000 | ((b & 3) << 29) | (((b >> 2) & 0x7ffff) << 5) | reg
        cases.append((len(pool_words), len(words), rng.randrange(len(states))))
        pool_words.extend(words)

    with open(args.out, "wb") as f:
        f.write(b"ISADIFF2" + struct.pack("<II", len(states), len(cases)))
        for _, st in states:
            f.write(gen.pack_state(st))
        for offset, n, s in cases:
            f.write(struct.pack("<IHHI", pool_words[offset], s, n, offset))
        f.write(struct.pack("<I", len(pool_words)))
        f.write(struct.pack(f"<{len(pool_words)}I", *pool_words))
    with open(args.out + ".meta.json", "w") as f:
        json.dump({"states": [name for name, _ in states], "streams": True, "groups": {}}, f)
    print(f"{len(cases)} streams, {len(pool_words)} words, {len(states)} states", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
