# isa-diff: differential testing of tinyarm against hardware and the Arm spec

This applies the approach of *"Detecting Inconsistent Instructions between
Emulators and Real Devices"* (arXiv 2105.14273) to tinyarm's AArch64 (A64)
CPU. Test cases come from Arm's machine-readable A64 specification. Each case
runs on a real AArch64 CPU and on tinyarm from the same full machine state,
and every difference is attributed to an encoding and a cause.

```
Arm A64 XML ──spec.py──> encodings.json ──gen.py──> cases.bin ─┬─ hwrun (AArch64 Linux, real CPU) ─> hw.results
                              │                                └─ isa-diff-runner (tinyarm, 3 engines) ─> *.results
                              └───────── asl.py (decode pseudocode, ARMv8.0) ──> compare.py ─> report/
```

## Pieces

| file | role |
|---|---|
| `spec.py` | Parses the A64 XML. For each encoding it records the fixed and variable bits, should-be bits, `!=` constraints, the architecture feature that introduces it, and the decode and execute pseudocode. |
| `gen.py` | The paper's test-case generator (section 3.3). Each field gets an initial mutation set from its type: register indices 0/1/2/30/31 plus a random one, immediate min/max/neighbours/sign patterns plus random values, and every value of small fields. The set is then extended with the constants the pseudocode compares the field against, plus explicit register-aliasing tuples (`Rd==Rn`, `Rt==Rt2`, `Rs==Rt`, `Rn==31`) and Hamming-1 fixed-bit boundary mutations (`--neighbors N`). The generator also flips should-be bits and adds uniformly random words for unallocated space plus explicit words (`privileged.txt`). Every word runs from 6 machine states: pointers into data, edge values, random values with a misaligned SP, `FPCR` set to DN\|FZ\|RP, `FPCR` set to RZ\|AHP, and `rm-tbi` (`FPCR` RM\|DN, TBI0-tagged pointers, and 4 KiB page-crossing pointers). |
| `asl.py` | Concrete evaluator for the decode ASL. The paper solves these constraints symbolically to *generate* inputs. Our words are concrete, so we *run* the decode on each word, as an ARMv8.0 CPU at EL0 with every `Have*()` returning false. The result is the specification's verdict for that word: `OK`, `UNDEFINED`, `UNPREDICTABLE:<kind>` (CONSTRAINED UNPREDICTABLE), `NOP`, `TRAP` or `SEE`. It decides 100% of the ARMv8.0 encodings sampled. |
| `hwrun.c` | Hardware runner for AArch64 Linux. A case starts from a UDF trap whose handler rewrites the signal frame with the full state (x0-x30, sp, pc, NZCV, v0-v31, FPCR, TPIDR_EL0) and returns into the tested word. That word sits at a fixed VA in an RX page filled with `udf #0`. The run ends at the next signal, whose frame (registers, FPSIMD, ESR) becomes the result. A seccomp filter keyed on the instruction pointer turns `SVC`s from the code page into `SIGSYS`, so tested syscalls never reach the kernel. Workers are forked processes, one per CPU. With `--twice` every case runs twice to flag nondeterminism. Throughput is about 1.8M cases/s on the 96-core AmpereOne. |
| `src/tinyarm/isa_diff_runner.zig` | tinyarm runner (`zig build isa-diff`). It uses the same VA layout with the MMU on (4K/48-bit tables, Linux-like TCR/SCTLR, TBI0) and runs at EL0. VBAR points at a page of `b .` (or `wfi` for `fast`/`aot_fast`), so exceptions are really taken. ESR/FAR/ELR are mapped to the signal Linux would deliver. `--engine reference\|interpreter\|threaded\|aot\|fast\|aot_fast` selects either non-passthrough engines (`reference`, `interpreter`, `threaded`, `aot`) or ARM64-on-ARM64 passthrough (`fast`, `aot_fast`). Each worker keeps one decoded-block cache (and one `FastEngine`) across cases and rewrites the code page from the host, attaching the cache with `Cpu.useDecodedCache`. |
| `compare.py` | Compares records, puts each mismatch into a category (see its docstring), and attaches the spec verdict, the disassembly (`objdump`) and examples. It also reports where tinyarm's engines diverge from each other. Writes `report.md`, `report.json` and `cases.tsv`. |
| `streams.py` | Instruction streams (case file version 2): 2-48 words each from the implemented encodings, with register fields constrained so that loads and stores hit the data region (including 4 KiB page-crossing pointers) and forward branches stay inside the stream. Also injects structured idioms for macro-op fusion (`SUBS/ANDS + B.cond`, including mid-pair branch targets, and `ADRP + ADD/LDR`), 16-entry RAS (`BL + B + RET`), forward indirect jumps (`ADR + BR`), `PRFM` (immediate/unscaled/register), and `DC CVAC`/`IC IVAU`. They check values, flags and FPCR flowing between instructions, the exclusive monitor, and tinyarm's block and fast engines. |
| `loops.py` | Streams with loops, functions called with BL and through a register, computed branches and system calls that return (case file version 3), for what compiled regions keep across blocks and hand to each other. They compare TinyARM's engines with each other, not with hardware. |
| `web.mjs` | Runs a case file on the browser build in node (`zig build isa-diff-web -Dwasm-jit=true`), on the WebAssembly JIT and on the interpreter, and compares the two. `--user-agent` selects the code for Safari or Firefox, `--without-fma` the code for browsers without relaxed SIMD. |
| `aot.py` | AOT regions from streams (`--aot`): the first N distinct streams of a stream case file become EL0 regions (`-Daot-blocks`), and a new case file runs each from K states. The runner built with them and `--engine aot` executes those streams as compiled region code, the production fast path that the other engines do not reach. |
| `minimize.py` | Shrinks every inconsistent stream, by batches of single-instruction removals rerun on both sides, to the instructions that still differ. |
| `run.sh` | Runs everything: `tools/isa-diff/run.sh <spec tarball or dir> <ssh host or "local"> [gen.py options]`, `... --streams [streams.py options]` for streams (then minimized), or `... --aot [streams.py options]` for AOT regions. The host part runs under `nohup` and is polled, so a dropped ssh connection does not lose a run. |

## Specification

The XML is Arm's *A64 ISA XML*, release 2023-03, stored in Git LFS as
`docs/isa-diff/spec/ISA_A64_xml_A_profile-2023-03.tar.gz` (the unmodified
download, sha256
`4be65585693d1bf1f1765bcc1a2493ce5df99718cc33d6e98fc3e83f76019bfd`, from
`https://developer.arm.com/-/media/developer/products/architecture/armv9-a-architecture/2023-03/ISA_A64_xml_A_profile-2023-03.tar.gz`).
Run `git lfs pull` after cloning. `run.sh` takes the tarball and unpacks it
into `zig-out/isa-diff/spec`. Arm's notice in the archive restricts
reproduction, so it stays in LFS rather than in the repository history.

## Running

Needs an AArch64 Linux host with gcc and python3 (no numpy), ideally with
many cores: the hardware side runs about 2M cases/s on 96 cores; each
tinyarm engine is slower, and a full single-instruction sweep with the
comparison takes about 20 minutes there. Result files are 848 bytes per case (about 22 GB per
engine for the single-instruction sweep), so give the host room. The
sweeps of `results/2026-10-22-*` were:

```sh
spec=docs/isa-diff/spec/ISA_A64_xml_A_profile-2023-03.tar.gz
# single instructions: 1,837 encodings, 17.9M words, 25.6M cases
ISA_DIFF_DIR=isa-diff-single tools/isa-diff/run.sh $spec <host> --budget 8000 --feature-budget 300 --random 16000000 --seed 5
# streams: 12M streams, 138M instructions, then minimized
ISA_DIFF_DIR=isa-diff-streams tools/isa-diff/run.sh $spec <host> --streams --streams 12000000 --seed 59
# AOT: 4,000 streams compiled as regions, 12 states each (48k cases)
ISA_DIFF_DIR=isa-diff-aot AOT_STREAMS=4000 AOT_STATES=12 tools/isa-diff/run.sh $spec <host> --streams 40000 --seed 83
```

Use a new `--seed` for each sweep so it covers new words. The AOT build
compiles the regions as 8 shards (about 5 minutes for 4,000 streams on a
10-core Mac); it grows faster than linearly with the region count.

The browser build needs no other machine:

```sh
zig build isa-diff-web -Dwasm-jit=true
python3 -I tools/isa-diff/loops.py zig-out/isa-diff/encodings.json zig-out/isa-diff/loops.bin
node --experimental-wasm-branch-hinting tools/isa-diff/web.mjs zig-out/isa-diff/loops.bin
```

A new category in `report.md`, any engine divergence, or an encoding listed
under "unexpected inconsistencies" (other than those in `FINDINGS.md`)
means a regression.

## Categories that are not tinyarm bugs

- `feature-undef`: the hardware (an AmpereOne, roughly ARMv8.6) implements a later feature. tinyarm reports ARMv8.0 (`ID_AA64ISAR*` = 0) and correctly UNDEFs.
- `unpredictable`, `sb-violation`: CONSTRAINED UNPREDICTABLE. The spec allows either behaviour.
- `fpsr-only`: tinyarm does not model the cumulative FPSR exception flags. This is a known limitation.
- `env-sysreg`, `hw-unstable`: counter frequency, cache geometry, RNDR and the ID registers Linux emulates.
- `lse2-alignment`: FEAT_LSE2 hardware relaxes the alignment of exclusives and acquire/release accesses and orders the check after translation; ARMv8.0 requires the fault.
- `hint-nop`: later features' hint-space encodings (PAC, BTI), which ARMv8.0 executes as NOPs.
- `esr`: same signal and address, different syndrome details.

- `monitor-impdef` (streams): whether an ordinary store clears the exclusive monitor is IMPLEMENTATION DEFINED.

Everything else is a difference that tinyarm should not have. See
`FINDINGS.md` for the sweeps and what they found.

## Known gaps

- Execution results are compared with the hardware, instruction by instruction (gen.py) and across streams (streams.py); the specification side only evaluates the decode pseudocode, not the execute part (so for behaviour the hardware does not have, such as ARMv8.0 alignment rules where it implements FEAT_LSE2, the spec is not an executable oracle).
- The streams that run on hardware (streams.py) use only forward branches, no BR/BLR/RET or system instructions beyond NZCV/FPCR/FPSR/TPIDR_EL0 accesses, barriers, hints and DC ZVA, and do not read FPSR or FPCR back. Constraint values are extracted with regexes instead of being solved, which could later be replaced by symbolic execution over `asl.py`'s AST.
- AOT is covered through streams compiled as regions (`--aot`), not through the single-instruction cases, and only regions at EL0.
- The hardware is newer than ARMv8.0. Where a later feature changes the behaviour of an ARMv8.0 encoding, the difference shows up as a mismatch, for example `AUTIASP` faulting under FEAT_FPAC.
