/* global TinyArmJitHost */
/* Secondary CPU Web Worker for TinyARM multi-core WASM SMP.
 *
 * Pre-spawned by tinyarm-worker.js before core 0 enters _start(), so Chrome
 * never stalls worker startup while core 0 blocks in synchronous Wasm.
 * Shares the compiled WebAssembly.Module and SharedArrayBuffer linear memory
 * with core 0, instantiates its own module instance (and own per-CPU JIT
 * host when enabled), signals readiness, then waits on its mailbox slot via
 * Atomics.wait until core 0 spawns it via tinyarm_wasm_spawn_cpu().
 */

importScripts('./tinyarm-jit.js' + (self.location?.search ?? '')); // of the same version

function makeMinimalWasi(memory, cpuIndex, postLog, baseTimeOrigin) {
  const ERRNO_SUCCESS = 0;
  const ERRNO_BADF = 8;
  const ERRNO_INVAL = 28;
  const ERRNO_NOSYS = 52;
  const CLOCKID_REALTIME = 0;
  // CLOCKID_MONOTONIC counts from core 0's performance.timeOrigin: each Web Worker's
  // performance.now() starts at 0 relative to its own timeOrigin, so secondary workers
  // spawned after pack download would otherwise lag core 0 by tens of seconds and
  // freeze secondary CPU CNTVCT_EL0 / Linux RCU timers.
  const originDeltaMs =
    Number.isFinite(baseTimeOrigin) && typeof performance !== 'undefined' && Number.isFinite(performance.timeOrigin)
      ? performance.timeOrigin - baseTimeOrigin
      : 0;

  function nowNs(clockId) {
    if (clockId === CLOCKID_REALTIME) {
      return BigInt(Date.now()) * 1000000n;
    }
    const ms = originDeltaMs + performance.now();
    return BigInt(Math.max(0, Math.round(ms * 1000000)));
  }

  let cachedBuf = memory.buffer;
  let cachedView = new DataView(cachedBuf);
  function getView() {
    if (memory.buffer !== cachedBuf) {
      cachedBuf = memory.buffer;
      cachedView = new DataView(cachedBuf);
    }
    return cachedView;
  }

  const base = {
    args_get: () => ERRNO_SUCCESS,
    args_sizes_get: (argcPtr, argvBufSizePtr) => {
      const v = getView();
      v.setUint32(argcPtr, 0, true);
      v.setUint32(argvBufSizePtr, 0, true);
      return ERRNO_SUCCESS;
    },
    environ_get: () => ERRNO_SUCCESS,
    environ_sizes_get: (countPtr, bufSizePtr) => {
      const v = getView();
      v.setUint32(countPtr, 0, true);
      v.setUint32(bufSizePtr, 0, true);
      return ERRNO_SUCCESS;
    },
    clock_res_get: (clockId, resPtr) => {
      getView().setBigUint64(resPtr >>> 0, 1000n, true);
      return ERRNO_SUCCESS;
    },
    clock_time_get: (clockId, _precision, timePtr) => {
      getView().setBigUint64(timePtr >>> 0, nowNs(clockId), true);
      return ERRNO_SUCCESS;
    },
    fd_write: (fd, iovsPtr, iovsLen, nwrittenPtr) => {
      if (fd !== 1 && fd !== 2) return ERRNO_BADF;
      iovsPtr >>>= 0;
      iovsLen >>>= 0;
      nwrittenPtr >>>= 0;
      const v = new DataView(memory.buffer);
      const mem = new Uint8Array(memory.buffer);
      let total = 0;
      const chunks = [];
      for (let i = 0; i < iovsLen; i += 1) {
        const ptr = v.getUint32(iovsPtr + i * 8, true);
        const len = v.getUint32(iovsPtr + i * 8 + 4, true);
        if (len > 0) {
          chunks.push(mem.slice(ptr, ptr + len));
          total += len;
        }
      }
      v.setUint32(nwrittenPtr, total, true);
      if (total > 0 && postLog) {
        const merged = new Uint8Array(total);
        let off = 0;
        for (const c of chunks) {
          merged.set(c, off);
          off += c.length;
        }
        postLog(fd === 1 ? 'stdout' : 'stderr', merged);
      }
      return ERRNO_SUCCESS;
    },
    fd_close: () => ERRNO_BADF,
    fd_fdstat_get: () => ERRNO_BADF,
    fd_fdstat_set_flags: () => ERRNO_BADF,
    fd_filestat_get: () => ERRNO_BADF,
    fd_filestat_set_size: () => ERRNO_BADF,
    fd_prestat_get: () => ERRNO_BADF,
    fd_prestat_dir_name: () => ERRNO_BADF,
    fd_pread: () => ERRNO_BADF,
    fd_pwrite: () => ERRNO_BADF,
    fd_read: () => ERRNO_BADF,
    fd_readdir: () => ERRNO_BADF,
    fd_seek: () => ERRNO_BADF,
    fd_sync: () => ERRNO_BADF,
    fd_tell: () => ERRNO_BADF,
    fd_datasync: () => ERRNO_BADF,
    fd_advise: () => ERRNO_BADF,
    fd_allocate: () => ERRNO_BADF,
    fd_filestat_set_times: () => ERRNO_BADF,
    fd_renumber: () => ERRNO_BADF,
    path_create_directory: () => ERRNO_NOSYS,
    path_filestat_get: () => ERRNO_NOSYS,
    path_filestat_set_times: () => ERRNO_NOSYS,
    path_link: () => ERRNO_NOSYS,
    path_open: () => ERRNO_NOSYS,
    path_readlink: () => ERRNO_NOSYS,
    path_remove_directory: () => ERRNO_NOSYS,
    path_rename: () => ERRNO_NOSYS,
    path_symlink: () => ERRNO_NOSYS,
    path_unlink_file: () => ERRNO_NOSYS,
    poll_oneoff: (subsPtr, eventsPtr, nsubs, neventsPtr) => {
      subsPtr >>>= 0;
      eventsPtr >>>= 0;
      nsubs >>>= 0;
      neventsPtr >>>= 0;
      if (nsubs === 0 || !neventsPtr) return ERRNO_INVAL;
      const v = new DataView(memory.buffer);
      let emitted = 0;
      const sleeper = new Int32Array(new SharedArrayBuffer(4));
      for (let i = 0; i < nsubs; i += 1) {
        const ptr = subsPtr + i * 48;
        const userdata = v.getBigUint64(ptr, true);
        const type = v.getUint8(ptr + 8);
        if (type === 0) {
          const clockId = v.getUint32(ptr + 16, true);
          const timeout = v.getBigUint64(ptr + 24, true);
          const flags = v.getUint16(ptr + 40, true);
          const abs = (flags & 1) !== 0;
          const now = nowNs(clockId);
          const deadline = abs ? timeout : now + timeout;
          if (deadline > now) {
            const ms = Number((deadline - now + 999999n) / 1000000n);
            Atomics.wait(sleeper, 0, 0, Math.min(ms, 2147483647));
          }
          const ep = eventsPtr + emitted * 32;
          v.setBigUint64(ep, userdata, true);
          v.setUint16(ep + 8, ERRNO_SUCCESS, true);
          v.setUint8(ep + 10, 0);
          emitted += 1;
        }
      }
      v.setUint32(neventsPtr, emitted, true);
      return ERRNO_SUCCESS;
    },
    proc_exit: (code) => {
      throw new Error(`cpu${cpuIndex} proc_exit(${code})`);
    },
    random_get: (bufPtr, bufLen) => {
      const dst = new Uint8Array(memory.buffer, bufPtr >>> 0, bufLen >>> 0);
      let off = 0;
      while (off < bufLen) {
        const n = Math.min(65536, bufLen - off);
        const tmp = new Uint8Array(n);
        crypto.getRandomValues(tmp);
        dst.set(tmp, off);
        off += n;
      }
      return ERRNO_SUCCESS;
    },
    sched_yield: () => ERRNO_SUCCESS,
    sock_accept: () => ERRNO_NOSYS,
    sock_recv: () => ERRNO_NOSYS,
    sock_send: () => ERRNO_NOSYS,
    sock_shutdown: () => ERRNO_NOSYS,
  };

  return new Proxy(base, {
    get(target, prop) {
      if (prop in target) return target[prop];
      return () => ERRNO_NOSYS;
    },
  });
}

self.onmessage = async (event) => {
  const msg = event.data || {};
  if (msg.type !== 'init') return;

  const { module: wasmModule, memory, cpuIndex, mailboxSab, jitEnabled, jitStats, baseTimeOrigin, bootTimeOriginMs, maxTouchPoints } = msg;
  const effectiveTimeOrigin = Number.isFinite(baseTimeOrigin) ? baseTimeOrigin : bootTimeOriginMs;
  const mailbox = new Int32Array(mailboxSab);
  const slot = cpuIndex * 4;

  let instance = null;
  let arg = 0;
  try {
    let jitHost = null;
    if (typeof TinyArmJitHost === 'function') {
      jitHost = new TinyArmJitHost({ memory, cpuIndex, enabled: jitEnabled !== false, maxTouchPoints: Number(maxTouchPoints) || 0 });
    }

    const tinyarmHost = {
      tinyarm_wasm_spawn_cpu: () => -1,
      ...(jitHost ? jitHost.imports() : {}),
    };

    const wasiImport = makeMinimalWasi(memory, cpuIndex, (stream, bytes) => {
      postMessage({ type: stream, buffer: bytes.buffer }, [bytes.buffer]);
    }, effectiveTimeOrigin);

    instance = await WebAssembly.instantiate(wasmModule, {
      env: { memory },
      wasi_snapshot_preview1: wasiImport,
      tinyarm_host: tinyarmHost,
    });

    if (jitHost) {
      jitHost.bind(instance);
    }

    postMessage({ type: 'ready', cpuIndex });

    // Wait synchronously until core 0 publishes { arg, stackTop } and sets flag = 1.
    while (true) {
      const flag = Atomics.load(mailbox, slot);
      if (flag === 1) break;
      if (flag === 2) return; // shutdown before spawn
      // Safari keeps code that the other cores replaced until this thread collects too.
      if (Atomics.wait(mailbox, slot, 0, 5000) === 'timed-out' && jitHost && jitHost.webkit) jitHost.collect();
    }

    arg = Atomics.load(mailbox, slot + 1) >>> 0;
    const stackTop = Atomics.load(mailbox, slot + 2) >>> 0;

    if (instance.exports.__stack_pointer) {
      instance.exports.__stack_pointer.value = stackTop;
    }
    instance.exports.tinyarm_wasm_cpu_entry(arg);
    if (jitStats && jitHost) {
      const bytes = new TextEncoder().encode(jitHost.summary() + '\n');
      postMessage({ type: 'stderr', buffer: bytes.buffer }, [bytes.buffer]);
    }
    postMessage({ type: 'cpu-exit', cpuIndex });
  } catch (err) {
    try {
      if (instance && typeof instance.exports.tinyarm_wasm_cpu_abort === 'function' && arg) {
        instance.exports.tinyarm_wasm_cpu_abort(arg);
      }
    } catch (_) {}
    postMessage({
      type: 'cpu-error',
      cpuIndex,
      detail: err && err.stack ? err.stack : String(err),
    });
  }
};
