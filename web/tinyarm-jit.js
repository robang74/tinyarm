/* TinyARM Browser / V8 Wasm JIT Host
 *
 * Works identically in Chrome Web Workers (tinyarm-worker.js, tinyarm-cpu-worker.js)
 * and Node.js V8 worker_threads. Each CPU core instantiates its own TinyArmJitHost
 * with its own pre-grown slots in its own __indirect_function_table, eliminating
 * cross-CPU locking during JIT compilation and execution under SMP.
 */

(function initTinyArmJitHost(globalScope) {
  const CAP_ENABLED = 1 << 0;
  const CAP_SIMD128 = 1 << 1;
  const CAP_TAIL_CALL = 1 << 2;
  const CAP_RELAXED_FMA = 1 << 3;
  const CAP_WIDE_MUL = 1 << 4;
  const CAP_SHARED_MEM = 1 << 5;

  function canValidate(bytes) {
    try {
      return WebAssembly.validate(new Uint8Array(bytes));
    } catch (_) {
      return false;
    }
  }

  // Minimal valid Wasm probe modules for V8 feature detection.
  const PROBE_SIMD = [
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7b,
    0x03, 0x02, 0x01, 0x00,
    0x0a, 0x16, 0x01, 0x14, 0x00,
    0xfd, 0x0c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0x0b,
  ];
  const PROBE_TAIL_CALL = [
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    0x03, 0x02, 0x01, 0x00,
    0x0a, 0x06, 0x01, 0x04, 0x00, 0x12, 0x00, 0x0b,
  ];
  const PROBE_RELAXED_FMA = [
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x08, 0x01, 0x60, 0x03, 0x7b, 0x7b, 0x7b, 0x01, 0x7b,
    0x03, 0x02, 0x01, 0x00,
    0x0a, 0x0d, 0x01, 0x0b, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0xfd, 0x85, 0x02, 0x0b,
  ];
  const PROBE_WIDE_MUL = [
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x08, 0x01, 0x60, 0x02, 0x7e, 0x7e, 0x02, 0x7e, 0x7e,
    0x03, 0x02, 0x01, 0x00,
    0x0a, 0x0a, 0x01, 0x08, 0x00, 0x20, 0x00, 0x20, 0x01, 0xfc, 0x16, 0x0b,
  ];

  // Minimal stub function `(i32, i32, i32, i32) -> i32 { return 0; }` used to
  // pre-populate and clear indirect table slots so freed JIT modules can be GC'd.
  const STUB_WASM = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x09, 0x01, 0x60, 0x04, 0x7f, 0x7f, 0x7f, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
    0x0a, 0x06, 0x01, 0x04, 0x00, 0x41, 0x00, 0x0b,
  ]);

  let cachedFeatureBits = null;
  let cachedStubFn = null;

  function detectFeatureBits() {
    if (cachedFeatureBits !== null) return cachedFeatureBits;
    let bits = 0;
    if (canValidate(PROBE_SIMD)) bits |= CAP_SIMD128;
    if (canValidate(PROBE_TAIL_CALL)) bits |= CAP_TAIL_CALL;
    if (canValidate(PROBE_RELAXED_FMA)) bits |= CAP_RELAXED_FMA;
    if (canValidate(PROBE_WIDE_MUL)) bits |= CAP_WIDE_MUL;
    cachedFeatureBits = bits;
    return bits;
  }

  function getStubFn() {
    if (cachedStubFn === null) {
      const mod = new WebAssembly.Module(STUB_WASM);
      const inst = new WebAssembly.Instance(mod);
      cachedStubFn = inst.exports.f;
    }
    return cachedStubFn;
  }

  class TinyArmJitHost {
    constructor(opts = {}) {
      this.memory = opts.memory || null;
      this.cpuIndex = opts.cpuIndex || 0;
      this.enabled = opts.enabled !== false;
      this.table = null;
      this.baseSlot = 0;
      this.slotCount = 0;
      this.compiledCount = 0;
      this.compileErrors = 0;
      this.compileBytes = 0;
      this.compileMs = 0;
      this.liveModules = 0;
      this.freedSinceGc = 0;
      this.registry = typeof FinalizationRegistry === 'function'
        ? new FinalizationRegistry(() => {
            this.liveModules = Math.max(0, this.liveModules - 1);
          })
        : null;
      this.firstErrorLogged = false;
    }

    bind(instance) {
      this.table = instance.exports.__indirect_function_table || null;
      if (!this.memory && instance.exports.memory) {
        this.memory = instance.exports.memory;
      }
    }

    caps() {
      if (!this.enabled || !this.table || !this.memory) return 0;
      let bits = CAP_ENABLED | detectFeatureBits();
      if (this.memory.buffer instanceof SharedArrayBuffer) {
        bits |= CAP_SHARED_MEM;
      }
      return bits >>> 0;
    }

    initSlots(count) {
      if (!this.table || count <= 0) return -1;
      if (this.slotCount > 0) return this.baseSlot | 0;
      const stub = getStubFn();
      const base = this.table.grow(count, stub);
      this.baseSlot = base;
      this.slotCount = count;
      return base | 0;
    }

    compile(wasmPtr, wasmLen, tableSlot) {
      if (!this.enabled || !this.table || !this.memory) return -1;
      const t0 = performance.now();
      try {
        // WebAssembly.Module rejects a view over SharedArrayBuffer, so copy out.
        const ptr = wasmPtr >>> 0;
        const len = wasmLen >>> 0;
        const bytes = new Uint8Array(len);
        bytes.set(new Uint8Array(this.memory.buffer, ptr, len));
        const mod = new WebAssembly.Module(bytes);
        const inst = new WebAssembly.Instance(mod, {
          e: { m: this.memory, t: this.table },
        });
        const fn = inst.exports.f;
        this.table.set(tableSlot >>> 0, fn);
        // Warm up with budget=0 (immediate return) so V8 initializes tiering cleanly
        // inside the SMP compile window instead of blocking on a hot path later.
        fn(0, 0, 0, 0);
        if (this.registry) {
          this.liveModules += 1;
          this.registry.register(fn, 1);
        }
        this.compiledCount += 1;
        this.compileBytes += len;
        this.compileMs += performance.now() - t0;
        return 0;
      } catch (err) {
        this.compileErrors += 1;
        if (!this.firstErrorLogged) {
          this.firstErrorLogged = true;
          console.error(`[tinyarm-jit cpu${this.cpuIndex}] compile failed:`, err);
        }
        return -1;
      }
    }

    freeSlot(tableSlot) {
      if (!this.table) return;
      this.table.set(tableSlot >>> 0, getStubFn());
      this.freedSinceGc += 1;
    }

    imports() {
      return {
        tinyarm_jit_caps: () => this.caps(),
        tinyarm_jit_init_slots: (count) => this.initSlots(count | 0),
        tinyarm_jit_compile: (ptr, len, slot) => this.compile(ptr, len, slot),
        tinyarm_jit_free: (slot) => this.freeSlot(slot),
      };
    }
  }

  globalScope.TinyArmJitHost = TinyArmJitHost;
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = { TinyArmJitHost };
  }
})(typeof self !== 'undefined' ? self : globalThis);
