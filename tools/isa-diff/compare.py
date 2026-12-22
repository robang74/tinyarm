#!/usr/bin/env python3
"""Compares hardware and emulator results of an isa-diff run.

usage: compare.py <encodings.json> <cases.bin> <hw.results> <emu.results>
                  [<emu2.results> ...] <out-dir> [--jobs N] [--objdump PATH]

The first emulator result file is compared with the hardware; further ones
(other engines) are compared with the first and reported as engine
divergences. Each word also gets the specification's verdict from its decode
pseudocode (asl.py, ARMv8.0 at EL0).

Writes <out-dir>/report.json, <out-dir>/report.md and <out-dir>/cases.tsv
(up to --rows cases per encoding and category).

Categories, first match wins:
  hw-unstable        hardware disagreed with itself (--twice) or crashed
  env-sysreg         MRS of a register describing the machine (counter,
                     cache geometry, ID registers): values may differ
  unpredictable      spec: CONSTRAINED UNPREDICTABLE; any behaviour allowed
  sb-violation       should-be bits flipped (CONSTRAINED UNPREDICTABLE)
  feature-undef      post-ARMv8.0 feature (or UNDEFINED in ARMv8.0): the
                     hardware runs it, tinyarm UNDEFs (expected, tinyarm is
                     an ARMv8.0 CPU)
  hint-nop           a later feature's hint-space encoding (PAC, BTI), which
                     ARMv8.0 executes as a NOP
  unalloc-exec       unallocated word (no encoding) that tinyarm executes
  hw-unalloc-exec    unallocated word the hardware executes (implementation
                     defined; tinyarm UNDEFs)
  spec-undef-exec    spec says UNDEFINED, tinyarm executes it
  missing            spec says defined, hardware runs it, tinyarm UNDEFs
  sysreg-access      system instruction: hardware traps, tinyarm executes
  hw-undef           spec says defined, hardware UNDEFs, tinyarm executes
  signal / pc / fault / esr
                     both trapped differently: signal, pc, fault address or
                     si_code, or only the syndrome
  gpr / sp / nzcv / vreg / fpcr / tpidr / memory
                     register or memory state differs
  fpsr-only          only the cumulative FP exception flags differ
  lse2-alignment     exclusive or acquire/release alignment fault that
                     FEAT_LSE2 hardware does not raise or orders differently
                     (ARMv8.0 requires it)
  monitor-impdef     (streams) a load-exclusive, an ordinary store, then a
                     store-exclusive: whether the store clears the monitor is
                     IMPLEMENTATION DEFINED
  esr                same signal and address, different syndrome details
                     (fault level, IL bit, fault priority)
"""
import argparse
import collections
import json
import mmap
import multiprocessing
import os
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import asl  # noqa: E402

REC_SIZE = 848
REC = struct.Struct("<IHBBiIQQQ31QQQQQ64QQII")
assert REC.size == REC_SIZE
INSN_VA = 0x1000000800
SIGNAMES = {0: "NONE", 4: "SIGILL", 5: "SIGTRAP", 7: "SIGBUS", 11: "SIGSEGV", 14: "TIMEOUT", 31: "SIGSYS"}
A64_CLASSES = ("general", "float", "fpsimd", "advsimd", "system")
IMPLEMENTED_FEATURES = {
    "ARMv8.0", "FEAT_LSE", "FEAT_CRC32", "FEAT_AES", "FEAT_SHA1", "FEAT_SHA256", "FEAT_SHA512", "FEAT_SHA3",
    "FEAT_JSCVT", "FEAT_RDM", "FEAT_DotProd", "FEAT_FCMA", "FEAT_LRCPC", "FEAT_LRCPC2", "FEAT_FlagM",
    "FEAT_FlagM2", "FEAT_FRINTTS", "FEAT_SB",
}
SYSTEM_MNEMONICS = {"MRS", "MSR", "SYS", "SYSL", "DC", "IC", "AT", "TLBI", "HINT", "CLREX", "DMB", "DSB", "ISB"}
ALLOWED = {"hw-unstable", "unpredictable", "sb-violation", "feature-undef", "fpsr-only", "env-sysreg", "lse2-alignment", "esr", "hint-nop",
           "monitor-impdef"}
# Exclusives and acquire/release: ARMv8.0 requires natural alignment; FEAT_LSE2
# hardware accepts misaligned accesses within 16 bytes and Linux sanitizes
# non-TTBR0 alignment-fault DFSC to L0 translation fault in set_thread_esr().
ALIGNED_ACCESS = ("ldstexcl", "ldstord", "memop", "comswap", "ldapstl")
# System registers readable at EL0 whose values describe the machine rather
# than the instruction (op0:op1:CRn:CRm:op2 of MRS bits 20:5): counter and
# timer frequency, cache geometry, the ID registers Linux emulates, RNDR.
ENV_SYSREGS = {
    (3, 3, 14, 0, 0), (3, 3, 14, 0, 1), (3, 3, 14, 0, 2), (3, 3, 14, 0, 5), (3, 3, 14, 0, 6),  # CNTFRQ, CNT[PV]CT(SS)
    (3, 3, 0, 0, 1), (3, 3, 0, 0, 7),  # CTR_EL0, DCZID_EL0
    (3, 3, 2, 4, 0), (3, 3, 2, 4, 1),  # RNDR, RNDRRS
}
# Post-ARMv8.0 EL0-readable system registers in MRS_RS_systemmove whose
# extensions tinyarm does not implement (FEAT_SME, FEAT_SSBS, FEAT_MTE,
# FEAT_PMUv3).
FEATURE_SYSREGS = {
    (3, 3, 4, 2, 2),   # SVCR (FEAT_SME)
    (3, 3, 4, 2, 6),   # SSBS (FEAT_SSBS)
    (3, 3, 4, 2, 7),   # TCO (FEAT_MTE)
    (3, 3, 9, 14, 0),  # PMUSERENR_EL0 (FEAT_PMUv3)
}


def parse(buf, i):
    t = REC.unpack_from(buf, i * REC_SIZE)
    r = {
        "word": t[0], "state": t[1], "sig": t[2], "flags": t[3], "code": t[4], "fpsr": t[5], "pc": t[6],
        "addr": t[7], "esr": t[8], "x": list(t[9:40]), "sp": t[40], "nzcv": t[41], "fpcr": t[42], "tpidr": t[43],
    }
    v = t[44:108]
    r["v"] = [v[2 * k] | (v[2 * k + 1] << 64) for k in range(32)]
    r["data_hash"], r["mem_first"], r["mem_last"] = t[108], t[109], t[110]
    return r


class Decoder:
    """Maps words to encodings (the most specific match)."""

    def __init__(self, encodings):
        self.encs = encodings
        self.by_top = collections.defaultdict(list)
        for i, e in enumerate(encodings):
            m = (e["mask"] >> 25) & 0xF
            for top in range(16):
                if (top & m) == ((e["value"] >> 25) & m):
                    self.by_top[top].append(i)

    def decode(self, word):
        best, best_bits = None, -1
        for i in self.by_top[(word >> 25) & 0xF]:
            e = self.encs[i]
            if (word & e["mask"]) != e["value"]:
                continue
            excluded = False
            for ex in e["excludes"]:
                lo = ex["hi"] - ex["width"] + 1
                field = (word >> lo) & ((1 << ex["width"]) - 1)
                pat = ex["value"]
                if len(pat) == ex["width"] and all(
                        p == "x" or int(p) == ((field >> (ex["width"] - 1 - k)) & 1) for k, p in enumerate(pat)):
                    excluded = True
                    break
            if excluded:
                continue
            bits = bin(e["mask"]).count("1")
            if bits > best_bits:
                best, best_bits = i, bits
        return best

    def nearest(self, word):
        """The encoding whose fixed bits differ from the word in the fewest
        places (for naming unallocated words)."""
        best, best_d = None, 33
        for i in self.by_top[(word >> 25) & 0xF]:
            e = self.encs[i]
            d = bin((word & e["mask"]) ^ e["value"]).count("1")
            if d < best_d or (d == best_d and best is not None and bin(e["mask"]).count("1") > bin(self.encs[best]["mask"]).count("1")):
                best, best_d = i, d
        return best


def diff_fields(h, t):
    out = []
    for k in range(31):
        if h["x"][k] != t["x"][k]:
            out.append(("gpr", f"x{k}", h["x"][k], t["x"][k]))
    if h["sp"] != t["sp"]:
        out.append(("sp", "sp", h["sp"], t["sp"]))
    if h["nzcv"] != t["nzcv"]:
        out.append(("nzcv", "nzcv", h["nzcv"] >> 28, t["nzcv"] >> 28))
    for k in range(32):
        if h["v"][k] != t["v"][k]:
            out.append(("vreg", f"v{k}", h["v"][k], t["v"][k]))
    # FPCR.Len/Stride exist only for AArch32 (hardware keeps them, tinyarm,
    # without AArch32, has them RES0).
    if (h["fpcr"] ^ t["fpcr"]) & 0x07C0_0000:
        out.append(("fpcr", "fpcr", h["fpcr"], t["fpcr"]))
    if h["tpidr"] != t["tpidr"]:
        out.append(("tpidr", "tpidr_el0", h["tpidr"], t["tpidr"]))
    if h["data_hash"] != t["data_hash"]:
        out.append(("memory", "data", (h["mem_first"], h["mem_last"]), (t["mem_first"], t["mem_last"])))
    if h["fpsr"] != t["fpsr"]:
        out.append(("fpsr", "fpsr", h["fpsr"], t["fpsr"]))
    return out


def esr_class(esr):
    ec = esr >> 26
    if ec in (0x20, 0x21, 0x24, 0x25):
        return (ec, (esr >> 6) & 1, (esr & 0x3C))  # WnR and the fault type, not the level
    return (ec,)


def classify(h, t, verdict, group, mnemonic, enc_name=None, sb_viol=False):
    if h["flags"]:
        return "hw-unstable"
    word = h["word"]
    h_undef = h["sig"] == 4 and h["pc"] == INSN_VA
    t_undef = t["sig"] == 4 and t["pc"] == INSN_VA
    if (word & 0xFFF00000) == 0xD5300000:  # MRS
        key = (2 + ((word >> 19) & 1), (word >> 16) & 7, (word >> 12) & 15, (word >> 8) & 15, (word >> 5) & 7)
        if key in ENV_SYSREGS or (key[0] == 3 and key[1] == 0 and key[2] == 0):  # ID space (Linux emulates)
            return "env-sysreg"
        if t_undef and not h_undef and key in FEATURE_SYSREGS:
            return "feature-undef"
    if (word & 0xFFF00000) == 0xD5100000:  # MSR (register)
        key = (2 + ((word >> 19) & 1), (word >> 16) & 7, (word >> 12) & 15, (word >> 8) & 15, (word >> 5) & 7)
        if t_undef and not h_undef and key in FEATURE_SYSREGS:
            return "feature-undef"
    # Post-ARMv8.0 EL0 SYS sub-encodings inside SYS_CR_systeminstrs:
    # FEAT_MTE tag cache ops (DC GVA/GZVA/CGVAC/CGDVAC/CGVAP/CGDVAP/CGVADP/CGDVADP)
    # and FEAT_DPB / FEAT_DPB2 persistent cache ops (DC CVAP / DC CVADP).
    if ((word & 0xFFFF_FFE0) in (
            0xD50B_7460, 0xD50B_7480, 0xD50B_7A60, 0xD50B_7AA0,
            0xD50B_7C20, 0xD50B_7C60, 0xD50B_7CA0,
            0xD50B_7D20, 0xD50B_7D60, 0xD50B_7DA0)
            and t_undef and not h_undef):
        return "feature-undef"
    # CTR_EL0.DIC=1 (IC IVAU) on hardware vs DIC=0 on tinyarm (so guest JITs
    # emit IC IVAU for code-cache coherency), and CTR_EL0.IDC=1 (DC CVAU) on
    # tinyarm vs IDC=0 on older hardware (e.g. Neoverse-V1 / AmpereOne):
    # cache-geometry NOP vs translation fault on unmapped Xt.
    if ((word & 0xFFFF_FFE0) == 0xD50B_7520
            and h["sig"] == 4 and h["pc"] == INSN_VA + 4
            and t["sig"] == 11 and t["pc"] == INSN_VA
            and not diff_fields(h, t)):
        return "env-sysreg"
    if ((word & 0xFFFF_FFE0) == 0xD50B_7B20
            and t["sig"] == 4 and t["pc"] == INSN_VA + 4
            and h["sig"] == 11 and h["pc"] == INSN_VA
            and not diff_fields(h, t)):
        return "env-sysreg"
    if verdict.startswith("UNPREDICTABLE"):
        return "unpredictable"
    if group == 1 or sb_viol:
        return "sb-violation"
    if verdict.startswith("FEATURE"):
        # Hint-space encodings of later features (PAC, BTI) are NOPs in ARMv8.0.
        if enc_name and enc_name.endswith("_hints") and t["sig"] == 4 and t["pc"] == INSN_VA + 4:
            return "hint-nop"
        if t_undef:
            return "feature-undef"
        # An extension tinyarm implements: compare like any other word.
    elif verdict == "UNALLOCATED":
        if h_undef and not t_undef:
            return "unalloc-exec"
        if t_undef and not h_undef:
            return "hw-unalloc-exec"
    elif verdict in ("UNDEFINED", "TRAP"):
        if not t_undef:
            return "spec-undef-exec"
        if not h_undef:
            return "feature-undef"  # UNDEFINED in ARMv8.0, an extension on the hardware
    elif h_undef != t_undef:
        if t_undef:
            return "missing"
        if mnemonic in SYSTEM_MNEMONICS:
            return "sysreg-access"
        return "hw-undef"
    if (t["sig"] == 7 and (t["esr"] >> 26) in (0x24, 0x25) and (t["esr"] & 0x3F) == 0x21
            and enc_name and any(k in enc_name for k in ALIGNED_ACCESS)):
        return "lse2-alignment"
    if h["sig"] != t["sig"]:
        return "signal"
    if h["pc"] != t["pc"]:
        return "pc"
    if h["sig"] in (7, 11) and (h["addr"] != t["addr"] or h["code"] != t["code"]):
        return "fault"
    kinds = [d[0] for d in diff_fields(h, t)]
    if not kinds:
        if h["esr"] and t["esr"] and esr_class(h["esr"]) != esr_class(t["esr"]):
            return "esr"
        return None
    if all(k == "fpsr" for k in kinds):
        return "fpsr-only"
    for k in ("gpr", "sp", "nzcv", "vreg", "fpcr", "tpidr", "memory"):
        if k in kinds:
            return k
    return "other"


def fmt(v):
    if isinstance(v, tuple):
        return "[" + ",".join(f"0x{a:x}" for a in v) + "]"
    return f"0x{v:x}"


def summary(r):
    return {"sig": SIGNAMES.get(r["sig"], r["sig"]), "pc": f"0x{r['pc']:x}", "addr": f"0x{r['addr']:x}",
            "code": r["code"], "esr": f"0x{r['esr']:x}"}


# Worker state (set by init_worker).
G = {}


def init_worker(args):
    G["args"] = args
    all_encs = json.load(open(args.encodings))
    G["encs"] = [e for e in all_encs if e["instr_class"] in A64_CLASSES]
    G["decoder"] = Decoder(G["encs"])
    G["ext_encs"] = [e for e in all_encs if e["instr_class"] not in A64_CLASSES]
    G["ext_decoder"] = Decoder(G["ext_encs"])
    meta = json.load(open(args.cases + ".meta.json"))
    G["states"] = meta["states"]
    G["groups"] = {int(k): v for k, v in meta["groups"].items()}
    G["verdicts"] = {}

    def open_map(path):
        f = open(path, "rb")
        return mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ)

    with open(args.cases, "rb") as f:
        head = f.read(16)
        nstates, ncases = struct.unpack_from("<II", head, 8)
        f.seek(16 + nstates * 784)
        G["streams"] = head[:8] == b"ISADIFF2"
        if G["streams"]:
            # Version 2: (word, state, nwords, offset) per case, then the pool,
            # read from a shared mapping (unpacking it would cost every
            # worker gigabytes for large sweeps).
            cases_at = 16 + nstates * 784
            G["file"] = open_map(args.cases)
            G["cases"] = memoryview(G["file"])[cases_at:cases_at + ncases * 12]
            G["pool_at"] = cases_at + ncases * 12 + 4
        else:
            G["cases"] = f.read(ncases * 8)
    G["hw"] = open_map(args.hw)
    G["emu"] = [open_map(p) for p in args.emu]


def verdict_of(word):
    cache = G["verdicts"]
    if word in cache:
        return cache[word]
    idx = G["decoder"].decode(word)
    if idx is None:
        ext_idx = G["ext_decoder"].decode(word)
        if ext_idx is not None:
            res = (-1 - ext_idx, "FEATURE:" + G["ext_encs"][ext_idx]["feature"])
        else:
            res = (None, "UNALLOCATED")
    else:
        e = G["encs"][idx]
        if e["feature"] not in IMPLEMENTED_FEATURES:
            res = (idx, "FEATURE:" + e["feature"])
        else:
            res = (idx, asl.evaluate(e["decode"], asl.word_fields(e, word)) or "UNKNOWN")
    cache[word] = res
    return res


def stream_words(i):
    _, _, n, offset = struct.unpack_from("<IHHI", G["cases"], i * 12)
    return struct.unpack_from(f"<{n}I", G["file"], G["pool_at"] + offset * 4)


def is_store(w):
    """An ordinary (non-exclusive) store: STR/STUR/STTR, STP/STNP, ST1-4."""
    if (w & 0x0A00_0000) != 0x0800_0000:
        return False
    if (w & 0x3F00_0000) == 0x0800_0000:  # exclusives / ordered: STLR only
        return (w >> 23) & 1 == 1 and (w >> 22) & 1 == 0
    if (w & 0x3A00_0000) == 0x2800_0000:  # pairs
        return (w >> 22) & 1 == 0
    if (w & 0x3B00_0000) in (0x3800_0000, 0x3900_0000):  # single register
        opc = (w >> 22) & 3
        return opc == 0 or ((w >> 26) & 1 == 1 and opc == 2)  # STR Q is opc 10
    if (w & 0xBF00_0000) in (0x0C00_0000, 0x0D00_0000):  # SIMD structures
        return (w >> 22) & 1 == 0
    return False


def monitor_sensitive(words):
    """A load-exclusive, an ordinary store, then a store-exclusive: whether
    the store clears the monitor is IMPLEMENTATION DEFINED (hardware clears
    it when it hits the marked granule, tinyarm does not); likewise a
    store-exclusive to another address."""
    state = 0
    base = None
    for w in words:
        exclusive = (w & 0x3F00_0000) == 0x0800_0000 and (w >> 23) & 1 == 0
        if exclusive and (w >> 22) & 1:
            state, base = 1, (w >> 5) & 0x1F
        elif state == 1 and is_store(w):
            state = 2
        elif state >= 1 and exclusive and (state == 2 or (w >> 5) & 0x1F != base):
            # Also a store-exclusive through another base register: an
            # address other than the load-exclusive's (CONSTRAINED
            # UNPREDICTABLE within the granule).
            return True
    return False


def classify_stream(h, t, words):
    """Categories for instruction streams; the spec verdict does not apply
    (every word is one the decode accepts)."""
    if h["flags"]:
        return "hw-unstable", None
    # The instruction at which tinyarm stopped, when inside the stream.
    stop = (t["pc"] - INSN_VA) // 4 if INSN_VA <= t["pc"] < INSN_VA + 4 * len(words) else None
    at = words[stop] if stop is not None else None
    idx = G["decoder"].decode(at) if at is not None else None
    name = G["encs"][idx]["name"] if idx is not None else None
    if (t["sig"] == 7 and (t["esr"] >> 26) in (0x24, 0x25) and (t["esr"] & 0x3F) == 0x21
            and name and any(k in name for k in ALIGNED_ACCESS)):
        return "lse2-alignment", name
    # CTR_EL0.DIC=1 (IC IVAU) on hardware skips translation and executes past
    # the IC IVAU, whereas tinyarm (DIC=0) faults on unmapped Xt.
    if at is not None and (at & 0xFFFF_FFE0) == 0xD50B_7520 and t["sig"] == 11 and h["pc"] > t["pc"]:
        return "env-sysreg", name
    # A store-exclusive whose status differs: the local monitor's response to
    # an ordinary store into the marked granule is IMPLEMENTATION DEFINED
    # (hardware clears it, tinyarm keeps it).
    if monitor_sensitive(words[:stop + 1] if stop is not None else words):
        return "monitor-impdef", name
    if h["sig"] != t["sig"]:
        return "signal", name
    if h["pc"] != t["pc"]:
        return "pc", name
    if h["sig"] in (7, 11) and (h["addr"] != t["addr"] or h["code"] != t["code"]):
        return "fault", name
    kinds = [d[0] for d in diff_fields(h, t)]
    if not kinds:
        if h["esr"] and t["esr"] and esr_class(h["esr"]) != esr_class(t["esr"]):
            return "esr", name
        return None, None
    if all(k == "fpsr" for k in kinds):
        return "fpsr-only", name
    for k in ("gpr", "sp", "nzcv", "vreg", "fpcr", "tpidr", "memory"):
        if k in kinds:
            return k, name
    return "other", name


def work_streams(span):
    start, end = span
    args = G["args"]
    hw, emu = G["hw"], G["emu"]
    per = {}
    divergence = {}
    totals = collections.Counter()
    for i in range(start, end):
        off = i * REC_SIZE
        hb = hw[off:off + REC_SIZE]
        tb = emu[0][off:off + REC_SIZE]
        totals["cases"] += 1
        words = stream_words(i)
        hexwords = [f"0x{w:08x}" for w in words]
        for k in range(1, len(emu)):
            ob = emu[k][off:off + REC_SIZE]
            if ob != tb and len(divergence) < 2000:
                a, b = parse(emu[0], i), parse(emu[k], i)
                divergence[(k, i)] = {"word": hexwords[0], "words": hexwords, "case": i, "engine": args.emu[k],
                                      "state": G["states"][a["state"]], "first": summary(a), "other": summary(b),
                                      "diffs": [f"{n}: {fmt(x)} vs {fmt(y)}" for _, n, x, y in diff_fields(a, b)][:6]}
        if hb == tb:
            continue
        h, t = parse(hw, i), parse(emu[0], i)
        cat, name = classify_stream(h, t, words)
        if cat is None:
            continue
        totals[cat] += 1
        slot = per.setdefault((name or "(stream)", cat), [0, []])
        slot[0] += 1
        if len(slot[1]) < args.rows:
            slot[1].append({
                "word": hexwords[0], "words": hexwords, "case": i, "state": G["states"][h["state"]], "verdict": "stream",
                "hw": summary(h), "tinyarm": summary(t),
                "diffs": [f"{n}: hw={fmt(a)} tinyarm={fmt(b)}" for _, n, a, b in diff_fields(h, t)][:8],
            })
    return per, divergence, totals


def work(span):
    if G["streams"]:
        return work_streams(span)
    start, end = span
    args = G["args"]
    hw, emu = G["hw"], G["emu"]
    encs = G["encs"]
    per = {}  # (enc name, category) -> [count, examples]
    divergence = {}
    totals = collections.Counter()
    verdict_counts = collections.Counter()
    for i in range(start, end):
        off = i * REC_SIZE
        hb = hw[off:off + REC_SIZE]
        tb = emu[0][off:off + REC_SIZE]
        word = struct.unpack_from("<I", G["cases"], i * 8)[0]
        totals["cases"] += 1
        for k in range(1, len(emu)):
            ob = emu[k][off:off + REC_SIZE]
            if ob != tb:
                key = (k, word)
                if key not in divergence:
                    a, b = parse(emu[0], i), parse(emu[k], i)
                    divergence[key] = {"word": f"0x{word:08x}", "engine": args.emu[k], "state": G["states"][a["state"]],
                                       "first": summary(a), "other": summary(b),
                                       "diffs": [f"{n}: {fmt(x)} vs {fmt(y)}" for _, n, x, y in diff_fields(a, b)][:6]}
        if hb == tb:
            continue
        idx, verdict = verdict_of(word)
        h, t = parse(hw, i), parse(emu[0], i)
        is_ext = idx is not None and idx < 0
        enc = G["ext_encs"][-1 - idx] if is_ext else (encs[idx] if idx is not None else None)
        sb_viol = enc is not None and not is_ext and (word & enc["sb_mask"]) != enc["sb_value"]
        cat = classify(h, t, verdict, G["groups"].get(word, 3), enc["mnemonic"] if enc else None, enc["name"] if enc else None, sb_viol)
        if cat is None:
            continue
        totals[cat] += 1
        if enc:
            name = enc["name"]
        else:
            near = G["decoder"].nearest(word)
            name = "(unallocated near " + (encs[near]["name"] if near is not None else "?") + ")"
        slot = per.setdefault((name, cat), [0, []])
        slot[0] += 1
        if len(slot[1]) < args.rows:
            slot[1].append({
                "word": f"0x{word:08x}", "state": G["states"][h["state"]], "verdict": verdict,
                "hw": summary(h), "tinyarm": summary(t),
                "diffs": [f"{n}: hw={fmt(a)} tinyarm={fmt(b)}" for _, n, a, b in diff_fields(h, t)][:8],
            })
    return per, divergence, totals


def disassemble(words, objdump):
    words = sorted(set(words))
    if not words:
        return {}
    with tempfile.NamedTemporaryFile(suffix=".bin", delete=False) as f:
        for w in words:
            f.write(struct.pack("<I", w))
        path = f.name
    try:
        out = subprocess.run([objdump, "-D", "-b", "binary", "-m", "aarch64", path], capture_output=True, text=True,
                             check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return {}
    finally:
        os.unlink(path)
    res = {}
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and parts[0].strip().endswith(":"):
            try:
                off = int(parts[0].strip()[:-1], 16)
            except ValueError:
                continue
            if off % 4 == 0 and off // 4 < len(words):
                res[words[off // 4]] = " ".join(p.strip() for p in parts[2:]).strip()
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("encodings")
    ap.add_argument("cases")
    ap.add_argument("hw")
    ap.add_argument("rest", nargs="+", help="emulator result files, then the output directory")
    ap.add_argument("--jobs", type=int, default=os.cpu_count())
    ap.add_argument("--rows", type=int, default=40, help="example cases kept per encoding and category")
    ap.add_argument("--objdump", default="objdump")
    args = ap.parse_args()
    args.emu, args.out = args.rest[:-1], args.rest[-1]
    if not args.emu:
        ap.error("need at least one emulator result file")

    ncases = os.path.getsize(args.hw) // REC_SIZE
    for p in args.emu:
        assert os.path.getsize(p) == ncases * REC_SIZE, p
    chunk = max(1, ncases // (args.jobs * 8) + 1)
    spans = [(s, min(s + chunk, ncases)) for s in range(0, ncases, chunk)]
    per, divergence, totals = {}, {}, collections.Counter()
    with multiprocessing.Pool(args.jobs, initializer=init_worker, initargs=(args,)) as pool:
        for p, d, t in pool.imap_unordered(work, spans):
            for key, (n, ex) in p.items():
                slot = per.setdefault(key, [0, []])
                slot[0] += n
                slot[1].extend(ex[:max(0, args.rows - len(slot[1]))])
            for key, v in d.items():
                divergence.setdefault(key, v)
            totals.update(t)

    encs = {e["name"]: e for e in json.load(open(args.encodings))}
    words = [int(x["word"], 16) for _, ex in per.values() for x in ex[:8]]
    words += [int(w, 16) for _, ex in per.values() for x in ex[:8] for w in x.get("words", [])]
    words += [int(w, 16) for v in list(divergence.values())[:200] for w in v.get("words", [])]
    words += [int(v["word"], 16) for v in list(divergence.values())[:2000]]
    dis = disassemble(words, args.objdump)

    os.makedirs(args.out, exist_ok=True)
    by_enc = collections.defaultdict(dict)
    for (name, cat), (n, ex) in per.items():
        for x in ex:
            x["asm"] = dis.get(int(x["word"], 16), "")
            if "words" in x:
                x["stream"] = [f"{w} {dis.get(int(w, 16), '')}" for w in x["words"]]
        by_enc[name][cat] = {"count": n, "examples": ex}
    report = []
    for name, cats in by_enc.items():
        e = encs.get(name)
        report.append({
            "encoding": name, "mnemonic": e["mnemonic"] if e else None, "feature": e["feature"] if e else None,
            "file": e["file"] if e else None, "inconsistent": sum(c["count"] for c in cats.values()),
            "categories": cats,
        })
    report.sort(key=lambda r: -r["inconsistent"])
    for v in divergence.values():
        v["asm"] = dis.get(int(v["word"], 16), "")
        if "words" in v:
            v["stream"] = [f"{w} {dis.get(int(w, 16), '')}" for w in v["words"]]
    cat_totals = {k: v for k, v in totals.items() if k != "cases"}
    with open(os.path.join(args.out, "report.json"), "w") as f:
        json.dump({"cases": totals["cases"], "categories": cat_totals, "encodings": report,
                   "engine_divergence": list(divergence.values())}, f, indent=1)

    with open(os.path.join(args.out, "cases.tsv"), "w") as f:
        f.write("encoding\tcategory\tword\tasm\tstate\tverdict\thw\ttinyarm\tdiffs\n")
        for r in report:
            for cat, c in r["categories"].items():
                for x in c["examples"]:
                    f.write(f"{r['encoding']}\t{cat}\t{x['word']}\t{x['asm']}\t{x['state']}\t{x['verdict']}\t"
                            f"{x['hw']['sig']}@{x['hw']['pc']}\t{x['tinyarm']}\t{'; '.join(x['diffs'])}\n")

    real = [r for r in report if set(r["categories"]) - ALLOWED]
    with open(os.path.join(args.out, "report.md"), "w") as f:
        f.write(f"# isa-diff: hardware vs tinyarm\n\n{totals['cases']} cases\n\n| category | cases | encodings |\n|---|---|---|\n")
        enc_count = collections.Counter(cat for r in report for cat in r["categories"])
        for cat, n in sorted(cat_totals.items(), key=lambda kv: -kv[1]):
            f.write(f"| {cat} | {n} | {enc_count[cat]} |\n")
        f.write(f"\nEngine divergences (words): {len(divergence)}\n")
        f.write(f"\n## Encodings with unexpected inconsistencies ({len(real)})\n\n")
        f.write("| encoding | feature | category | cases | example |\n|---|---|---|---|---|\n")
        for r in real:
            for cat, c in sorted(r["categories"].items(), key=lambda kv: -kv[1]["count"]):
                if cat in ALLOWED:
                    continue
                x = c["examples"][0]
                f.write(f"| {r['encoding']} | {r['feature']} | {cat} | {c['count']} | `{x['word']}` {x['asm']} "
                        f"({x['state']}, spec {x['verdict']}): hw {x['hw']['sig']}@{x['hw']['pc'][-3:]}, "
                        f"tinyarm {x['tinyarm']['sig']}@{x['tinyarm']['pc'][-3:]}; {'; '.join(x['diffs'][:2])} |\n")
    print(f"{totals['cases']} cases; " + ", ".join(f"{c}: {n}" for c, n in sorted(cat_totals.items(), key=lambda kv: -kv[1])),
          file=sys.stderr)
    print(f"{len(real)} encodings with unexpected inconsistencies, {len(divergence)} engine divergences -> {args.out}",
          file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
