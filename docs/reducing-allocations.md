# Reducing allocations, copies and memory

A plan for finding and cutting heap allocations on hot paths, needless
copies of data, unsafe references, and memory waste or leaks, in tinyarm and
its embedding (`lib.zig`, the iOS app). It starts with what was found on
2026-10-29 and lists the steps that remain, each with how to find, measure
and fix.

## What started this

Building the device library with 48,000 AOT blocks took more than two hours.
The main module thrashed with 57 GB in macOS's memory compressor. The cause
was comptime code, not the shards:

- **Reading a comptime `var` array copies all of it** (Zig 0.17). `aot_lookup`
  probed `table[slot]` in its insertion loop, so each of 48,000 insertions
  copied a 512 KB table: about 100 GB in all. Stores are cheap; reads through
  a pointer (`const slots = &table; slots[slot]`) are cheap too.
  - Measured on a 128 KB table with 12,000 insertions: indexing the array
    takes 5.9 GB and 4.4 s, through a pointer 108 MB and 0.4 s.
- **`out = out ++ x` in a loop** copied the list so far each time: quadratic.
  `aot_blocks` is now filled in place at each region's first block.
- With both fixed (14abeca), the 48,000-block device library builds in
  10.4 minutes with a 5.3 GB peak.

### Audit of the same pattern (done)

- **Fixed:** `aotBlockStarts` read its `is_start` var array in a fixpoint loop,
  once per region. It is small per region (median 9 words, at most 1,024), but
  it runs for every region: the sum of squares is about 21 million at 96,000
  blocks. It now reads through a pointer.
- **Fine as they are:**
  - The handler tables (`threaded_handler_table`, `threaded_full_handler_table`
    and the general ones) and the superinstruction pair tables
    (`fused_pair_index`, `general_fused_pair_index`) are only stored to.
  - `crc32Table` writes through `&table`.
  - `aot_region_first_block`, `aotShardTable` and `aot_inline_handlers` are only
    stored to.
  - `aot_shard_first_block` reads its array, but it has 17 entries.
- **No other `++` appends** remain in `src/`.

### Spot check of runtime copies (done)

Hot-path code reaches `DecodedBlock` (about 0.5 KB), `BlockLinks`,
`TlbEntry` and `PageCacheEntry` through pointers. `DecodedInsn` (16 bytes)
is passed by value, which is fine. This was a grep, not a proof; step 2 below
makes it systematic.

## Hot paths in scope

| Path | Where | Why it matters |
|---|---|---|
| CPU run loop: decode, dispatch, block links, AOT lookup | `aarch64_cpu.zig` | Every guest instruction |
| TLB and page cache | `aarch64_cpu.zig` (`tlb_*`, `page_cache`) | Every guest memory access |
| SMP: TLB shootdown, IPIs, WFE/WFI, barriers | `smp.zig`, `aarch64_cpu.zig` (`smp*`) | Every DSB after a broadcast TLBI; parallel builds |
| virtio queues: block, net, console, ports | `virtio_runtime.zig`, `virtio_queue.zig` | Disk and terminal I/O |
| Network bridge (wsproxy, VibeNet) | `network.zig` | Every packet; `cargo` and `npm` downloads |
| 9p server (`/workspace` and other shares) | `ninep.zig` | Every file operation on a share |
| Snapshots: save, restore | `snapshot.zig` | App suspend and resume on iOS |
| Embedding: VM start and stop | `lib.zig`, `main.zig` | The app starts and stops many VMs per process |

## 1. Allocations on hot paths

### Find

- **Inventory (first pass, 2026-10-29).** The CPU core allocates only at setup.
  Per-request allocations are in the device paths:
  - `network.zig`: one allocation per frame and one copy per packet
    (lines 276, 307, 452, 521, 610).
  - `ninep.zig`: per request, a request buffer (573), a reply payload list
    (586), a reply buffer (936), path copies in walks (856) and path joins
    (1178–1184).
  - `virtio_runtime.zig`: per net packet and frame (558, 609), and per console
    or port read larger than the stack buffer (816, 888).
- **Counting allocator.** Add a build option (`-Dalloc-stats`) that wraps the
  allocator handed to the runtime. Per call site (`@returnAddress()`), it counts
  calls, bytes and live bytes, and prints the top sites at exit
  (`TINYARM_ALLOC_STATS=1`). Off by default and compiled out when off.
- **Static check.** Grep `src/tinyarm` for `alloc`, `create`, `dupe`, `append`
  and `ArrayList` in functions reachable from the run loop and the device
  `poll` paths. Keep the list in this file, so new ones stand out in review.

### Measure

- **Workloads:** boot, `npm install` of a mid-size project (network and disk),
  `cargo install voff` with `-smp 6` (network, disk, SMP), `git clone` and
  `rg` on a 9p share, and an idle terminal (console).
- **Numbers per workload:** allocations per second, bytes per second, and the
  top 10 call sites (from `-Dalloc-stats`), plus host CPU time in `malloc` and
  `free` (Instruments Time Profiler on macOS, `xctrace` on the phone).
- **Tools:** Instruments' Allocations template on the macOS CLI, and
  `MallocStackLogging=1` with `malloc_history` for call stacks.

### Reduce

- **Network:** a fixed ring of frame buffers per device (MTU plus header),
  reused. Packets passed as slices into the ring, not `dupe`d.
- **9p:** one request buffer and one reply `ArrayList` per server, reused with
  `clearRetainingCapacity`. Path work in a per-request arena that is reset,
  not freed piece by piece.
- **virtio:** extend the existing scratch buffers (`block_scratch`,
  `mux_scratch`) to net packets and console reads.
- **Target:** no allocation per request or per packet in steady state.
  Allocations only grow a buffer to a new high-water mark.

## 2. Unnecessary copies

### Find

- **`memcpy` calls in hot functions.** Disassemble the release library
  (`tools/device-perf/dis.sh`, or `objdump -d`) and list the calls to `memcpy`
  and `memmove` inside the threaded handlers, `runDecodedBlockHot`, the TLB and
  page-cache lookups and the virtio `poll` functions. Each one is a copy
  someone wrote by value.
- **By-value bindings of large types.** A script lists:
  - `for (x) |v|` over slices whose element is larger than 64 bytes;
  - `const v = a[i];` of such elements;
  - parameters of such types passed by value.
  Sizes come from a test that prints `@sizeOf` of the main structs.
- **Comptime.** A test or lint that flags reads of a comptime `var` array
  inside a loop (see "What started this"). The device-library build's peak
  RSS is the guard (step 4).

### Measure

- **Counts:** `memcpy` calls and bytes per workload, from Instruments' Time
  Profiler (self time of `_platform_memmove`) and from the call sites above.

### Reduce

- Bind by pointer (`|*v|`, `&a[i]`, `*const T` parameters) where the value
  is larger than a few registers and is only read.
- Fill results in place through out pointers instead of returning large
  structs from functions on hot paths.
- Keep `DecodedBlock` updates in place (`reset` already does this for the cache;
  see `DecodedCacheStorage.reset`).

## 3. Safety of references

Pointers that can outlive what they point to, and how each is kept valid:

| Reference | Invalidated by | Guard today | To do |
|---|---|---|---|
| `BlockLinks.block` (`*DecodedBlock`) | Block eviction, cache reset | `pc` tag check before use; `no_decoded_block` sentinel | A debug-build generation counter per block, checked on link follow |
| `aot_links` entries | Cache reset | Reset clears them | Same generation check |
| `PageCacheEntry.page_ptr` (guest RAM) | Remap, snapshot restore, TLB flush | `epoch`, tag | Test: restore a snapshot mid-run, then touch every cached page |
| Slices into `ArrayList` items (9p `fids`, network `rx_raw`) | `append` (reallocation) | By convention | Return indices, not pointers, across calls that can append |
| Per-CPU state read by other cores (`PerCpu`) | Core stop, snapshot restore | Atomics | Run the SMP tests under ThreadSanitizer |
| Guest RAM slices handed to the host (virtio buffers) | Guest reusing the descriptor | Copy on read today | Keep the copy, or pin until the used ring is written |

Steps:

- **Document ownership** at each long-lived pointer field: who owns the
  target, what invalidates it, and the check that guards it.
- **Debug builds:**
  - Add generation counters to `DecodedBlock`, checked when a link is
    followed.
  - Run `zig build test` in `ReleaseSafe` too (bounds and overflow checks).
- **ThreadSanitizer:** build the SMP tests and `guest-probes/smp-torture` with
  `-fsanitize-thread`. Run `smp-stress.sh` under it. The DSB hang fixed in
  cd598af was a cross-core protocol bug that TSan would not catch, so keep the
  SMP stress runs long (`cargo install` with `-smp 6`) as well.

## 4. Memory usage and leaks

### Known sizes (estimates, to be measured)

| Per core | Size |
|---|---|
| Decoded block cache: 32,768 blocks × ~0.5 KB | ~16 MB |
| `code_page_bits`, `code_write_epoch`, `code_vpage_bits` | ~1.2 MB |
| `aot_links`: 32 bytes × AOT blocks | 1.5 MB at 48,000 blocks, 3 MB at 96,000 |

With `-smp 6` that is about 110 MB of host memory beside guest RAM. On iOS
this counts against the app's memory limit, which also caps the sandbox's
RAM.

### Find and measure

- **Leaks:** `leaks --atExit -- tinyarm …` on macOS, and `zig build test`
  with `std.heap.DebugAllocator` (it reports leaks and double frees). The
  tests already use `std.testing.allocator`; extend this to the device paths'
  tests.
- **Start/stop loop:** the iOS app starts and stops many VMs in one process.
  A test drives `lib.zig`: start, boot, stop, 50 times. Record the footprint
  after each cycle (`task_info` `phys_footprint`). Any growth is a leak
  (guest RAM mappings, decoded caches, device threads, file descriptors).
- **Footprint breakdown:** `vmmap --summary` and `footprint` on macOS; on the
  phone, Xcode's memory graph and `os_proc_available_memory` beside the VM.
- **Build memory:** record the device-library build's peak RSS
  (`/usr/bin/time -l scripts/build-tinyarm.sh` in vibeduo). Fail the check if
  it exceeds twice the last recorded value. 48,000 blocks: 5.3 GB.

### Reduce

- **Size the decoded-block cache by core count and the app's memory limit**
  instead of a fixed 32,768 blocks per core. Measure the hit rate first
  (`TINYARM_SMP_STATS=1` and the profile counters).
- **Allocate `aot_links` lazily per page of blocks**, or share it across cores
  where a link is core-independent.
- **Return guest RAM to the OS** for pages the guest frees (balloon or
  free-page reporting), when the sandbox idles.

## Order of work

1. **`-Dalloc-stats`** and the workload runs above: numbers first.
2. **Network ring buffers and 9p buffer reuse:** the largest per-packet and
   per-request counts.
3. **`memcpy` audit of the hot functions** (disassembly), then fixes.
4. **The start/stop leak loop and footprint test**, run in CI on macOS.
5. **Generation counters and ThreadSanitizer runs** for references.
6. **Per-core memory sizing** (decoded cache, `aot_links`).

## Done when

- **No allocations in steady state:** none per guest instruction, packet, 9p
  request or disk request. The only allocations are buffers growing to a new
  high-water mark.
- **No leaks:** 50 VM start/stop cycles in one process leave the footprint
  flat, within 1 MB.
- **No needless copies:** the hot functions have no `memcpy` the audit could
  not justify.
- **Guarded builds:** the device-library build's peak RSS is recorded and
  checked, and no comptime loop reads a `var` array directly.
