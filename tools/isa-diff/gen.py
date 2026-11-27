#!/usr/bin/env python3
"""Generates isa-diff test cases from the A64 encodings (spec.py output).

Follows the test-case generator of "Detecting Inconsistent Instructions
between Emulators and Real Devices" (arXiv 2105.14273, Section 3.3): every
encoding's variable fields get an initial mutation set by type (register
indices: 0, 1, 2, 30, 31 and a random one; immediates: min, max, their
neighbours, sign-bit patterns and random values; small fields: every value),
extended with the constants the decode/execute pseudocode compares the
fields against (the constraint-solving step, done here by extracting the
comparisons rather than with an SMT solver). Instruction words are the
Cartesian product of the sets, sampled down to a per-encoding budget while
keeping every value of every field. Encodings with should-be bits ("(0)",
"(1)") also get words with those bits flipped (CONSTRAINED UNPREDICTABLE).

Each word runs from several machine states (pointer-heavy, edge values,
random with a misaligned sp, and edge values under a non-default FPCR).
Optionally adds uniformly random words (--random N) to probe unallocated
space.

usage: gen.py <encodings.json> <out.bin> [--budget N] [--random N] [--seed S]
Writes <out.bin> and <out.bin>.meta.json (encodings and case groups).
"""
import argparse
import json
import random
import re
import struct
import sys

CODE_VA = 0x0000001000000000
INSN_VA = CODE_VA + 0x800
DATA_VA = 0x0000001000010000
DATA_MID = DATA_VA + 0x1000

A64_CLASSES = ("general", "float", "fpsimd", "advsimd", "system")
IMPLEMENTED_FEATURES = {
    "ARMv8.0", "FEAT_LSE", "FEAT_CRC32", "FEAT_AES", "FEAT_SHA1", "FEAT_SHA256", "FEAT_SHA512", "FEAT_SHA3",
    "FEAT_JSCVT", "FEAT_RDM", "FEAT_DotProd", "FEAT_FCMA", "FEAT_LRCPC", "FEAT_LRCPC2", "FEAT_FlagM",
    "FEAT_FlagM2", "FEAT_FRINTTS", "FEAT_SB",
}
REG_NAMES = re.compile(r"^(R[a-z]\w*|Rt2|X[a-z]\w*|Xt2)$")


def f32(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def f64(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]


INT64_EDGES = [0, 1, 2, 0x7F, 0x80, 0xFF, 0x7FFF, 0x8000, 0xFFFF, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF,
               0x100000000, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x8000000000000001, 0xFFFFFFFFFFFFFFFF,
               0xFFFFFFFFFFFFFFFE, 0x5555555555555555, 0xAAAAAAAAAAAAAAAA, 0x123456789ABCDEF0, 63, 64, 32, 31]

F32_EDGES = [f32(0.0), f32(-0.0), f32(1.0), f32(-1.0), f32(0.5), f32(1.5), f32(2.5), f32(-2.5), 0x7F800000,
             0xFF800000, 0x7FC00001, 0xFFC12345, 0x7F800001, 0xFFA00000, 0x00000001, 0x007FFFFF, 0x80000001,
             0x00800000, 0x7F7FFFFF, 0xFF7FFFFF, f32(2147483648.0), f32(-2147483648.0), f32(4294967296.0),
             f32(1e10), f32(1.0 / 3.0), f32(65504.0), f32(8388607.5)]
F64_EDGES = [f64(0.0), f64(-0.0), f64(1.0), f64(-1.0), f64(0.5), f64(1.5), f64(2.5), f64(-2.5),
             0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000001, 0xFFF8123456789ABC, 0x7FF0000000000001,
             0xFFF4000000000000, 0x0000000000000001, 0x000FFFFFFFFFFFFF, 0x8000000000000001, 0x0010000000000000,
             0x7FEFFFFFFFFFFFFF, f64(9.2233720368547758e18), f64(-9.2233720368547758e18), f64(1.8446744073709552e19),
             f64(4294967295.5), f64(2147483647.5), f64(1e300), f64(1.0 / 3.0), f64(4503599627370495.5)]
F16_EDGES = [0x0000, 0x8000, 0x3C00, 0xBC00, 0x3800, 0x7C00, 0xFC00, 0x7E01, 0xFE55, 0x7D00, 0x0001, 0x03FF,
             0x0400, 0x7BFF]
INT_LANE_EDGES = {8: [0, 1, 0x7F, 0x80, 0x81, 0xFF, 0xFE, 0x55], 16: [0, 1, 0x7FFF, 0x8000, 0xFFFF, 0x00FF, 0xFF00],
                  32: [0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x0000FFFF], 64: [0, 1, 0x7FFFFFFFFFFFFFFF,
                                                                                 0x8000000000000000, 2**64 - 1]}


def vec_from_lanes(lanes, width):
    v = 0
    for i, lane in enumerate(lanes):
        v |= (lane & ((1 << width) - 1)) << (i * width)
    return v


def make_states(rng):
    """Returns a list of (name, state) with state = (x[31], sp, nzcv, fpcr, v[32])."""
    states = []

    def vregs(kind_seed):
        r = random.Random(kind_seed)
        out = []
        kinds = ["f32", "f64", "f16", "i8", "i16", "i32", "i64", "rand"]
        for i in range(32):
            kind = kinds[(i + kind_seed) % len(kinds)]
            if kind == "f32":
                out.append(vec_from_lanes([r.choice(F32_EDGES) for _ in range(4)], 32))
            elif kind == "f64":
                out.append(vec_from_lanes([r.choice(F64_EDGES) for _ in range(2)], 64))
            elif kind == "f16":
                out.append(vec_from_lanes([r.choice(F16_EDGES) for _ in range(8)], 16))
            elif kind.startswith("i"):
                w = int(kind[1:])
                out.append(vec_from_lanes([r.choice(INT_LANE_EDGES[w]) for _ in range(128 // w)], w))
            else:
                out.append(r.getrandbits(128))
        return out

    # 0: pointers. Even registers point into the data region (mostly 16-byte
    # aligned, a few misaligned), odd ones hold small offsets, so base+index
    # addressing lands in the data region for most register choices.
    x = []
    for i in range(31):
        if i % 2 == 0:
            off = (i - 15) * 0x40
            if i in (6, 14, 22):
                off += i % 8 + 1  # misaligned bases
            x.append(DATA_MID + off)
        else:
            x.append([0, 1, 8, 16, 3, 0x20, 0x7, 2][(i // 2) % 8])
    states.append(("ptr", (x, DATA_MID + 0x200, 0x60000000, 0, vregs(1))))

    # 1: edge values.
    x = [INT64_EDGES[(i * 7) % len(INT64_EDGES)] for i in range(31)]
    states.append(("edge", (x, DATA_MID - 0x300, 0x90000000, 0, vregs(2))))

    # 2: random values, sp 8-byte aligned only (SP alignment check).
    r = random.Random(rng.getrandbits(32))
    x = [r.getrandbits(64) for _ in range(31)]
    x[0] = DATA_MID  # keep one pointer
    states.append(("rand", (x, DATA_MID + 0x108, 0xF0000000, 0, vregs(3))))

    # 3: edge values with FPCR DN | FZ | RMode=RP, other NZCV.
    x = [INT64_EDGES[(i * 5 + 3) % len(INT64_EDGES)] for i in range(31)]
    x[1] = DATA_MID
    fpcr = (1 << 25) | (1 << 24) | (1 << 22)
    states.append(("fpcr", (x, DATA_MID, 0x20000000, fpcr, vregs(4))))

    # 4: pointers with FPCR RMode=RZ | AHP, all flags set.
    x = list(states[0][1][0])
    states.append(("ptr-rz", (x, DATA_MID - 0x80, 0xF0000000, (3 << 22) | (1 << 26), vregs(5))))

    # 5: RMode=RM | DN + TBI0-tagged pointers + 4 KiB page-boundary pointers.
    x = list(states[0][1][0])
    x[0] = DATA_VA + 0xFF8   # crosses 4 KiB page boundary for 16B accesses
    x[2] = DATA_VA + 0xFFC   # crosses 4 KiB page boundary for 8B/16B accesses
    x[4] = DATA_VA + 0xFFF   # crosses 4 KiB page boundary for 2B/4B/8B/16B accesses
    x[6] = (0x5A << 56) | DATA_MID          # TBI0-tagged positive pointer
    x[8] = (0xFF << 56) | (DATA_MID + 0x80) # TBI0-tagged 0xff top byte (bit 55 = 0)
    x[10] = (0xA5 << 56) | (CODE_VA + 0x804) # TBI0-tagged code pointer (for BR/BLR/RET)
    states.append(("rm-tbi", (x, DATA_VA + 0xFF0, 0xA0000000, (2 << 22) | (1 << 25), vregs(6))))
    return states


def pack_state(state):
    x, sp, nzcv, fpcr, v = state
    out = struct.pack("<31Q", *[a & (2**64 - 1) for a in x])
    out += struct.pack("<QQQ", sp, nzcv, fpcr)
    for value in v:
        out += struct.pack("<QQ", value & (2**64 - 1), value >> 64)
    assert len(out) == 784
    return out


# ------------------------------------------------------------ mutation sets

def imm_set(width, rng):
    m = (1 << width) - 1
    vals = {0, 1, m, m - 1, 1 << (width - 1), (1 << (width - 1)) - 1, (0x5555555555555555 & m), (0xAAAAAAAAAAAAAAAA & m)}
    for _ in range(min(width - 2, 6)):
        vals.add(rng.getrandbits(width))
    return vals


def initial_set(field, rng):
    name, width = field["name"], field["width"]
    if REG_NAMES.match(name) and width == 5:
        return {0, 1, 2, 30, 31, rng.randrange(3, 30)}
    if REG_NAMES.match(name):
        return {0, 1, (1 << width) - 1, rng.getrandbits(width)}
    if width <= 4:
        return set(range(1 << width))
    if width <= 6:
        return set(range(1 << width)) if width <= 5 else imm_set(width, rng) | set(range(0, 64, 7)) | {31, 32, 33}
    return imm_set(width, rng)


CMP_BITS = re.compile(r"\b(\w+)\s*(==|!=)\s*'([01x ]+)'")
CMP_UINT = re.compile(r"UInt\((\w+)\)\s*(==|!=|<=|>=|<|>)\s*(\d+)")
BIT_TEST = re.compile(r"\b(\w+)<(\d+)>\s*(==|!=)\s*'([01])'")
IN_SET = re.compile(r"\b(\w+)\s+IN\s+\{([^}]*)\}")


def constraint_values(enc, fields_by_name):
    """Constants the pseudocode compares fields against (and neighbours)."""
    text = enc["decode"] + "\n" + enc["execute"]
    extra = {}

    def add(name, value):
        f = fields_by_name.get(name)
        if f is None:
            return
        if 0 <= value < (1 << f["width"]):
            extra.setdefault(name, set()).add(value)

    for name, _, bits in CMP_BITS.findall(text):
        bits = bits.replace(" ", "")
        f = fields_by_name.get(name)
        if f is None or len(bits) != f["width"]:
            continue
        for fill in ("0", "1"):
            add(name, int(bits.replace("x", fill), 2))
    for name, op, num in CMP_UINT.findall(text):
        n = int(num)
        for v in (n - 1, n, n + 1):
            add(name, v)
    for name, bit, _, val in BIT_TEST.findall(text):
        f = fields_by_name.get(name)
        if f is None or int(bit) >= f["width"]:
            continue
        add(name, 1 << int(bit))
        add(name, ((1 << f["width"]) - 1) ^ (1 << int(bit)))
    for name, items in IN_SET.findall(text):
        f = fields_by_name.get(name)
        if f is None:
            continue
        for item in re.findall(r"'([01x]+)'", items):
            if len(item) == f["width"]:
                add(name, int(item.replace("x", "0"), 2))
    return extra


def place(fields, values, base):
    word = base
    for f, v in zip(fields, values):
        lo = f["hi"] - f["width"] + 1
        word |= (v & ((1 << f["width"]) - 1)) << lo
    return word


def matches(enc, word):
    if (word & enc["mask"]) != enc["value"]:
        return False
    for ex in enc["excludes"]:
        lo = ex["hi"] - ex["width"] + 1
        field = (word >> lo) & ((1 << ex["width"]) - 1)
        pattern = ex["value"]
        if len(pattern) != ex["width"]:
            continue
        if all(p == "x" or int(p) == ((field >> (ex["width"] - 1 - i)) & 1) for i, p in enumerate(pattern)):
            return False
    return True


def words_for(enc, budget, rng):
    fields = enc["fields"]
    by_name = {}
    for f in fields:
        by_name.setdefault(f["name"], f)
    sets = [initial_set(f, rng) for f in fields]
    extra = constraint_values(enc, by_name)
    for f, s in zip(fields, sets):
        s |= extra.get(f["name"], set())
    sets = [sorted(s) for s in sets]
    base = enc["value"] | enc["sb_value"]
    out = []
    seen = set()

    def emit(values, base_word=base):
        w = place(fields, values, base_word)
        if w not in seen and matches(enc, w):
            seen.add(w)
            out.append(w)

    total = 1
    for s in sets:
        total *= len(s)
    if total <= budget:
        def rec(i, acc):
            if i == len(sets):
                emit(acc)
                return
            for v in sets[i]:
                rec(i + 1, acc + [v])
        rec(0, [])
    else:
        # Every value of every field at least once, plus explicit register-aliasing
        # tuples (Rd==Rn, Rt==Rt2, Rs==Rt, Rn==31, etc.), then random combinations.
        for i, s in enumerate(sets):
            for v in s:
                emit([v if j == i else rng.choice(sets[j]) for j in range(len(sets))])
        reg_idxs = [i for i, f in enumerate(fields) if REG_NAMES.match(f["name"]) and f["width"] == 5]
        if len(reg_idxs) >= 2:
            for rval in (0, 1, 30, 31):
                vals = [rval if j in reg_idxs else rng.choice(sets[j]) for j in range(len(sets))]
                emit(vals)
            for a_i in range(len(reg_idxs)):
                for b_i in range(a_i + 1, len(reg_idxs)):
                    rval = rng.choice((0, 1, 2, 30, 31))
                    vals = [rval if j in (reg_idxs[a_i], reg_idxs[b_i]) else rng.choice(sets[j]) for j in range(len(sets))]
                    emit(vals)
        attempts = 0
        while len(out) < budget and attempts < budget * 4:
            attempts += 1
            emit([rng.choice(s) for s in sets])
    # Should-be bits flipped, one at a time, over a few field combinations.
    sb = []
    if enc["sb_mask"]:
        for bit in range(32):
            if enc["sb_mask"] >> bit & 1:
                for _ in range(3):
                    values = [rng.choice(s) for s in sets]
                    w = place(fields, values, base ^ (1 << bit))
                    if w not in seen and (w & enc["mask"]) == enc["value"]:
                        seen.add(w)
                        sb.append(w)
    return out, sb


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("encodings")
    ap.add_argument("out")
    ap.add_argument("--budget", type=int, default=1500, help="words per ARMv8.0 encoding")
    ap.add_argument("--feature-budget", type=int, default=60, help="words per later-feature encoding")
    ap.add_argument("--neighbors", type=int, default=2, help="Hamming-1 fixed-bit flips per encoding (boundary fuzzing)")
    ap.add_argument("--random", type=int, default=0, help="uniformly random words to add")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--only", default=None, help="regex on encoding names")
    ap.add_argument("--words", default=None, help="file of extra hex words (one per line, '#' comments)")
    args = ap.parse_args()
    rng = random.Random(args.seed)
    encodings = [e for e in json.load(open(args.encodings)) if e["instr_class"] in A64_CLASSES]
    if args.only:
        encodings = [e for e in encodings if re.search(args.only, e["name"])]
    states = make_states(rng)

    words = {}  # word -> (enc index, group)
    groups = {"spec": 0, "sb": 1, "feature": 2, "random": 3, "explicit": 4, "neighbor": 5}
    for idx, enc in enumerate(encodings):
        erng = random.Random(f"{args.seed}:{enc['name']}")
        base = enc["feature"] in IMPLEMENTED_FEATURES
        main_words, sb_words = words_for(enc, args.budget if base else args.feature_budget, erng)
        for w in main_words:
            words.setdefault(w, (idx, groups["spec"] if base else groups["feature"]))
        for w in sb_words:
            words.setdefault(w, (idx, groups["sb"] if base else groups["feature"]))
        # Hamming-1 mutations of fixed mask bits probe unallocated-encoding boundaries.
        if args.neighbors > 0 and main_words:
            fixed_bits = [b for b in range(32) if (enc["mask"] >> b) & 1]
            for bit in fixed_bits:
                for _ in range(args.neighbors if base else 1):
                    w = erng.choice(main_words) ^ (1 << bit)
                    words.setdefault(w, (0xFFFF, groups["neighbor"]))
    if args.words:
        for line in open(args.words):
            line = line.split("#")[0].strip()
            if line:
                words.setdefault(int(line, 16), (0xFFFF, groups["explicit"]))
    for _ in range(args.random):
        w = rng.getrandbits(32)
        words.setdefault(w, (0xFFFF, groups["random"]))

    cases = []
    for w in sorted(words):
        idx, group = words[w]
        for s in range(len(states)) if group not in (groups["random"], groups["neighbor"]) else (0,):
            cases.append((w, s, idx))
    rng.shuffle(cases)  # spread slow cases across workers

    with open(args.out, "wb") as f:
        f.write(b"ISADIFF1" + struct.pack("<II", len(states), len(cases)))
        for _, st in states:
            f.write(pack_state(st))
        for w, s, idx in cases:
            f.write(struct.pack("<IHH", w, s, idx))
    meta = {
        "states": [name for name, _ in states],
        "encodings": [{k: e[k] for k in ("name", "file", "mnemonic", "feature", "instr_class", "mask", "value", "sb_mask", "excludes")}
                      for e in encodings],
        "groups": {str(w): g for w, (i, g) in words.items()},
    }
    with open(args.out + ".meta.json", "w") as f:
        json.dump(meta, f)
    counts = {}
    for _, (i, g) in words.items():
        counts[g] = counts.get(g, 0) + 1
    names = {v: k for k, v in groups.items()}
    print(f"{len(encodings)} encodings, {len(words)} words "
          f"({', '.join(f'{names[g]}: {n}' for g, n in sorted(counts.items()))}), {len(states)} states, "
          f"{len(cases)} cases", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
