  Highest Impact Plan

  1. Basic-block decode cache / superinstructions
     Current hot loop still fetches and decodes AArch64 instructions every time through V8’s million-iteration loops. Cache decoded basic blocks
     keyed by guest PC/page epoch, with predecoded operands and a compact opcode enum. This is the most plausible 2-4x win for string/array loops.
  2. Wasm-friendly fast memory path
     String concat and array push/pop are allocation/write-barrier/load-store heavy. Optimize aligned cached LDR/STR/LDP/STP paths to avoid error-
     union-heavy helpers and repeated page-cache lookups. Add a few “last page” fast slots for stack/heap/code pages.
  3. SIMD for guest NEON and bulk memory
     Current aarch64_simd_bypass intentionally falls back on wasm hosts. Add a wasm-native @Vector/v128 path for common AdvSIMD ops and for
     16/32/64-byte vector loads/stores. This may help if guest Node/V8 uses NEON for string/memory routines, but it is probably secondary for this
     exact benchmark.
  4. Host copy/zero/string helpers
     Make DC ZVA, vector load/store structures, and any guest memcpy/memmove-like patterns lower to fewer host operations. Wasm SIMD’s v128 is use
     ful here; V8’s own docs frame Wasm SIMD as fixed-width 128-bit data parallelism, not scalar control-flow acceleration:
     https://v8.dev/features/simd.
  5. Profiling before cutting
     Add WASI-compatible profiling env support or run Wasmtime guest profiling (--profile=guest). Wasmtime exposes optimization/codegen knobs and
     guest profiling through CLI options: https://docs.wasmtime.dev/cli-options.html. I’d first profile string-only and array-only guest commands,
     then optimize the top 5 TinyARM functions.
     
