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
| `gen.py` | The paper's test-case generator (section 3.3). Each field gets an initial mutation set from its type: register indices 0/1/2/30/31 plus a random one, immediate min/max/neighbours/sign patterns plus random values, and every value of small fields. The set is then extended with the constants the pseudocode compares the field against. The result is a sampled Cartesian product per encoding. The generator also flips should-be bits and adds uniformly random words for unallocated space plus explicit words (`privileged.txt`). Every word runs from 5 machine states: pointers into data, edge values, random values with a misaligned SP, `FPCR` set to DN\|FZ\|RP, and `FPCR` set to RZ\|AHP. |
| `asl.py` | Concrete evaluator for the decode ASL. The paper solves these constraints symbolically to *generate* inputs. Our words are concrete, so we *run* the decode on each word, as an ARMv8.0 CPU at EL0 with every `Have*()` returning false. The result is the specification's verdict for that word: `OK`, `UNDEFINED`, `UNPREDICTABLE:<kind>` (CONSTRAINED UNPREDICTABLE), `NOP`, `TRAP` or `SEE`. It decides 100% of the ARMv8.0 encodings sampled. |
| `hwrun.c` | Hardware runner for AArch64 Linux. A case starts from a UDF trap whose handler rewrites the signal frame with the full state (x0-x30, sp, pc, NZCV, v0-v31, FPCR, TPIDR_EL0) and returns into the tested word. That word sits at a fixed VA in an RX page filled with `udf #0`. The run ends at the next signal, whose frame (registers, FPSIMD, ESR) becomes the result. A seccomp filter keyed on the instruction pointer turns `SVC`s from the code page into `SIGSYS`, so tested syscalls never reach the kernel. Workers are forked processes, one per CPU. With `--twice` every case runs twice to flag nondeterminism. Throughput is about 1.8M cases/s on the 96-core AmpereOne. |
| `../../src/tinyarm/isa_diff_runner.zig` | tinyarm runner (`zig build isa-diff`). It uses the same VA layout with the MMU on (4K/48-bit tables, Linux-like TCR/SCTLR, TBI0) and runs at EL0. VBAR points at a page of `b .`, so exceptions are really taken. ESR/FAR/ELR are mapped to the signal Linux would deliver. `--engine reference\|interpreter\|threaded` selects the engine. |
| `compare.py` | Compares records, puts each mismatch into a category (see its docstring), and attaches the spec verdict, the disassembly (`objdump`) and examples. It also reports where tinyarm's engines diverge from each other. Writes `report.md`, `report.json` and `cases.tsv`. |
| `streams.py` | Instruction streams (case file version 2): 2-48 words each from the implemented encodings, with register fields constrained so that loads and stores hit the data region and forward branches stay inside the stream. They check values, flags and FPCR flowing between instructions, the exclusive monitor, and tinyarm's block engines, which the runner then drives a block at a time. |
| `minimize.py` | Shrinks every inconsistent stream, by batches of single-instruction removals rerun on both sides, to the instructions that still differ. |
| `run.sh` | Runs everything: `tools/isa-diff/run.sh <ISA_A64_xml dir> <ssh host or "local"> [gen.py options]`, or `... --streams [streams.py options]` for streams (then minimized) |

The XML is Arm's *A64 ISA XML*, for example
`https://developer.arm.com/-/media/developer/products/architecture/armv9-a-architecture/2023-03/ISA_A64_xml_A_profile-2023-03.tar.gz`.

## Categories that are not tinyarm bugs

- `feature-undef`: the hardware (an AmpereOne, roughly ARMv8.6) implements a later feature. tinyarm reports ARMv8.0 (`ID_AA64ISAR*` = 0) and correctly UNDEFs.
- `unpredictable`, `sb-violation`: CONSTRAINED UNPREDICTABLE. The spec allows either behaviour.
- `fpsr-only`: tinyarm does not model the cumulative FPSR exception flags. This is a known limitation.
- `env-sysreg`, `hw-unstable`: counter frequency, cache geometry, RNDR and the ID registers Linux emulates.
- `lse2-alignment`: FEAT_LSE2 hardware relaxes the alignment of exclusives and acquire/release accesses and orders the check after translation; ARMv8.0 requires the fault.
- `hint-nop`: later features' hint-space encodings (PAC, BTI), which ARMv8.0 executes as NOPs.
- `esr`: same signal and address, different syndrome details.

Everything else is a difference that tinyarm should not have. See
`FINDINGS.md` for the first sweep.

## Known gaps

- Execution results are compared with the hardware, instruction by instruction (gen.py) and across streams (streams.py); the specification side only evaluates the decode pseudocode, not the execute part (so for behaviour the hardware does not have, such as ARMv8.0 alignment rules where it implements FEAT_LSE2, the spec is not an executable oracle).
- Streams use only forward branches, no BR/BLR/RET or system instructions beyond NZCV/FPCR/FPSR/TPIDR_EL0 accesses, barriers, hints and DC ZVA, and do not read FPSR or FPCR back. Constraint values are extracted with regexes instead of being solved, which could later be replaced by symbolic execution over `asl.py`'s AST.
- The hardware is newer than ARMv8.0. Where a later feature changes the behaviour of an ARMv8.0 encoding, the difference shows up as a mismatch, for example `AUTIASP` faulting under FEAT_FPAC.
