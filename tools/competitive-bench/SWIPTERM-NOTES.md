# SwiptermKit interpreter architecture and TinyARM optimization leads

Scope: TestFlight/App Store execution only. Runtime JIT is deliberately out of
scope. SwiptermKit's benchmark app sets `isJITEnabled = false`, never calls
`prepareJIT()`, and records `jitActive = false`. TinyARM's build-time static AOT
is labelled separately from its no-AOT interpreter.

## Measured coverage experiment (2026-11-25, XlabDuo)

The first full image-only A/B showed a missing-profile problem, not an
unavoidable cost of static AOT. Current production regions had essentially no
wall-time benefit for GraphicsMagick. One isolated profile covering 99.7% of
the image workload needed only 12,152 selected blocks. Times below are medians
from two runs per engine, cooled by the user's quick iteration setting
(`COOL=0`, nominal thermal states); runtime JIT was off.

| Guest step | Old TinyARM 96k AOT | New image-AOT | SwiptermKit interpreter |
|---|---:|---:|---:|
| Generate image | 7.29 s | 2.54 s | 2.21 s |
| 8 JPEG conversions, serial | 23.78 s | 7.42 s | 6.45 s |
| 8 JPEG conversions, parallel workers | 24.06 s | 7.56 s | 6.46 s |

The focused region set made serial conversion about 3.2x faster than before
and put it within 13.1% of SwiptermKit. Parallel conversion improved similarly
and was 14.5% behind. The whole three-step image workload dropped from 55.13 s
to 17.52 s (68.2%). This did not require a huge new AOT table or suppress the
rest of the production profile.

### Combined production profile

The combined production+image profile was then built and run twice over all ten
steps in the competitive suite. These are cross-run medians; both engines used
one core and interpreter-only SwiptermKit settings:

| Guest step | Combined TinyARM AOT | Old TinyARM 96k AOT | SwiptermKit interpreter |
|---|---:|---:|---:|
| Node startup | 0.70 s | 0.70 s | 0.88 s |
| Node version | 0.06 s | 0.06 s | 0.07 s |
| Node V8 loop | 0.50 s | 0.52 s | 0.60 s |
| Node JSON | 1.75 s | 1.86 s | 1.75 s |
| Claude version | 0.20 s | 0.21 s | 0.29 s |
| Claude help | 1.57 s | 1.61 s | 1.47 s |
| Codex version | 0.29 s | 0.29 s | 0.12 s |
| Codex help | 0.05 s | 0.05 s | 0.04 s |
| Generate image | 2.61 s | 8.05 s | 2.44 s |
| 8 JPEG conversions, serial | 7.70 s | 25.12 s | 6.99 s |
| 8 JPEG conversions, parallel workers | 7.79 s | 25.71 s | 7.00 s |

Median whole-command wall time was 24.23 s combined, 65.23 s old and 22.79 s
SwiptermKit: a 62.9% reduction relative to old TinyARM. All ten steps returned
zero. Later pairs ran hot (`fair`/`serious` thermal states); those states are
kept in metadata, while `COOL=0` made the requested quick iteration possible.
The first pair started nominal and showed the same large image gap.

The combined list was evaluated as a focused coverage experiment, but has been
**reverted from VibeDuo production**. Promoting the new benchmark-shaped region
file risked displacing relevant blocks from the much broader real tool set.
Default profiling no longer adds `image`; it remains an optional, isolated
experiment. The measured coverage change is not a substitute for improving
unseen execution, and it is not evidence that every workload gains the same
amount without runtime JIT.

Two six-core runs with interactive host QoS completed without errors. Across
the two medians, image generation was 1.42 s versus 1.405 s for SwiptermKit,
serial conversion 4.63 s versus 4.57 s, and the parallel workers case 3.645 s
versus 4.240 s (16.2% faster for TinyARM). Sample-to-sample variation was large
with the device already thermal-serious, so this is a successful scaling sanity
check rather than a universal multicore performance claim. Raw full-suite
results are in `.perf-lab/compare-merged/`; the 6-core results are in
`.perf-lab/compare-merged-smp6/` and `.perf-lab/compare-merged-smp6-r2/`.

## Where SwiptermKit's speed comes from

The interpreter is a low-level execution engine, not a straightforward
instruction-at-a-time C interpreter:

- `VMM/cpu/cpu_exec.c` (`decode_page`, `predecode_insn`, `fuse_page`,
  `cpu_fast_resolve`) decodes a 4 KiB guest page once. Its IR entries are 32
  bytes and contain a threaded-dispatch offset plus precomputed operands.
- `VMM/cpu/cpu_fast_arm64.S` dispatches through a 32-bit offset and indirect
  branch. Direct in-page branches only replace the IR pointer. A 16-entry
  return-address stack handles common returns without a normal translation or
  cache lookup. Common compare/branch and address/load pairs are fused.
- Crucially for TestFlight, `Tools/gen_a64/passthrough.py` and
  `VMM/cpu/cpu_fast_decode.inc` provide native passthrough handlers without JIT
  executable memory. A handler loads a small number of guest registers,
  executes one original scalar, FP/SIMD, atomic or crypto instruction on the
  host, stores the result, and dispatches the next IR entry. This is native
  instruction selection for the interpreter, not a hot-block JIT.
- Guest NZCV and SP stay in host state inside the fast interpreter and are
  committed on exits. Guest GPRs otherwise live in the VCPU register array,
  with precomputed byte offsets. Cold operations exit to C.
- `VMM/mmu/mmu.h` uses banked tag/addend TLB entries (four banks, 4096 entries
  per bank) for read/write and EL0/EL1 access classes. The execution cache has
  16,384 entries per EL/context. Page generations and exec epochs protect
  decoded-page reuse. Self-modifying code is retired by the guest's required
  cache-maintenance sequence rather than a check after every fast store.
- Interrupts are atomic pending state polled at page/backedge budgets. SMP
  bookkeeping, WFI/WFE wakeups and block I/O have separate slow paths and
  waiters rather than forcing every hot instruction through a host call.

SwiptermKit also has a heat-driven, register-allocating A64-to-A64 runtime JIT
in `VMM/cpu/cpu_jit.inc` and `cpu_jit_memory.c`. It is not available in normal
TestFlight builds and is not used for this comparison. Do not attribute benchmark
wins to that path without first checking both JIT flags.

## Why these mechanisms matter to TinyARM

`docs/PERFORMANCE.md` records that TinyARM's no-AOT interpreter is dispatch and
branch bound, while dense static AOT shifts much of the remaining cost to
instruction cache and memory translation. Current decoded blocks are much
shorter than SwiptermKit's page-granular IR, and TinyARM's AOT still routes
memory accesses through its page-cache machinery.

The structural lesson is not "execute on ARM because the guest is ARM". Both
engines already exploit host AArch64. The important parts are persistent
low-level IR, cheap control flow, pervasive native scalar/SIMD instruction
selection, and state that remains in suitable host locations across an entire
block rather than being repacked for every guest instruction.

## Implemented generic-engine work

The production AOT region file has been restored to its original state. These
engine changes use no benchmark-specific AOT regions and no runtime JIT.

- `src/tinyarm/aarch64_native.zig` selects native ZIP/UZP/TRN, XTN, SHRN,
  RSHRN, USHLL/SSHLL (zero shift), and SHLL operations, with portable fallbacks.
  The compare/branch helper uses LLVM's `:w` modifier for exact 32-bit NZCV.
- Both fused threaded handlers select immediate and register CMP/CMN plus one
  of six common conditions. The host consumes the condition before committing
  NZCV once. This is a localized producer/consumer optimization, not a claim
  that all block flags are permanently host-resident or that AOT already takes
  this exact fused path.
- The no-AOT configuration leaves `page_fast_slots` disabled. The isolated
  experiment with two slots was worse on every out-of-sample step: Node was
  4.55 s versus 4.38 s, image transforms 2.13 s versus 2.05 s, fixed-work crypto
  2.72 s versus 2.58 s. Its generated text also grew by about 595 KiB. Do not
  promote this cache merely because it resembles a SwiptermKit memory bank.
- A separate fused consecutive-U64-load experiment prepared one valid page
  entry, used its cached address for the first load, and reused it for the
  second after recomputing the updated address and checking tag and epoch. It
  retained the original cold, cross-page, profiling and debug-trace fallbacks.
  The corrected warm fixture passed, and the full host suite passed with 2,000
  differential programs. Device medians for shared-pair versus unified-no-slots
  were Node 4.08 vs 4.06 s, image 1.98 vs 2.01 s, crypto 2.56 vs 2.58 s, SQLite
  0.40 vs 0.38 s and git 0.75 vs 0.72 s. All six steps returned zero, but there
  was no robust aggregate gain, so this extra complexity was **removed**, not
  promoted. Its only added native text was 768 bytes. The ignored experiment
  diff and logs are `.perf-lab/shared-pair-experiment.diff` and
  `.perf-lab/compare-shared-pair/`; restored sources match the verified unified
  source hashes byte-for-byte.

The accepted first no-AOT measurement used two matched samples per engine on
XlabDuo, with one core, matched interactive QoS, and `COOL=0`. These are guest
`WL` step medians, not app startup or network/model latency:

| Unprofiled step | Baseline TinyARM | Native + fused, no slots | SwiptermKit interpreter |
|---|---:|---:|---:|
| Shell traversal/hash | 0.40 s | 0.39 s | 0.29 s |
| Node zlib/HMAC | 4.46 s | 4.03 s | 2.21 s |
| Wave/rotate/blur transforms | 2.10 s | 1.98 s | 0.89 s |
| Fixed-work hashes + AES round trip | 2.63 s | 2.58 s | 1.33 s |
| SQLite arithmetic | 0.39 s | 0.38 s | 0.27 s |
| Local git commit | 0.73 s | 0.73 s | 0.58 s |

Every measured step returned zero. Across the whole six-step set this is about
5.8% less time; the more compute-heavy Node and image steps improved 9.7% and
5.7%, respectively. These are **generic improvements outside the AOT training
set**, but not a completed 30% improvement or SwiptermKit parity. Raw results are
in `.perf-lab/compare-page-slots/` and `.perf-lab/compare-unified-no-slots/`.
The earlier `out-crypto` `openssl speed` test was a fixed-duration throughput
loop and was replaced with fixed work for exactly this reason.

`zig build test` passed after each integration phase. The explicit 2,000-program
differential run passed all 274 tests, including native vector and flag checks.
The helper module also compiled for x86_64 with tests disabled, preserving the
non-AArch64 fallback. After rejecting the fused-load experiment, the restored
CPU/native source hashes exactly match that verified unified implementation.

## Out-of-sample coverage discovery

The six local out-of-sample workloads also ran on the host profiling VM, all
returning `rc=0`. The profile contains 6,101,943,200 instruction executions
(block count multiplied by instruction length); this is an execution profile,
not a device timing measurement. Against VibeDuo's original production regions,
`profile-coverage.py` found:

- **59.4% candidate instruction coverage** (3,626,407,187 / 6,101,943,200).
- **8.6% candidate distinct-block coverage** (23,564 / 275,539).
- Thus **40.6% of executed instructions have no matching EL/word block** in the
  production list. The dominant uncovered blocks combine ordinary scalar
  loads/ALU work, compare/branches and wider vector loops, rather than merely
  repeating the earlier targeted image blocks.

Region entries additionally require execution-class and surrounding-region
matching, which their generated files do not record as metadata per entry. These
figures are therefore candidate-pattern upper bounds, not measured AOT hits or
wall-time speedup predictions. The point is to find generic execution work that
static AOT cannot cover, not to generate another benchmark-shaped production
profile.

`AOT_PROFILE_DIR` and `AOT_OUTPUT` isolate all generated inputs and outputs under
`.perf-lab/ooss-profile/`; VibeDuo's production region file is unchanged. The
experiment region list is explicitly analysis-only. Use
`tools/competitive-bench/profile-coverage.py` to reproduce the comparison and
`test_profile_coverage.py` to check its parsing and coverage calculations.
`README.md` documents the isolated host-profile command.

## Existing production AOT on the unseen workloads

A separate two-run device comparison used the clean, pre-generic-optimization
`current-96k.app` with the original production regions, the current generic
no-AOT engine, and SwiptermKit. All steps returned zero, all runs stayed at
nominal thermal state, and SwiptermKit's JIT fields were explicitly false.

| Unprofiled step | Generic no AOT | Original production AOT | SwiptermKit interpreter |
|---|---:|---:|---:|
| Shell traversal/hash | 0.38 s | 0.26 s | 0.29 s |
| Node zlib/HMAC | 3.92 s | 3.16 s | 2.09 s |
| Wave/rotate/blur transforms | 1.91 s | 1.69 s | 0.85 s |
| Fixed-work hashes + AES round trip | 2.49 s | 1.38 s | 1.28 s |
| SQLite arithmetic | 0.36 s | 0.35 s | 0.26 s |
| Local git commit | 0.72 s | 0.49 s | 0.60 s |

The shared original profile is therefore useful even outside these exact
training commands: Node was 19.4% faster, image transforms 11.5% faster, and
fixed-work crypto 44.6% faster than generic no-AOT. The sum of step medians was
7.33 s for original AOT versus 9.78 s generic. Original AOT also beat
SwiptermKit for shell and local git, but not for the Node or image cases. This
is the clean **existing** AOT baseline, not the build containing the new generic
engine work; `.perf-lab/compare-original-aot-oos/` retains the raw logs.

## New generic engine + original production AOT

The same generic engine was also built with the original production region file,
not the out-of-sample experiment. Its metadata records `aot=1` and the exact
VibeDuo region path; source and region hashes passed, and the temporary harness
region file was restored. Its native text section is 59,343,604 bytes. All
runs used one core and interactive host QoS, stayed nominal, and returned zero
for every expected step; SwiptermKit explicitly had all JIT fields false.

Two-run medians on XlabDuo:

| Unprofiled step | Generic no AOT | New generic + original AOT | SwiptermKit interpreter |
|---|---:|---:|---:|
| Shell traversal/hash | 0.38 s | 0.26 s | 0.29 s |
| Node zlib/HMAC | 3.94 s | 3.02 s | 2.13 s |
| Wave/rotate/blur transforms | 1.92 s | 1.67 s | 0.85 s |
| Fixed-work hashes + AES round trip | 2.50 s | 1.40 s | 1.29 s |
| SQLite arithmetic | 0.36 s | 0.35 s | 0.26 s |
| Local git commit | 0.72 s | 0.49 s | 0.58 s |

The generic improvement survives static AOT: Node and image respectively go
from 3.16/1.69 s in the older original-AOT engine to 3.02/1.67 s here. Crypto
was 1.40 s versus 1.38 s in those separate short comparisons, so there is no
claim of an across-the-board additional win. Replacement of the broad
production region file is not required for these gains; indeed its sum of
matched step medians is 7.19 s versus 9.82 s generic and 5.40 s for SwiptermKit
in the combined trial.

This is not generic no-AOT parity. The combined Node and image cases remain
respectively about 1.42x and 1.96x SwiptermKit's time. The remaining structural
work is broader block/dispatch and persistent host-state handling, not further
benchmark-shaped static-profile tuning. Raw logs and metadata are in
`.perf-lab/compare-native-production-aot/`; the app identity and input hashes are
`.perf-lab/apps/native-production-aot.txt` and
`.perf-lab/native-production-aot-inputs.txt`. The cold original-profile build was
very expensive in this iteration, reinforcing the need for a fast general
fallback rather than repeating profile generation for every tool.

## Generic no-AOT follow-up (2026-11-26)

The current optimization round is **generic no-AOT only**. The production AOT
region file is unchanged, and no JIT is used for any TinyARM or SwiptermKit
measurement below.

A bounded conditional-branch experiment passed 274/274 host tests with 2,000
differential programs. It passes the already-known threaded `DecodedKind` into
the conditional predicate rather than re-deriving it from decoded memory; the
runtime-kind trace fallback is retained. Two independent same-ELF runs per
engine on XlabDuo, with one core and explicit JIT-off SwiptermKit settings,
produced:

| Loop | Unified generic | Kind-specialized generic | SwiptermKit interpreter |
|---|---:|---:|---:|
| ALU | 0.079 s | 0.073 s | 0.044 s |
| Memory | 0.104 s | 0.096 s | 0.059 s |
| Branch-heavy | 0.105 s | 0.090 s | 0.054 s |
| Call/return | 0.110 s | 0.104 s | 0.086 s |

Versus unchanged generic execution, the kind-specialized candidate reduced
those times by 7.6%, 7.7%, 15.1% and 4.7% respectively. Both runs and all six
expected workload receipts returned zero. The raw logs and two-sample report
are under `.perf-lab/micro-branch-kind-two/`; the shared guest hash is recorded
by `micro-report.py`. The prototype is `.perf-lab/apps/branch-kind.app`,
built with AOT disabled. Existing native CMP/branch fast paths can bypass the
generic conditional predicate, so these gains are not a model of all branch
work. This is not SwiptermKit parity and no six-workload global improvement is
claimed yet.

A separate `regbench` control is preserved in `.perf-lab/regbench-branch-kind/`.
It confirms that branch-heavy execution remains a priority without assuming
that SwiptermKit is faster on every straight-line mix. The two internal samples
per engine are not treated as a full six-workload measurement.

## Deferred candidate backlog (historical, includes AOT)

Keep this historical backlog separate from the current generic no-AOT work. In
particular, no AOT experiment should run until the requested generic no-AOT /
SwiptermKit parity gate is met.

1. **Block control flow and cold-code layout.** Investigate direct branch/return
   links and an AOT return stack before enlarging blocks again. Keep cold slow
   calls and exits out of hot lines; sharing duplicate AOT slow paths avoids
   text growth as well as call count. These aim at the dominant static-AOT
   costs without requiring runtime code generation.
2. **Last-page translation reuse inside AOT regions.** Reuse validated page
   read/write entries across consecutive accesses to the same page and drop
   them at epoch/code-cache changes. A stack push/store/pair-load sequence
   should not repeat identical tag/index/pointer work. Any cached generation
   check must remain SMP-correct.
3. **Resident flags across fused regions.** Native `adds/subs/ands` plus a lazy
   NZCV commit is worth evaluating across a whole block, particularly fused
   compare/branch forms. Our November 2026 per-operation `nativeAddSubFlags`
   experiment was not accepted: standalone randomized tests and all 267 test
   groups with 2,000 difftest programs passed, but synthetic AOT text grew
   from 8.66 MB to 8.78 MB (+1.4%), and the no-AOT improvements were small.
   The full experiment is preserved only as `.perf-lab/nzcv.patch`; no source
   change was retained. Repeating `mrs nzcv` after each guest operation is not
   equivalent to SwiptermKit's host-PSTATE-resident flags.
4. **Small AOT-site reductions.** Fold known-EL SP writeback selection, hoist
   repeated alignment/FP-trap checks, and specialize remaining generic scalar
   load/store forms. Verify actual body sizes and then use cooled device A/B;
   plausible source-level changes can produce worse LLVM output.
5. **Memory/cache sizing only after counters.** Compare 1024/2048/4096 page-cache
   entries and larger TLBs on the actual workload, including data-cache and
   per-core allocation costs. Consider the existing `page_fast_slots` option
   before adding another scheme. Do not assume SwiptermKit's sizes are optimal
   for TinyARM's different AOT representation.
6. **Targeted native SIMD/scalar handlers.** SwiptermKit's broad passthrough
   explains why interpreter-only SIMD/crypto can be fast. TinyARM should first
   identify its hottest remaining forms with instruction profiles and code-size
   attribution, then improve those specific handlers. A full register-allocating
   runtime JIT solves a different problem and is out of scope here.

Static AOT coverage is also a configuration variable, not an unconditional
virtue: compare region counts on out-of-sample workloads as well as on the
profile inputs. Larger code can move the bottleneck to instruction cache.

## Generic no-AOT iterations (2026-11-26, XlabDuo)

All performance comparisons in this section used no-AOT TinyARM apps, with
SwiptermKit report records explicitly showing `jitActive=false`. No runtime
JIT or benchmark-generated AOT region set was used. Device was nominal in the
recorded comparisons; `COOL=0`, one CPU, interactive host QoS, and interleaved
engine order were common. Raw logs and complete expected-step checks are kept
in `.perf-lab`.

- Conditional-kind and native compare/branch, arithmetic/branch, and
  conditional-select work improved the fixed-instruction micro loops, but not
  a broad tool result. The corrected select/SUBS-32 candidate passed 9/9
  independent native helper tests (including all four comparison/select width
  pairs), 278/278 tests and 2,000 differential programs. Its two-sample
  dispatch medians versus generic were ALU 0.065/0.079 s, memory 0.089/0.103 s,
  branch 0.077/0.106 s, call 0.096/0.110 s (`.perf-lab/micro-select-width-direct`).
  Its six out-of-sample medians were Node 4.09/2.20 s TinyARM/SwiptermKit, image
  1.96/0.88 s, crypto 2.58/1.31 s; other labels are in
  `.perf-lab/oos-select-width/report.txt`. The micro-only gains are not parity.
- The select fix separates CMP/CMN operand width from CS{L,INC,INV,NEG} result
  width; using the producer's 32-bit comparison width for a 64-bit select was
  caught by a random threaded differential. The focused probe's budget must be
  at least the complete block length, or `runDecodedBlockHot` deliberately uses
  the portable interpreter instead of the fused threaded handler. The current
  mixed-width CPU probe uses a terminating three-instruction block and disables
  AOT explicitly.
- A straight-line body handler for EL0 scalar blocks without any fused pair
  passed 279/279 tests and 2,000 differential programs. It was rejected and
  removed: the dispatch medians were within about 1.5% of select/SUBS, while
  real medians regressed Node 4.26 versus 4.10 s, crypto 2.65 versus 2.60 s,
  SQLite 0.40 versus 0.38 s, and Git 0.77 versus 0.72 s
  (`.perf-lab/oos-scalar-body`). Do not promote a smaller handler-call count on
  that theoretical basis alone: runtime-kind switches and frontend effects
  still dominate here.
- The plain `run.sh out-of-sample` alias covers six labels. Standalone dispatch
  microbenchmarks must instead use
  `GUEST_COMMAND='sh /workspace/aot-workloads/dispatch-micro.sh 25000000'`;
  asking the general runner for `dispatch-micro` does not invoke its benchmark
  and leaves strict validation with no expected step. Empty reports were
  invocation errors, not timing evidence.

### Scalar FP shortcuts and transition profiling (2026-11-26)

Decoded SCVTF/UCVTF/scalar-FMA kinds now reuse the original numerical handlers
without the catch-all FP/SIMD mask chain. Unsupported forms retain fallback
handling. Fixed-point scaling has an exact reciprocal implementation, but that
is not the hot unscaled `ucvtf d15,w0` path. These changes preserve FPCR and
NaN semantics and use no benchmark-shaped AOT or runtime JIT.

The first two-sample, interleaved no-AOT comparison measured Node 4.06 versus
4.11 s, image 1.94 versus 1.78 s, crypto 2.56 versus 2.57 s, SQLite 0.36
versus 0.38 s and Git 0.74 versus 0.74 s (previous versus scalar-FP kinds).
SwiptermKit JIT-off was 2.16, 0.88, 1.31, 0.27 and 0.59 s. This is a provisional
image improvement of about 8%, not broad SwiptermKit parity; all six workloads
returned zero and both TinyARM apps reported `aot_installed=0`.
See `.perf-lab/oos-scalar-fp-kinds/` and `.perf-lab/simple-fp-test-summary.log`.

A host Time Profiler recording of four offline Node tasks, with frame pointers
but no instruction-mix recording, attributed 14.2% inclusive time to
`threadedNextBlock`, 6.7% to `decodedBlockFor`, 4.6% to block filling and only
1.6% to `translateAddress`. `readReg`/`writeReg` were 4.6%/2.3%. All four tasks
returned zero (`.perf-lab/node-cost-profile.txt`).

Counters behind `-Druntime-profile` and `TINYARM_PROFILE=1` then measured
662,743,993 transition attempts, 646,712,292 validated chained blocks (97.6%)
and 2,919,749,085 accepted steps: 4.51 instructions per accepted transition.
Unmatched hints were 1.1%; slot 1 supplied about 15% of attempts. This supports
investigating block-transition layout rather than more page-TLB tuning
(`.perf-lab/link-counter-node.log`).

The bounded layout experiment puts links, target tag/generation, length and a
cached entry handler in one 64-byte prefix. `entry` is synchronized with
`handlers[0]` after ordinary/fused selection and AOT override. A cached
eligibility boolean preserves the original user/general dispatch predicate.
Compile-time assertions prove alignment 64, size 512, links 0, tag 32,
validity 40, entry 48, eligibility 56, length 58 and dispatch 61 in
explicit-layout records. PC/epoch/tag validation, budgets and fallbacks remain
in place, with a debug entry-equivalence assertion. The larger block raises
the 32,768-entry cache from 15 MiB to 16 MiB per CPU. The full gate passed
282/282 tests with `TINYARM_DIFFTEST_PROGRAMS=2000`
(`.perf-lab/compact-entry-full-test.log`). Four interleaved runs per engine rejected the layout: scalar-FP versus packed-header
Node 4.045 versus 4.030 s, image 1.775 versus 1.750 s, SQLite 0.360
versus 0.405 s and crypto 2.540 versus 2.545 s. The Node result is essentially
neutral and image is only 1.4% faster, while SQLite is 12.5% slower. This is
neither robust improvement nor SwiptermKit parity; it does not justify the
added structure and memory.
The layout and trial-only counter instrumentation are not promoted. Only the
raw evidence is retained (`.perf-lab/oos-compact-link-head-combined.txt`), and
source restoration must be verified against the tested scalar-FP sources
before another full differential gate.

## Evidence protocol

Use `run.sh` with the same guest binaries and commands on both engines. The
SwiptermKit root is converted from the inner `oci/rootfs` of the VibeDuo pack,
preserving ownership, and gets an Alpine `linux-virt` kernel; TinyARM keeps its
own kernel. Managed/direct execution, no snapshots, equal core counts, and
/tmpfs-backed `/tmp` are required. Compare guest `WL` medians by workload, not
just total app wall time. Keep `aot_installed`, kernel release, JIT flags,
thermal state and raw logs. `COOL=0` permits quick interleaved iteration;
`COOL=1` adds the nominal-state wait for small thermal-sensitive comparisons.

SwiptermKit is GPL-3.0 and TinyARM is Apache-2.0. These notes describe design
concepts for independent Zig implementations. Do not copy SwiptermKit source,
assembly, generated tables or comments into TinyARM without complying with its
license.

## Canonical operand boundaries after nonstandard handlers

The first predecoded-register payload candidate was rejected: its interleaved
no-AOT Node median was 4.12 s versus 3.97 s for the scalar-FP baseline
(SwiptermKit 2.14 s). Its correctness-only full gate was not sufficient.
Removing a hot validity check then exposed a serious boundary error: a raw
`ADD X1, X3, X1` at user pc `0x85bb8` could later enter a standard fast handler
whose payload had deliberately been left canonical for a fused/AOT predecessor.
The host and the phone both reproduced `/sbin/init` dying with SIGSEGV and a
kernel panic. That run is a crash, not a performance result.

`installThreadedNativeOperands` now gives such strict-native boundary slots
the existing canonical full handler. Only after that full (or an ordinary
standard) boundary may the next slot be packed again. There is a direct raw-ADD
regression, an offline minimal boot that now exits normally, and all six
offline workload commands returning zero. Debug instrumentation was removed
before the clean full-gate/app builds. An independent read-only review found no
payload-type error in the corrected bridge. The corrected bridge passed 284/284 tests with `TINYARM_DIFFTEST_PROGRAMS=2000`
and all six offline workloads plus all six device steps returned zero. It was
nevertheless rejected: Node 4.41 s versus 4.00 s baseline (SwiptermKit 2.15 s),
image 1.88 versus 1.75 (0.88), crypto 2.67 versus 2.53 (1.31), SQLite 0.42
versus 0.36 (0.26), shell 0.43 versus 0.40 (0.29). See
`.perf-lab/oos-predecoded-boundary/report.txt`. Runtime `aot_installed=0` and
SwiptermKit JIT flags false were observed. The payload experiment is being
restored to the verified scalar-FP baseline rather than retained. All these are interpreter paths, with no runtime JIT and no
benchmark-derived AOT region changes.

### Rejected: scalar FP inline helpers (2026-11-26)

A narrowly scoped native conversion/FMA helper patch kept canonical decoded instructions and passed its 16 native tests, 284/284 CPU tests (first with `TINYARM_DIFFTEST_PROGRAMS=0`), and a real standalone run of `TINYARM_DIFFTEST_PROGRAMS=2000 .perf-lab/native-scalar-tests` (284/284). The ordinary build test cache does not fingerprint the runtime difftest environment variable: the first 2000-program build invocation was cached and was not accepted as execution evidence. The test executable selected by its unique new test names, executable identity and Mach-O format was copied to `.perf-lab/native-scalar-tests`; identity is recorded in `.perf-lab/native-scalar-tests.sha256`.

The frozen `.perf-lab/apps/native-scalar-fma.app` was built with `aot=0`; its matching source hashes are in `.perf-lab/native-scalar-candidate.sha256`. All six unlocked XlabDuo workloads passed in both candidate passes and reported `aot_installed=0`; SwiptermKit reported `jitEnabled=false` and `jitActive=false`. Medians in `.perf-lab/oos-native-scalar-fma-unlocked/report.txt` (baseline, SwiptermKit, candidate) were Node 3.98/2.12/4.00 seconds, image 1.74/0.86/1.74, crypto 2.49/1.29/2.52, SQLite 0.37/0.26/0.37, shell 0.38/0.29/0.38, and Git 0.72/0.60/0.69. There was no robust broad gain from adding ~21.6 KiB of text, so the inline helper expansion was removed and the verified scalar-FP checkpoint restored. Sources and frozen artifacts are retained in `.perf-lab/rejected-native-scalar-fma`; the earlier locked-device launch is kept separately in `.perf-lab/oos-native-scalar-fma`.

The actual AArch64 preserve-none ABI was verified independently in `.perf-lab/handler-abi-layout-probe.s`: CPU `x20`, memory `x21`, block `x22`, instruction index `w0`, step budget `w23`, packed exit in `x0`. A review's suggested ordinary AAPCS argument mapping was not adopted. The next scalar experiment operates on existing decoded `op1` operands inside `.executeDecodedUserScalar(.fast)` only; it does not change payload meaning or handler ABI.

### Rejected: guarded non-31 scalar arithmetic (2026-11-26)

The direct-register fast path for add/sub immediate and add/sub register forms, with fallback whenever an operand register was 31, was functionally safe: `native-simple-alu-smoke.log` passed 13/13 steps and 283/283 tests, and the directly invoked matching test binary ran `TINYARM_DIFFTEST_PROGRAMS=2000` through `native-simple-alu-2000.log` (283/283). Inputs, source snapshot, test binary identity and the frozen `AOT=0` app are preserved in `.perf-lab/native-simple-alu-inputs.sha256`, `.perf-lab/native-simple-alu-source`, and `.perf-lab/apps/native-simple-alu.app` (`__text` 2,397,580 bytes).

The valid awake-phone interleaved report is `.perf-lab/oos-native-simple-alu-awake/report.txt`; all expected steps returned zero, both candidates reported `aot_installed=0`, and SwiptermKit reported JIT disabled/inactive. Baseline/SwiptermKit/candidate medians were Node 3.97/2.14/4.03 seconds, image 1.74/0.87/1.75, crypto 2.50/1.29/2.52, SQLite 0.36/0.26/0.37, shell 0.38/0.29/0.38, and Git 0.74/0.60/0.67. The earlier locked-launch log in `.perf-lab/oos-native-simple-alu` is not a timing result. Although Git improved in these two passes, the intended major workloads did not improve robustly, so the arithmetic guards were removed and retained only as experimental artifacts in `.perf-lab/rejected-native-simple-alu` and the frozen app.

Handler-table inspection of the frozen scalar-FP baseline found 160 real decoded-kind entries. Slot 78 (`add_imm64`) maps to the 108-byte handler at `0x1002358c4`; slot 92 (`cmp_shifted32`) maps to its 264-byte handler at `0x100163948`. These were recovered through `dyld_info -fixups`, not inferred from compiler-generated `struct_N` names. The latter name happens to contain `threadedGeneralHandler`, although identical-code folding shares the actual user-scalar compare; its source semantics still resolve 31 as ZR. The add-immediate handler already has specialized SP handling and no runtime kind switch. See `.perf-lab/baseline-add-imm64-handler.s` and `.perf-lab/baseline-cmp-shifted32-handler.s`.

The next experiment changes only `cmp_shifted32/64`: native CMP plus `mrs nzcv`, with the former software flag arithmetic as fallback. Native-only references and state-aware CPU cases cover both widths and register-31-as-ZR. It passed its focused native tests and the full 13/13-step, 284/284-test smoke gate. No payload or handler-table ABI change was made. Its verified app is `native-compare-flags.app`, with `aot=0` and `__text` 2,388,752 bytes (3,052 bytes less than baseline); performance is assessed separately from correctness.

### No-AOT native table lookups (2026-11-26)

The later scalar/helper trials were archived rather than retained as broad wins. Whole-device profiling with process/thread filters now provides better evidence. The earlier apparent hot logger was a resolver attribution error: unrelated kernel frames were being mapped into the chosen binary. `tools/device-perf/tprof.py` now restricts that fallback to the binary's symbol-code range; resolved stack evidence is preserved under `.perf-lab`.

Actual handler mapping identified `Cpu.execVectorTableLookup` as a real 4.0% filtered-profile helper in a scalar byte-loop. A native ARM64 TBL/TBX implementation now covers contiguous 1–4-register windows, retaining the portable path for wraparound, unsupported encodings, unavailable FP/SIMD, and non-ARM64. Source and API details are in `.perf-lab/native-table-status.md`.

The first generic vector-operand inline assembly passed debug tests but failed optimized host/ISA/iOS builds because LLVM allocated nonsequential registers for table lists. It was rejected. The revised helper loads explicit sequential registers, declares the Zig 0.17 scratch-register clobbers, preserves TBX destination data and writes the CPU destination only after return. It passes 10/10 native helper tests, 287/287 CPU tests and a genuine standalone 2,000-program run. Optimized host/ISA-diff and non-ARM Haswell builds pass; a normal Node guest run has all four expected `rc=0` results.

The frozen app is `.perf-lab/apps/native-tbl-seq.app`, with build metadata `aot=0`. Matched isolation measurements in `.perf-lab/oos-native-tbl-isolation/report.txt` compare unchanged baseline, previous sidecar, table candidate and unchanged Swiper harness. All eight passes returned zero for all six workloads; TinyARM has `aot_installed=0` and Swiper has all JIT flags false in the top-level current logs.

Median seconds (baseline, previous sidecar, table, Swiper JIT-off) are Node 4.00/3.96/3.63/2.12, image 1.75/1.70/1.65/0.86, crypto 2.52/2.52/2.51/1.31, SQLite 0.37/0.38/0.38/0.27, shell 0.38/0.38/0.38/0.28 and Git 0.73/0.71/0.74/0.58. Relative to the immediately previous sidecar, the table helper reduces Node time by 8.3% and image by 2.9%, with other results near neutral or small regressions. Retain it as a verified workload-specific improvement, not proof of universal gains or parity. Node is still about 1.71x Swiper, image about 1.92x, and crypto about 1.92x. Future percentage estimates must come from measured execution bodies rather than assuming many small helper changes compose into another 2x.

### Native widening by-element arithmetic (2026-11-26)

`execVectorLongByElement` was identified by actual handler mapping and image opcode frequency as another per-lane portable helper. The native path covers all six signed/unsigned widening by-element multiply/accumulate/subtract operations, with explicit legal selector cases and the full original reference fallback. Static host inspection contains the expected 144 vector forms; unrelated scalar UMULL is excluded. No runtime JIT, payload-layout changes or new AOT regions were introduced.

The candidate passed native debug and optimized tests, integrated 289/289 CPU tests, and a genuine matched-binary `TINYARM_DIFFTEST_PROGRAMS=2000` run. Optimized host/ISA-diff and non-ARM Haswell builds passed, as did the ordinary four Node checks. Frozen app identity is `.perf-lab/apps/native-long-element-final.app` (`native-long-element-final-app.sha256`), with `aot=0`. Detailed iteration and semantics are preserved in `.perf-lab/native-long-element-status.md`.

In balanced XlabDuo comparisons against the immediately prior native-table app, all six workload records returned zero for all eight passes. Top-level TinyARM logs show `aot_installed=0`; Swiper JIT flags are all false. Median seconds in `.perf-lab/oos-native-long-element/report.txt` are baseline / native-table / by-element / Swiper: Node 4.06/3.67/3.62/2.16, image 1.78/1.69/1.67/0.86, crypto 2.56/2.54/2.53/1.31, SQLite 0.38/0.39/0.38/0.27, shell 0.39/0.39/0.38/0.29, Git 0.75/0.74/0.76/0.59.

The isolated by-element effect is only about 1.4% less Node time and 1.2% less image time, with a small Git regression. It is a small investigated native-path improvement, not a universal speedup or a path established to another 2x. The next investigation is whether common scalar-FP raw-instruction and operand handling has a materially larger addressable cost. Raw instruction counts are not time profiles and will not alone justify another helper.
