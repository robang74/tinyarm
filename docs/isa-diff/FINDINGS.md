# isa-diff findings

## Sweep of 2026-12-18 (v1.5.1): Graviton4 (Neoverse-V2, ARMv9.0), FastEngine V2g–V2k + `CTR_EL0.IDC=1`

Hardware parity and fuzzing sweep on AWS Graviton4 (`c8g.4xlarge`, 16-core `Neoverse-V2`, ARMv9.0-A, Linux `7.0.0-1021-aws`, A64 XML 2023-03) auditing `v1.5.0`'s `FastEngine` V2g–V2k overhaul (16-byte `FastInsn` IR, 64K TLB, 319+ native handlers, direct host `FPCR` mirroring, chunk-gated FP checks, 2/3/4-op fusions, and 7 native glibc/musl loops) plus the `v1.5.1` fixes below. Unlike Graviton3 (ARMv8.4), Graviton4 natively implements every ARMv8.0–v8.5 feature TinyARM advertises (`flagm2`, `frint`, `sb`, `dcpodp`, `uscat`, `ilrcpc`, `dit`, `fcma`, `jscvt`, `asimddp`, `asimdrdm`, `sha3`, `sha512`).

- **Without ARM64-on-ARM64 passthrough (`-Darm64-fast=false`: `reference`, `interpreter`, `threaded`):** **0 unexpected inconsistencies, 0 engine divergences** across all 13.59M cases.
- **With ARM64-on-ARM64 passthrough (`-Darm64-fast=true`: `fast`):** **0 unexpected inconsistencies, 0 engine divergences** across all 13.59M cases (55.7M+ executed instructions) after fixing the `SQSHL`/`SRSHL` & `UQSHL`/`URSHL` opcode swap caught below.

| sweep | cases | engines tested | unexpected inconsistencies | engine divergences |
|---|---:|---|---:|---:|
| single instructions, seed 401 (1,837 encodings, 5.30M words incl. 4.40M random + 46.3k `--neighbors 2`, 6 states) | 9,589,859 | `reference`, `interpreter`, `threaded` (`-Darm64-fast=false`), `fast` (`-Darm64-fast=true`) | **0** | **0** *(5,898 in `v1.5.0` before fix #1)* |
| streams, seed 402 (46.12M instructions, 1,269 ARMv8.0–v8.5 encodings, 48 states) | 4,000,000 | `reference`, `interpreter`, `threaded`, `fast` | **0** | **0** *(63,671 in `v1.5.0` before fix #1)* |
| targeted V2i/V2j/V2k fusion + all 7 native glibc/musl loops (`memcpy`/`memset`/`strlen`/`memcmp`, page-crossing, overlapping, faulting, non-default FPCR) | 432 | `reference`, `threaded`, `fast` | **0** | **0** |

Reports: `results/2026-12-18-graviton4-v151-single/`, `results/2026-12-18-graviton4-v151-streams/`.

### Defects caught and fixed in v1.5.1

1. **`FastEngine` V2g `SQSHL`/`SRSHL` and `UQSHL`/`URSHL` opcodes swapped** (5,898 single + 63,671 stream `fast` divergences = 100.0% of all engine divergences in `v1.5.0`). In AdvSIMD integer three-same shifts (`src/tinyarm/aarch64_fast.zig`), `opc == 9` (`01001`) is `SQSHL`/`UQSHL` and `opc == 10` (`01010`) is `SRSHL`/`URSHL`; `v1.5.0` swapped `9` and `10` for both `u == 0` and `u == 1`. Fixed and verified with 0 divergences across all 13.59M cases.
2. **Cache-maintenance Data Abort `ESR_EL1` missing `CM=1` and `WnR=1`** (4 `DC CIVAC` `esr` cases). Synchronous Data Aborts on `DC CVAC/CVAP/CVADP/CIVAC` and `IC IVAU` now set `ISS.CM = 1` (bit 8) and `ISS.WnR = 1` (bit 6) in `tryTakeSyncException` (keeping `DC ZVA` at `CM = 0, WnR = 1`), matching ARMv8 and Graviton4 (`0x92000145`) with zero hot-path cost.
3. **Faulting page-crossing pair/vector loads and stores left partial register or memory state** (2 `v2k_loops` cases on faulting page-crossing `LDP Q`/`STP Q`). Although partial state on a synchronous Data Abort is architecturally UNKNOWN, buffering loaded registers before writing and pre-validating the second page on the cold page-crossing store fallback (`execVectorLoadStorePair`, `execLoadStorePair`, `execStorePairDecoded`, `storeVector128`, `execVectorSingleStructure`, `execVectorMultipleStructure`) makes all pair and structure loads/stores cleanly fault-atomic with zero same-page fast-path overhead.
4. **`CTR_EL0.IDC = 1` (`0x9444_c004`) and `DC CVAU` NOP** (4 `DC CVAU` cases on Graviton4). Because TinyARM has unified guest RAM with no separate D-cache writeback buffer, advertising `CTR_EL0.IDC = 1` (while keeping `DIC = 0` so guest JITs continue emitting `IC IVAU` for code-cache coherency) and executing `DC CVAU` as a pure NOP after the EL0 `SCTLR_EL1.UCI` check matches Graviton4 natively and eliminates unnecessary `DC CVAU` cache-line loops in guest JITs.
5. **Spec classifier refinements in `tools/isa-diff/compare.py`:** check XML `sb_mask`/`sb_value` on `--neighbors`/`--random` words (fixing `CFINV`/`AXFLAG`/`XAFLAG` `CRm != 0` classification across Neoverse-V1 vs V2), decode `sve`/`sve2`/`mortlach`/`mortlach2` via `ext_decoder` as `feature-undef` instead of `hw-unalloc-exec`, classify unimplemented post-ARMv8.0 EL0 `MRS`/`MSR` registers (`TCO`, `SSBS`, `SVCR`, `PMUSERENR_EL0`) as `feature-undef`, classify `CTR_EL0.DIC`/`IDC` `IC IVAU`/`DC CVAU` NOP-vs-fault differences as `env-sysreg`, and include `ldapstl` in `ALIGNED_ACCESS` (matching Linux `set_thread_esr()` non-TTBR0 sanitization).

---

## Sweep of 2026-11-27 (v1.4.0): Graviton3 (Neoverse-V1), ARMv8.1–v8.5 ISA + FastEngine V2e/V2f

Hardware parity and fuzzing sweep on AWS Graviton3 (`c7g.2xlarge`, 8-core Neoverse-V1, ARMv8.4-A, Linux `7.0.0-1018-aws`, A64 XML 2023-03) after adding ARMv8.1–v8.5 user-space ISA extensions (`FEAT_RDM`, `FEAT_DotProd`, `FEAT_FCMA`, `FEAT_LRCPC`, `FEAT_LRCPC2`, `FEAT_LSE2`, `FEAT_FlagM`, `FEAT_FlagM2`, `FEAT_DIT`, `FEAT_DPB`, `FEAT_DPB2`, `FEAT_SB`, `FEAT_FRINTTS`), `FastEngine` V2e passthrough for the new extensions, and `FastEngine` V2f cold-op bypasses (fixing pre-existing `LD1R` dead-code masks + adding `FCCMP`/`FCCMPE`, `FCVT{N,P,M,A}U`, `FRINTI`/`FRINTX`, `FCVT` half-precision, scalar AdvSIMD FP, `FABD`, scalar `FADDP`, `FCVTL`/`FCVTN`, `FMAXV`/`FMINV`, vector `FMOV` imm, `CASP`, `LD1`/`ST1` single-element lane, and `LD3`/`ST3`/`LD4`/`ST4`, bringing real-world `.text` native `FastEngine` coverage to 99.9993% across 6.68M instructions):

- **Without ARM64-on-ARM64 passthrough (`reference`, `interpreter`, `threaded`):** **0 unexpected emulator defects, 0 engine divergences** after fixing the 5 defects caught below.
- **With ARM64-on-ARM64 passthrough (`fast`):** **0 unexpected emulator defects, 0 engine divergences** across all 16.90M cases (59M+ executed instructions) from the very first run.
- **ARMv8.5-only features (`FEAT_FRINTTS`, `FEAT_FlagM2`, `FEAT_SB`):** Graviton3 is ARMv8.4-A and raises `SIGILL` on these 15 encodings (`hw-undef` in the single-instruction report); all 15 were differentially verified against real Apple M1 Max (ARMv8.5-A) hardware with **0 mismatches** across 146,000+ `FRINT32/64` edge/random inputs (9 FPCR modes) and all 16 NZCV states for `AXFLAG`/`XAFLAG`/`CFINV`/`SB`.

| sweep | cases | engines tested | unexpected emulator defects | engine divergences |
|---|---:|---|---:|---:|
| single instructions, seed 301 (1,837 encodings, 5.52M words incl. 4.00M random + 45.7k `--neighbors 2`, 6 states) | 12,904,138 | `reference`, `interpreter`, `threaded`, `fast` | 0 (18 host-version/Graviton3-specific: 15 v8.5 `FRINTTS`/`FlagM2`/`SB` + SVE + `mrs ssbs` + `DIC=1` `ic ivau`) | 0 |
| streams, seed 302 (46.1M instructions, 1,254 ARMv8.0–v8.4 encodings, 48 states) | 4,000,000 | `reference`, `interpreter`, `threaded`, `fast` | 0 (1 CONSTRAINED UNPREDICTABLE `LDP_Q` synchronous Data Abort partial-register value) | 0 |

Reports: `results/2026-11-27-graviton3-v140-single/`, `results/2026-11-27-graviton3-v140-streams/`.

### Defects caught and fixed before v1.4.0

1. **`FEAT_LSE2` alignment check priority and LSE RMW `WnR` bit** (30,694 `signal` + 1,711 `lse2-alignment` + 83,700 `esr` single-instruction mismatches). `checkAlignment` translated before checking the 16-byte boundary, raising `SIGSEGV` instead of `SIGBUS` on unmapped 16B-crossing addresses, and passed `.write` (`WnR=1`) on LSE read-modify-write atomics (`LD*`/`SWP`/`CAS`/`CASP`). Fix: check `(addr & 15) + bytes > 16` before translation (still translating afterwards for store-exclusives so failed monitors fault on unmapped addresses) and pass `.read` (`WnR=0`) for LSE RMW atomics.
2. **`LDAPR{B,H}` (`FEAT_LRCPC`) accepted `Rs != 31`** (122 `hw-undef` cases). `bits[20:16]` is fixed to `11111` (`0x3fff_fc00 == 0x38bf_c000`); non-31 values raise `SIGILL` on hardware. Fixed in `aarch64_cpu.zig` and `aarch64_fast.zig`.
3. **`CFINV`, `XAFLAG`, `AXFLAG`, and `SB` accepted `CRm != 0`** (229 `hw-undef` cases). All four encodings require `CRm == 0000`. Fixed in `aarch64_unallocated.zig`, `aarch64_cpu.zig`, and `aarch64_fast.zig`.
4. **`CAS` / `CASP` skipped write-permission check when `old != expected`** (24 `signal` cases on read-only code page). Per Arm A64, `CAS`/`CASP` must raise `PermissionFault` (`SIGSEGV`, `WnR=1`) on a read-only page even when comparison fails. Fixed in `execCompareAndSwap` and `execCompareAndSwapPair`.
5. **`FJCVTZS +subnormal` with `FPCR.FZ = 1` set `Z = 1`** (199 `nzcv` + 7 `gpr` stream cases). Per Arm A64 `FPToFixedJS` (`sign == '0' && value == 0.0 && !IsZero(op<51:0>) => z = '0'`) and Neoverse-V1 hardware, `+subnormal` must clear `Z` even under `FPCR.FZ = 1` (Apple Silicon has a silicon erratum returning `Z = 1`). Fixed `javascriptToInt32` in `aarch64_cpu.zig` and updated the 2 Apple-recorded cases in `aarch64_golden_cases.zig`.
6. **Harness fix (`tools/isa-diff/hwrun.c`):** `load_case` did not clear `PSTATE.DIT` (bit 24) between cases, causing streams executing `msr dit` to leak `0x1000000` into subsequent `mrs xN, dit` streams. Cleared bit 24 (`~0xf1000c00ull`) in `hwrun.c`.

---

## Sweep of 2026-11-27 (v1.3.2): Graviton3 (Neoverse-V1), non-passthrough vs FastEngine v2

Hardware parity and fuzzing sweep on AWS Graviton3 (`c7g.2xlarge`, 8-core Neoverse-V1, Linux `7.0.0-1018-aws`, A64 XML 2023-03) after `FastEngine` v2 (`SharedFastPagePool`, decoupled `FS_EXEC_GEN`, 8K SoftTLB / 16K exec cache, and new compiler/Julia/OpenBLAS passthrough ops `mrs_cntfrq_el0`, `wfe`, `saddp_d`, `vfmla_e`/`vfmls_e`/`vfmul_e`, `vld2`/`vst2`):

- **Without ARM64-on-ARM64 passthrough (`-Darm64-fast=false`):** `reference`, `interpreter`, `threaded` — **0 unexpected emulator defects, 0 engine divergences**.
- **With ARM64-on-ARM64 passthrough (`-Darm64-fast=true`):** `fast` (`FastEngine` v2) — **0 unexpected emulator defects, 0 engine divergences** after fixing 1 decode-mask defect caught by Hamming-1 boundary fuzzing below.

| sweep | cases | engines tested | unexpected emulator defects | engine divergences |
|---|---:|---|---:|---:|
| single instructions, seed 201 (1,837 encodings, 5.24M words incl. 4.40M random + 42.9k `--neighbors 2`, 6 states) | 9,216,911 | `reference`, `interpreter`, `threaded` (`-Darm64-fast=false`), `fast` (`-Darm64-fast=true`) | 0 | 0 (2 in `fast` before `saddp_d` fix) |
| streams, seed 202 (46.1M instructions, 48 states) | 4,000,000 | `reference`, `interpreter`, `threaded` (`-Darm64-fast=false`), `fast` (`-Darm64-fast=true`) | 0 | 0 |

Reports: `results/2026-11-27-graviton3-v132-single/`, `results/2026-11-27-graviton3-v132-streams/`.

### Defect caught and fixed before v1.3.2

1. **`ADDP Dd, Vn.2D` (`saddp_d`) decode mask bit 10** (2 single-instruction divergences on `0x5ef1be2d` and `0x5ef1bc40`). `decodeFpSimd` checked `(word & 0xffff_fc00) == 0x5ef1_bc00` instead of `0x5ef1_b800`, accepting unallocated bit-10 encodings instead of raising `SIGILL` (and missing valid `ADDP Dd, Vn.2D`). Fixed to `0x5ef1_b800` and re-verified on Graviton3 (0 divergences across all 13.22M cases).

---

## Sweep of 2026-11-27: Graviton3 (Neoverse-V1), non-passthrough vs ARM64-on-ARM64 passthrough

Hardware parity sweep on an AWS Graviton3 instance (`c7g.2xlarge`, 8-core Neoverse-V1, Linux `7.0.0-1018-aws`, A64 XML 2023-03) testing both execution modes:

- **Without ARM64-on-ARM64 passthrough:** `reference`, `interpreter`, `threaded`, and `aot`.
- **With ARM64-on-ARM64 passthrough:** `fast` (native assembly `FastEngine`, production non-exact mode exercising `fastTlbFill`, `exec_cache`, 16-entry RAS, and macro-op fusion) and `aot_fast` (hybrid AOT + `FastEngine` dispatch).

The fuzzer was revised prior to this sweep (following arXiv 2105.14273 and targeting decode-mask / fast-path boundaries):

- `gen.py`: added machine state 5 (`rm-tbi`: `RMode=RM|DN`, TBI0-tagged pointers, 4 KiB page-crossing pointers), explicit register-aliasing tuples (`Rd==Rn`, `Rt==Rt2`, `Rs==Rt`, `Rn==31`), and Hamming-1 fixed-bit boundary mutations (`--neighbors 2`, 42,315 boundary words).
- `streams.py`: added 4 KiB page-crossing base pointers (`DATA_VA + 0xFF8/0xFFC`), structured macro-op fusion sequences (`SUBS/ANDS + B.cond` including mid-pair branch targets that must suppress fusion, `ADRP + ADD/LDR`), forward `BL + B + RET` (16-entry RAS), forward `ADR + BR` (indirect branch), `PRFM` (immediate, unscaled, register-offset), and `DC CVAC`/`IC IVAU`.

| sweep | cases | engines tested | unexpected emulator defects | engine divergences |
|---|---:|---|---:|---:|
| single instructions, seed 101 (1,837 encodings, 5.26M words, 6 states, `--neighbors 2`) | 11,357,092 | `reference`, `interpreter`, `threaded`, `fast` | 0 | 0 (231,694 in `fast` before fixes below) |
| streams, seed 102 (46.1M instructions) | 4,000,000 | `reference`, `interpreter`, `threaded`, `fast` | 0 | 0 non-timeout (5,821 in `fast` before fixes below) |
| AOT: 4,000 streams compiled as EL0 regions, 12 states each, seed 103 | 48,000 | `reference`, `aot`, `aot_fast` (52,196 AOT blocks) | 0 | 0 |

Reports: `results/2026-11-27-graviton3-single/`, `results/2026-11-27-graviton3-streams/`, `results/2026-11-27-graviton3-aot/`.

### Defects found and fixed in `FastEngine` (ARM64-on-ARM64 passthrough)

Non-passthrough engines (`reference`, `interpreter`, `threaded`, `aot`) had zero new emulator defects across all 15.4M cases. The initial sweep caught 7 defects in `FastEngine`, all fixed and re-verified on Graviton3:

1. **Instruction-fetch fault `FAR_EL1` was page-aligned** (193,121 single + 2,610 stream divergences). `FastEngine.findOrDecodePage` translated `va_page = pc & ~0xfff` and stored `va_page` into `cpu.debug_fault_addr` instead of `pc`, reporting a page-aligned `FAR_EL1` on instruction-fetch faults. Fix: pass the full `pc` to `findOrDecodePage` and record `cpu.debug_fault_addr = pc`.
2. **`ADD`/`SUB` (extended register) accepted unallocated `opt != 00`** (~28k single divergences). `decodeInsn` checked `(op2 & 0b1001) == 0b1001` instead of `op2 == 0b1001`, executing encodings with reserved bits `23:22` (`01`/`10`/`11`) instead of raising `SIGILL`.
3. **`LDNP` accepted unallocated `opc == 1` (`LDNPSW`)** (~2k single divergences). `decodeLoadStore` allowed `opc == 1` when `mode_bits == 0` (non-temporal pair); `LDNPSW` does not exist in A64. Fix: reject `opc == 1` when `!load or mode_bits == 0`.
4. **`FCMP`/`FCMPE` omitted bits `15:14 == 00`** (~75 single divergences). `decodeFpSimd` masked `0x0000_3c07` instead of `0x0000_fc07`, executing unallocated encodings where bits `15:14 != 0`.
5. **`SHA3` (`EOR3`/`BCAX`) omitted bit `15 == 0`** (~1.9k single divergences). `decodeFpSimd` masked `0xffc0_0000` instead of `0xffc0_8000`, executing unallocated encodings with bit 15 set.
6. **Writeback loads with `Rt == Rn` / `Rt2 == Rn`** (5,168 single divergences). CONSTRAINED UNPREDICTABLE in ARMv8; `FastEngine` wrote `Rn` before `Rt`, whereas `reference` writes `Rt` before `Rn`. Fix: delegate pre/post-index integer loads with `Rt == Rn` (or `Rt2 == Rn`) to `.cold` to match `reference` with zero hot-path overhead.
7. **Exclusive monitor (`LDXR`/`STXR`) sync and granule semantics** (~3k stream divergences). `FastEngine` checked exact HVA and `CAS` against `excl_val` even in single-core mode, and `syncToCpu`/`syncFromCpu` did not bidirectionally sync `cpu.exclusive_valid`/`exclusive_addr`. Fix: track guest `excl_va` in `FastState`, sync bidirectionally with `Cpu`, check the 64-byte reservation granule `(excl_va ^ addr) >> 6 == 0` matching `reference`, and use plain/release stores in single-core mode while keeping `CAS` (with `.cold` fallback on size/address mismatch) under `FLAG_SMP`.

### Expected / hardware-specific differences on Graviton3

- `hw-unalloc-exec` (132,179 single cases): Neoverse-V1 implements SVE, which `spec.py` excludes ("non-SVE A64 encodings"); uniformly random words hitting SVE encodings execute on Graviton3 and correctly UNDEF on tinyarm.
- `SYS_CR_systeminstrs` `ic ivau, x0` (2 single cases): Neoverse-V1 sets `CTR_EL0.DIC = 1` (instruction cache invalidation not required to PoU), so `ic ivau` executes as a NOP without faulting on unmapped `x0`, whereas ARMv8.0 (`DIC = 0`) faults on translation.
- `LD1_asisdlse_R4_4v` (1 stream case): `ld1 {v13.2d-v16.2d}, [x25]` faulting with `SIGSEGV` at the unmapped page boundary `0x1000012000`; partial register values on a synchronous Data Abort in multi-register loads are UNKNOWN (CONSTRAINED UNPREDICTABLE) per ARMv8.
- 4 stream cases (`pc: 3`, `signal: 1`) / 7 `fast` stream divergences were `TIMEOUT`s caused by random branches landing directly onto an `ADR + BR` slot whose register held a backward address (fixed in `streams.py` by also excluding `BR` slots from random branch targets).

---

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
