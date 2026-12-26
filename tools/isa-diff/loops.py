#!/usr/bin/env python3
"""Generates streams with loops, calls and system calls (case file version 3).

The streams of streams.py only branch forward, so that a region compiled from
one runs through once. These have what a region keeps across blocks and hands to
the next one: registers and flags that live round a loop, loops in loops, exits
from the middle, functions called with BL and through a register, computed
branches, and SVC, after which the kernel of the test returns with ERET.

They compare TinyARM's engines with each other, not with hardware: on a real
CPU's Linux the system calls would not return. tools/isa-diff/web.mjs runs them
on the browser build.

Each stream is a list of parts (plain instructions, a branch around some, a
loop, a call, a computed branch). Loops count down from at most five in x19-x21,
which nothing else writes, so that they end; a stream that branches on random
flags may still go round for long, and then stops at the runner's limit at the
same instruction or is left out by it.

usage: loops.py <encodings.json> <out.bin> [--streams N] [--seed S] [--states K]
"""
import argparse
import json
import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen  # noqa: E402
import streams  # noqa: E402

COUNTERS = (19, 20, 21, 22)  # by depth; the last one is for loops in functions
WALKERS = (23, 28)           # pointers that loads and stores move on
TARGET, KERNEL, LINK = 16, 18, 30
MAX_WORDS = 250
SVC, RET, UDF = 0xd4000001, 0xd65f03c0, 0
NE, EQ, HI, CC, LT, GT = 1, 0, 8, 3, 11, 12


class Stream:
    """Words with labels: a branch is patched once its target is known."""

    def __init__(self):
        self.words, self.at, self.patches, self.functions = [], {}, [], []

    def emit(self, *words):
        self.words.extend(words)

    def label(self):
        self.at[len(self.at)] = None
        return len(self.at) - 1

    def place(self, label):
        self.at[label] = len(self.words)

    def branch(self, word, label, lo=5, width=19):
        self.patches.append((len(self.words), label, lo, width))
        self.words.append(word)

    def b(self, label, link=False):
        self.branch(0x94000000 if link else 0x14000000, label, 0, 26)

    def b_cond(self, cond, label):
        self.branch(0x54000000 | cond, label)

    def cbz(self, reg, label, nonzero=False, wide=True):
        self.branch((0xb4000000 if wide else 0x34000000) | nonzero << 24 | reg, label)

    def tbz(self, reg, bit, label, nonzero=False):
        self.branch(0x36000000 | nonzero << 24 | (bit >> 5) << 31 | (bit & 31) << 19 | reg, label, 5, 14)

    def adr(self, reg, label):
        self.branch(0x10000000 | reg, label)

    def finish(self):
        for i, label, lo, width in self.patches:
            self.words[i] |= (self.at[label] - i & (1 << width) - 1) << lo
        return self.words


def movz(rd, value):
    return 0xd2800000 | value << 5 | rd


def add_imm(rd, rn, value, sub=False, flags=False):
    return 0x91000000 | sub << 30 | flags << 29 | value << 10 | rn << 5 | rd


class Generator:
    def __init__(self, encodings, seed):
        self.rng = random.Random(seed)
        reserved = {*COUNTERS, *WALKERS, TARGET, TARGET + 1, KERNEL, LINK}
        streams.FREE = self.free = [r for r in range(31) if r not in streams.PROTECTED and r not in reserved]
        self.plain, self.memory = [], []
        for e in encodings:
            rng = random.Random(f"{seed}:{e['name']}")
            words = [w for w in (streams.make_word(e, rng) for _ in range(24)) if w is not None]
            # Exclusives: whether an interrupt or another core ends the monitor is up to the engine.
            words = [w for w in words if w & 0x3f000000 != 0x08000000]
            if words:
                kind = self.memory if streams.MEMORY.search(e["name"]) else self.plain
                kind.append((words, 3 if e["instr_class"] == "general" else 1))

    def draw(self, pool):
        return self.rng.choice(self.rng.choices(pool, [weight for _, weight in pool])[0][0])

    def reg(self):
        return self.rng.choice(self.free)

    def set_flags(self, s):
        rng, wide = self.rng, self.rng.getrandbits(1) << 31
        rn, rm, rd = self.reg(), self.reg(), rng.choice(self.free + [31])
        nzcv, cond = rng.randrange(16), rng.randrange(14)
        s.emit(rng.choice((
            wide | 0x71000000 | rng.randrange(4096) << 10 | rn << 5 | rd,  # SUBS imm
            wide | 0x31000000 | rng.randrange(4096) << 10 | rn << 5 | rd,  # ADDS imm
            wide | 0x6b000000 | rm << 16 | rn << 5 | rd,                   # SUBS
            wide | 0x2b000000 | rm << 16 | rn << 5 | rd,                   # ADDS
            wide | 0x6a000000 | rm << 16 | rn << 5 | rd,                   # ANDS
            wide | 0x3a000000 | rm << 16 | rn << 5 | rd,                   # ADCS
            wide | 0x72000000 | rng.randrange(31) << 10 | rn << 5 | rd,    # ANDS imm
            wide | 0x7a400800 | rm << 16 | cond << 12 | rn << 5 | nzcv,    # CCMP imm
            wide | 0x3a400000 | rm << 16 | cond << 12 | rn << 5 | nzcv,    # CCMN
        )))

    def use_flags(self, s):
        rng, wide = self.rng, self.rng.getrandbits(1) << 31
        rn, rm, rd, cond = self.reg(), self.reg(), self.reg(), rng.randrange(14)
        s.emit(rng.choice((
            wide | 0x1a800000 | rm << 16 | cond << 12 | rn << 5 | rd,      # CSEL
            wide | 0x5a800400 | rm << 16 | cond << 12 | rn << 5 | rd,      # CSNEG
            wide | 0x1a9f07e0 | cond << 12 | rd,                           # CSET
            wide | 0x1a000000 | rm << 16 | rn << 5 | rd,                   # ADC
            0xd53b4200 | rd,                                               # MRS NZCV
        )))

    def walk(self, s):
        """A load or store that moves its pointer on, over the end of the data at times."""
        rng = self.rng
        by = rng.choice((1, 2, 4, 8, 16, -1, -8, -16)) & 0x1ff
        base = by << 12 | rng.choice(WALKERS) << 5
        s.emit(rng.choice((0x38400400, 0x38000400, 0xf8400c00, 0xf8000400)) | base | self.reg())

    def simple(self, s):
        kind = self.rng.random()
        if kind < 0.36:
            s.emit(self.draw(self.plain))
        elif kind < 0.50:
            s.emit(self.draw(self.memory))
        elif kind < 0.72:
            self.set_flags(s)
        elif kind < 0.84:
            self.use_flags(s)
        elif kind < 0.93:
            self.walk(s)
        else:
            s.emit(SVC)

    def some(self, s, low, high):
        for _ in range(self.rng.randint(low, high)):
            self.simple(s)

    def leave(self, s, label):
        """A branch to `label`, taken or not."""
        rng = self.rng
        kind = rng.randrange(4)
        if kind < 2:
            if rng.random() < 0.6:
                self.set_flags(s)
            s.b_cond(rng.randrange(14), label)
        elif kind == 2:
            s.cbz(self.reg(), label, rng.random() < 0.5, rng.random() < 0.5)
        else:
            s.tbz(self.reg(), rng.randrange(64), label, rng.random() < 0.5)

    def loop(self, s, depth, function):
        rng = self.rng
        count = COUNTERS[-1] if function else COUNTERS[depth]
        head, out = s.label(), s.label()
        inside = 3 if function else depth + 1
        length = rng.randint(1, 4)
        kind = rng.randrange(6)
        s.emit(movz(count, rng.randint(1, 5 if depth == 0 else 3)))
        if kind == 0:  # tested at the top
            s.place(head)
            s.cbz(count, out)
            s.emit(add_imm(count, count, 1, sub=True))
            self.parts(s, inside, length, function, out)
            s.b(head)
        elif kind == 1:  # one or two blocks
            s.place(head)
            self.some(s, 1, 3)
            if rng.random() < 0.5:
                self.leave(s, out)
            s.emit(add_imm(count, count, 1, sub=True, flags=True))
            s.b_cond(NE, head)
        elif kind == 2:  # its head reads the flags of the round before
            self.set_flags(s)
            s.place(head)
            self.use_flags(s)
            self.parts(s, inside, length, function, out)
            s.emit(add_imm(count, count, 1, sub=True))
            self.set_flags(s)
            s.cbz(count, head, nonzero=True)
        elif kind == 5:  # the same in one block, with a store that the JIT looks up ahead of the loop
            at = rng.choice((0xb2402c00, 0xb27d2000, 0xb2400000))  # ORR with 0xfff, 0xff8 or 1
            s.emit(at | rng.choice(WALKERS) << 5 | TARGET)
            self.set_flags(s)
            s.place(head)
            self.use_flags(s)
            s.emit(rng.choice((0xf9000000, 0xb9000000, 0xf9400000)) | TARGET << 5 | self.reg())
            s.emit(add_imm(count, count, 1, sub=True))
            self.set_flags(s)
            s.cbz(count, head, nonzero=True)
        elif kind == 3:  # no flags at all in the loop, a system call behind it
            s.place(head)
            s.cbz(count, out)
            s.emit(add_imm(count, count, 1, sub=True), 0x8b000000 | self.reg() << 16 | self.reg() << 5 | self.reg())
            s.b(head)
            s.place(out)
            s.emit(SVC)
            return
        else:
            s.place(head)
            self.parts(s, inside, length, function, out)
            s.emit(add_imm(count, count, 1, sub=True, flags=True))
            s.b_cond(rng.choice((NE, GT)), head)
        s.place(out)

    def parts(self, s, depth, count, function=False, out=None):
        rng = self.rng
        for _ in range(count):
            kind = rng.random()
            if kind < 0.60:
                self.simple(s)
            elif kind < 0.76:
                over = s.label()
                self.leave(s, over)
                self.some(s, 1, 4)
                if rng.random() < 0.25:  # an else side
                    end = s.label()
                    s.b(end)
                    s.place(over)
                    self.some(s, 1, 3)
                    s.place(end)
                else:
                    s.place(over)
            elif kind < 0.90 and depth < 3:
                self.loop(s, depth, function)
            elif kind < 0.94 and not function:
                if not s.functions or rng.random() < 0.5:
                    s.functions.append(s.label())
                callee = rng.choice(s.functions)
                if rng.random() < 0.5:
                    s.b(callee, link=True)
                else:
                    s.adr(TARGET, callee)
                    s.emit(0xd63f0000 | TARGET << 5)
            elif kind < 0.97:
                either, other = s.label(), s.label()
                s.adr(TARGET, either)
                s.adr(TARGET + 1, other)
                s.emit(0x9a800000 | TARGET + 1 << 16 | rng.randrange(14) << 12 | TARGET << 5 | TARGET, 0xd61f0000 | TARGET << 5)
                s.place(either)
                self.some(s, 1, 2)
                s.place(other)
                self.some(s, 1, 2)
            elif out is not None:
                self.leave(s, out)
            else:
                self.simple(s)

    def stream(self):
        while True:
            s = Stream()
            self.parts(s, 0, self.rng.randint(3, 15))
            s.emit(UDF)
            for function in s.functions:
                s.place(function)
                self.parts(s, 2, self.rng.randint(1, 3), function=True)
                s.emit(RET)
            if len(s.words) <= MAX_WORDS:
                return s.finish()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("encodings")
    ap.add_argument("out")
    ap.add_argument("--streams", type=int, default=20_000)
    ap.add_argument("--states", type=int, default=3, help="states that each stream runs from")
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()
    encodings = [e for e in json.load(open(args.encodings))
                 if e["instr_class"] in streams.A64_CLASSES and e["feature"] in streams.FEATURES
                 and e["file"] not in streams.EXCLUDED_FILES and e["file"] not in streams.BRANCH_FILES]
    generator = Generator(encodings, args.seed)
    rng = generator.rng
    states = streams.make_states(rng)
    for _, (x, *_) in states:
        for r in WALKERS:
            x[r] = gen.DATA_MID + rng.randrange(-0x400, 0x400)
    cases, pool = [], []
    for _ in range(args.streams):
        words = generator.stream()
        for state in rng.sample(range(len(states)), args.states):
            cases.append((len(pool), len(words), state))
        pool.extend(words)
    with open(args.out, "wb") as f:
        f.write(b"ISADIFF3" + struct.pack("<II", len(states), len(cases)))
        for _, state in states:
            f.write(gen.pack_state(state))
        for offset, n, state in cases:
            f.write(struct.pack("<IHHI", pool[offset], state, n, offset))
        f.write(struct.pack(f"<I{len(pool)}I", len(pool), *pool))
    print(f"{len(cases)} cases of {args.streams} streams, {len(pool)} words", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
