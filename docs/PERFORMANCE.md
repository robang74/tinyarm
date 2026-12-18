# Performance work: what worked, what did not, where to continue

Notes from the October 2026 optimization rounds for JIT-heavy guests (Node, Bun,
Codex) on Apple cores. All numbers come from an iPhone 16 Pro (A18) unless
stated otherwise.

## How it was measured

- **Target:** the tinyarm-ios harness (`../tinyarm-ios`), running the vibeduo
  guest pack with `-smp 6`, on the `vercel` part of the JIT suite
  (`sh /workspace/jit/run.sh vercel`, Node `vercel whoami` and `--help`).
- **Metric:** total CPU cycles from Instruments' CPU Counters template
  (`xctrace record --template 'CPU Counters' --launch -- dev.trylle.tinyarm-harness ...`).
  The work is fixed, so cycles compare across builds. Two runs of one build
  agree within about 1%, while wall time on the phone varies 5–10%.
- **Counting modes:** `delivery` mode adds the front-end stall breakdown
  (`delivery_latency_icache` is the instruction-cache share used below), and
  `bottlenecks` gives the top-level slot split.
- **A/B discipline:**
  - Build each variant as its own app first; build only, no install.
  - Run the variants interleaved (A B A B), and let the phone cool to the
    nominal thermal state before each run (harness flag `-cool`).
  - Sequential runs without cooling showed fake 5–10% losses from throttling.
- **With and without AOT:** always measure both. AOT code and interpreter
  handlers compete for the instruction cache, so a change can win in one mode
  and lose in the other.
- **Freeze the source for device builds.** `build-variant.sh` builds from
  an rsync copy of the worktree. The AOT shards compile as separate objects. If the `Cpu` layout changes
  while a build runs, the shards no longer match and `aotShardsMatch` turns
  AOT off without any error. The run then looks like plain interpretation:
  about 360G cycles, i-cache stalls about 0.1.
- **Scripts:** `tools/device-perf/` (see its README). The results directory
  is `.perf-lab/`, which is git-ignored.
  - `build-variant.sh NAME DIR` builds a harness app from a frozen copy of
    the source.
  - `cc-ab.sh MODE A B ...` records CPU Counters for each app in turn and
    prints the counter totals.
  - In vibeduo, `scripts/e2e-ab.sh` runs the app e2e A/B.
- **Check before merging:**
  - `zig build test`, also with `TINYARM_DIFFTEST_PROGRAMS=2000`. Difftest
    compares the engines, AOT included.
  - On a Mac build with the vibeduo regions (`-Daot-blocks=...`):
    `smp-torture` and `smp-torture-llsc` with 4 cores, plus the vercel,
    compute, codex and shell suite.
  - In the vibeduo app on the phone: the e2e `vercel` case.

## Where the time goes

- **Without AOT:** the threaded interpreter is front-end and branch bound. In
  the `bottlenecks` slot split, 37% of slots go to delivery and 26% are
  discarded, three quarters of those by mispredicted indirect handler
  dispatch. Cost follows the number of dispatches.
- **With AOT:** the 12,000 hottest blocks (vibeduo's `regions.zig`) are
  compiled into the binary. Region code was 47 MB, and instruction-cache
  misses were the main stall, about 0.95 against about 0.1 without AOT.
  Memory instructions make up about 75% of region code.

## Results

CPU cycles for the `vercel` work. Each step is measured against the previous
one.

| Commit | Change | With AOT | Without AOT |
|---|---|---|---|
| a425a38 | FP/SIMD fast path for interpreted code | | |
| 859a838 | General handlers skip the pc write and exit checks where no executor needs them | | |
| 73794fc | TLBI by VA drops one user page, not every translation; revalidations 25.4M → 3.6M | | |
| 5ddeddf | About 30 specialized fast kinds for slow, frequent forms | | −4.5% |
| 7a42ff3 | Superinstructions, 64 + 64 pairs | −0.6% | −7.8% |
| e9c796f | Dense AOT: only the `.fast` path inline, everything else out of line | 311G → 291.6G | |
| c4b4b4a | Page cache tags carry the cache epoch (superseded by 5258fdd) | → 284.6G | |
| e06da5c | `preserve_none` threaded handlers | → 282.4G | 359G → 355G |
| e4b7aca | AOT stores stop the region only at block ends; SP misalignment goes to the slow path | → 277.6G | |
| 5258fdd | Leaner page-cache lookups | → 271.3G | |
| 800a32e | 256 + 256 superinstruction pairs | → 270.6G (noise) | → 343.4G (−2.8%) |
| vibeduo 55993d5 | 24,000 AOT blocks instead of 12,000 | → 257.0G (−5%) | |

- **Overall:** with AOT, 311G → 257G (−17%), and i-cache stalls about 0.95 →
  0.5. Without AOT, 360G → 343G.
- **AOT code:** about 47 MB → about 12 MB at 12,000 blocks. The vibeduo app's
  `__text` went from 59 MB to 30 MB while compiling twice the blocks.
- **Production:** the vibeduo app e2e on the phone. The warm `vercel whoami`
  median went from 8.4–8.7 s to 6.9–7.1 s, and `--help` from 600–800 ms to
  about 500 ms.

## What worked, and why

### Dense AOT regions (e9c796f)

- **Only the fast path inline.** A region expands each instruction's `.fast`
  path only: a page-cache hit, no translation and no fault bookkeeping.
- **One out-of-line slow path.** `.fast` raises `ThreadedSlowPath` before it
  changes any guest state. The region then calls `aotSlowUser` or
  `aotSlowGeneral` (one copy per shard), which runs the `.full` path. It
  returns the region's exit, or 0 to continue.
- **How often the slow path runs.** `aot_slow_steps` counts the calls (build
  with `-Druntime-profile`, read with `TINYARM_DUMP_EXIT=1`). It's about 0.2%
  of memory accesses in region code. That is far too often to leave the
  region on a slow path, but rare enough to call out of line.
- **Rare paths out of line.** Region exits (`threadedNextBlock`, through
  `aot_exit_user` and `aot_exit_general`), faults (`aotSiteFault`), and the
  code-page check on stores (`checkStoreCodePage`) all run out of line.
- **Each region knows its EL.** It asserts that `current_el` is its EL, so SP
  and tag selection fold.
- **One call site per instruction.** `aotSlow*` takes only
  `ThreadedSlowPath`, and other errors go to `aotSiteFault`. Passing the
  error code made LLVM copy each call block into every failing branch
  (47k calls for 29k sites).

### `preserve_none` handlers (e06da5c)

- Threaded handlers tail-call each other. Under the default calling
  convention every handler that made a call saved and restored x19–x28, in
  the prologue and at every exit.
- With `callconv(.aarch64_preserve_none)` (aarch64 only, `handler_cc`)
  prologues shrink to `stp x29, x30`. The arguments arrive in x20 and up,
  which survive calls to normal functions.
- This helped the interpreter too: −1.2% without AOT.

### Store-to-code detection at block ends (e4b7aca)

- A `.fast` plain store can change only `decoded_epoch`, and only when it
  hits a page with decoded code.
- Regions used to check after every store and exit right away. They now rely
  on the epoch checks at block transitions and exits.
- **Why this is safe:**
  - CTR_EL0 advertises DIC=0 (and IDC=1), so a guest must run IC IVAU and an
    ISB before it may rely on new code.
  - An ISB always ends a tinyarm block.
  - The interpreter keeps its per-store check.

### SP misalignment on the fast path (e4b7aca)

- `addressBaseVia(.fast, ...)` sends a misaligned SP to the slow path; the
  `.full` path raises the architectural fault.
- SP-relative accesses then raise only `ThreadedSlowPath`, so they need no
  fault call block.
- LLVM also learns that SP is 16-byte aligned, so aligned SP accesses lose
  their page-crossing check: 31.7k → 19.8k checks.

### Leaner page-cache lookups (5258fdd)

- **One cache line per slot.** The read and write entries of a slot sit side
  by side (`page_caches`). Both are in one cache line, and the base is within
  reach of a load immediate. The separate `read_cache` needed `mov` plus
  `add` per lookup.
- **Crossing check in the tag compare.** Lookups index by the access's first
  byte and compare the tag of its last byte (`lastByte`). A crossing access
  can't hit, because the slot of its first page can't hold the next page.
- **No epoch compare.** `bumpPageCacheEpoch` clears the page caches; a Node
  CLI run bumps the epoch only about 1,500 times on core 0. Tags compare as
  plain page tags.
- The device gain (−2.7%) was larger than the size cut suggests, because
  every access also does less work at run time.

### More AOT coverage once code was dense (vibeduo 55993d5)

- 24,000 blocks raise profile coverage from 81.7% to 88.2%, and for the
  vercel profile from 64.4% to 77.2%. The result is −5% cycles.
- The device AOT library builds in about 8.5 minutes.

### 256 + 256 superinstruction pairs (800a32e)

- Before dense AOT, 256 + 256 pairs cost +1.9% with AOT (i-cache stalls
  +38%), so 64 + 64 was kept.
- After it: neutral with AOT, −2.8% without.
- 128 + 128 measured −1.3% without AOT.

## What did not work

| Attempt | Result | Why |
|---|---|---|
| Longer blocks through conditional branches (exp-long-blocks) | No gain | Dispatch savings were small next to the extra exit logic. |
| Guest registers in host registers | Not built | Probes showed dependent register-file loads and stores cost almost nothing on the A18. |
| Hot-first region ordering in `regions.zig` | +3% | Layout by hotness did not reduce i-cache misses. |
| 256 + 256 pairs with the old AOT code | +1.9% with AOT | Instruction-cache pressure; fine after dense AOT. |
| Per-region frame in a `Cpu` field, so slow calls pass only `(cpu, site)` | +2.2%, +1% even with `preserve_none` | Stores at every region entry and an extra register pair cost more than the smaller call sites saved. |
| Code-page bitmap check out of line | Neutral | Kept for its smaller code. It runs for about 2.5% of guest instructions. |
| `storeToCodePage` out of line and fewer post-store checks | Neutral | Kept, and superseded by deferring the check to block ends. |
| 48,000 AOT blocks (2026-10-16) | Not measured then | The build ran for hours. The cause was not a shard: the main module's comptime copied its tables on every read (14abeca, 3a3e97f). Since then 48,000 blocks build in 10.4 min and 96,000 in 19.6 min; VibeDuo ships 96,000 (its docs/RUNTIME.md: `cargo install voff` on the iPhone Duo 18% faster than with 48,000, short commands unchanged). |

## Tools

- **Code-size attribution per guest instruction form:**
  1. Generate a synthetic regions file with one region per instruction form,
     each repeated 8 times, using samples from the real `regions.zig`.
  2. Build it with `-Daot-shards=0`, with the region body called through a
     volatile function pointer from `aotEntryHandler`, so that bodies are not
     inlined into entry handlers.
  3. Read the symbol sizes in region order and subtract a NOP region.
  4. Weight by how often each form appears in the real regions file.

  The scripts are in `tools/device-perf/aot-attribution/`; forms are
  classified with `llvm-mc --disassemble`:
  ```sh
  A=tools/device-perf/aot-attribution
  $A/gen.py ../vibeduo/native/tinyarm/aot/regions.zig .perf-lab/attr
  $A/build.sh . .perf-lab/attr       # about 3 min on the Mac
  $A/report.py .perf-lab/attr 30
  ```

  Examples. At e4b7aca with 12,000 blocks:
  - User `ldr x, [x, #imm]`: 124 bytes. Its hot path is about 14
    instructions.
  - `str x, [sp, #imm]`: 136 bytes.
  - `stp ..., [sp, #imm]`: 136 bytes.
  - `b.cond`: 20 bytes.

  At 800a32e with 24,000 blocks:
  - User `ldr x, [x, #imm]`: 101 bytes.
  - `stp ..., [sp, #imm]`: 133 bytes.
  - `str x, [sp, #imm]`: 130 bytes.
  - About 50 bytes per guest instruction on average, before region-level
    code.
- **Other device tools:** `tools/device-perf/` also has `abab.sh`
  (wall-time A/B), `kinds-ab.sh` with `micro/` (per-form microbenchmarks),
  `tprof.py` (Time Profiler summaries), `kind-effects.py` and
  `handler-kinds.sh`.
- **Superinstruction pairs:** `-Dcpu-profile=true` with `TINYARM_INSN_PROFILE`
  gives `el0_pair` and `el1_pair` counts.
  `tools/gen-superinsn-pairs.py N PROFILES...` writes
  `src/tinyarm/superinsn_pairs.zig`.
- **Instruction counts per region:** use `llvm-objdump -d` on a Mac build
  with the vibeduo regions, and look at the `aotRegionBody` symbols. The
  number of `bl _aarch64_cpu.aotSlow*` calls is the number of memory
  instruction sites.

## Where to continue

AOT at 800a32e averages about 19 host instructions per guest instruction, and
i-cache stalls are about 0.5 at 24,000 blocks. In rough order of expected
value:

1. **Cold blocks laid out inline.**
   - LLVM places each slow-call block (about 9 instructions) and each early
     exit (about 7) right after its hot path, so hot code is interleaved with
     cold code.
   - Hot/cold splitting would make hot lines dense without changing code
     size, e.g. LLVM's machine function splitter or `-hot-cold-split`. Zig
     does not expose these, and `@branchHint(.cold)` alone did not move the
     blocks.
2. **Per-core memory.**
   - Each core's DecodedCacheStorage (32,768 decoded blocks, the code-page
     tables, `aot_links`) costs about 18 MB, all written by `reset()` at
     start: a 6-core VM spends ~110 MB of host memory before the guest uses
     any (2026-10-30, `/usr/bin/time -l`, 1 core 99.7 MB, 6 cores 190.4 MB).
   - An empty block that is all zeros would let the array stay untouched
     zero pages until code fills it. Today an empty slot has tag all-ones,
     and a zero tag would match pc 0; storing tags inverted (`~pc`) makes
     zero memory mean empty, but the tag is read in ~47 places (decoded
     blocks, TLB, page cache, AOT links).
   - Or size the cache by core count, after measuring the hit rate per core
     (the fills and conflicts in `TINYARM_SMP_STATS` with profiling on).
3. **Duplicate slow paths.**
   - `aotSlowGeneral` and `aotSlowUser` are compiled into each of the 8 shard
     objects: 1.9 MB of cold code.
   - Export them once from the main module and reference them with
     `@extern`.
4. **Calling convention for slow calls.**
   - A slow call needs 5 argument moves, because region values sit in x19
     and up while the callee wants x0–x5.
   - A `preserve_most`-style convention, not available in Zig 0.17, or a
     slow path that takes the region's own registers would cut each call
     block to about 3 instructions.
   - The frame approach above lost at run time.
5. **SP writeback select.**
   - Pre/post-index SP writeback re-reads `current_el` after the guest store,
     because the store may alias `Cpu`. That costs a 7-instruction select.
   - Computing the SP slot pointer before the store would fold it; about
     1,200 sites.
6. **Interpreter without AOT.**
   - Still dispatch bound. 256 pairs gave −2.8%; 512 pairs, or triples for
     the hottest chains, have not been tried.
   - Check i-cache with AOT every time.
7. **Out-of-sample workloads.** The regions come from profiles of the same
   workloads used to measure. Check AOT gains on a workload that was not
   profiled before raising the block count again.
