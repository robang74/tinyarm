/* TinyARM Browser / V8 / WebKit Wasm JIT Host
 *
 * Works identically in Chrome/Safari Web Workers (tinyarm-worker.js,
 * tinyarm-cpu-worker.js) and Node.js V8 worker_threads. Each CPU core
 * instantiates its own TinyArmJitHost with its own pre-grown slots in its own
 * __indirect_function_table, eliminating cross-CPU locking during JIT
 * compilation and execution under SMP.
 */

(function initTinyArmJitHost(globalScope) {
  const CAP_ENABLED = 1 << 0;
  const CAP_SIMD128 = 1 << 1;
  const CAP_TAIL_CALL = 1 << 2;
  const CAP_RELAXED_FMA = 1 << 3;
  const CAP_WIDE_MUL = 1 << 4;
  const CAP_SHARED_MEM = 1 << 5;
  const CAP_MOBILE_WEBKIT = 1 << 6;
  const CAP_WEBKIT_DESKTOP = 1 << 7;
  const CAP_SPIDERMONKEY = 1 << 8;

  // Compile-cost feedback thresholds (microseconds per KiB of Wasm emitted).
  const COST_SLOW_US_PER_KIB = 68;
  const COST_NORMAL_US_PER_KIB = 54;
  const COST_MIN_COMPILES = 64;

  // Periodic GC nudge in synchronous Web Workers: FinalizationRegistry
  // callbacks cannot run while `instance.start()` executes synchronously, so
  // nudge once every N frees with an untouched ArrayBuffer to cross the
  // engine's external-memory GC threshold without stalling or falsely refusing
  // compiles.
  // - WebKit/JSC waits for ~4-6 GiB of external allocation (proportional to
  //   Wasm linear memory) before reclaiming freed modules: 128 MiB every 16
  //   frees supplies 4 GiB per 512 frees (~0.6 ms total) so ExecutableAllocator
  //   reclaims freed modules synchronously and never overflows into LLInt.
  // - SpiderMonkey/Firefox rounds every Wasm CodeSegment up to 64 KiB
  //   (~192-320 KiB per module across Baseline + entry stub + Tier-2 Ion)
  //   inside a hard 2,044 MiB per-process ProcessExecutableMemory pool shared
  //   across all Workers + main-thread JS JIT: 96 MiB every 16 frees triggers
  //   timely zone GC + background CodeSegment sweep during synchronous Worker
  //   execution so executable memory stays <1 GiB even under 8-core Clang.
  // - V8: 64 MiB every 512 frees suffices with zero stall.
  const FREED_PER_NUDGE = 512;
  const FREED_PER_NUDGE_WEBKIT = 16;
  const FREED_PER_NUDGE_SPIDERMONKEY = 16;
  const NUDGE_BYTES = 64 << 20;
  const NUDGE_BYTES_WEBKIT = 128 << 20;
  const NUDGE_BYTES_SPIDERMONKEY = 64 << 20;

  function canValidate(bytes) {
    try {
      return WebAssembly.validate(new Uint8Array(bytes));
    } catch (_) {
      return false;
    }
  }

  function isWebKit() {
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    return /AppleWebKit/.test(ua) && !/Chrome\/|Chromium\/|CriOS\/|Edg\/|Firefox\/|FxiOS\//.test(ua);
  }

  // Phone-class mobile WebKit (iPhone Safari / WKWebView with `Mobile/` in UA).
  // Desktop Safari and iPadOS desktop-mode Safari (`Macintosh; Intel Mac OS X`)
  // have full desktop compile speeds (~20 us/KiB on M4) and receive
  // CAP_WEBKIT_DESKTOP instead of CAP_MOBILE_WEBKIT.
  function isMobileWebKit() {
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    return isWebKit() && /Mobile\//.test(ua);
  }

  function isSpiderMonkey() {
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    return /\b(?:Firefox|FxiOS)\//.test(ua) || (/\bGecko\/\d/.test(ua) && !/\blike Gecko\b/i.test(ua));
  }

  function detachNudges() {
    return !isSpiderMonkey();
  }

  // Minimal valid Wasm probe modules for browser feature detection.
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
  const PROBE_WIDE_MUL = [
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x08, 0x01, 0x60, 0x02, 0x7e, 0x7e, 0x02, 0x7e, 0x7e,
    0x03, 0x02, 0x01, 0x00,
    0x0a, 0x0a, 0x01, 0x08, 0x00, 0x20, 0x00, 0x20, 0x01, 0xfc, 0x16, 0x0b,
  ];

  // Probe relaxed_madd / relaxed_nmadd for true single-rounding FMA fusion
  // (the Wasm spec permits unfused mul+add on hosts without hardware FMA).
  function fmaBody(t, op) {
    const splat = t === 0x7c ? 0x14 : 0x13;
    const lane = t === 0x7c ? 0x21 : 0x1f;
    const b = [0, 0x20, 0, 0xfd, splat, 0x20, 1, 0xfd, splat, 0x20, 2, 0xfd, splat, 0xfd, op, 2, 0xfd, lane, 0, 0x0b];
    return [b.length, ...b];
  }
  const PROBE_RELAXED_FMA = new Uint8Array([
    0, 97, 115, 109, 1, 0, 0, 0,
    1, 15, 2,
      0x60, 3, 0x7c, 0x7c, 0x7c, 1, 0x7c,
      0x60, 3, 0x7d, 0x7d, 0x7d, 1, 0x7d,
    3, 5, 4, 0, 0, 1, 1,
    7, 17, 4, 1, 97, 0, 0, 1, 98, 0, 1, 1, 99, 0, 2, 1, 100, 0, 3,
    10, 85, 4,
      ...fmaBody(0x7c, 0x87),
      ...fmaBody(0x7c, 0x88),
      ...fmaBody(0x7d, 0x85),
      ...fmaBody(0x7d, 0x86),
  ]);

  function detectFusedFma() {
    try {
      const ex = new WebAssembly.Instance(new WebAssembly.Module(PROBE_RELAXED_FMA)).exports;
      const x = 1 + 2 ** -27, y = 1 + 2 ** -26;
      const fx = 1 + 2 ** -12, fy = 1 + 2 ** -11;
      return ex.a(x, x, -y) === 2 ** -54 &&
        ex.b(x, x, y) === -(2 ** -54) &&
        ex.c(fx, fx, -fy) === 2 ** -24 &&
        ex.d(fx, fx, fy) === -(2 ** -24);
    } catch (_) {
      return false;
    }
  }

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
    const simd = canValidate(PROBE_SIMD);
    if (simd) bits |= CAP_SIMD128;
    if (canValidate(PROBE_TAIL_CALL)) bits |= CAP_TAIL_CALL;
    if (simd && detectFusedFma()) bits |= CAP_RELAXED_FMA;
    if (canValidate(PROBE_WIDE_MUL)) bits |= CAP_WIDE_MUL;
    if (isMobileWebKit()) {
      bits |= CAP_MOBILE_WEBKIT;
    } else if (isWebKit()) {
      bits |= CAP_WEBKIT_DESKTOP;
    } else if (isSpiderMonkey()) {
      bits |= CAP_SPIDERMONKEY;
    }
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
      this.maxCompileMs = 0;
      this.liveModules = 0;
      this.maxLive = 0;
      this.freedCount = 0;
      this.collectedCount = 0;
      this.retained = 0;
      this.maxRetained = 0;
      this.gcNudges = 0;
      this.refusedCount = 0;
      this.webkit = isWebKit();
      this.mobileWebKit = isMobileWebKit();
      this.spiderMonkey = isSpiderMonkey();
      this.freedPerNudge = this.webkit
        ? FREED_PER_NUDGE_WEBKIT
        : this.spiderMonkey
          ? FREED_PER_NUDGE_SPIDERMONKEY
          : FREED_PER_NUDGE;
      this.detachNudges = detachNudges();
      this.nudgeBytes = this.webkit
        ? NUDGE_BYTES_WEBKIT
        : this.spiderMonkey
          ? NUDGE_BYTES_SPIDERMONKEY
          : NUDGE_BYTES;
      this.freedSinceNudge = 0;
      this.slowCompiles = false;
      this.occupiedSlots = new Set();
      this.registry = typeof FinalizationRegistry === 'function'
        ? new FinalizationRegistry(() => {
            this.collectedCount += 1;
            this.retained = Math.max(0, this.freedCount - this.collectedCount);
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
      if (!(this.memory.buffer instanceof ArrayBuffer)) {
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

    _nudgeGc() {
      try {
        const ab = new ArrayBuffer(this.nudgeBytes);
        if (this.detachNudges && typeof ab.transfer === 'function') {
          ab.transfer(0);
        }
        this.gcNudges += 1;
      } catch (_) {
        if (this.nudgeBytes > (1 << 20)) this.nudgeBytes >>= 1;
      }
    }

    _costFeedback() {
      if (this.mobileWebKit) return 2;
      if (this.compiledCount < COST_MIN_COMPILES || this.compileBytes <= 0) return 0;
      const usPerKiB = (this.compileMs * 1000) / (this.compileBytes / 1024);
      this.slowCompiles = usPerKiB >= (this.slowCompiles ? COST_NORMAL_US_PER_KIB : COST_SLOW_US_PER_KIB);
      return this.slowCompiles ? 2 : 1;
    }

    compile(wasmPtr, wasmLen, tableSlot) {
      if (!this.enabled || !this.table || !this.memory) return -1;
      try {
        if (this.freedSinceNudge >= this.freedPerNudge) {
          this.freedSinceNudge = 0;
          this._nudgeGc();
        }
        const t0 = performance.now();
        // WebAssembly.Module rejects a view over SharedArrayBuffer, so copy out.
        const ptr = wasmPtr >>> 0;
        const len = wasmLen >>> 0;
        const slot = tableSlot >>> 0;
        const view = new Uint8Array(this.memory.buffer, ptr, len);
        const bytes = (this.memory.buffer instanceof ArrayBuffer) ? view : view.slice();
        const mod = new WebAssembly.Module(bytes);
        const inst = new WebAssembly.Instance(mod, {
          e: { m: this.memory, t: this.table },
        });
        const fn = inst.exports.f;
        // Warm up with budget=0 (immediate return) on V8/JSC so tiering
        // initializes cleanly inside the SMP compile window. Skip on
        // SpiderMonkey so cold regions do not allocate JS call-IC stubs or
        // queue eager Tier-2 Ion compiles unless entered via Wasm call_indirect.
        if (!this.spiderMonkey) {
          fn(0, 0, 0, 0);
        }
        this.table.set(slot, fn);
        if (this.occupiedSlots.has(slot)) {
          this.freedCount += 1;
          this.freedSinceNudge += 1;
          if (this.registry) {
            this.retained = Math.max(0, this.freedCount - this.collectedCount);
            if (this.retained > this.maxRetained) this.maxRetained = this.retained;
          }
        } else {
          this.occupiedSlots.add(slot);
        }
        this.liveModules = this.occupiedSlots.size;
        if (this.liveModules > this.maxLive) this.maxLive = this.liveModules;
        if (this.registry) {
          // Track the Instance (kept alive by the table slot across V8/JSC/SM).
          this.registry.register(inst, 1);
        }
        this.compiledCount += 1;
        this.compileBytes += len;
        const dt = performance.now() - t0;
        this.compileMs += dt;
        if (dt > this.maxCompileMs) this.maxCompileMs = dt;
        return this._costFeedback();
      } catch (err) {
        const msg = err && err.message ? err.message : String(err);
        if (/out of memory/i.test(msg)) {
          // Transient executable-memory / GC backpressure: force immediate GC
          // nudges so SpiderMonkey sweeps freed CodeSegments, and return -2 so
          // WasmJit retries later without blacklisting the hot PC or starving
          // the main thread's JS JIT.
          this.refusedCount += 1;
          this.freedSinceNudge = 0;
          this._nudgeGc();
          this._nudgeGc();
          return -2;
        }
        this.compileErrors += 1;
        if (!this.firstErrorLogged) {
          this.firstErrorLogged = true;
          this.firstErrorMsg = msg;
          console.error(`[tinyarm-jit cpu${this.cpuIndex}] compile failed:`, err);
        }
        return -1;
      }
    }

    freeSlot(tableSlot) {
      if (!this.table) return;
      try {
        const slot = tableSlot >>> 0;
        this.table.set(slot, getStubFn());
        if (this.occupiedSlots.delete(slot)) {
          this.freedCount += 1;
          this.freedSinceNudge += 1;
          this.liveModules = this.occupiedSlots.size;
          if (this.registry) {
            this.retained = Math.max(0, this.freedCount - this.collectedCount);
            if (this.retained > this.maxRetained) this.maxRetained = this.retained;
          }
        }
      } catch (_) {}
    }

    summary() {
      const usPerKiB = this.compileBytes > 0 ? (this.compileMs * 1000) / (this.compileBytes / 1024) : 0;
      const errSuffix = this.compileErrors > 0 ? ` err=${this.compileErrors}(${this.firstErrorMsg || ''})` : '';
      return `tinyarm-jit-host[cpu${this.cpuIndex}]: compiled=${this.compiledCount} live=${this.liveModules} maxLive=${this.maxLive} freed=${this.freedCount} bytes=${this.compileBytes} compileMs=${this.compileMs.toFixed(1)} (${usPerKiB.toFixed(1)} us/KiB, max=${this.maxCompileMs.toFixed(2)}ms) collected=${this.collectedCount} retained=${this.retained} maxRet=${this.maxRetained} gcNudges=${this.gcNudges} refused=${this.refusedCount}${errSuffix}`;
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
    module.exports = {
      TinyArmJitHost,
      CAP_SPIDERMONKEY,
      isSpiderMonkey,
      _resetFeatureBitsForTest: () => {
        cachedFeatureBits = null;
      },
    };
  }
})(typeof self !== 'undefined' ? self : globalThis);
