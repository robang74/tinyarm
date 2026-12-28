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

## The browser JIT (December 2026)

Notes on the WebAssembly JIT (`src/tinyarm/wasm_jit`, `web/tinyarm-jit.js`). Every guest
core is a worker with a table of its own, and every compiled region is one wasm module.
The engines differ so much that most of what follows holds for one of them only.

### How it was measured

- **Guest work:** Clang 21 compiling one large C file at `-O2` (22,000 regions, a flat
  profile: the hardest case), a build of 16 programs with GCC and LTO on 8 cores,
  PractRand, and Geekbench 6. For floats and V registers a game that draws every pixel on the
  CPU (Arrakis for VioletOS), with fixed scenes and a checksum of the pictures.
- **Hosts:** Chromium on an x86-64 desktop (Core i9), Brave on an Android phone, Safari on an
  iPad (M4).
- A phone needs minutes to cool between runs, or the second run looks slower than it is.
- V8 with `--perf-prof`, and `perf stat` with the top-down events, show what the machine
  code waits for. On the desktop it was the front end: instruction cache, instruction TLB
  and branch predictors, not the execution units.

### What worked on V8

| Change | Effect on Clang (desktop) and why |
|---|---|
| One pool of slots for all cores | A single busy core had 1,536 of 12,288 slots and evicted all the time: 105 s, and 78 s with room. |
| Same bytes on every core | V8 gives equal modules of one process the same machine code. A region therefore holds nothing that depends on its core (the caller marks its slot as used), and a core that compiles a region another one has follows that core's choices. |
| Leaving out code that never ran, and blocks another region has | Less code for the same work: about a tenth of the blocks were in another region already. |
| Guest state in `Cpu` between blocks | Locals that live across a region's blocks cost V8 spills, moves and phi nodes at every join. Now a register is in a local only within its block or its inner loop, and flags are left as operands (`parked`). |
| V registers in `Cpu` between blocks too, scalars in `f32` and `f64` locals, `FCMP` as pending flags | The game's frame 114 ms -> 101 ms (one core). A scalar no longer goes through a vector, and a compare followed by its branch makes no flags. |
| Hot loops as one region | 101 ms -> 78 ms, no change for Clang. Where a chunk of the budget ends is a sample. When samples show code going round through several regions, those are built again as one of up to 96 blocks and 1,536 instructions. |
| Exits that go straight to the next region | A constant place in the transfer cache instead of a common epilogue. |
| Branch hints | `metadata.code.branch_hint` moves slow paths out of the hot code. |
| Optimizing a region at once | V8 tiers a function up after thousands of visits in slow code. A loop that only the warm-up call runs uses up that budget in microseconds. |
| `sp`, `nzcv`, `x0`... first in `Cpu` | One-byte offsets on x86-64. |

### The limit that ends pages on V8

- Linux by default, and Android, allow a process 65,530 memory mappings (`vm.max_map_count`). When
  a change of V8's code space needs one more, V8 ends the page ("Decommit Wasm code space" and
  similar), which looks like a lack of memory and is none.
- An optimized module takes two or three mappings, because V8 unmaps the code of its first
  compiler, which lies in the middle. V8 returns all of them with the module.
- That needs a full garbage collection (mark-compact) of *every* worker that had the module. V8
  hardly starts one here: to it a module is a few hundred bytes. Minor collections, which v1.7.10
  caused, never find a module dead. A crash record showed about 13,500 modules in one worker, of
  which at most 6,144 were in use.
- So the engine counts what it drops, and has the host start a collection when it is time
  (`collectIfDue`, `_fullGc` in `web/tinyarm-jit.js`). An untouched resizable buffer that brings
  V8's external memory over its limit starts the marking. V8's threads mark while the guest runs
  on, and later compiles end the collection, with a pause of 3 ms.
- Since 15.3 V8 lets go of dead modules only when the next mark-compact starts, because a worker
  that never returns to its event loop does not sweep. That is most of what a start costs: with
  eight Clangs 4 ms on the desktop and 11 ms on the phone, at most 37 and 78 ms; with eight
  programs that share no code 14 and 46 ms, at most 172 and 478 ms, or 7% and 9% of the time.
- V8 charges each worker with the shared memory (4 GiB here), sets its limit at least a tenth
  above that (more, the faster the worker allocates), and looks only when the total is higher than
  ever since the last mark-compact. So the buffers grow in steps of 128 MiB, and one of 512 MiB
  starts the marking. It takes several times as long as another of its size right after it, which
  tells the host that V8 has started: with eight Clangs at least 0.16 ms on the desktop and 0.26
  ms on the phone, where others mostly take 0.005 ms. But the first buffer after guest code is
  slow at any size (0.07 and 0.1 ms), so a small one goes first. Without it the host saw starts
  that were none, and the phone rose to 51,900 mappings.
- Linux and Windows count untouched buffers as memory in use, and Chrome's sandbox on Linux allows
  a process 8 GB on machines with up to 16 GB of RAM. So each buffer is freed at once, and one
  core collects at a time.
- While V8 marks, another buffer does nothing until 2.3 GiB (with 4 GiB of guest memory; 640 MiB
  with 256 MiB). Then V8 collects within the allocation and counts the buffer for its next limit.
  From there the buffers climbed to 8 GiB, and ended the page where that is all it may have. So
  they stop at 1 GiB. If none started the marking, small arrays for 2 ms mostly end the one that
  runs, and the buffers start again. Each call that still started nothing lets the next one go 128
  MiB further, in case V8's limit is higher for another reason.

| Eight Clangs on the desktop, as a phone | Time | Mappings | Memory |
|---|---|---|---|
| 6,144 slots, minor collections (v1.7.10 on Android) | 126 s | 57,600 | 2.8 GiB |
| 6,144 slots, full collections (an early version) | 136 s | 21,900 | 2.0 GiB |
| 12,288 slots, minor collections (v1.7.10 elsewhere) | 79 s | 46,200 | 2.6 GiB |
| 12,288 slots, full collections | 80 s | 28,700 | 2.1 GiB |

- On an Android phone (Snapdragon 8 Elite Gen 5, 8 guest cores) eight Clangs take 184 s instead of
  265 s, with at most 35,000 mappings. All of Geekbench 6 runs; before, its multi-core part ended
  the page.
- Eight programs that share no code, with 4,000 functions each, are the hardest case: 24,000
  mappings instead of 64,100, and a third more work in the same time.
- Not every call starts a collection: with those programs one in six found V8 still marking. And
  one start in twenty was none, only a slow buffer. The next call makes up for both.
- It needs Chrome 114 (May 2023), whose JavaScript can free a buffer at once. In older ones the
  limit can still end the page (not tested).
- V8's own repair is Chromium change 9044731, still open in December 2026.

### What worked on WebKit

- JavaScriptCore's memory for machine code is fixed: 372 MiB for WebAssembly, on a Mac and
  on an M4 iPad alike. A region that is due for its first compiler (BBQ) when that is full
  stays in the interpreter for good, 4 to 20 times slower, and nobody is told. Its best
  compiler (OMG) works on helper threads, and what waits for it keeps its memory: 1,600 new
  modules a second from four workers filled it on the iPad, 200 a second did not. So regions
  are padded beyond the size that JavaScriptCore optimizes, and only hot ones are compiled
  again without padding. Without any padding Luma's boot took 110 s in place of 92.
- Dead OMG code goes like any other, once it is collected and swept. So a promotion ends with
  its region, and regions are promoted after 1 M instructions (without a loop 256 K) in place of
  16 M and 4 M: Luma's boot on the iPad takes 59 s in place of 65.
- One pool of slots and one of promotions for all cores help here too, but the sums must
  stay as they are: with 15,360 slots and 7,680 promotions Safari on an iPad fell off that
  cliff in the ninth test of Geekbench 6, and without padding in the fifteenth.
  Since the host frees all dead code (below), 24,576 slots in place of 8,192 run through, and
  Clang on 8 cores takes 349 s in place of 369. But on a Mac live and dead code then took up to
  310 of the 372 MiB, so the limit stayed.
- What makes JavaScriptCore collect must not touch fresh memory: 32 new buffers of 256 MiB
  each time took 6 ms in a new page, and up to 350 ms in one that had run a machine before.
  Luma's boot there took 153 s, 212 s, and once more than 330 s.
- Guest state in `Cpu` between blocks, as on V8: the game's frame took 56 ms instead of 67 ms
  (drawn by four cores), Clang 138 s instead of 140 s. It was long left out because the first
  compiler keeps locals in memory anyway, but nine tenths of a game run in optimized code.
- Safari has relaxed SIMD, the only fused multiply-add of WebAssembly, since 27.3 (December
  2026). Before that every `FMADD` and `FMLA` went to the interpreter, and the game made 0.2
  pictures a second instead of 7. Now it is put together from ordinary operations: for floats a
  sum in doubles, with a way out of line for the sums that a double cannot decide, for doubles
  the algorithm of Boldo and Melquiond. `tools/isa-diff/web.mjs --without-fma` tests it.
- That code is long: 380 `FMADD` in a row do not fit into the buffer for one module. A region
  that does not fit is compiled again with half the instructions (`too_long` in the
  statistics). Before, it was refused again and again, and the loop stayed in the interpreter.

### Dead code on WebKit

JavaScriptCore frees the code of a dropped region late or never, and the more memory the guest
has, the later. Geekbench 6 on 8 cores with 3,800 MiB filled the 372 MiB in its multi-core part.
There are three reasons:

- Only a full collection finds a module that has survived one before. To JavaScriptCore each
  handle of the guest's shared memory is as large as that memory, and it collects when the
  heap has grown in proportion. So with 4 GiB full collections are rare. In a test with a small
  guest all looks well.
- A collection only marks. The code goes when the module's place in the heap is swept: when a
  new module needs the place, or on a timer of the event loop, to which a core never returns.
- When a region gets OMG code, its BBQ code goes to every thread of the page, and is freed when
  all of them have collected since. A core that rests does not.

So the host makes JavaScriptCore collect after 256 dropped regions of a core, and after 256
promotions of all (`_collectStep`, `gc_promotions`). Handles of the guest's memory, first held and
then not, start a minor and a full collection, whatever the size of the guest. Then copies of a tiny
module take all free places at the same time, which has them swept, and a second collection
frees these places. It has to be all: the search starts at the first place each time, so with
too few copies the same dead modules stay for ever. The five steps take about 5 ms
together on an M1 Max: one per compile after dropped regions, all at once after promotions.

Before Safari 27 a clone of shared memory was a copy. Where `clonesShare` is false, a buffer of
256 MiB that nobody touches changes hands instead, as often as the size of the guest's memory asks
for. Never clone the guest's memory without that check.

| Regions that are replaced, 2,000 live, a guest of 4 GiB | Machine code |
|---|---|
| Live regions | 17.0 MiB |
| 3,000 replaced, no collections asked for | 42.1 MiB, and rising |
| 3,000 replaced, v1.8.0's way (buffers of 256 MiB) | 21 to 22 MiB |
| 3,000 replaced, `_collectStep` | 17.1 to 18.5 MiB |

The promotions weigh more. With 100 live regions, 2,400 promotions beside a core that rests left
21.7 MiB, and 3.7 MiB if that core collects too.

The threads of the page that run no core need collections too. One that makes 200 small objects
30 times a second has them by itself. A quiet one never does: on violetos.dev the worker for the
network had its last one 11 s after the start. So core 0 sends a message on the channel
`tinyarm-collect` each time, and each such thread, the page's own included, has to collect then.
GUIDE.md ("Browser demo") has the lines for it. Beside a quiet page and a quiet worker 3,000
promotions left 26.5 MiB, and 2.9 with the lines in both. One of the two is not enough.

What a thread needs depends on what is in its heap. A buffer that nobody touches counts again each
time it changes hands: 8 times 32 MiB are enough for most threads. One that holds the guest's memory
needs more, for the first of the reasons above: 256 times for each GiB. More than that only costs
time, as each move starts a collection: 32 GiB of moves with a guest of 256 MiB stopped the page for
5 to 89 ms.

The buffer is kept, as a new one of 256 MiB can take 11 ms, and it is small, as to JavaScriptCore it
is in use: it waits for about as much garbage before it collects by itself. A thread that then made
40 MiB of arrays per second for 4 s, Safari 27.3 on an iPad M4:

| Moved at each message | Garbage at most | Stops the thread for | For, after 1 GiB was used and freed |
|---|---|---|---|
| Nothing | 7 to 8 MiB | | |
| A kept buffer of 256 MiB, 4 times | all 160 MiB | 0.5 to 2.0 ms | 0.5 to 8.6 ms |
| A new buffer of 256 MiB, 4 times | 69 MiB | 1.9 to 2.6 ms | 5.5 to 11 ms |
| A kept buffer of 32 MiB, 8 times | 34 to 38 MiB | 1.4 to 3.1 ms | 1.4 to 2.2 ms |

All three collected each time, and the last one also in an audio worklet (2 ms), in a page with
960,000 objects, and in a thread that held 3.8 GiB of guest memory with 969 moves (2 ms).

| Geekbench 6, 8 cores, 3,800 MiB, Safari 27.3 on an iPad M4 | v1.7.9 | v1.8.0 | v1.8.1 |
|---|---|---|---|
| File Compression, Navigation, HTML5 Browser, multi core | 37, 17, 30 s | 138, 69, 88 s | 20, 13, 21 s |
| PDF Renderer, multi core | 60 s | 335 s | 33 s |
| Single / multi core | 252 / 527 | stopped by hand here | 412 / 1,044 |

Geekbench 7 there, with 4 cores and 4,028 MiB: v1.8.0 had not finished after two hours (Video Encoder
387 s, Text Processing with 4 cores 728 s). v1.8.1 ends after 48 minutes with 282 / 702, and these
two take 33 and 49 s.

To measure it, `JSC_logGC=1` shows the collections of each heap. A synchronous `XMLHttpRequest`
in a worker lets the timers run and hides the effect.

### Guests of nearly 4 GiB

WebAssembly has 4 GiB for the guest and the emulator together. The slots of a core get their
memory in chunks of 512 (364 KiB), and beside a guest of 4,028 MiB there is room for 34, where
four cores could use 96.

- Until v1.8.0 who came first had them, for ever. A core that began late kept 512 slots,
  compiled the same regions again and again, and took twice as long.
- Now a core that needs a chunk asks for one (`askForChunk`): a core that rests (has compiled
  nothing for 1 s), or the one with the most if that has at least two more. It gives its last
  chunk between two regions (`giveChunk`), straight to the one that asked, not to the allocator.
- A core that only sleeps between its turns looks the same. If it wants a chunk back soon after it
  gave one, that time doubles, up to 4 s, or 32 s if it wants it back at once.
- One Clang on each of four cores of a phone (Chromium, 34 chunks): the slowest core took 26 s
  and the others 13 to 14, now all take 13 to 14. The whole test ends after 170 s in place of 207,
  with 125,000 regions compiled in place of 186,000.
- With 8 cores and a guest of 3,960 MiB four of the phone's cores had one chunk each and ran at half
  speed. Geekbench 6 there gives 145 / 634, before 147 / 549 (one run each, both slowed by heat).

| Geekbench 7, 4 cores, 4,028 MiB, Chromium on a Core i9 | Single / multi core | Time |
|---|---|---|
| v1.8.0, three runs | 198 / 590, 225 / 621, 231 / 604 | 3,643, 3,269, 3,195 s |
| v1.8.1, four runs | 238 / 676, 239 / 680, 240 / 675, 242 / 668 | 2,865 to 2,870 s |

### What the rules cost when they are wrong

- The pool's limit on V8 counts different modules. Counting slots instead refuses room that
  equal modules do not take; counting nothing lets the live modules grow to several times
  the pool. A core above its even share gives up more than one slot when it needs one.
- "Never ran" must be true. Code before a system call, or behind a branch in the middle of
  a block, once counted as never run: loops through it were up to nine times slower.
- A region that leaves with parked flags must say so to whoever stores the guest's flags
  next. `SVC` did not, and wrote the marker into `SPSR_EL1`. Streams of single instructions
  cannot find such errors; `tools/isa-diff/loops.py` and
  `acceptance/virt-guest/syscalls.S` can.
- Both ways out of a memory lookup must start from the same flags. In a loop of one block the
  way for a failed lookup took them as the other way had left them, and a branch after it
  could go wrong. `loops.py` makes such loops now.

### What did not work

| Attempt | Result | Why |
|---|---|---|
| Direct links between regions (V8) | No gain | The transfer cache hits nearly always, and its load is cheap next to the indirect call. |
| A typed table of fixed size | No gain | The checks it saves are predicted. |
| Several regions in one module | 10 s slower | More code per hot path, and a module is freed only as a whole. |
| Raising the compile threshold while the pool churns (V8) | Slower | Interpreting costs more than compiling. |
| One large buffer, or one that cannot be had, to make V8 collect | No collection, or an exception | V8 starts marking only at a new maximum, and ends it at a later allocation. |
| Ending V8's collection at once, with small arrays | Eight Clangs 83 s instead of 79 s, 0.5 GiB more memory | V8 marks 64 KiB per array of 64 KiB, and its heap grows by the arrays. |
| Buffers of 512 MiB that V8 frees itself | Pages with 8 GB of memory at most ended | Each core held 1 to 5 GiB, some of it until its next collection. |
| `new WebAssembly.Memory` when all fast ones are taken, to have WebKit collect at once | Works, 2 ms | It uses up the page's fast memories (3 on iOS), and a machine that starts after a reload could get a slow one. |
| Half the slots on Android | Eight Clangs 136 s instead of 79 s | The cores compile nearly three times as often. |
| Hot loops as one region on WebKit | The game's frame 62 ms instead of 57 ms | One of the passes gained a quarter, the largest one lost more. |
| Raising WebKit's threshold by one step at most | One Clang 81 s instead of 83 s, eight Clangs 336 s instead of 259 s | With many busy cores, compiling costs more than interpreting. |

### Where to continue

- The interpreter and the runtime still take a fifth of Clang's time, compiling a seventh.
- A load pair or a group of accesses that crosses a page ends in a second compile without
  grouping: 6,000 in one Clang run.
- Firefox keeps its even share of 2,048 slots per core, and one busy core interprets about
  half of Clang. With a common pool of 4,096 slots, the back-off of WebKit and a warm-up
  call that has Ion optimize a region at once, Clang took 143 s instead of 165 s. That
  doubles the machine code in a process that may have 2,044 MiB of it, so it needs long
  runs on many cores first.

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
