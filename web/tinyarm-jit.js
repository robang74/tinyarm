/* TinyARM Browser / V8 / WebKit Wasm JIT Host
 *
 * Works identically in Chrome/Safari Web Workers (tinyarm-worker.js,
 * tinyarm-cpu-worker.js) and Node.js V8 worker_threads. Each CPU core
 * instantiates its own TinyArmJitHost with its own pre-grown slots in its own
 * __indirect_function_table, eliminating cross-CPU locking during JIT
 * compilation and execution under SMP.
 */

(function initTinyArmJitHost(globalScope) {
  // Enough for V8's first tier to use up the budget after which a function is optimized.
  const WARM_UP_TURNS = 12500;
  const CAP_ENABLED = 1 << 0;
  const CAP_SIMD128 = 1 << 1;
  const CAP_TAIL_CALL = 1 << 2;
  const CAP_RELAXED_FMA = 1 << 3;
  const CAP_WIDE_MUL = 1 << 4;
  const CAP_SHARED_MEM = 1 << 5;
  const CAP_MOBILE_WEBKIT = 1 << 6;
  const CAP_WEBKIT_DESKTOP = 1 << 7;
  const CAP_SPIDERMONKEY = 1 << 8;
  const CAP_ANDROID_V8 = 1 << 9;

  // Compile-cost feedback thresholds (microseconds per KiB of Wasm emitted).
  const COST_SLOW_US_PER_KIB = 68;
  const COST_NORMAL_US_PER_KIB = 54;
  const COST_MIN_COMPILES = 64;

  // Periodic GC nudge in synchronous Web Workers: FinalizationRegistry
  // callbacks cannot run while `instance.start()` executes synchronously, so
  // engines whose external-memory accounting does not sweep Wasm machine code
  // during synchronous loops nudge once every N frees:
  // - SpiderMonkey/Firefox rounds every Wasm CodeSegment up to 64 KiB
  //   (~192-320 KiB per module across Baseline + entry stub + Tier-2 Ion)
  //   inside a hard 2,044 MiB per-process ProcessExecutableMemory pool shared
  //   across all Workers + main-thread JS JIT: 64 MiB every 16 frees triggers
  //   timely zone GC + background CodeSegment sweep during synchronous Worker
  //   execution so executable memory stays <1 GiB even under 8-core Clang.
  // - V8 frees a module only after a mark-compact of every worker that had it. It rarely
  //   has a reason for one here: the heap stays small, and a core whose memory.grow made
  //   the guest's RAM waits for another tenth of that. Each optimized module costs two or
  //   three memory mappings, because V8 unmaps the first tier's code in its middle. Linux
  //   and Android allow a process 65,530 (`vm.max_map_count`), and V8 ends the page beyond
  //   them. Eight Clangs reached 57,500 before `_fullGc`, and stay below 35,000 with it.
  const COST_VERY_SLOW_US_PER_KIB = 180;
  const COST_WINDOW_COMPILES = 128;
  const V8_GC_STEP_BYTES = 128 << 20;
  const V8_GC_BYTES_CAP = 2 ** 30;
  const V8_GC_BYTES_MAX = 8 * 2 ** 30;
  const V8_GC_START_MS = 0.05;
  const V8_GC_PAUSE_MS = 0.7;
  const V8_GC_ARRAYS_MS = 2;
  const V8_GC_TRIES = 3;
  const FREED_PER_NUDGE_SPIDERMONKEY = 16;
  const NUDGE_BYTES_SPIDERMONKEY = 64 << 20;

  // JSC has 372 MiB for the machine code of all cores. When they are full, a function that is
  // due for its first compiler stays in the interpreter for good. And JSC frees the code of
  // dead modules late here, or never:
  // - Only a full collection finds a dead module that has survived one before. To JSC the
  //   guest's memory belongs to the heap of every core, and with 4 GiB of it full collections
  //   are rare.
  // - The code goes when the module's place in the heap is swept: when a new module needs the
  //   place, or on a timer of the event loop, to which a core never returns. A core that lost
  //   its regions to others and compiled few new ones kept the code of all.
  // So the host does it after so many dropped modules, in steps (`_collectStep`). All steps
  // together take about 5 ms on an M1 Max.
  const FREED_PER_COLLECTION_WEBKIT = 256;
  // A compile is the best time for a step: no other core waits for this one then. A core that
  // only drops regions takes the steps after so many.
  const FREED_IN_A_ROW_WEBKIT = 64;
  const MEMORY_HANDLES_WEBKIT = 8;
  // Safari before 27 copies shared memory that is cloned. There a buffer that nobody writes to
  // changes hands: it counts again each time.
  const MOVED_BYTES_WEBKIT = 256 << 20;
  const COPIES_PER_STEP_WEBKIT = 1024;
  const SPARE_COPIES_WEBKIT = 64;

  // JSC compiles a Wasm function again in its best tier (OMG) after about 3,000 entries,
  // on helper threads. For every region of a guest that boots this is too much work beside
  // the cores (Luma's boot took 110 s in place of 92), so only regions that the engine
  // found hot get there. JSC skips BBQ->OMG tier-up checks and background OMGPlan
  // compilation when a Wasm function body exceeds `Options::maximumOMGCandidateCost`
  // (100,000 B), while `FunctionParser<BBQJIT>` skips unreachable ops after `return` (0x0f)
  // in polymorphic stack state without emitting a single byte of machine code. The memory
  // of both tiers comes back with `_collectStep()`.
  const WEBKIT_OMG_COST_LIMIT = 100000;
  const WEBKIT_PAD_PAIR_BYTES = 10; // `f64.const 0.0` (9 B) + `drop` (1 B), stack-neutral Wasm 1.0
  // `WasmJit` sets `tableSlot | 0x80000000` (`compile_flag_allow_omg`) ONLY when a
  // compiled region has retired >= 1M guest instructions (256K within 4 s for
  // loopless DAGs). `webkit_omg_pool_total` in wasm_jit/runtime.zig bounds the
  // promoted regions of all workers together.
  const SLOT_FLAG_ALLOW_OMG = 0x80000000;
  let cachedWebKitPadSlab = null;

  function getWebKitPadSlab() {
    if (cachedWebKitPadSlab !== null) return cachedWebKitPadSlab;
    const pairs = Math.ceil((WEBKIT_OMG_COST_LIMIT + 16) / WEBKIT_PAD_PAIR_BYTES);
    const slab = new Uint8Array(1 + pairs * WEBKIT_PAD_PAIR_BYTES);
    slab[0] = 0x0f; // `return` — consumes top-of-stack return value & enters unreachable state
    for (let off = 1; off < slab.length; off += WEBKIT_PAD_PAIR_BYTES) {
      slab[off] = 0x44; // `f64.const` (+ 8 zero bytes)
      slab[off + 9] = 0x1a; // `drop`
    }
    cachedWebKitPadSlab = slab;
    return slab;
  }

  function readU32Leb(buf, pos, end) {
    let val = 0;
    let shift = 0;
    let p = pos;
    while (p < end) {
      const b = buf[p];
      p += 1;
      val |= (b & 0x7f) << shift;
      if ((b & 0x80) === 0) return { val: val >>> 0, next: p };
      shift += 7;
      if (shift >= 35) return null;
    }
    return null;
  }

  function writeU32Leb(dst, pos, val) {
    let v = val >>> 0;
    let p = pos;
    while (true) {
      let b = v & 0x7f;
      v >>>= 7;
      if (v !== 0) b |= 0x80;
      dst[p] = b;
      p += 1;
      if (v === 0) return p;
    }
  }

  function ulebByteLen(val) {
    let v = val >>> 0;
    let n = 0;
    do {
      n += 1;
      v >>>= 7;
    } while (v !== 0);
    return n;
  }

  // Appends an unreachable stack-neutral tail before EVERY function's closing
  // `0x0b` (including multi-cluster modules with `nFuncs >= 2`, such as large
  // Clang/LLVM regions!) so `function.data.size() > 100,000`
  // (`Options::maximumOMGCandidateCost`), keeping dynamic JIT regions in fast,
  // synchronously GC-reclaimable BBQ code unless explicitly promoted to OMG.
  function padWebKitBbqOnly(src, scratchHolder) {
    const len = src.length;
    if (len < 12 || src[0] !== 0x00 || src[1] !== 0x61 || src[2] !== 0x73 || src[3] !== 0x6d) {
      return null;
    }
    let off = 8;
    while (off < len) {
      const secId = src[off];
      const secLenStart = off + 1;
      const secHdr = readU32Leb(src, secLenStart, len);
      if (!secHdr) return null;
      const secPayloadStart = secHdr.next;
      const secEnd = secPayloadStart + secHdr.val;
      if (secEnd > len) return null;
      if (secId === 10) {
        const fnCountHdr = readU32Leb(src, secPayloadStart, secEnd);
        if (!fnCountHdr || fnCountHdr.val < 1) return null;
        const fnCount = fnCountHdr.val;
        const funcs = [];
        let cur = fnCountHdr.next;
        let anyNeedsPad = false;
        let newCodeSecLen = ulebByteLen(fnCount);
        for (let fi = 0; fi < fnCount; fi += 1) {
          const bodyLenHdr = readU32Leb(src, cur, secEnd);
          if (!bodyLenHdr) return null;
          const bodyStart = bodyLenHdr.next;
          const bodyLen = bodyLenHdr.val;
          const bodyEnd = bodyStart + bodyLen;
          if (bodyEnd > secEnd || bodyLen < 2 || src[bodyEnd - 1] !== 0x0b) return null;
          let slabBytes = 0;
          if (bodyLen <= WEBKIT_OMG_COST_LIMIT) {
            const minExtra = (WEBKIT_OMG_COST_LIMIT + 16) - bodyLen;
            const pairs = Math.max(1, Math.ceil(minExtra / WEBKIT_PAD_PAIR_BYTES));
            slabBytes = 1 + pairs * WEBKIT_PAD_PAIR_BYTES;
            anyNeedsPad = true;
          }
          const newBodyLen = bodyLen + slabBytes;
          newCodeSecLen += ulebByteLen(newBodyLen) + newBodyLen;
          funcs.push({ bodyStart, bodyLen, bodyEnd, slabBytes, newBodyLen });
          cur = bodyEnd;
        }
        if (cur !== secEnd || !anyNeedsPad) return null;

        const slab = getWebKitPadSlab();
        const tailLen = len - secEnd;
        const needed = secLenStart + 10 + newCodeSecLen + tailLen;
        if (!scratchHolder.buf || scratchHolder.buf.length < needed) {
          scratchHolder.buf = new Uint8Array(Math.max(needed + 16384, 327680));
        }
        const dst = scratchHolder.buf;
        dst.set(src.subarray(0, secLenStart), 0);
        let p = writeU32Leb(dst, secLenStart, newCodeSecLen);
        p = writeU32Leb(dst, p, fnCount);
        for (let fi = 0; fi < fnCount; fi += 1) {
          const fn = funcs[fi];
          p = writeU32Leb(dst, p, fn.newBodyLen);
          if (fn.slabBytes > 0) {
            const origBodyWithoutEnd = fn.bodyLen - 1;
            dst.set(src.subarray(fn.bodyStart, fn.bodyEnd - 1), p);
            p += origBodyWithoutEnd;
            dst.set(slab.subarray(0, fn.slabBytes), p);
            p += fn.slabBytes;
            dst[p] = 0x0b; // closing `end`
            p += 1;
          } else {
            dst.set(src.subarray(fn.bodyStart, fn.bodyEnd), p);
            p += fn.bodyLen;
          }
        }
        if (tailLen > 0) {
          dst.set(src.subarray(secEnd, len), p);
          p += tailLen;
        }
        return dst.subarray(0, p);
      }
      off = secEnd;
    }
    return null;
  }

  function canValidate(bytes) {
    try {
      return WebAssembly.validate(new Uint8Array(bytes));
    } catch (_) {
      return false;
    }
  }

  // Chrome (CriOS), Firefox (FxiOS) and Edge (EdgiOS) on iPhone and iPad run on
  // WebKit: only their names are those of V8 and SpiderMonkey browsers.
  function isWebKit() {
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    if (/AppleWebKit\/.*\b(?:CriOS|FxiOS|EdgiOS)\//.test(ua)) return true;
    return /AppleWebKit/.test(ua) && !/Chrome\/|Chromium\/|CriOS\/|Edg\/|Firefox\/|FxiOS\//.test(ua);
  }

  // iOS / iPadOS WebKit (iPhone, iPad, WKWebView, including iPadOS desktop-mode
  // Safari whose UA mimics macOS `Macintosh; Intel Mac OS X` while reporting
  // `navigator.maxTouchPoints > 1` on the main window). WebKit omits
  // `maxTouchPoints` on `WorkerNavigator`, so workers receive it via `opts`.
  function isMobileWebKit(maxTouchPoints = 0) {
    if (!isWebKit()) return false;
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    if (/\b(?:iPhone|iPad|iPod)\b|Mobile\//.test(ua)) return true;
    const mtp = (typeof navigator !== 'undefined' && Number(navigator.maxTouchPoints)) || Number(maxTouchPoints) || 0;
    return /Macintosh/.test(ua) && mtp > 1;
  }

  function isSpiderMonkey() {
    if (isWebKit()) return false;
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    return /\b(?:Firefox|FxiOS)\//.test(ua) || (/\bGecko\/\d/.test(ua) && !/\blike Gecko\b/i.test(ua));
  }

  // Android V8 (Chrome, Brave, Edge, WebView on Android). With "Desktop site" on,
  // both the user agent and `userAgentData.platform` say Linux; only
  // `navigator.platform` still names the ARM CPU ("Linux armv81").
  function isAndroidV8() {
    if (isWebKit() || isSpiderMonkey()) return false;
    const ua = (typeof navigator !== 'undefined' && navigator.userAgent) || '';
    if (/\bAndroid\b/i.test(ua)) return true;
    const uaPlatform = (typeof navigator !== 'undefined' && navigator.userAgentData && navigator.userAgentData.platform) || '';
    if (/^Android$/i.test(uaPlatform)) return true;
    return typeof navigator !== 'undefined' && /^Linux armv/i.test(navigator.platform || '');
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

  let cachedWasmFeatureBits = null;
  let cachedStubFn = null;
  let cachedStubModule = null;

  function detectWasmFeatureBits() {
    if (cachedWasmFeatureBits !== null) return cachedWasmFeatureBits;
    let bits = 0;
    const simd = canValidate(PROBE_SIMD);
    if (simd) bits |= CAP_SIMD128;
    if (canValidate(PROBE_TAIL_CALL)) bits |= CAP_TAIL_CALL;
    if (simd && detectFusedFma()) bits |= CAP_RELAXED_FMA;
    if (canValidate(PROBE_WIDE_MUL)) bits |= CAP_WIDE_MUL;
    cachedWasmFeatureBits = bits;
    return bits;
  }

  function detectFeatureBits(maxTouchPoints = 0) {
    let bits = detectWasmFeatureBits();
    if (isMobileWebKit(maxTouchPoints)) {
      bits |= CAP_MOBILE_WEBKIT;
    } else if (isWebKit()) {
      bits |= CAP_WEBKIT_DESKTOP;
    } else if (isSpiderMonkey()) {
      bits |= CAP_SPIDERMONKEY;
    } else if (isAndroidV8()) {
      bits |= CAP_ANDROID_V8;
    }
    return bits;
  }

  function getStubFn() {
    if (cachedStubFn === null) {
      cachedStubModule = new WebAssembly.Module(STUB_WASM);
      const inst = new WebAssembly.Instance(cachedStubModule);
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
      this.gcMs = 0;
      this.maxGcMs = 0;
      this.gcRefused = 0;
      this.gcMissed = 0;
      this.gcCap = V8_GC_BYTES_CAP;
      this.refusedCount = 0;
      this.maxTouchPoints = Number(opts.maxTouchPoints) || 0;
      this.webkit = isWebKit();
      this.mobileWebKit = isMobileWebKit(this.maxTouchPoints);
      this.spiderMonkey = isSpiderMonkey();
      // On V8 the engine asks for a collection when it is due (`collect`).
      this.freedPerNudge = this.spiderMonkey ? FREED_PER_NUDGE_SPIDERMONKEY : 0;
      this.nudgeBytes = this.spiderMonkey ? NUDGE_BYTES_SPIDERMONKEY : 0;
      this.freedSinceNudge = 0;
      // On JSC (`_collectStep`): the last step taken, what it keeps alive, and how many
      // places for modules the heap may have.
      this.step = 0;
      this.held = null;
      this.clonesShare = null;
      this.moved = null;
      this.places = 0;
      this.freedSinceCollection = 0;
      this.freedInARow = 0;
      this.others = null;
      this.slowCompiles = false;
      this.costLevel = 1;
      this.winCompiles = 0;
      this.winCompileMs = 0;
      this.winCompileBytes = 0;
      this.webkitPadScratch = { buf: null };
      this.copyScratch = null;
      this._cachedCaps = null;
      this.webkitOmgCount = 0;
      this.occupiedSlots = new Set();
      this.registry = (opts.trackFinalization === true && typeof FinalizationRegistry === 'function')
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
      this._cachedCaps = null;
    }

    caps() {
      if (!this.enabled || !this.table || !this.memory) return 0;
      if (this._cachedCaps !== null) return this._cachedCaps;
      let bits = CAP_ENABLED | detectFeatureBits(this.maxTouchPoints);
      if (!(this.memory.buffer instanceof ArrayBuffer)) {
        bits |= CAP_SHARED_MEM;
      }
      this._cachedCaps = bits >>> 0;
      return this._cachedCaps;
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
      if (!this.spiderMonkey) {
        this._fullGc();
        return;
      }
      try {
        new ArrayBuffer(this.nudgeBytes);
        this.gcNudges += 1;
      } catch (_) {
        if (this.nudgeBytes > (4 << 20)) this.nudgeBytes >>= 1;
      }
    }

    // One step of a collection on JSC, mostly about 1 ms:
    // 1, 2: a full collection finds the dead modules.
    // 3: a copy of a tiny module takes every free place. JSC sweeps the place for it, at
    //    1.5 us each, and that frees the machine code. All live at the same time, or they
    //    would take the same few places again.
    // 4, 5: a second collection finds the copies dead, so that the next ones have places.
    _collectStep() {
      const start = performance.now();
      if (this.step === 0) {
        // Every module since the last collection took a place, and the dead ones still have it.
        this.places = Math.max(this.places, this.liveModules + this.freedSinceCollection);
        this.freedSinceCollection = 0;
      }
      this.step += 1;
      try {
        if (this.step !== 3) {
          this._countMemory(this.step === 1 || this.step === 4);
        } else {
          this.held ??= [];
          const copies = this.places + SPARE_COPIES_WEBKIT - this.liveModules;
          const now = Math.min(copies, this.held.length + COPIES_PER_STEP_WEBKIT);
          getStubFn();
          while (this.held.length < now) this.held.push(structuredClone(cachedStubModule));
          if (now < copies) this.step = 2;
        }
      } catch (_) {}
      if (this.step === 5) {
        this.step = 0;
        this.gcNudges += 1;
      }
      const dt = performance.now() - start;
      this.gcMs += dt;
      if (dt > this.maxGcMs) this.maxGcMs = dt;
    }

    // JSC collects when enough was allocated since the last time, and fully if much was alive
    // then. To it every handle of the guest's shared memory is as large as that memory. So
    // some are held, and then as many again are not.
    _countMemory(hold) {
      this.held = null;
      const memory = this.memory.buffer;
      this.clonesShare ??= !(memory instanceof ArrayBuffer)
        && structuredClone(new SharedArrayBuffer(8)) instanceof SharedArrayBuffer;
      if (!this.clonesShare) {
        this.moved ??= new ArrayBuffer(MOVED_BYTES_WEBKIT);
        const moves = Math.max(16, MEMORY_HANDLES_WEBKIT * memory.byteLength / MOVED_BYTES_WEBKIT);
        for (let i = 0; i < moves; i += 1) this.moved = this.moved.transfer();
        return;
      }
      const held = [];
      for (let i = 0; i < MEMORY_HANDLES_WEBKIT; i += 1) {
        const handle = structuredClone(memory);
        if (hold) held.push(handle);
      }
      if (hold) this.held = held;
    }

    _afterFree() {
      this.freedCount += 1;
      this.freedSinceNudge += 1;
      this.freedSinceCollection += 1;
      this.liveModules = this.occupiedSlots.size;
      if (this.registry) {
        this.retained = Math.max(0, this.freedCount - this.collectedCount);
        if (this.retained > this.maxRetained) this.maxRetained = this.retained;
      }
    }

    _collectIfDue() {
      if (this.webkit) {
        if (this.step > 0 || this.freedSinceCollection >= FREED_PER_COLLECTION_WEBKIT) this._collectStep();
      } else if (this.freedPerNudge > 0 && this.freedSinceNudge >= this.freedPerNudge) {
        this.freedSinceNudge = 0;
        this._nudgeGc();
      }
    }

    // An untouched buffer that is freed at once, and how long it took.
    _bufferMs(bytes) {
      const start = performance.now();
      new ArrayBuffer(bytes, { maxByteLength: bytes }).transferToFixedLength(0);
      return performance.now() - start;
    }

    // Has V8 start marking; false if it did not, mostly because it is still marking.
    // V8 starts when a buffer brings its external memory over a limit, a tenth above what it
    // held at the last mark-compact, and looks only if the total is a new maximum: so the
    // buffers grow. The one that starts the marking takes far longer than another of its size
    // right after it. So does the very first one after guest code, of any size.
    _startMarking() {
      this._bufferMs(1 << 20);
      for (let bytes = V8_GC_STEP_BYTES; bytes <= this.gcCap; bytes += V8_GC_STEP_BYTES) {
        const ms = this._bufferMs(bytes);
        if (ms > V8_GC_START_MS && ms > 3 * this._bufferMs(bytes)) return true;
      }
      return false;
    }

    // Small arrays advance the marking by as much as they take, until a pause may have been
    // its end.
    _advanceMarking() {
      const start = performance.now();
      for (let last = start; last - start < V8_GC_ARRAYS_MS;) {
        const arr = new Array(8192);
        arr[0] = 0.5;
        const now = performance.now();
        if (now - last > V8_GC_PAUSE_MS) return;
        last = now;
      }
    }

    // Has V8 start a mark-compact. V8's threads mark while the guest runs on, and later
    // compiles end the collection, in about 3 ms. V8 (since 15.3) lets go of the dead modules
    // when the next one starts, as a worker that never returns to its event loop does not
    // sweep.
    //
    // Nobody touches the buffers, but Linux and Windows count them as memory in use, and
    // Chrome's sandbox on Linux allows a process 8 GB: so each is freed at once, and they end
    // at 1 GiB. While V8 marks, one of 2 GiB would make it collect at once and count that
    // buffer for its next limit, and later ones would grow to 8 GiB. The cap rises by a step
    // per call, only as long as nothing starts below it. If V8 is still marking after the last
    // try, the next call comes soon enough.
    _fullGc() {
      const start = performance.now();
      try {
        let started = this._startMarking();
        for (let i = 1; i < V8_GC_TRIES && !started; i += 1) {
          this._advanceMarking();
          started = this._startMarking();
        }
        if (!started) this.gcMissed += 1;
        this.gcCap = started ? V8_GC_BYTES_CAP : Math.min(this.gcCap + V8_GC_STEP_BYTES, V8_GC_BYTES_MAX);
      } catch (_) {
        // No room: V8 has collected everything it could before it gave up. Or a V8 before 11.4
        // (May 2023), which has no way to free a buffer at once.
        this.gcRefused += 1;
      }
      const dt = performance.now() - start;
      this.gcNudges += 1;
      this.gcMs += dt;
      if (dt > this.maxGcMs) this.maxGcMs = dt;
    }

    // The engine asks for it: on V8 when enough modules died, on JSC when enough regions were
    // optimized. JSC keeps their first code until every thread of the page has collected, also
    // those that run no core. A quiet one never does by itself: what it needs is in
    // docs/GUIDE.md, "Browser demo".
    collect() {
      if (this.webkit) {
        do this._collectStep(); while (this.step > 0);
        if (this.cpuIndex === 0 && typeof BroadcastChannel === 'function') {
          this.others ??= new BroadcastChannel('tinyarm-collect');
          this.others.postMessage(0);
        }
      } else if (!this.spiderMonkey) {
        this._nudgeGc();
      }
    }

    // JSC seldom says when its memory for machine code is full: new code just stays in the
    // interpreter. Only collections in time help.
    _emergencyGc() {
      if (this.webkit) {
        if (this.freedSinceCollection >= FREED_PER_COLLECTION_WEBKIT / 16) this.collect();
        return;
      }
      // The second one frees what the first one found.
      this._nudgeGc();
      this._nudgeGc();
    }

    _costFeedback() {
      // On WebKit, `padWebKitBbqOnly` inflates parsed byte size to 100 KiB while
      // `compileBytes` records unpadded `len`; Apple Silicon compiles BBQ in ~0.2ms,
      // so only signal slow compiles if rolling average time exceeds 0.75ms.
      if (this.webkit) {
        if (this.compiledCount < COST_MIN_COMPILES) return 0;
        if (this.winCompiles >= COST_WINDOW_COMPILES) {
          const avgMs = this.winCompileMs / this.winCompiles;
          this.slowCompiles = avgMs >= (this.slowCompiles ? 0.55 : 0.75);
          this.costLevel = this.slowCompiles ? 2 : 1;
          this.winCompiles = 0;
          this.winCompileMs = 0;
          this.winCompileBytes = 0;
        }
        return this.costLevel;
      }
      if (this.compiledCount < COST_MIN_COMPILES || this.compileBytes <= 0) return 0;
      if (this.winCompiles >= COST_WINDOW_COMPILES && this.winCompileBytes > 0) {
        const usPerKiB = (this.winCompileMs * 1000) / (this.winCompileBytes / 1024);
        if (usPerKiB >= COST_VERY_SLOW_US_PER_KIB) {
          this.slowCompiles = true;
          this.costLevel = 3;
        } else if (usPerKiB >= (this.slowCompiles ? COST_NORMAL_US_PER_KIB : COST_SLOW_US_PER_KIB)) {
          this.slowCompiles = true;
          this.costLevel = 2;
        } else {
          this.slowCompiles = false;
          this.costLevel = 1;
        }
        this.winCompiles = 0;
        this.winCompileMs = 0;
        this.winCompileBytes = 0;
      } else if (this.compiledCount === COST_MIN_COMPILES) {
        const usPerKiB = (this.compileMs * 1000) / (this.compileBytes / 1024);
        this.slowCompiles = usPerKiB >= COST_SLOW_US_PER_KIB;
        this.costLevel = usPerKiB >= COST_VERY_SLOW_US_PER_KIB ? 3 : (this.slowCompiles ? 2 : 1);
      }
      return this.costLevel;
    }

    compile(wasmPtr, wasmLen, rawTableSlot) {
      if (!this.enabled || !this.table || !this.memory) return -1;
      const slot = (rawTableSlot >>> 0) & 0x7fffffff;
      let replaced = null;
      try {
        const ptr = wasmPtr >>> 0;
        const len = wasmLen >>> 0;
        const allowOmg = ((rawTableSlot >>> 0) & SLOT_FLAG_ALLOW_OMG) !== 0;
        // Unroot any evicted module before nudging GC and compiling its
        // replacement so WebKit's FixedVMPoolExecutableAllocator can reclaim it.
        if (this.occupiedSlots.has(slot)) {
          replaced = this.table.get(slot);
          this.occupiedSlots.delete(slot);
          this.table.set(slot, getStubFn());
          this._afterFree();
        }
        this.freedInARow = 0;
        this._collectIfDue();
        const t0 = performance.now();
        // WebAssembly.Module rejects a view over SharedArrayBuffer, so copy out.
        const view = new Uint8Array(this.memory.buffer, ptr, len);
        let bytes = null;
        if (this.webkit) {
          if (allowOmg) {
            this.webkitOmgCount += 1;
          } else {
            bytes = padWebKitBbqOnly(view, this.webkitPadScratch);
          }
        }
        if (!bytes) {
          if (this.memory.buffer instanceof ArrayBuffer) {
            bytes = view;
          } else {
            // Reuse one non-shared ArrayBuffer scratch per Worker instead of
            // `view.slice()` so Blink PartitionAlloc / Oilpan never accumulates
            // dead DOMArrayBuffers across synchronous compile loops.
            if (!this.copyScratch || this.copyScratch.length < len) {
              this.copyScratch = new Uint8Array(Math.max(len + 16384, 196608));
            }
            this.copyScratch.set(view, 0);
            bytes = this.copyScratch.subarray(0, len);
          }
        }
        const mod = new WebAssembly.Module(bytes);
        const inst = new WebAssembly.Instance(mod, {
          e: { m: this.memory, t: this.table },
        });
        const fn = inst.exports.f;
        // V8 compiles the function at its first call. Skip on WebKit and SpiderMonkey so
        // cold regions do not allocate JSToWasm/IC wrapper stubs in fixed per-process
        // executable memory pools.
        const v8 = !this.spiderMonkey && !this.webkit;
        if (v8) fn(0, 0, 0, 0);
        const dt = performance.now() - t0;
        // The warm-up loop has V8 optimize it at once (`emitTierUp`). Its time says nothing
        // about the cost of compiles.
        if (v8) fn(0, WARM_UP_TURNS, 0, 0);
        this.table.set(slot, fn);
        this.occupiedSlots.add(slot);
        this.liveModules = this.occupiedSlots.size;
        if (this.liveModules > this.maxLive) this.maxLive = this.liveModules;
        if (this.registry) {
          // Track the Instance (kept alive by the table slot across V8/JSC/SM).
          this.registry.register(inst, 1);
        }
        this.compiledCount += 1;
        this.compileBytes += len;
        this.compileMs += dt;
        this.winCompiles += 1;
        this.winCompileBytes += len;
        this.winCompileMs += dt;
        if (dt > this.maxCompileMs) this.maxCompileMs = dt;
        return this._costFeedback();
      } catch (err) {
        if (replaced !== null) {
          // `recompileSlot` keeps the slot and its transfers when this fails. The
          // stub in their place would retire the whole budget without moving PC.
          this.table.set(slot, replaced);
          this.occupiedSlots.add(slot);
          this.freedCount -= 1;
          this.liveModules = this.occupiedSlots.size;
        }
        const msg = err && err.message ? err.message : String(err);
        if (/out of (executable )?memory/i.test(msg)) {
          // Transient executable-memory / GC backpressure: force immediate GC
          // nudges so the engine sweeps freed code, and return -2 so WasmJit
          // retries later without blacklisting the hot PC.
          this.refusedCount += 1;
          this.freedSinceNudge = 0;
          this._emergencyGc();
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
          this._afterFree();
          this.freedInARow += 1;
          if (!this.webkit || this.freedInARow > FREED_IN_A_ROW_WEBKIT) this._collectIfDue();
        }
      } catch (_) {}
    }

    summary() {
      const usPerKiB = this.compileBytes > 0 ? (this.compileMs * 1000) / (this.compileBytes / 1024) : 0;
      const errSuffix = this.compileErrors > 0 ? ` err=${this.compileErrors}(${this.firstErrorMsg || ''})` : '';
      const omgSuffix = this.webkit ? ` omg=${this.webkitOmgCount}` : '';
      return `tinyarm-jit-host[cpu${this.cpuIndex}]: compiled=${this.compiledCount} live=${this.liveModules} maxLive=${this.maxLive} freed=${this.freedCount} bytes=${this.compileBytes} compileMs=${this.compileMs.toFixed(1)} (${usPerKiB.toFixed(1)} us/KiB, max=${this.maxCompileMs.toFixed(2)}ms) collected=${this.collectedCount} retained=${this.retained} maxRet=${this.maxRetained} gcNudges=${this.gcNudges} gcMs=${this.gcMs.toFixed(0)} maxGc=${this.maxGcMs.toFixed(1)} gcRefused=${this.gcRefused} gcMissed=${this.gcMissed} refused=${this.refusedCount}${omgSuffix}${errSuffix}`;
    }

    imports() {
      return {
        tinyarm_jit_caps: () => this.caps(),
        tinyarm_jit_init_slots: (count) => this.initSlots(count | 0),
        tinyarm_jit_compile: (ptr, len, slot) => this.compile(ptr, len, slot),
        tinyarm_jit_free: (slot) => this.freeSlot(slot),
        tinyarm_jit_collect: () => this.collect(),
      };
    }
  }

  globalScope.TinyArmJitHost = TinyArmJitHost;
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = {
      TinyArmJitHost,
      CAP_MOBILE_WEBKIT,
      CAP_WEBKIT_DESKTOP,
      CAP_SPIDERMONKEY,
      CAP_ANDROID_V8,
      isWebKit,
      isMobileWebKit,
      isSpiderMonkey,
      isAndroidV8,
      padWebKitBbqOnly,
      WEBKIT_OMG_COST_LIMIT,
      _resetFeatureBitsForTest: () => {
        cachedWasmFeatureBits = null;
      },
    };
  }
})(typeof self !== 'undefined' ? self : globalThis);
