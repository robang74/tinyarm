# isa-diff findings

## Sweep of 2026-10-22: master a0d65bf

The first sweep after the performance work (fast kinds, superinstructions,
the FP/SIMD fast path, page cache tags, preserve_none handlers, dense AOT
regions) and multi-core support. New seeds throughout, same AmpereOne-1a
hardware, A64 XML 2023-03. The commands are in README.md ("Running").

| sweep | cases | unexpected | engine divergences |
|---|---:|---:|---:|
| single instructions, seed 5 (1,837 encodings, 17.9M words) | 25,560,360 | 3 known, no new | 0 |
| streams, seed 59 (138M instructions) | 12,000,000 | 0 | 0 (1,470 before the runner fix below) |
| AOT: 4,000 streams compiled as EL0 regions, 12 states each, seed 83 | 48,000 | 0 | 0 |

Reports: `results/2026-10-22-master-a0d65bf/`, `results/2026-10-22-streams/`,
`results/2026-10-22-aot/`. The minimizer found no inconsistent stream on
either engine.

No instruction executes differently from the hardware beyond the expected
categories. The sweep found two defects, both fixed:

1. **AOT regions with a shift of XZR do not compile** (AOT build failure).
   In region code the decoded instruction is comptime-known, so for
   SBFM with Rn = 31 (`asr x2, xzr, #3`) the source folded to an untyped
   `comptime_int` 0 and `@bitCast` rejected it. Any region holding such an
   instruction broke the build. Fix: `execBitfieldShiftDecoded` types the
   source as `u64`. Regression test: an `asr x2, xzr, #3` region in the
   test build's AOT list (`aot_blocks_difftest.zig`) and
   "aarch64 AOT shift of XZR compiles and reads zero". This was the first
   sweep that ran AOT code at all (`--engine aot`, `aot.py`).
2. **The runner's decoded-block cache leaked between cases** (harness bug,
   not in the emulator). Since multi-core support (f2d9f78), a `Cpu` reads
   code-write epochs and code-page bits through its own pointers, which
   default to a process-wide fallback storage. The runner set only
   `decoded_cache`, so its per-case code-write bump went to storage the
   CPU no longer read, and a block decoded for an earlier case was reused
   when only its first word matched. Result: 1,470 streams where the
   interpreter or threaded engine stopped early or computed wrong values.
   Each one ran correctly on its own. Guest code is not affected:
   `initWithAllocator`, snapshot restore and `powerOnReset` set all
   three pointers. Fix: `Cpu.useDecodedCache`, used by the runner and the
   golden-test fixture (`aarch64_golden.zig`, which had the same latent
   gap). After the fix all three engines agree on all 12M streams.

Expected differences, unchanged from 2026-10-12:

- `feature-undef`, `lse2-alignment`, `unpredictable`, `sb-violation`,
  `fpsr-only`, `hint-nop`, `env-sysreg`, `hw-unstable` and `monitor-impdef`
  (see README.md).
- `missing`: three post-ARMv8.0 system registers or instructions the
  hardware has: `PMUSERENR_EL0` (PMU), `DC CVAP` and `S3_5_C4_C5_6` (DIT).
- `esr` (21 cases): `dc civac, xzr` faulting at address 0. Hardware reports
  ISS 0x145 (CM = 1, WnR = 1), tinyarm 0x005. Signal, address and pc
  match. This is the same CM bit as for IC IVAU before; tinyarm leaves CM
  and WnR clear for cache-maintenance aborts.

---

# Sweeps of 2026-10-12

## Status

Every defect below is fixed on branch `insn-diff`, each with regression
tests (unit tests in `aarch64_cpu.zig`, hardware-generated golden cases in
`aarch64_golden_cases.zig`, `aarch64_fp.zig` and `aarch64_unallocated.zig`
tests). A second sweep with a new seed and twice the budget (25.6M cases,
`gen.py --budget 8000 --feature-budget 300 --random 16000000 --seed 3`)
found one more defect (#9, fixed) and now reports no unexpected differences
other than three post-ARMv8.0 system features the hardware has; see
`results/2026-10-12-after-fixes/report.md`.

| # | defect | fix |
|---|---|---|
| 1 | EL0 can use EL1 system state, HVC/SMC power off the VM | `b1eee05` |
| 2 | FPCR rounding, FZ, DN, AHP ignored | `e1b27e5` (`aarch64_fp.zig`) |
| 3 | LDR (literal) to SIMD&FP writes a general register | `64d8379` |
| 4 | threaded engine reads past `regs` for XZR shifts | `0ebe541` |
| 5 | store-exclusive skips its checks | `7a0baea`, `76ba239` |
| 6 | no SP / exclusive / acquire-release alignment faults | `7a0baea`, `76ba239` |
| 7 | unallocated and UNDEFINED encodings execute (CAS/LSE: see below) | `7a0baea`, `a13fde0` |
| 8 | branch target tags, PC alignment, DC/IC by VA, ESR IL and level, DC ZVA FAR | `76ba239`, `6132814` |
| 9 | branch to `0xffff_ffff_ffff_ffff` crashes the host (threaded engine) | `14d82db` |

Remaining, expected differences in the second sweep: post-ARMv8.0 features
of the hardware (`feature-undef`, the FEAT_LSE2 alignment rules
`lse2-alignment`, DIT, DC CVAP, a PMU), CONSTRAINED UNPREDICTABLE encodings,
FPSR cumulative flags (not modelled), counter/ID register values, and the
cache-maintenance bit (CM) in the syndrome of an IC IVAU abort.

Corrections to the first sweep's write-up below: the single-structure
`LD1-4`/`ST1-4` `.h` "spec UNDEFINED" cases were a fault of `asl.py`
(fixed); tinyarm is right. Since the sweep, master gained full LSE atomics
(CAS/CASP included), CRC32, AES/PMULL, SHA1/SHA2/SHA512 and SHA3, all advertised in
`ID_AA64ISAR0_EL1`, and FJCVTZS (JSCVT, `ID_AA64ISAR1_EL1`); the CAS and LSE items of #7 are resolved by that work,
and the alignment rules of #6 apply to the atomics too.

## Execution sweeps: instruction streams and master at 49782ef

Single-instruction cases already compare every register, flag and the data
memory after execution; what they cannot see is behaviour across
instructions. `streams.py` runs streams of 2-48 instructions (values,
flags and FPCR flowing between them, the exclusive monitor, forward
branches, loads and stores through computed registers), and the tinyarm
runner drives its engines a whole block at a time, as for a guest.

| sweep | cases | unexpected | engine divergences |
|---|---:|---:|---:|
| streams, seed 11 | 4M (46M instructions) | 2 defects, fixed | 0 |
| streams, seed 23 | 12M (138M instructions) | 0 | 0 |
| single instructions, seed 3, master 49782ef (SHA512/SHA3, JSCVT, host crypto) | 25.6M | 2 defects, fixed | 0 |
| streams, seed 41, same master, with SHA512/SHA3/JSCVT | 12M (138M instructions) | 0 | 0 |

Defects found and fixed:

- **FPCR/FPSR kept every bit written.** Without AArch32, FP16 or FP traps,
  only AHP/DN/FZ/RMode and QC plus the cumulative flags exist; the rest are
  RES0 (streams).
- **Store-exclusives compared the exact address and size.** The monitor
  marks the 64-byte reservation granule tinyarm advertises in CTR_EL0.ERG;
  hardware, like tinyarm now, lets a store-exclusive anywhere in it pass
  (streams).
- **CAS/CASP with Rt2 != 11111 ran as CAS.** Those words are unallocated
  (single instructions, after the LSE work).
- **SHA three-register encodings with size != 00 ran as SHA1/SHA256.**
  The host-crypto path decoded `insn & 0xff208c00 == 0x5e000000` without
  the size field; those words are unallocated, many of them FP16 encodings
  (single instructions, master 49782ef).

Expected differences these sweeps keep reporting: `monitor-impdef` (a
load-exclusive, an ordinary store, then a store-exclusive, or a
store-exclusive through another base: hardware clears the monitor on such a
store, tinyarm does not, and the architecture leaves it IMPLEMENTATION
DEFINED), `lse2-alignment`, `fpsr-only`, and the hardware's DIT, DC CVAP
and PMU registers. Streams leave out WFI/WFE (whether an interrupt clears
the monitor meanwhile depends on the host), BR/BLR/RET, and reads of FPSR
and FPCR.

Results: `results/2026-10-12-streams/` (seed 41 streams) and
`results/2026-10-12-master-49782ef/` (single instructions).

## 9. Branch to 0xffff_ffff_ffff_ffff crashes the host (critical, found by the second sweep)

Block links mark an unset successor with pc `0xffff_ffff_ffff_ffff` and an
undefined block pointer. A guest branch to exactly that address (`br x0`
with x0 = -1, from user space too) matched the unset link, and the threaded
engine jumped through the garbage pointer: the tinyarm process crashed.

---

# First sweep

The sweep compared tinyarm at `1dd026b` (engines `reference`, `interpreter` and `threaded`) with an AmpereOne-1a host (96 cores, Linux 7.0) and with the A64 spec (2023-03 XML).

| | |
|---|---|
| Encodings | 1,833 non-SVE A64 encodings: 1,039 ARMv8.0 and 794 later-feature |
| Generation | `gen.py --budget 4000 --feature-budget 200 --random 4000000 --seed 2` |
| Words | 5.42M (1.30M spec-derived, 4.0M random, 677 with should-be bits flipped, 42 explicit) |
| Cases | 11.1M (spec-derived words run from 5 machine states each) |
| Wall time on 96 cores | 54 s for hardware, 3 tinyarm engines and the comparison |

The full data is in `report.json` (all encodings and categories, with 40 examples each), `cases.tsv` and `report.md`. They were produced by `run.sh` / `compare.py`; `results/2026-10-12/report.md` is the generated summary from this run.

| category | cases | encodings | meaning |
|---|---:|---:|---|
| fpsr-only | 445,288 | 285 | Cumulative FP flags not modelled (known, ignored) |
| feature-undef | 316,336 | 439 | Hardware has the extension; tinyarm (v8.0) UNDEFs. **Correct** |
| unalloc-exec | 163,959 | 319 groups | **Unallocated encodings that tinyarm executes** |
| unpredictable | 95,141 | 69 | CONSTRAINED UNPREDICTABLE per `asl.py`; allowed |
| feature-exec | 89,881 | 143 | **Post-v8.0 encodings that tinyarm executes instead of UNDEF** |
| sysreg-access | 82,862 | 4 | **EL1-only system instructions executed at EL0** |
| signal | 69,245 | 363 | **Different trap: mostly alignment faults and failed store-exclusives** |
| spec-undef-exec | 64,958 | 45 | **Spec says UNDEFINED, tinyarm executes** |
| vreg | 51,498 | 143 | **Wrong SIMD/FP result** |
| sb-violation | 1,781 | 28 | Should-be bits flipped; allowed |
| nzcv | 775 | 12 | **Wrong flags from FP compares** |
| gpr | 591 | 9 | **Wrong general register** |
| hw-undef | 275 | 2 | **HVC/SMC at EL0** |
| pc / fault | 6 | 4 | Branch to a tagged address; DC ZVA FAR |
| engine divergence | 56 words | | **The `threaded` engine differs from `reference`** |

The bold rows are tinyarm defects. Below, they are grouped by root cause and ordered by severity.

---

## 1. EL0 can execute EL1-only instructions: privilege escalation in the guest (critical)

tinyarm never checks the exception level for system-register access, system instructions, `ERET` or `HVC`/`SMC`. On the hardware every row below raises SIGILL at the instruction. On tinyarm, all of them execute at EL0:

| word | instruction | tinyarm at EL0 |
|---|---|---|
| `d5182000` | `msr ttbr0_el1, x0` | Writes TTBR0. The next fetch fails (bus error with x0=0) |
| `d5181000` | `msr sctlr_el1, x0` | Turns the MMU off |
| `d518c000` | `msr vbar_el1, x0` | Executes |
| `d5182040`, `d518a200`, `d5184000`, `d5184020`, `d5184100`, `d518d080` | `msr tcr_el1` / `mair_el1` / `spsr_el1` / `elr_el1` / `sp_el0` / `tpidr_el1` | All execute |
| `d5381000`, `d5382000`, `d538c000`, `d5384000`, `d538d080` | `mrs` of `sctlr_el1` / `ttbr0_el1` / `vbar_el1` / `spsr_el1` / `tpidr_el1` | Read the EL1 values |
| `d69f03e0` | `eret` | Branches to ELR_EL1 and takes SPSR_EL1, so a user process can enter EL1 |
| `d4000002` / `d4000003` | `hvc` / `smc` | Treated as PSCI calls (`handlePsciCall`): from EL0, `x0=0x84000008` (SYSTEM_OFF) or `0x84000009` (SYSTEM_RESET) powers off or resets the VM |
| `d50343df`, `d50342df`, `d53b4220`, `d51b4220` | `msr daifclr` / `daifset`, `mrs` / `msr daif` | Execute (`SCTLR_EL1.UMA=0` should make them trap) |
| `d508871f`, `d508751f`, `d5087620`, `d5087800` | `tlbi vmalle1is`, `ic iallu`, `dc ivac`, `at s1e1r` | Execute |
| `d51bd060` | `msr tpidrro_el0, x0` | Writes TPIDRRO_EL0 (EL0 may only read it) |
| `d53be220`, `d53be020` | `mrs cntp_ctl_el0`, `cntpct_el0` | Execute; Linux does not enable EL0 access to them |

On top of that, `sysreg-access` found 82,862 more cases: arbitrary `MRS`/`MSR`/`SYS`/`SYSL` encodings that hardware traps. tinyarm reads 0 for them or does nothing.

**Fix:** decode op0/op1/CRn/CRm/op2 with the access rules for EL0. Traps go through `UnsupportedInstruction` (EC=0, or EC=0x18 for sysreg traps). `HVC`/`SMC`/`ERET` at EL0 must UNDEF.

## 2. FPCR is ignored by most FP arithmetic (high)

The failures appear only in the states that set `FPCR` (`fpcr`: DN|FZ|RMode=RP; `ptr-rz`: RMode=RZ|AHP). Default-FPCR states match the hardware. 143 encodings and about 52k cases are affected, covering scalar and vector `FADD`/`FSUB`/`FMUL`/`FDIV`/`FMULX`/`FMADD` family/`FMLA`/`FMLS` (vector and by element)/`FSQRT`/`FRECPS`/`FRSQRTS`/`FRECPE`/`FMIN*`/`FMAX*` (and pairwise/across), `FABD`, `FCMxx`/`FACxx`, `FRINT*`, `FCVT*` (including narrowing), and `SCVTF`/`UCVTF` (integer and fixed-point):

- **RMode is ignored.** Results are always round-to-nearest. For example, `fmul d31, d30, d31` under RZ gives `…7507` on hardware and `…7508` on tinyarm. `ucvtf d17, d1, #54` gives `0x408fffffffffffff` against `0x4090000000000000`. Overflow under RZ/RM gives ∞ instead of the largest normal: `fnmadd s9,s2,s30,s31` gives `0x7f7fffff` against `0x7f800000`.
- **DN is ignored.** NaN inputs propagate instead of the default NaN: `fadd v28.2s` gives `0x7fc00000` against `0xffffffff` / `0x7fff0001`.
- **FZ is ignored.** Denormal inputs and outputs are not flushed: `fcvtms x30, s31` with a negative denormal gives 0 against -1, and `fcmp s31, #0.0` gives NZCV 0110 against 1000 (12 FCMP/FCCMP encodings).
- **AHP is ignored** for half-precision conversions: `fcvt h1, d2` gives `0x7fff` against `0x7c00`, and `fcvtl2` behaves the same way.

This matters for binaries built with `-ffast-math` / `-Ofast`, because crtfastmath sets FZ, and for code that calls `fesetround`.

## 3. `LDR (literal)` into SIMD/FP registers writes a general register (high)

`execLoadLiteral` matches `insn & 0x3b000000 == 0x18000000` and ignores V (bit 26). So `ldr s/d/q<t>, label` loads into **x<t>**, using the GPR opc meaning: S becomes a 32-bit load, D a 64-bit load, and Q a sign-extended 32-bit load. The SIMD register stays unchanged. Example: `0x5c08b638` `ldr d24, lit` sets x24 to the value and leaves v24 alone. 659 cases are affected (`LDR_{S,D,Q}_loadlit`). JITs and `-mpc-relative-literal-loads` code use literal FP loads. `opc=11, V=1` (unallocated) is silently treated as PRFM.

## 4. Threaded engine reads garbage for XZR in shift aliases (high, engine bug)

Under `--engine threaded` only, `lsl` / `lsr` / `asr xN, xzr, #imm` (UBFM/SBFM with Rn=31) produce values like `0xf502ea4e55a0 >> n`. That looks like a host value, as if register 31 were read from memory instead of returning zero. 56 words diverge from `reference`/`interpreter` and from hardware, for example `0xd340ffe2` `lsr x2, xzr, #0` gives `0xf502ea4e55a0`. The interpreter and reference engines are correct.

## 5. Store-exclusive without a monitor skips the access (medium)

`STXR`/`STLXR`/`STXP`/`STLXP` (all sizes) at an unmapped or misaligned address return status 1 (failed) without faulting. Hardware raises SIGSEGV for an unmapped address and SIGBUS for a misaligned one. 20,477 cases across 24 encodings fall in this group. Arm requires the alignment check for exclusives regardless of the monitor. `LDXP`/`LDAXP` misaligned: SIGSEGV instead of SIGBUS (alignment is checked first on hardware).

## 6. Alignment faults are not modelled (medium)

- **SP alignment (`SCTLR_EL1.SA0`).** Any load or store with SP as base and SP not 16-byte aligned should raise SIGBUS (EC 0x26). tinyarm performs the access. About 48k cases across 339 encodings (`LDP`/`STP`/`LDR`/`STR`/`LD1-4`/`ST1-4` with `[sp]`).
- **Exclusives, LSE atomics and `LDAR`/`STLR` require natural alignment.** Hardware gives SIGBUS; tinyarm performs the access or reports SIGSEGV.

Linux never relies on these with well-formed code. Even so, a misaligned SP in hand-written assembly will crash on hardware and run on tinyarm.

## 7. Decoder accepts encodings the spec says are UNDEFINED or unallocated (medium)

These matter because software that probes for features by trying an instruction and catching SIGILL gets the wrong answer, and because the instructions then run with the wrong semantics.

**Post-v8.0 features executed** (89,881 cases; tinyarm reports ISAR0 = 0):
- `CAS*` (FEAT_LSE, 16 encodings, 16k cases) runs **with the wrong semantics**. It appears to land in the load/store-exclusive group (`insn & 0x3f000000 == 0x08000000`), which ignores o1. Rs does not receive the old value and memory is written differently: `cas x15, x24, [x30]` returns x15 = old memory on hardware and 2 on tinyarm.
- `LDADD`/`LDCLR`/`LDEOR`/`LDSET`/`LDS{MAX,MIN}`/`LDU{MAX,MIN}`/`SWP` (78 encodings): implemented and **correct** wherever they don't fault. But LSE isn't advertised.
- `ADDG`/`SUBG` (MTE) and `SMAX`/`SMIN`/`UMAX`/`UMIN` (immediate, CSSC) run as `ADD`/`SUB` (immediate): bit 23 is ignored.
- `LDLAR`/`STLLR` (LOR) run as `LDAR`/`STLR`; `LDAPR` (RCpc) as `LDAR`.
- `MRRS`/`MSRR`/`SYSP`, `TSTART`/`TTEST`/`TCOMMIT`, `WFET`/`WFIT` and `DSB nXS` act as NOPs. `ST64B`/`ST64BV`/`ST64BV0`/`LD64B` perform an access.
- `PACIZA`/`PACDZA`/`PACIZB`/`PACDZB` (`dp_1src`, not hint space) **zero the register**.
- `CFINV`/`AXFLAG`/`XAFLAG` (MSR-immediate space) **corrupt NZCV**, for example setting it to `0xf`.
- Hint-space PAC (`PACIASP` and so on) runs as NOP, which is correct for v8.0.

**Spec-UNDEFINED encodings executed** (64,958 cases, 45 encodings, checked with `asl.py`):
- Vector integer ops with `size=11, Q=0` (the reserved `.1d` arrangement): `ADD`, `SUB`, `ADDP`, `CMEQ`/`CMGE`/`CMGT`/`CMHI`/`CMHS`/`CMTST`, `SSHL`/`USHL`, `UMAXP`/`UMINP`; `CM{EQ,GE,GT,LT}` #0 with `.1d`.
- `SSHR`/`USHR` scalar with `immh<3> = 0` (only the 64-bit scalar form exists).
- `LD1-4`/`ST1-4` single structure, `.h` lane with `size<0> = 1` (all offset/post-index forms, 24 encodings).
- `MSR (immediate)` with unallocated PSTATE fields acts as NOP (4,720 cases).

**Unallocated words executed** (163,959 cases; grouped by the nearest encoding in `report.json`). These cover add/sub immediate with bit 23 set; add/sub extended with `opt != 00` or `imm3 > 4`; shifted-register add/sub/logical with reserved shift or `sf=0, imm6 ≥ 32`; `EXTR` with `N != sf` or `o0=1`; `MOVZ`/`MOVK` with `opc=01` or a 32-bit `hw ≥ 2`; `BFM`/`UBFM` with `N != sf`; `CSEL`/`CSINC`/`CSNEG` with `S=1` or `o2`; `LDAR`/`STLR`/`LDXR` group with wrong `o0`/`Rs`/`Rt2`; `LDR`/`STR` with reserved `opc`/`size` combinations; `MRS`/`MSR`/`SYS`/`SYSL` in unallocated op0/op1 space.

## 8. Smaller items

- **Branch target tags.** With `TCR.TBI0`, a `BR`/`BLR`/`RET` target's top byte should become the sign extension of bit 55 (AArch64.BranchAddr). tinyarm keeps it: `br x2` with x2 = `0x8000000000000000` gives pc 0 on hardware and `0x8000000000000000` on tinyarm.
- **ESR details.** IL (bit 25) is never set, and translation faults always report level 3. Hardware reports the actual level, for example level 0 for addresses ≥ 2^48.
- **DC ZVA fault address.** On a fault, FAR is the block-aligned address on tinyarm and Xt on hardware.
- **WFI/WFE.** The decoded engines stop with `wfi_wait` set (the harness clears it after each step); the reference engine continues. This is not a bug in the full system.

## Not counted as defects

- `feature-undef` (316k): hardware has FP16, crypto, PMULL-64, LSE, RDM, dot product and more; tinyarm correctly UNDEFs them.
- `unpredictable` (95k): CONSTRAINED UNPREDICTABLE according to the ASL, for example `LDP` with Rt==Rt2 (UNDEF on Ampere), writeback with Rn==Rt, and `STXR` with Rs==Rt.
- `fpsr-only` (445k): cumulative IOC/DZC/OFC/UFC/IXC/IDC flags are not modelled.
- `CNTFRQ_EL0` reads 62.5 MHz on tinyarm and 1 GHz on hardware; counters and RNDR differ.
