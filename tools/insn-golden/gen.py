#!/usr/bin/env python3
"""Generates tinyarm's golden AArch64 instruction tables from real hardware.

Every instruction form below is assembled with GNU as for ARMv8.0-A plus
the cryptographic extensions (`-march=armv8.3-a+crypto+sha3`, only
ARMv8.0 forms plus AES/PMULL/SHA1/SHA2/SHA512/SHA3 and FJCVTZS; the guest's
/proc/cpuinfo lists "fp asimd aes pmull sha1 sha2 crc32 atomics sha3
sha512 jscvt"), run on the host CPU over a fixed set of edge-case inputs by
runner.c, and the resulting register state is written to
src/tinyarm/aarch64_golden_cases.zig, which src/tinyarm/aarch64_golden.zig
replays on the emulator.

Needs an AArch64 Linux host with python3, gcc and binutils. On any other
machine (e.g. macOS on Apple silicon) run ./gen.sh, which does the same in
an arm64 container. The output is deterministic: rerunning it on the same
inputs must not change the table.

Each register-state case records the inputs (by index into a shared pool of
vector/general register values), FPCR, and the hardware's v0, x0 and NZCV.
The generator checks that nothing else changed on the hardware; forms that
write more (loads, stores, multi-register results, branches) go to the
`full_cases` table, which records every register and the memory buffer.

Inputs: lanes are drawn from per-element-size edge values (0, +-1, the
signed/unsigned limits and their neighbours, alternating bit patterns; for
floating point also +-0, +-inf, quiet and signalling NaNs with payloads,
denormals, the normal limits, ties at every rounding boundary and values just
below 2^mantissa and the integer limits) plus seeded pseudo-random lanes.
FPSR is not compared: tinyarm does not model the cumulative exception bits.
"""
import os
import random
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "..", "src", "tinyarm", "aarch64_golden_cases.zig")
SWEEP_OUT = os.path.join(HERE, "..", "..", "src", "tinyarm", "aarch64_golden_baseline.bin")

# ---------------------------------------------------------------- inputs

def f32(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]

def f64(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]

INT_EDGES = {
    8: [0, 1, 2, 0x7F, 0x80, 0x81, 0xFF, 0xFE, 0x40, 0x3F, 0x55, 0xAA, 0x10, 0xC0],
    16: [0, 1, 0x7FFF, 0x8000, 0x8001, 0xFFFF, 0xFFFE, 0x4000, 0x00FF, 0xFF00, 0x7F80, 0x0080, 0x5555, 0xC000],
    32: [0, 1, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFF, 0xFFFFFFFE, 0x40000000, 0x0000FFFF, 0x00010000,
         0x7FFF8000, 0x55555555, 0xC0000000, 0x00008000],
    64: [0, 1, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x8000000000000001, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFE,
         0x4000000000000000, 0x00000000FFFFFFFF, 0x0000000100000000, 0x7FFFFFFF80000000, 0x5555555555555555,
         0xC000000000000000, 0x0000000080000000],
}

F32_EDGES = [
    f32(0.0), f32(-0.0), f32(1.0), f32(-1.0), f32(0.5), f32(-0.5), f32(1.5), f32(2.5), f32(-2.5), f32(3.5),
    0x3EFFFFFF,  # 0.49999997: x + 0.5 rounds up to 1.0
    f32(8388607.5), f32(-8388607.5), f32(8388609.0), f32(16777216.0),
    f32(2147483648.0), f32(-2147483648.0), f32(2147483520.0), f32(4294967296.0), f32(4294967040.0),
    f32(9.2233720368547758e18), f32(-9.2233720368547758e18), f32(1e10), f32(-1e10),
    0x7F800000, 0xFF800000,  # +-inf
    0x7FC00001, 0xFFC12345,  # quiet NaNs with payloads
    0x7F800001, 0xFFA00000,  # signalling NaNs
    0x00000001, 0x007FFFFF, 0x80000001, 0x00800000, 0x7F7FFFFF, 0xFF7FFFFF,  # denormals, limits
    f32(65504.0), f32(65520.0), f32(5.9604645e-8), f32(6.1035156e-5), f32(1.0 / 3.0), f32(-7.75), f32(100.25),
    f32(-0.75), f32(2.0), f32(3.0), f32(0.25),
]

F64_EDGES = [
    f64(0.0), f64(-0.0), f64(1.0), f64(-1.0), f64(0.5), f64(-0.5), f64(1.5), f64(2.5), f64(-2.5), f64(3.5),
    0x3FDFFFFFFFFFFFFF,  # just below 0.5
    f64(4503599627370495.5), f64(-4503599627370495.5), f64(4503599627370497.0), f64(9007199254740992.0),
    f64(2147483647.5), f64(2147483648.0), f64(-2147483648.5), f64(4294967295.5), f64(4294967296.0),
    f64(9.2233720368547758e18), f64(-9.2233720368547758e18), f64(1.8446744073709552e19), f64(1e300), f64(-1e-300),
    0x7FF0000000000000, 0xFFF0000000000000,
    0x7FF8000000000001, 0xFFF8123456789ABC,
    0x7FF0000000000001, 0xFFF4000000000000,
    0x0000000000000001, 0x000FFFFFFFFFFFFF, 0x8000000000000001, 0x0010000000000000, 0x7FEFFFFFFFFFFFFF,
    0xFFEFFFFFFFFFFFFF,
    f64(3.4028234663852886e38), f64(3.4028235677973366e38), f64(1.401298464324817e-45), f64(1.0 / 3.0),
    f64(-7.75), f64(100.25), f64(-0.75), f64(2.0), f64(0.25), f64(65520.0),
]

F16_EDGES = [0x0000, 0x8000, 0x3C00, 0xBC00, 0x3800, 0x4100, 0x7C00, 0xFC00, 0x7E01, 0xFE55, 0x7D00, 0xFC01,
             0x0001, 0x03FF, 0x0400, 0x7BFF, 0xFBFF, 0x3555, 0xC7C0, 0x5640]


def lane_edges(kind):
    return {"b": (8, INT_EDGES[8]), "h": (16, INT_EDGES[16]), "s": (32, INT_EDGES[32]), "d": (64, INT_EDGES[64]),
            "f16": (16, F16_EDGES), "f32": (32, F32_EDGES), "f64": (64, F64_EDGES)}[kind]


POOL = []  # list of (v[8], x[3], nzcv)
POOL_INDEX = {}

GPR_EDGES = INT_EDGES[64] + [f64(2.5), f32(-1.5), 0x00000000FFFFFFFF, 0x123456789ABCDEF0, 3, 5, 0x40]


# Targeted lane values (kinds "<float>-nan" and "<float>-fma"): every lane of
# every register is drawn from these, so each lane of a form meets them.
# "-nan": signalling and quiet NaNs with payloads in the top and bottom
# fraction bits, which conversions and FRINT* must quieten and keep.
# "-fma": operands whose products underflow far below the addend or into the
# subnormal range, and addends next to rounding ties.
TARGETED = {
    "f16-nan": (16, [0x7C01, 0xFD00, 0x7D55, 0xFE01, 0x7E00, 0x3C00, 0xFC01, 0x7DFF, 0xFC80, 0x0001]),
    "f32-nan": (32, [0x7F800001, 0xFFA00000, 0x7FA12345, 0xFF812345, 0x7FC00001, f32(1.5), 0xFFBFFFFF,
                     0x7F800400, 0x7F802000, f32(-2.5)]),
    "f64-nan": (64, [0x7FF0000000000001, 0xFFF4000000000000, 0x7FF0040000000000, 0xFFF7FFFFFFFFFFFF,
                     0x7FF0000020000000, f64(1.5), 0xFFF8123456789ABC, 0x7FF0000000002000, 0x7FF00000E0000000,
                     f64(-2.5)]),
    "f32-fma": (32, [f32(1.0), 0x3F800001, 0x39800001, 0x397FFFFE, 0x0B800000, 0x00000001, 0x007FFFFF,
                     0x80000001, 0x1E800000, 0xA0000000, f32(-1.5), 0x33800001, f32(3.0), 0x00800000]),
    "f64-fma": (64, [f64(1.0), 0x3FF0000000000001, 0x1430000000000000, 0x1A70000000000000, 0x2250000000000000,
                     0x0000000000000001, 0x000FFFFFFFFFFFFF, 0x36A0000000000000, 0x8000000000000001,
                     0x2000000000000000, f64(-1.5), 0x3CA0000000000001, f64(3.0), 0x0010000000000000]),
}


def make_input(kind, s, xkind):
    """Input set `s` for lanes of `kind`; deterministic."""
    key = (kind, s, xkind)
    if key in POOL_INDEX:
        return POOL_INDEX[key]
    if kind in TARGETED:
        bits, edges = TARGETED[kind]
        rng = random.Random(f"{kind}/{s}/{xkind}")
        vs = []
        for r in range(8):
            value = 0
            for lane in range(128 // bits):
                value |= edges[rng.randrange(len(edges))] << (lane * bits)
            vs.append(value)
        xs = [rng.getrandbits(64) for _ in range(3)]
        POOL.append((vs, xs, s % 16))
        POOL_INDEX[key] = len(POOL) - 1
        return len(POOL) - 1
    bits, edges = lane_edges(kind)
    rng = random.Random(f"{kind}/{s}/{xkind}")
    lanes = 128 // bits
    vs = []
    for r in range(8):
        value = 0
        for lane in range(lanes):
            if s % 4 == 3:
                lane_value = rng.getrandbits(bits)
                if kind.startswith("f") and rng.random() < 0.3:
                    lane_value = edges[rng.randrange(len(edges))]
            else:
                # Different strides per register and lane: each operand pair
                # meets many edge combinations over the sets.
                lane_value = edges[(s * 5 + r * 7 + lane * (3 + r) + s * lane) % len(edges)]
            value |= lane_value << (lane * bits)
        vs.append(value)
    if xkind == "mem":
        xs = [rng.getrandbits(64), 0, [0, 3, 16, 0x7FFF][s % 4]]
    elif xkind == "f32":
        xs = [rng.getrandbits(64)] + [F32_EDGES[(s * 3 + i * 11) % len(F32_EDGES)] | (rng.getrandbits(32) << 32) for i in range(2)]
    elif xkind == "f64":
        xs = [rng.getrandbits(64)] + [F64_EDGES[(s * 3 + i * 11) % len(F64_EDGES)] for i in range(2)]
    else:
        xs = [GPR_EDGES[(s * 5 + i * 3) % len(GPR_EDGES)] if s % 4 != 3 else rng.getrandbits(64) for i in range(3)]
    nzcv = (s * 7 + 3) % 16 if s >= 16 else s
    POOL.append((vs, xs, nzcv))
    POOL_INDEX[key] = len(POOL) - 1
    return len(POOL) - 1


# ---------------------------------------------------------------- forms

class Form:
    def __init__(self, asm, kind, sets=8, xkind="int", fpcrs=(0,), mem=False, group=""):
        self.asm = asm if isinstance(asm, list) else [asm]
        self.kind = kind
        self.sets = sets
        self.xkind = xkind
        self.fpcrs = fpcrs
        self.mem = mem
        self.group = group


FORMS = []
UNDEF = []  # (description, word or None, asm or None, march)


def add(asm, kind, **kw):
    FORMS.append(Form(asm, kind, **kw))


def ekind(t):
    """Lane kind of an arrangement like 8h or 2s."""
    return {"b": "b", "h": "h", "s": "s", "d": "d"}[t[-1]]


def fkind(t):
    return {"h": "f16", "s": "f32", "d": "f64"}[t[-1]]


def esize(t):
    return {"b": 8, "h": 16, "s": 32, "d": 64}[t[-1]]


BHS = ["8b", "16b", "4h", "8h", "2s", "4s"]
ALL = BHS + ["2d"]
HS = ["4h", "8h", "2s", "4s"]
FS = ["2s", "4s", "2d"]
NARROW = [("8b", "8h", ""), ("16b", "8h", "2"), ("4h", "4s", ""), ("8h", "4s", "2"), ("2s", "2d", ""), ("4s", "2d", "2")]
LONG = [("8h", "8b", ""), ("8h", "16b", "2"), ("4s", "4h", ""), ("4s", "8h", "2"), ("2d", "2s", ""), ("2d", "4s", "2")]
PAIRLONG = [("4h", "8b"), ("8h", "16b"), ("2s", "4h"), ("4s", "8h"), ("1d", "2s"), ("2d", "4s")]
FPCR_RMODES = (0, 1 << 22, 2 << 22, 3 << 22)


def right_shifts(bits):
    return sorted({1, bits // 2, bits - 1, bits})


def left_shifts(bits):
    return sorted({0, 1, bits - 1})


# Integer three-same (vector): halving, absolute difference, pairwise min/max,
# saturating doubling multiply high, shifts by register.
for m in ["shadd", "uhadd", "srhadd", "urhadd", "shsub", "uhsub", "sabd", "uabd", "saba", "uaba", "smaxp", "sminp",
          "umaxp", "uminp", "smax", "smin", "umax", "umin", "addp", "mul", "mla", "mls", "pmul"]:
    for t in (["8b", "16b"] if m == "pmul" else BHS):
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", ekind(t), sets=6, group="int-three-same")
for m in ["sqdmulh", "sqrdmulh"]:
    for t in HS:
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", ekind(t), sets=6, group="int-three-same")
for m in ["sqadd", "uqadd", "sqsub", "uqsub", "sshl", "ushl", "srshl", "urshl", "sqshl", "uqshl", "sqrshl", "uqrshl",
          "cmgt", "cmhi", "cmge", "cmhs", "cmeq", "cmtst", "add", "sub"]:
    for t in ALL:
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", ekind(t), sets=6, group="int-three-same")

# Integer three-different: long/wide/narrow-high, absolute difference long,
# polynomial multiply long (8-bit lanes; the 64-bit form needs FEAT_PMULL).
for m in ["sabdl", "uabdl", "sabal", "uabal", "smull", "umull", "smlal", "umlal", "smlsl", "umlsl", "saddl", "uaddl",
          "ssubl", "usubl"]:
    for wide, narrow, two in LONG:
        add(f"{m}{two} v0.{wide}, v1.{narrow}, v2.{narrow}", ekind(narrow), group="int-three-different")
for m in ["sqdmull", "sqdmlal", "sqdmlsl"]:
    for wide, narrow, two in LONG[2:]:
        add(f"{m}{two} v0.{wide}, v1.{narrow}, v2.{narrow}", ekind(narrow), group="int-three-different")
    for wide, narrow in [("s", "h"), ("d", "s")]:
        add(f"{m} {wide}0, {narrow}1, {narrow}2", narrow, group="int-three-different")
for two, narrow in [("", "8b"), ("2", "16b")]:
    add(f"pmull{two} v0.8h, v1.{narrow}, v2.{narrow}", "b", group="int-three-different")

# Cryptographic extension (advertised: aes pmull sha1 sha2).
for two, wide in [("", "1d"), ("2", "2d")]:
    add(f"pmull{two} v0.1q, v1.{wide}, v2.{wide}", "d", sets=16, group="crypto")
for m in ["aese", "aesd"]:
    add(f"{m} v0.16b, v1.16b", "b", sets=16, group="crypto")
for m in ["aesmc", "aesimc"]:
    add(f"{m} v0.16b, v1.16b", "b", sets=16, group="crypto")
for m in ["sha1c", "sha1p", "sha1m"]:
    add(f"{m} q0, s1, v2.4s", "s", sets=16, group="crypto")
add("sha1h s0, s1", "s", sets=16, group="crypto")
add("sha1su0 v0.4s, v1.4s, v2.4s", "s", sets=16, group="crypto")
add("sha1su1 v0.4s, v1.4s", "s", sets=16, group="crypto")
for m in ["sha256h q0, q1, v2.4s", "sha256h2 q0, q1, v2.4s", "sha256su1 v0.4s, v1.4s, v2.4s", "sha256su0 v0.4s, v1.4s"]:
    add(m, "s", sets=16, group="crypto")
for m in ["sha512h q0, q1, v2.2d", "sha512h2 q0, q1, v2.2d", "sha512su1 v0.2d, v1.2d, v2.2d", "sha512su0 v0.2d, v1.2d",
          "rax1 v0.2d, v1.2d, v2.2d", "eor3 v0.16b, v1.16b, v2.16b, v3.16b", "bcax v0.16b, v1.16b, v2.16b, v3.16b"]:
    add(m, "d", sets=16, group="crypto")
for amount in [0, 1, 17, 63]:
    add(f"xar v0.2d, v1.2d, v2.2d, #{amount}", "d", sets=8, group="crypto")
for m in ["saddw", "uaddw", "ssubw", "usubw"]:
    for wide, narrow, two in LONG:
        add(f"{m}{two} v0.{wide}, v1.{wide}, v2.{narrow}", ekind(narrow), group="int-three-different")
for m in ["addhn", "raddhn", "subhn", "rsubhn"]:
    for narrow, wide, two in NARROW:
        add(f"{m}{two} v0.{narrow}, v1.{wide}, v2.{wide}", ekind(wide), group="int-three-different")

# Integer two-register miscellaneous (vector).
for m in ["rev64"]:
    for t in BHS:
        add(f"{m} v0.{t}, v1.{t}", ekind(t), group="int-misc")
for t in ["8b", "16b", "4h", "8h"]:
    add(f"rev32 v0.{t}, v1.{t}", ekind(t), group="int-misc")
for t in ["8b", "16b"]:
    for m in ["rev16", "cnt", "rbit", "not"]:
        add(f"{m} v0.{t}, v1.{t}", "b", group="int-misc")
for m in ["cls", "clz"]:
    for t in BHS:
        add(f"{m} v0.{t}, v1.{t}", ekind(t), group="int-misc")
for m in ["saddlp", "uaddlp", "sadalp", "uadalp"]:
    for wide, narrow in PAIRLONG:
        add(f"{m} v0.{wide}, v1.{narrow}", ekind(narrow), group="int-misc")
for m in ["cmeq", "cmgt", "cmge", "cmlt", "cmle"]:
    for t in ALL:
        add(f"{m} v0.{t}, v1.{t}, #0", ekind(t), group="int-misc")
for m in ["abs", "neg", "sqabs", "sqneg", "suqadd", "usqadd"]:
    for t in ALL:
        add(f"{m} v0.{t}, v1.{t}", ekind(t), group="int-misc")
for m in ["xtn", "sqxtn", "uqxtn", "sqxtun"]:
    for narrow, wide, two in NARROW:
        add(f"{m}{two} v0.{narrow}, v1.{wide}", ekind(wide), group="int-misc")
for wide, narrow, two in LONG:
    add(f"shll{two} v0.{wide}, v1.{narrow}, #{esize(narrow)}", ekind(narrow), group="int-misc")

# Shift by immediate (vector).
for m in ["sshr", "ushr", "ssra", "usra", "srshr", "urshr", "srsra", "ursra", "sri"]:
    for t in ALL:
        for n in right_shifts(esize(t)):
            add(f"{m} v0.{t}, v1.{t}, #{n}", ekind(t), sets=3, group="shift-imm")
for m in ["shl", "sli", "sqshl", "uqshl", "sqshlu"]:
    for t in ALL:
        for n in left_shifts(esize(t)):
            add(f"{m} v0.{t}, v1.{t}, #{n}", ekind(t), sets=3, group="shift-imm")
for m in ["sshll", "ushll"]:
    for wide, narrow, two in LONG:
        for n in left_shifts(esize(narrow)):
            add(f"{m}{two} v0.{wide}, v1.{narrow}, #{n}", ekind(narrow), sets=3, group="shift-imm")
for m in ["shrn", "rshrn", "sqshrn", "sqrshrn", "uqshrn", "uqrshrn", "sqshrun", "sqrshrun"]:
    for narrow, wide, two in NARROW:
        for n in right_shifts(esize(narrow)):
            add(f"{m}{two} v0.{narrow}, v1.{wide}, #{n}", ekind(wide), sets=3, group="shift-imm")
for m in ["scvtf", "ucvtf"]:
    for t in FS:
        for n in [1, esize(t) // 2, esize(t)]:
            add(f"{m} v0.{t}, v1.{t}, #{n}", ekind(t), sets=6, group="shift-imm")
for m in ["fcvtzs", "fcvtzu"]:
    for t in FS:
        for n in [1, esize(t) // 2, esize(t)]:
            add(f"{m} v0.{t}, v1.{t}, #{n}", fkind(t), sets=8, group="shift-imm")

# By element. For 16-bit lanes Rm is 4 bits (v0-v15) and the index H:L:M;
# for 32-bit lanes Rm is M:Rm, so v16+ checks the M bit.
def by_element_operands(t):
    if t[-1] == "h":
        return [("v2", i) for i in (0, 3, 5, 7)] + [("v3", 6)]
    return [("v2", 0), ("v3", 1), ("v18", 1), ("v19", 3), ("v16", 2)]

for m in ["mul", "mla", "mls", "sqdmulh", "sqrdmulh"]:
    for t in HS:
        for reg, index in by_element_operands(t):
            add(f"{m} v0.{t}, v1.{t}, {reg}.{t[-1]}[{index}]", ekind(t), sets=4, group="by-element")
for m in ["smull", "umull", "smlal", "umlal", "smlsl", "umlsl"]:
    for wide, narrow, two in LONG[2:]:
        for reg, index in by_element_operands(narrow):
            add(f"{m}{two} v0.{wide}, v1.{narrow}, {reg}.{narrow[-1]}[{index}]", ekind(narrow), sets=4, group="by-element")
for m in ["sqdmull", "sqdmlal", "sqdmlsl"]:
    for wide, narrow, two in LONG[2:]:
        for reg, index in by_element_operands(narrow)[::2]:
            add(f"{m}{two} v0.{wide}, v1.{narrow}, {reg}.{narrow[-1]}[{index}]", ekind(narrow), sets=4, group="by-element")
    for wide, narrow in [("s", "h"), ("d", "s")]:
        for reg, index in by_element_operands("4" + narrow)[::2]:
            add(f"{m} {wide}0, {narrow}1, {reg}.{narrow}[{index}]", narrow, sets=4, group="by-element")
for m in ["sqdmulh", "sqrdmulh"]:
    for r in ["h", "s"]:
        for reg, index in by_element_operands("4" + r)[::2]:
            add(f"{m} {r}0, {r}1, {reg}.{r}[{index}]", r, sets=4, group="by-element")
for m in ["fmla", "fmls", "fmulx", "fmul"]:
    for r, ops in [("s", [("v2", 0), ("v18", 1), ("v19", 3)]), ("d", [("v2", 0), ("v18", 1)])]:
        for reg, index in ops:
            add(f"{m} {r}0, {r}1, {reg}.{r}[{index}]", "f32" if r == "s" else "f64", sets=6, group="by-element")
for m in ["fmul", "fmla", "fmls", "fmulx"]:
    for t in FS:
        ops = [("v2", 0), ("v18", 1), ("v19", 3), ("v3", 2)] if t[-1] == "s" else [("v2", 0), ("v18", 1), ("v17", 0)]
        for reg, index in ops:
            add(f"{m} v0.{t}, v1.{t}, {reg}.{t[-1]}[{index}]", fkind(t), sets=6, group="by-element")

# Floating-point three-same (vector and scalar), pairwise.
for m in ["fadd", "fsub", "fmul", "fdiv", "fabd", "fmla", "fmls", "fmax", "fmin", "fmaxnm", "fminnm", "fmulx",
          "frecps", "frsqrts", "facge", "facgt", "fcmeq", "fcmge", "fcmgt", "faddp", "fmaxp", "fminp", "fmaxnmp",
          "fminnmp"]:
    for t in FS:
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", fkind(t), sets=12, group="fp-three-same")
for m in ["fmulx", "frecps", "frsqrts", "facge", "facgt", "fcmeq", "fcmge", "fcmgt", "fabd"]:
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1, {r}2", "f32" if r == "s" else "f64", sets=12, group="fp-three-same")
for m in ["faddp", "fmaxp", "fminp", "fmaxnmp", "fminnmp"]:
    add(f"{m} s0, v1.2s", "f32", sets=12, group="fp-three-same")
    add(f"{m} d0, v1.2d", "f64", sets=12, group="fp-three-same")

# Floating-point two-register miscellaneous (vector and scalar).
for m in ["frintn", "frintm", "frintp", "frintz", "frinta", "fcvtns", "fcvtnu", "fcvtms", "fcvtmu", "fcvtas",
          "fcvtau", "fcvtps", "fcvtpu", "fcvtzs", "fcvtzu", "fabs", "fneg", "fsqrt", "frecpe", "frsqrte"]:
    for t in FS:
        add(f"{m} v0.{t}, v1.{t}", fkind(t), sets=12, group="fp-misc")
for m in ["frintx", "frinti"]:
    for t in FS:
        add(f"{m} v0.{t}, v1.{t}", fkind(t), sets=8, fpcrs=FPCR_RMODES, group="fp-misc")
for m in ["scvtf", "ucvtf"]:
    for t in FS:
        add(f"{m} v0.{t}, v1.{t}", ekind(t), sets=8, group="fp-misc")
for m in ["fcmgt", "fcmge", "fcmeq", "fcmle", "fcmlt"]:
    for t in FS:
        add(f"{m} v0.{t}, v1.{t}, #0.0", fkind(t), sets=12, group="fp-misc")
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1, #0.0", "f32" if r == "s" else "f64", sets=12, group="fp-misc")
for m in ["fcvtns", "fcvtnu", "fcvtms", "fcvtmu", "fcvtas", "fcvtau", "fcvtps", "fcvtpu", "fcvtzs", "fcvtzu",
          "frecpe", "frsqrte", "frecpx"]:
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1", "f32" if r == "s" else "f64", sets=12, group="fp-misc")
for wide, narrow, two in [("4s", "4h", ""), ("4s", "8h", "2"), ("2d", "2s", ""), ("2d", "4s", "2")]:
    add(f"fcvtl{two} v0.{wide}, v1.{narrow}", fkind(narrow), sets=12, group="fp-misc")
    add(f"fcvtn{two} v0.{narrow}, v1.{wide}", fkind(wide), sets=12, group="fp-misc")
for narrow, wide, two in [("2s", "2d", ""), ("4s", "2d", "2")]:
    add(f"fcvtxn{two} v0.{narrow}, v1.{wide}", "f64", sets=12, group="fp-misc")
add("fcvtxn s0, d1", "f64", sets=12, group="fp-misc")
for m in ["urecpe", "ursqrte"]:
    for t in ["2s", "4s"]:
        add(f"{m} v0.{t}, v1.{t}", "s", sets=8, group="fp-misc")
for m in ["fmaxv", "fminv", "fmaxnmv", "fminnmv"]:
    add(f"{m} s0, v1.4s", "f32", sets=12, group="fp-misc")
for r in ["s", "d"]:
    add(f"frecpe {r}0, {r}1", "f32" if r == "s" else "f64", sets=4, fpcrs=FPCR_RMODES[1:], group="fp-misc")

# Scalar integer (Advanced SIMD scalar).
for m in ["sqadd", "uqadd", "sqsub", "uqsub"]:
    for r, k in [("b", "b"), ("h", "h"), ("s", "s"), ("d", "d")]:
        add(f"{m} {r}0, {r}1, {r}2", k, group="scalar-int")
for m in ["sqdmulh", "sqrdmulh"]:
    for r in ["h", "s"]:
        add(f"{m} {r}0, {r}1, {r}2", r, group="scalar-int")
for m in ["sqabs", "sqneg", "suqadd", "usqadd"]:
    for r in ["b", "h", "s", "d"]:
        add(f"{m} {r}0, {r}1", r, group="scalar-int")
for m in ["sqshl", "uqshl", "sqrshl", "uqrshl"]:
    for r in ["b", "h", "s", "d"]:
        add(f"{m} {r}0, {r}1, {r}2", r, group="scalar-int")
for m in ["sqxtn", "uqxtn", "sqxtun"]:
    for narrow, wide in [("b", "h"), ("h", "s"), ("s", "d")]:
        add(f"{m} {narrow}0, {wide}1", wide, group="scalar-int")
for m in ["sqshl", "uqshl", "sqshlu"]:
    for r, bits in [("b", 8), ("h", 16), ("s", 32), ("d", 64)]:
        for n in left_shifts(bits):
            add(f"{m} {r}0, {r}1, #{n}", r, sets=3, group="scalar-int")
for m in ["sqshrn", "sqrshrn", "uqshrn", "uqrshrn", "sqshrun", "sqrshrun"]:
    for narrow, wide, bits in [("b", "h", 8), ("h", "s", 16), ("s", "d", 32)]:
        for n in right_shifts(bits):
            add(f"{m} {narrow}0, {wide}1, #{n}", wide, sets=3, group="scalar-int")
for m in ["scvtf", "ucvtf"]:
    for r, bits in [("s", 32), ("d", 64)]:
        for n in [1, bits // 2, bits]:
            add(f"{m} {r}0, {r}1, #{n}", r, sets=4, group="scalar-int")
for m in ["fcvtzs", "fcvtzu"]:
    for r, bits in [("s", 32), ("d", 64)]:
        for n in [1, bits // 2, bits]:
            add(f"{m} {r}0, {r}1, #{n}", "f32" if r == "s" else "f64", sets=6, group="scalar-int")
for m in ["abs", "neg"]:
    add(f"{m} d0, d1", "d", group="scalar-int")
for m in ["cmeq", "cmgt", "cmge", "cmlt", "cmle"]:
    add(f"{m} d0, d1, #0", "d", group="scalar-int")
for m in ["cmeq", "cmgt", "cmge", "cmhi", "cmhs", "cmtst", "add", "sub", "sshl", "ushl", "srshl", "urshl"]:
    add(f"{m} d0, d1, d2", "d", group="scalar-int")
for m in ["sshr", "ushr", "ssra", "usra", "srshr", "urshr", "srsra", "ursra", "sri"]:
    for n in right_shifts(64):
        add(f"{m} d0, d1, #{n}", "d", sets=3, group="scalar-int")
for m in ["shl", "sli"]:
    for n in left_shifts(64):
        add(f"{m} d0, d1, #{n}", "d", sets=3, group="scalar-int")

# Scalar floating point.
for m in ["fmax", "fmin", "fmaxnm", "fminnm", "fadd", "fsub", "fmul", "fdiv", "fnmul"]:
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1, {r}2", "f32" if r == "s" else "f64", sets=16, group="scalar-fp")
for m in ["frintn", "frintm", "frintp", "frintz", "frinta", "fabs", "fneg", "fsqrt"]:
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1", "f32" if r == "s" else "f64", sets=12, group="scalar-fp")
for m in ["frintx", "frinti"]:
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1", "f32" if r == "s" else "f64", sets=8, fpcrs=FPCR_RMODES, group="scalar-fp")
for m in ["fmadd", "fmsub", "fnmadd", "fnmsub"]:
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1, {r}2, {r}3", "f32" if r == "s" else "f64", sets=12, group="scalar-fp")
for dst, src, k in [("h", "s", "f32"), ("h", "d", "f64"), ("s", "h", "f16"), ("d", "h", "f16"), ("s", "d", "f64"),
                    ("d", "s", "f32")]:
    add(f"fcvt {dst}0, {src}1", k, sets=12, group="scalar-fp")
for m in ["fcmp", "fcmpe"]:
    for r in ["s", "d"]:
        add(f"{m} {r}1, {r}2", "f32" if r == "s" else "f64", sets=12, group="scalar-fp")
        add(f"{m} {r}1, #0.0", "f32" if r == "s" else "f64", sets=8, group="scalar-fp")

# Conversions between floating point and general registers.
for m in ["fcvtns", "fcvtnu", "fcvtms", "fcvtmu", "fcvtas", "fcvtau", "fcvtps", "fcvtpu", "fcvtzs", "fcvtzu"]:
    for g in ["w", "x"]:
        for r in ["s", "d"]:
            add(f"{m} {g}0, {r}1", "f32" if r == "s" else "f64", sets=12, group="fp-gpr")
for m in ["fcvtzs", "fcvtzu"]:
    for g, width in [("w", 32), ("x", 64)]:
        for r in ["s", "d"]:
            for n in [1, width // 2, width]:
                add(f"{m} {g}0, {r}1, #{n}", "f32" if r == "s" else "f64", sets=8, group="fp-gpr")
# FJCVTZS (FEAT_JSCVT): JavaScript ToInt32, Z set when exact and in range.
add("fjcvtzs w0, d1", "f64", sets=48, fpcrs=(0, 1 << 24), group="fp-gpr")
for m in ["scvtf", "ucvtf"]:
    for g, width in [("w", 32), ("x", 64)]:
        for r in ["s", "d"]:
            add(f"{m} {r}0, {g}1", "d", sets=8, group="fp-gpr")
            add(f"{m} {r}0, {g}1, #{width // 2}", "d", sets=4, group="fp-gpr")
for asm in ["fmov x0, v1.d[1]", "fmov v0.d[1], x1", "fmov w0, s1", "fmov x0, d1", "fmov s0, w1", "fmov d0, x1"]:
    add(asm, "d", sets=4, group="fp-gpr")

# Conditions, including NV (0b1111), which AArch64 executes as "always".
for cond in ["eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"]:
    add(f"csel x0, x1, x2, {cond}", "d", sets=16, group="condition")
    add([f"b.{cond} .+8", "movz x0, #1"], "d", sets=16, group="condition")
for cond in ["eq", "ge", "hi", "vs", "al", "nv"]:
    for m in ["csinc", "csinv", "csneg"]:
        add(f"{m} x0, x1, x2, {cond}", "d", sets=16, group="condition")
    add(f"ccmp x1, x2, #5, {cond}", "d", sets=16, group="condition")
    add(f"ccmn w1, #3, #10, {cond}", "d", sets=16, group="condition")
    add(f"fcsel s0, s1, s2, {cond}", "f32", sets=16, group="condition")
    add(f"fcsel d0, d1, d2, {cond}", "f64", sets=16, group="condition")
    add(f"fccmp s1, s2, #4, {cond}", "f32", sets=16, group="condition")
    add(f"fccmpe d1, d2, #9, {cond}", "f64", sets=16, group="condition")

# Element moves.
for t, idx in [("b", 9), ("h", 5), ("s", 3), ("d", 1)]:
    for arr in [a for a in ALL if a[-1] == t]:
        add(f"dup v0.{arr}, v1.{t}[{idx}]", t, sets=4, group="element")
        add(f"dup v0.{arr}, {'x' if t == 'd' else 'w'}1", t, sets=4, group="element")
    add(f"ins v0.{t}[{idx // 2}], v1.{t}[{idx}]", t, sets=4, group="element")
    add(f"ins v0.{t}[{idx}], {'x' if t == 'd' else 'w'}1", t, sets=4, group="element")
    add(f"umov {'x' if t == 'd' else 'w'}0, v1.{t}[{idx}]", t, sets=4, group="element")
    if t != "d":
        add(f"smov x0, v1.{t}[{idx}]", t, sets=4, group="element")
        if t != "s":
            add(f"smov w0, v1.{t}[{idx}]", t, sets=4, group="element")

# Load/store single structure (LD1-LD4/ST1-ST4 to one lane) and LD1R-LD4R,
# no offset and post-indexed (immediate and register). x1 is the base.
def reglist(n, t):
    return "{" + ", ".join(f"v{i}.{t}" for i in range(n)) + "}"

for n in range(1, 5):
    for t, idx in [("b", 13), ("h", 6), ("s", 2), ("d", 1)]:
        size = esize(t) // 8
        for op in [f"ld{n}", f"st{n}"]:
            add(f"{op} {reglist(n, t)}[{idx}], [x1]", "b", sets=2, xkind="mem", mem=True, group="ldst-single")
            add(f"{op} {reglist(n, t)}[{idx // 2}], [x1], #{n * size}", "b", sets=1, xkind="mem", mem=True, group="ldst-single")
            add(f"{op} {reglist(n, t)}[0], [x1], x2", "b", sets=4, xkind="mem", mem=True, group="ldst-single")
    for t in ALL + ["1d"]:
        size = esize(t) // 8
        add(f"ld{n}r {reglist(n, t)}, [x1]", "b", sets=1, xkind="mem", mem=True, group="ldst-single")
        add(f"ld{n}r {reglist(n, t)}, [x1], #{n * size}", "b", sets=1, xkind="mem", mem=True, group="ldst-single")
        add(f"ld{n}r {reglist(n, t)}, [x1], x2", "b", sets=2, xkind="mem", mem=True, group="ldst-single")

# Targeted inputs (added after the tables above, so their input sets come
# last in the pool). NaN quieting and payloads in every FRINT* variant and
# precision conversion, scalar and vector:
for m in ["frintn", "frintm", "frintp", "frintz", "frinta", "frintx", "frinti"]:
    for t in FS:
        add(f"{m} v0.{t}, v1.{t}", fkind(t) + "-nan", sets=4, group="fp-nan")
    for r in ["s", "d"]:
        add(f"{m} {r}0, {r}1", ("f32" if r == "s" else "f64") + "-nan", sets=4, group="fp-nan")
for wide, narrow, two in [("4s", "4h", ""), ("4s", "8h", "2"), ("2d", "2s", ""), ("2d", "4s", "2")]:
    add(f"fcvtl{two} v0.{wide}, v1.{narrow}", fkind(narrow) + "-nan", sets=4, group="fp-nan")
    add(f"fcvtn{two} v0.{narrow}, v1.{wide}", fkind(wide) + "-nan", sets=4, group="fp-nan")
for two, narrow in [("", "2s"), ("2", "4s")]:
    add(f"fcvtxn{two} v0.{narrow}, v1.2d", "f64-nan", sets=4, group="fp-nan")
add("fcvtxn s0, d1", "f64-nan", sets=4, group="fp-nan")
for dst, src in [("h", "s"), ("h", "d"), ("s", "h"), ("d", "h"), ("s", "d"), ("d", "s")]:
    add(f"fcvt {dst}0, {src}1", fkind(src) + "-nan", sets=4, group="fp-nan")
# Fused multiply-adds whose product underflows (also into subnormals), and
# FRECPS/FRSQRTS, which are fused too:
for t in FS:
    for m in ["fmla", "fmls", "frecps", "frsqrts"]:
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", fkind(t) + "-fma", sets=6, group="fp-fma")
    for m in ["fmla", "fmls"]:
        add(f"{m} v0.{t}, v1.{t}, v2.{t[-1]}[1]", fkind(t) + "-fma", sets=4, group="fp-fma")
for r in ["s", "d"]:
    k = ("f32" if r == "s" else "f64") + "-fma"
    for m in ["fmadd", "fmsub", "fnmadd", "fnmsub"]:
        add(f"{m} {r}0, {r}1, {r}2, {r}3", k, sets=6, group="fp-fma")
    for m in ["fmla", "fmls"]:
        add(f"{m} {r}0, {r}1, v2.{r}[1]", k, sets=4, group="fp-fma")
    for m in ["frecps", "frsqrts"]:
        add(f"{m} {r}0, {r}1, {r}2", k, sets=6, group="fp-fma")

# Every FPCR mode bit (rounding modes, FZ, DN, AHP), each on its own and
# combined, through the arithmetic, conversions, compares and estimates.
FPCR_MODES = (1 << 22, 2 << 22, 3 << 22, 1 << 24, 1 << 25, (1 << 25) | (1 << 24) | (1 << 22), (1 << 26) | (3 << 22))
for r, k in [("s", "f32"), ("d", "f64")]:
    for m in ["fadd", "fsub", "fmul", "fdiv", "fnmul", "fmax", "fmin", "fmaxnm", "fminnm", "fmulx", "fabd", "frecps",
              "frsqrts", "fcmeq", "fcmge", "facgt"]:
        add(f"{m} {r}0, {r}1, {r}2", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["fsqrt", "frintn", "frintm", "frintx", "frinti", "frecpe", "frsqrte", "frecpx", "scvtf", "ucvtf"]:
        add(f"{m} {r}0, {r}1", k if m[-2:] != "tf" else r, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["fmadd", "fmsub", "fnmadd", "fnmsub"]:
        add(f"{m} {r}0, {r}1, {r}2, {r}3", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
        add(f"{m} {r}0, {r}1, {r}2, {r}3", k + "-fma", sets=2, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["fcmp", "fcmpe"]:
        add(f"{m} {r}1, {r}2", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fcmp {r}1, #0.0", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fccmp {r}1, {r}2, #4, ne", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fcmgt {r}0, {r}1, #0.0", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fmla {r}0, {r}1, v2.{r}[1]", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fmul {r}0, {r}1, v2.{r}[1]", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
    for g in ["w", "x"]:
        for m in ["fcvtzs", "fcvtms", "fcvtnu"]:
            add(f"{m} {g}0, {r}1", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
        add(f"fcvtzs {g}0, {r}1, #3", k, sets=3, fpcrs=FPCR_MODES, group="fpcr")
        for m in ["scvtf", "ucvtf"]:
            add(f"{m} {r}0, {g}1", "d", sets=3, fpcrs=FPCR_MODES, group="fpcr")
            add(f"{m} {r}0, {g}1, #7", "d", sets=3, fpcrs=FPCR_MODES, group="fpcr")
for dst, src in [("h", "s"), ("h", "d"), ("s", "h"), ("d", "h"), ("s", "d"), ("d", "s")]:
    add(f"fcvt {dst}0, {src}1", fkind(src), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fcvt {dst}0, {src}1", fkind(src) + "-nan", sets=2, fpcrs=FPCR_MODES, group="fpcr")
for t in ["4s", "2d"]:
    for m in ["fadd", "fsub", "fmul", "fdiv", "fabd", "fmulx", "fmla", "fmls", "frecps", "frsqrts", "fmax", "fminnm",
              "faddp", "fmaxp", "fminnmp", "fcmeq", "fcmge", "facge"]:
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", fkind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["fmla", "fmls"]:
        add(f"{m} v0.{t}, v1.{t}, v2.{t}", fkind(t) + "-fma", sets=2, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["fmul", "fmla", "fmulx"]:
        add(f"{m} v0.{t}, v1.{t}, v2.{t[-1]}[1]", fkind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["fsqrt", "frecpe", "frsqrte", "frintx", "frinta", "fcvtzs", "fcvtnu"]:
        add(f"{m} v0.{t}, v1.{t}", fkind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fcmlt v0.{t}, v1.{t}, #0.0", fkind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fcvtzs v0.{t}, v1.{t}, #5", fkind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    for m in ["scvtf", "ucvtf"]:
        add(f"{m} v0.{t}, v1.{t}", ekind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
        add(f"{m} v0.{t}, v1.{t}, #9", ekind(t), sets=3, fpcrs=FPCR_MODES, group="fpcr")
for wide, narrow, two in [("4s", "4h", ""), ("4s", "8h", "2"), ("2d", "2s", ""), ("2d", "4s", "2")]:
    add(f"fcvtl{two} v0.{wide}, v1.{narrow}", fkind(narrow), sets=3, fpcrs=FPCR_MODES, group="fpcr")
    add(f"fcvtn{two} v0.{narrow}, v1.{wide}", fkind(wide), sets=3, fpcrs=FPCR_MODES, group="fpcr")
add("fcvtxn v0.2s, v1.2d", "f64", sets=3, fpcrs=FPCR_MODES, group="fpcr")
add("fcvtxn s0, d1", "f64", sets=3, fpcrs=FPCR_MODES, group="fpcr")
for m in ["fmaxv", "fminnmv"]:
    add(f"{m} s0, v1.4s", "f32", sets=3, fpcrs=FPCR_MODES, group="fpcr")

# Encodings tinyarm must reject (undefined instruction), from two sources:
# (1) unallocated encodings, confirmed by SIGILL on the hardware;
UNALLOCATED = [
    (0x4E100420, "dup v0.16b, v1 with imm5 = 10000"),
    (0x0E080420, "dup with imm5 = x1000 and Q = 0 (no 1D form)"),
    (0x4E100C20, "dup v0, w1 with imm5 = 10000"),
    (0x0E080C20, "dup v0, x1 with imm5 = x1000 and Q = 0"),
    (0x4E101C20, "ins v0, w1 with imm5 = 10000"),
    (0x6E100420, "ins v0, v1 with imm5 = 10000"),
    (0x0E103C20, "umov w0, v1 with imm5 = 10000"),
    (0x4E103C20, "umov x0, v1 with imm5 = 10000"),
    (0x0E102C20, "smov w0, v1 with imm5 = 10000"),
    (0x4E102C20, "smov x0, v1 with imm5 = 10000"),
    (0x0D408820, "ld1 single structure, 32-bit lanes with size = 10"),
    (0x0D404420, "ld1 single structure, 16-bit lanes with size = x1"),
    (0x0D40D020, "ld1r with S = 1"),
    (0x0D00C020, "st1 single structure with opcode 110 (no ST1R)"),
    (0x0D420020, "ld1 single structure, no post-index, Rm != 0"),
    (0x4E0C3C20, "umov x0, v1 with a 32-bit element"),
    (0x0E083C20, "umov w0, v1 with a 64-bit element"),
    (0x0E011C20, "ins v0, w1 with Q = 0"),
    (0x2E30C820, "fmaxnmv with Q = 0"),
]
# (2) forms of extensions the guest is not told about (FP16, SM3/SM4).
NOT_ADVERTISED = [
    "fadd h0, h1, h2", "fsub h0, h1, h2", "fmul h0, h1, h2", "fdiv h0, h1, h2", "fmax h0, h1, h2",
    "fminnm h0, h1, h2", "fnmul h0, h1, h2", "fmadd h0, h1, h2, h3", "fabs h0, h1", "fneg h0, h1",
    "fsqrt h0, h1", "frintn h0, h1", "frintx h0, h1", "fcmp h1, h2", "fcmpe h1, #0.0", "fccmp h1, h2, #0, eq",
    "fcsel h0, h1, h2, eq", "fmov h0, h1", "fmov h0, #1.0", "fmov h0, w1", "fmov w0, h1", "fmov x0, h1",
    "scvtf h0, w1", "ucvtf h0, x1", "fcvtzs w0, h1", "fcvtzu x0, h1, #3", "fcvtns w0, h1", "fcvtas x0, h1",
    "fadd v0.8h, v1.8h, v2.8h", "fabs v0.4h, v1.4h", "sm3ss1 v0.4s, v1.4s, v2.4s, v3.4s", "sm4e v0.4s, v1.4s",
]

# ---------------------------------------------------------------- assembling and running

def sh(cmd, **kw):
    return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw).stdout


def assemble(lines, march):
    """Assembles `lines` (one instruction each) and returns their words."""
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "a.s")
        with open(src, "w") as f:
            f.write("\n".join(lines) + "\n")
        return assemble_file(src, march, len(lines))


# ---------------------------------------------------------------- baseline sweep
#
# The Advanced SIMD and floating-point data-processing space (bits 27:25 =
# 111) with Rd = 0 and Rn = 1 fixed: 2^19 encodings, indexed by their other
# bits (10-24 and 28-31, low to high). An encoding is a baseline ARMv8.0
# instruction when binutils disassembles it and the text assembles back to the
# same word with -march=armv8-a. The bitmap (bit i of byte i / 8) marks those;
# tinyarm must execute every one of them.

SWEEP_BITS = [b for b in range(10, 32) if b not in (25, 26, 27)]


def sweep_word(index):
    word = 0x0E000020
    for i, b in enumerate(SWEEP_BITS):
        if (index >> i) & 1:
            word |= 1 << b
    return word


def sweep():
    count = 1 << len(SWEEP_BITS)
    words = [sweep_word(i) for i in range(count)]
    with tempfile.TemporaryDirectory() as tmp:
        raw = os.path.join(tmp, "all.bin")
        with open(raw, "wb") as f:
            f.write(b"".join(struct.pack("<I", w) for w in words))
        dump = sh(["objdump", "-D", "-b", "binary", "-m", "aarch64", raw])
        text = {}
        for line in dump.splitlines():
            parts = line.split("\t")
            if len(parts) < 3 or not parts[0].strip().endswith(":"):
                continue
            asm = parts[2].split("//")[0].strip()
            if len(parts) > 3:
                asm = (asm + " " + parts[3].split("//")[0]).strip()
            if not asm or asm.startswith(".inst") or asm.startswith("udf"):
                continue
            text[int(parts[1].strip(), 16)] = asm
        items = list(text.items())
        src = os.path.join(tmp, "a.s")
        with open(src, "w") as f:
            f.write("\n".join(asm for _, asm in items) + "\n")
        result = subprocess.run(["as", "-march=armv8-a", src, "-o", os.path.join(tmp, "a.o")], capture_output=True, text=True)
        bad = set()
        for line in result.stderr.splitlines():
            head = line.split(":")
            if len(head) > 2 and head[0].endswith("a.s") and head[1].isdigit():
                bad.add(int(head[1]) - 1)
        good = [item for i, item in enumerate(items) if i not in bad]
        with open(src, "w") as f:
            f.write("\n".join(asm for _, asm in good) + "\n")
        back = assemble_file(src, "armv8-a", len(good))
    valid = {w for (w, _), b in zip(good, back) if w == b}
    bitmap = bytearray(count // 8)
    for i, w in enumerate(words):
        if w in valid:
            bitmap[i // 8] |= 1 << (i % 8)
    with open(SWEEP_OUT, "wb") as f:
        f.write(bytes(bitmap))
    return len(valid)


def assemble_file(src, march, expected):
    obj = src + ".o"
    result = subprocess.run(["as", f"-march={march}", src, "-o", obj], capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"assembler rejected forms:\n{result.stderr}")
    words = []
    for line in sh(["objdump", "-d", obj]).splitlines():
        parts = line.split("\t")
        if len(parts) >= 2 and parts[0].strip().endswith(":") and len(parts[1].strip()) == 8:
            words.append(int(parts[1].strip(), 16))
    if len(words) != expected:
        sys.exit(f"assembled {len(words)} words for {expected} lines")
    return words


def build_runner(tmp):
    exe = os.path.join(tmp, "runner")
    sh(["gcc", "-O1", "-o", exe, os.path.join(HERE, "runner.c")])
    return exe


def h128(v):
    return f"{v:032x}"


def main():
    lines = [line for form in FORMS for line in form.asm]
    words = assemble(lines, "armv8.3-a+crypto+sha3")
    at = 0
    for form in FORMS:
        form.words = words[at:at + len(form.asm)]
        at += len(form.asm)
    na_words = assemble(NOT_ADVERTISED, "armv8.2-a+fp16+sm4")

    jobs = []  # (form, input index, fpcr)
    for form in FORMS:
        for fpcr in form.fpcrs:
            for s in range(form.sets):
                jobs.append((form, make_input(form.kind, s, form.xkind), fpcr))
    probe = [(w, d) for w, d in UNALLOCATED]

    with tempfile.TemporaryDirectory() as tmp:
        runner = build_runner(tmp)
        request = []
        for form, idx, fpcr in jobs:
            vs, xs, nzcv = POOL[idx]
            request.append(" ".join([",".join(f"{w:08x}" for w in form.words), f"{fpcr:x}", f"{nzcv:x}"] +
                                    [h128(v) for v in vs] + [f"{x:016x}" for x in xs] + ["1" if form.mem else "0"]))
        zero = " ".join(["0"] * 8)
        for w, _ in probe:
            request.append(f"{w:08x} 0 0 {zero} 0 0 0 0")
        out = subprocess.run([runner], input="\n".join(request) + "\n", capture_output=True, text=True, check=True).stdout
    results = out.splitlines()
    assert len(results) == len(request), (len(results), len(request))

    compact, full, undef = [], [], []
    initial_mem = bytes((i * 37 + 11) & 0xFF for i in range(64))
    for (form, idx, fpcr), res in zip(jobs, results):
        if res == "UNDEF":
            sys.exit(f"hardware rejected {form.asm}")
        f = res.split()
        vs = [int(x, 16) for x in f[1:9]]
        xs = [int(x, 16) for x in f[9:12]]
        nzcv = int(f[12], 16)
        mem = bytes.fromhex(f[14])
        in_vs, in_xs, _ = POOL[idx]
        if vs[4:] != in_vs[4:] or xs[2] != in_xs[2]:
            sys.exit(f"{form.asm} wrote v16-v19 or x2; the tables cannot express that")
        if vs[1:4] == in_vs[1:4] and xs[1] == in_xs[1] and mem == initial_mem and not form.mem and len(form.words) <= 2:
            compact.append((form, idx, fpcr, vs[0], xs[0], nzcv))
        else:
            full.append((form, idx, fpcr, vs, xs, nzcv, mem))
    for (w, desc), res in zip(probe, results[len(jobs):]):
        if res != "UNDEF":
            sys.exit(f"hardware executes {w:08x} ({desc}); not an unallocated encoding")
        undef.append((w, desc))
    for w, asm in zip(na_words, NOT_ADVERTISED):
        undef.append((w, asm + " (not advertised)"))

    write_zig(compact, full, undef)
    baseline = sweep()
    print(f"{len(FORMS)} forms, {len(POOL)} input sets, {len(compact)} compact + {len(full)} full cases, "
          f"{len(undef)} undefined encodings, {baseline} baseline encodings in the sweep", file=sys.stderr)


def write_zig(compact, full, undef):
    o = []
    o.append("//! Generated by tools/insn-golden/gen.py from runs on AArch64 hardware. Do not edit.")
    o.append("//! Replayed by aarch64_golden.zig, which documents the fields; an omitted")
    o.append("//! output field means the register is unchanged from the input.")
    o.append("const T = @import(\"aarch64_golden.zig\");")
    o.append("")
    o.append("pub const inputs = [_]T.Input{")
    for i, (vs, xs, nzcv) in enumerate(POOL):
        o.append(f"    // {i}")
        o.append("    .{ .v = .{ " + ", ".join(f"0x{v:x}" for v in vs) + " }, .x = .{ " +
                 ", ".join(f"0x{x:x}" for x in xs) + f" }}, .nzcv = 0x{nzcv:x} }},")
    o.append("};")
    o.append("")

    def outputs(idx, regs):
        in_vs, in_xs, in_nzcv = POOL[idx]
        out = ""
        for name, value, before in regs:
            if value != before:
                out += f", .{name} = 0x{value:x}"
        return out

    o.append("pub const cases = [_]T.Case{")
    last = None
    for form, idx, fpcr, v0, x0, nzcv in compact:
        if form is not last:
            o.append(f"    // {' ; '.join(form.asm)}  [{form.group}]")
            last = form
        in_vs, in_xs, in_nzcv = POOL[idx]
        second = f", .insn2 = 0x{form.words[1]:08x}" if len(form.words) > 1 else ""
        fp = f", .fpcr = 0x{fpcr:x}" if fpcr else ""
        outs = outputs(idx, [("v0", v0, in_vs[0]), ("x0", x0, in_xs[0]), ("nzcv", nzcv, in_nzcv)])
        o.append(f"    .{{ .insn = 0x{form.words[0]:08x}{second}, .in = {idx}{fp}{outs} }},")
    o.append("};")
    o.append("")
    o.append("pub const full_cases = [_]T.FullCase{")
    last = None
    initial_mem = bytes((i * 37 + 11) & 0xFF for i in range(64))
    for form, idx, fpcr, vs, xs, nzcv, mem in full:
        if form is not last:
            o.append(f"    // {' ; '.join(form.asm)}  [{form.group}]")
            last = form
        in_vs, in_xs, in_nzcv = POOL[idx]
        fp = f", .fpcr = 0x{fpcr:x}" if fpcr else ""
        ws = ", ".join(f"0x{w:08x}" for w in form.words)
        memf = ", .mem = true" if form.mem else ""
        outs = outputs(idx, [(f"v{i}", vs[i], in_vs[i]) for i in range(4)] +
                       [("x0", xs[0], in_xs[0]), ("x1", xs[1], 0 if form.mem else in_xs[1]), ("nzcv", nzcv, in_nzcv)])
        data = ""
        if mem != initial_mem:
            data = ", .data = \"" + "".join(f"\\x{b:02x}" for b in mem) + "\""
        ws = f"{{{ws}}}" if len(form.words) == 1 else f"{{ {ws} }}"
        o.append(f"    .{{ .words = &.{ws}, .in = {idx}{fp}{memf}{outs}{data} }},")
    o.append("};")
    o.append("")
    o.append("pub const undefined_encodings = [_]T.Undefined{")
    for w, desc in undef:
        o.append(f"    .{{ .insn = 0x{w:08x}, .what = \"{desc}\" }},")
    o.append("};")
    with open(OUT, "w") as f:
        f.write("\n".join(o) + "\n")


if __name__ == "__main__":
    main()
