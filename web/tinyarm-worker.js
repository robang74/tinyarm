/* global WASI, ConsoleStdout, Directory, File, Fd, PreopenDirectory, wasi, TinyArmJitHost */

// These scripts and tinyarm.wasm only work with files of the same version. A page that adds a
// query to this worker's address, such as ?v=1.7.11, gets the others by the same query; a
// `wasmUrl` of its own needs one too.
const VERSION_QUERY = self.location?.search ?? '';
importScripts('./browser_wasi_shim/index.js' + VERSION_QUERY);
importScripts('./tinyarm-jit.js' + VERSION_QUERY);

const textEncoder = new TextEncoder();

let started = false;
let stdinFd = null;
let cpuWorkers = [];
let ioWorker = null;

class StdinFd extends Fd {
  constructor(sharedBuffer, initialText) {
    super();
    this.initial = initialText ? textEncoder.encode(initialText) : new Uint8Array();
    this.initialOffset = 0;
    this.ctrl = sharedBuffer ? new Int32Array(sharedBuffer, 0, 2) : null;
    this.data = sharedBuffer ? new Uint8Array(sharedBuffer, 8) : null;
  }

  push(text) {
    if (!text || this.ctrl) return;
    this.pushBytes(textEncoder.encode(text));
  }

  pushBytes(next) {
    if (!next || next.length === 0 || this.ctrl) return;
    const merged = new Uint8Array(this.initial.length - this.initialOffset + next.length);
    merged.set(this.initial.slice(this.initialOffset));
    merged.set(next, this.initial.length - this.initialOffset);
    this.initial = merged;
    this.initialOffset = 0;
  }

  fd_fdstat_get() {
    const fdstat = new wasi.Fdstat(wasi.FILETYPE_CHARACTER_DEVICE, 0);
    fdstat.fs_rights_base = BigInt(wasi.RIGHTS_FD_READ);
    fdstat.fs_rights_inheriting = 0n;
    return {ret: wasi.ERRNO_SUCCESS, fdstat};
  }

  fd_filestat_get() {
    return {
      ret: wasi.ERRNO_SUCCESS,
      filestat: new wasi.Filestat(0n, wasi.FILETYPE_CHARACTER_DEVICE, 0n),
    };
  }

  fd_read(size) {
    if (this.initialOffset < this.initial.length) {
      const end = Math.min(this.initial.length, this.initialOffset + size);
      const data = this.initial.slice(this.initialOffset, end);
      this.initialOffset = end;
      return {ret: wasi.ERRNO_SUCCESS, data};
    }

    if (!this.ctrl || !this.data) {
      return {ret: wasi.ERRNO_SUCCESS, data: new Uint8Array()};
    }

    const capacity = this.data.length;
    let read = Atomics.load(this.ctrl, 0);
    const write = Atomics.load(this.ctrl, 1);
    const available = write >= read ? write - read : capacity - read + write;
    if (available === 0) {
      return {ret: wasi.ERRNO_SUCCESS, data: new Uint8Array()};
    }

    const count = Math.min(size, available);
    const data = new Uint8Array(count);
    for (let i = 0; i < count; i += 1) {
      data[i] = this.data[read];
      read = (read + 1) % capacity;
    }
    Atomics.store(this.ctrl, 0, read);
    return {ret: wasi.ERRNO_SUCCESS, data};
  }

  fd_read_ready() {
    if (this.initialOffset < this.initial.length) return true;
    if (!this.ctrl || !this.data) return false;
    return this.availableSharedBytes() > 0;
  }

  availableSharedBytes() {
    const capacity = this.data.length;
    const read = Atomics.load(this.ctrl, 0);
    const write = Atomics.load(this.ctrl, 1);
    return write >= read ? write - read : capacity - read + write;
  }
}

self.onmessage = event => {
  const message = event.data || {};
  if (message.type === 'stdin') {
    if (stdinFd) stdinFd.push(message.text || '');
    return;
  }
  if (message.type === 'stdin-bytes') {
    if (stdinFd) stdinFd.pushBytes(new Uint8Array(message.buffer || new ArrayBuffer(0)));
    return;
  }
  if (message.type !== 'boot') return;
  if (started) {
    postStatus('error', 'worker already started');
    return;
  }
  started = true;
  boot(message).catch(error => {
    cleanupCpuWorkers();
    postStatus('error', error && error.stack ? error.stack : String(error));
  });
};

// The machine's core count: -smp, or else what the config says (`cpus`). CPU
// workers must exist before _start, so it cannot wait for TinyARM to read it.
function parseSmpCount(args, packFiles) {
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if ((arg === '-smp' || arg === '--smp') && i + 1 < args.length) {
      const n = parseInt(args[i + 1], 10);
      if (Number.isFinite(n) && n >= 1) return Math.min(n, 64);
    } else if (arg.startsWith('-smp=') || arg.startsWith('--smp=')) {
      const n = parseInt(arg.slice(arg.indexOf('=') + 1), 10);
      if (Number.isFinite(n) && n >= 1) return Math.min(n, 64);
    }
  }
  return configCpus(args, packFiles);
}

function configCpus(args, packFiles) {
  const flag = args.findIndex(arg => arg === '-config' || arg === '--config');
  const path = normalizePackPath(flag >= 0 ? args[flag + 1] || '' : 'pack/config');
  const entry = packFiles.find(file => file.buffer && normalizePackPath(file.path || '') === path);
  if (!entry) return 1;
  const text = new TextDecoder().decode(entry.buffer);
  // Strings and comments first, so that neither can hold a `cpus:`.
  const bare = text.replace(/"(?:[^"\\]|\\.)*"|\/\/[^\n]*|\/\*[^]*?\*\//g, match => (match === '"cpus"' ? 'cpus' : ' '));
  const cpus = /[{,\s]cpus\s*:\s*(0x[0-9a-f]+|\d+)/i.exec(bare);
  return cpus ? Math.min(Math.max(Number(cpus[1]), 1), 64) : 1;
}

function cleanupCpuWorkers(mailbox) {
  if (mailbox) {
    for (let cpu = 1; cpu < 64; cpu += 1) {
      const slot = cpu * 4;
      if (Atomics.compareExchange(mailbox, slot, 0, 2) === 0) {
        Atomics.notify(mailbox, slot, 1);
      }
    }
  }
  for (const w of cpuWorkers) {
    try {
      w.terminate();
    } catch (_) {}
  }
  cpuWorkers = [];
  if (ioWorker) {
    try {
      ioWorker.terminate();
    } catch (_) {}
    ioWorker = null;
  }
}

async function preSpawnCpuWorkers(wasmModule, memory, smpCount, jitEnabled, jitStats, baseTimeOrigin, maxTouchPoints) {
  const mailboxSab = new SharedArrayBuffer(64 * 16);
  const mailbox = new Int32Array(mailboxSab);
  if (smpCount <= 1) {
    return {mailboxSab, mailbox};
  }
  const readyPromises = [];
  for (let cpuIndex = 1; cpuIndex < smpCount; cpuIndex += 1) {
    const worker = new Worker('tinyarm-cpu-worker.js' + VERSION_QUERY);
    cpuWorkers.push(worker);
    readyPromises.push(
      new Promise((resolve, reject) => {
        worker.onmessage = ev => {
          const m = ev.data || {};
          if (m.type === 'ready') {
            resolve();
          } else if (m.type === 'stdout' || m.type === 'stderr') {
            postMessage({type: m.type, buffer: m.buffer}, [m.buffer]);
          } else if (m.type === 'cpu-error') {
            postBytes('stderr', textEncoder.encode(`[cpu${m.cpuIndex}] ${m.detail}\n`));
          }
        };
        worker.onerror = err => {
          reject(new Error(`cpu${cpuIndex} worker failed: ${err.message || err}`));
        };
        worker.postMessage({
          type: 'init',
          module: wasmModule,
          memory,
          cpuIndex,
          mailboxSab,
          jitEnabled,
          jitStats,
          baseTimeOrigin,
          bootTimeOriginMs: baseTimeOrigin,
          maxTouchPoints,
        });
      }),
    );
  }
  await Promise.all(readyPromises);
  return {mailboxSab, mailbox};
}

function parseWasmMemoryInitial(wasmBuffer) {
  try {
    const b = new Uint8Array(wasmBuffer);
    if (b.length < 8 || b[0] !== 0x00 || b[1] !== 0x61 || b[2] !== 0x73 || b[3] !== 0x6d) return 64;
    let p = 8;
    const readUleb = () => {
      let v = 0;
      let s = 0;
      while (p < b.length) {
        const c = b[p++];
        v |= (c & 0x7f) << s;
        if ((c & 0x80) === 0) return v >>> 0;
        s += 7;
      }
      return 0;
    };
    const dec = new TextDecoder();
    while (p < b.length) {
      const sid = b[p++];
      const sz = readUleb();
      const end = p + sz;
      if (sid === 2) {
        const cnt = readUleb();
        for (let i = 0; i < cnt && p < end; i += 1) {
          const ml = readUleb();
          const mod = dec.decode(b.subarray(p, p + ml));
          p += ml;
          const nl = readUleb();
          const nm = dec.decode(b.subarray(p, p + nl));
          p += nl;
          const kind = b[p++];
          if (kind === 0) {
            readUleb();
          } else if (kind === 1) {
            p += 1;
            const fl = b[p++];
            readUleb();
            if (fl & 1) readUleb();
          } else if (kind === 2) {
            const fl = b[p++];
            const ini = readUleb();
            if (fl & 1) readUleb();
            if (mod === 'env' && nm === 'memory' && ini > 0) return ini;
          } else if (kind === 3) {
            p += 2;
          } else {
            break;
          }
        }
        break;
      }
      p = end;
    }
  } catch (_) {}
  return 64;
}

async function boot(message) {
  postStatus('loading', 'loading wasm');
  const wasmResponse = await fetch(message.wasmUrl || 'tinyarm.wasm' + VERSION_QUERY, {cache: 'no-store'});
  if (!wasmResponse.ok) {
    throw new Error(`failed to fetch wasm: ${wasmResponse.status}`);
  }
  const wasm = await wasmResponse.arrayBuffer();
  const wasmModule = await WebAssembly.compile(wasm);
  const moduleImports = WebAssembly.Module.imports(wasmModule);
  const importsMemory = moduleImports.some(i => i.module === 'env' && i.name === 'memory' && i.kind === 'memory');

  postStatus('mounting', 'mounting pack');
  const httpInodes = [];
  const root = buildRoot(message.packFiles || [], httpInodes);
  if (httpInodes.length > 0 && typeof SharedArrayBuffer === 'function' && typeof Atomics.wait === 'function') {
    await startIoPrefetchWorker(httpInodes);
  }
  stdinFd = new StdinFd(message.stdinBuffer || null, message.initialStdin || '');

  const stdout = new ConsoleStdout(bytes => postBytes('stdout', bytes));
  const stderr = new ConsoleStdout(bytes => postBytes('stderr', bytes));
  const fds = [];
  fds[0] = stdinFd;
  fds[1] = stdout;
  fds[2] = stderr;
  fds[3] = new PreopenDirectory('/', root.contents);

  const args = [message.programName || 'tinyarm', ...(message.args || [])];
  const env = message.env || [];
  const smpCount = parseSmpCount(args, message.packFiles || []);
  const jitEnabled = message.jitEnabled !== false && !args.includes('-no-jit') && !args.includes('--no-jit');
  const jitStats = env.some(e => e.startsWith('TINYARM_JIT_STATS=') && e.length > 'TINYARM_JIT_STATS='.length);

  const instance = new WASI(args, env, fds, {debug: false});
  installPollOneoff(instance);

  let memory = null;
  let mailbox = null;
  let jitHost = null;
  const importObj = {
    wasi_snapshot_preview1: instance.wasiImport,
  };

  if (importsMemory) {
    if (typeof SharedArrayBuffer === 'undefined') {
      throw new Error('SharedArrayBuffer unavailable: serve TinyARM with COOP/COEP headers for Web SMP/JIT');
    }
    const iniPages = parseWasmMemoryInitial(wasm);
    const reqMaxPages = Number.isFinite(message.maxMemoryPages)
      ? Math.max(iniPages, Math.min(65536, message.maxMemoryPages | 0))
      : 65536;
    for (const cap of [reqMaxPages, 61440, 57344, 32768, 16384, 8192]) {
      if (iniPages > cap) continue;
      try {
        memory = new WebAssembly.Memory({initial: iniPages, maximum: cap, shared: true});
        break;
      } catch (_) {}
    }
    if (!memory) {
      throw new Error('Failed to allocate shared WebAssembly.Memory');
    }
    importObj.env = {memory};

    if (smpCount > 1) {
      postStatus('spawning', `starting ${smpCount} Web Worker CPU cores`);
    }
    const baseTimeOrigin = typeof performance !== 'undefined' && Number.isFinite(performance.timeOrigin)
      ? performance.timeOrigin
      : null;
    const maxTouchPoints = Number(message.maxTouchPoints) ||
      ((typeof navigator !== 'undefined' && Number(navigator.maxTouchPoints)) || 0);
    const spawned = await preSpawnCpuWorkers(wasmModule, memory, smpCount, jitEnabled, jitStats, baseTimeOrigin, maxTouchPoints);
    mailbox = spawned.mailbox;

    if (typeof TinyArmJitHost === 'function') {
      jitHost = new TinyArmJitHost({memory, cpuIndex: 0, enabled: jitEnabled, maxTouchPoints});
    }

    importObj.tinyarm_host = {
      tinyarm_wasm_spawn_cpu(cpuIndex, arg, stackTop) {
        if (!mailbox || cpuIndex < 1 || cpuIndex >= smpCount) return -1;
        const slot = cpuIndex * 4;
        Atomics.store(mailbox, slot + 1, arg | 0);
        Atomics.store(mailbox, slot + 2, stackTop | 0);
        Atomics.store(mailbox, slot, 1);
        Atomics.notify(mailbox, slot, 1);
        return cpuIndex | 0;
      },
      ...(jitHost ? jitHost.imports() : {}),
    };
  }

  postStatus('instantiating', 'instantiating wasm');
  const wasmInstance = await WebAssembly.instantiate(wasmModule, importObj);
  if (jitHost) {
    jitHost.bind(wasmInstance);
  }

  // browser_wasi_shim reads `this.inst.exports.memory.buffer`. When memory is
  // imported (shared-memory SMP build), expose it on the wrapper object too.
  const startInstance = memory && !wasmInstance.exports.memory
    ? {exports: {...wasmInstance.exports, memory}}
    : wasmInstance;

  postStatus('running', `running ${args.join(' ')}`);
  let code = 0;
  try {
    code = instance.start(startInstance);
  } finally {
    if (jitStats && jitHost) {
      postBytes('stderr', textEncoder.encode(jitHost.summary() + '\n'));
    }
    // Allow secondary CPU workers to flush jitHost.summary() or cpu-error before termination.
    if (cpuWorkers.length > 0) {
      await new Promise(r => setTimeout(r, 20));
    }
    cleanupCpuWorkers(mailbox);
  }
  postStatus('exit', `exited with status ${code}`, code);
}

function installPollOneoff(instance) {
  instance.wasiImport.poll_oneoff = (subscriptionsPtr, eventsPtr, subscriptionCount, eventCountPtr) => {
    subscriptionsPtr >>>= 0;
    eventsPtr >>>= 0;
    subscriptionCount >>>= 0;
    eventCountPtr >>>= 0;
    if (subscriptionCount === 0 || !eventCountPtr) return wasi.ERRNO_INVAL;
    const memory = instance.inst && instance.inst.exports && instance.inst.exports.memory;
    if (!memory) return wasi.ERRNO_INVAL;

    const view = new DataView(memory.buffer);
    const subscriptionSize = 48;
    const eventSize = 32;
    let emitted = 0;

    for (let i = 0; i < subscriptionCount; i += 1) {
      const ptr = subscriptionsPtr + i * subscriptionSize;
      const userdata = view.getBigUint64(ptr, true);
      const eventType = view.getUint8(ptr + 8);

      if (eventType === wasi.EVENTTYPE_FD_READ) {
        const fd = view.getInt32(ptr + 16, true);
        const fdObj = instance.fds[fd];
        if (fdObj && (!fdObj.fd_read_ready || fdObj.fd_read_ready())) {
          writePollEvent(view, eventsPtr + emitted * eventSize, userdata, eventType, 0n, 0);
          emitted += 1;
        }
        continue;
      }

      if (eventType === wasi.EVENTTYPE_FD_WRITE) {
        writePollEvent(view, eventsPtr + emitted * eventSize, userdata, eventType, 0n, 0);
        emitted += 1;
        continue;
      }

      if (eventType === wasi.EVENTTYPE_CLOCK) {
        waitForClockSubscription(view, ptr);
        writePollEvent(view, eventsPtr + emitted * eventSize, userdata, eventType, 0n, 0);
        emitted += 1;
        continue;
      }

      return wasi.ERRNO_INVAL;
    }

    view.setUint32(eventCountPtr, emitted, true);
    return wasi.ERRNO_SUCCESS;
  };
}

function waitForClockSubscription(view, ptr) {
  const clockId = view.getUint32(ptr + 16, true);
  const timeout = view.getBigUint64(ptr + 24, true);
  const flags = view.getUint16(ptr + 40, true);
  const absolute = (flags & wasi.SUBCLOCKFLAGS_SUBSCRIPTION_CLOCK_ABSTIME) !== 0;
  const deadline = absolute ? timeout : wasiNow(clockId) + timeout;
  const now = wasiNow(clockId);
  if (deadline <= now) return;
  blockingSleepMillis(nanosToMillisCeil(deadline - now));
}

function nanosToMillisCeil(ns) {
  const ms = (ns + 999999n) / 1000000n;
  return Number(ms > 2147483647n ? 2147483647n : ms);
}

function blockingSleepMillis(ms) {
  if (ms <= 0) return;
  if (typeof SharedArrayBuffer === 'function' && typeof Atomics.wait === 'function') {
    const sleeper = new Int32Array(new SharedArrayBuffer(4));
    Atomics.wait(sleeper, 0, 0, ms);
    return;
  }

  const end = performance.now() + ms;
  while (performance.now() < end) {}
}

function wasiNow(clockId) {
  if (clockId === wasi.CLOCKID_REALTIME) {
    return BigInt(Date.now()) * 1000000n;
  }
  return BigInt(Math.round(performance.now() * 1000000));
}

function writePollEvent(view, ptr, userdata, eventType, nbytes, flags) {
  view.setBigUint64(ptr, userdata, true);
  view.setUint16(ptr + 8, wasi.ERRNO_SUCCESS, true);
  view.setUint8(ptr + 10, eventType);
  view.setUint8(ptr + 11, 0);
  view.setUint32(ptr + 12, 0, true);
  view.setBigUint64(ptr + 16, nbytes, true);
  view.setUint16(ptr + 24, flags, true);
  view.setUint16(ptr + 26, 0, true);
  view.setUint32(ptr + 28, 0, true);
}

class HttpRangeInode {
  constructor(url, size, fileId = -1) {
    this.ino = HttpRangeInode.nextIno++;
    this.url = url;
    this.size = Number(size) || 0;
    this.fileId = fileId;
    this.io = null;
    this.chunkSize = 262144;
    const ua = typeof navigator !== 'undefined' ? (navigator.userAgent || '') : '';
    const isWebKit = /AppleWebKit/i.test(ua) && !/Chrome|Chromium|Edg|OPR|Firefox|FxiOS/i.test(ua);
    this.maxChunks = isWebKit ? 128 : 256; // 32 MiB on Safari (Jetsam-safe), 64 MiB on desktop
    this.cache = new Map();
    this.bytesFetched = 0;
    this.httpReqs = 0;
    this.lastFetchedEnd = -1;
    this.seqStreak = 0;
  }

  stat() {
    return new wasi.Filestat(this.ino, wasi.FILETYPE_REGULAR_FILE, BigInt(this.size));
  }

  path_open() {
    return {ret: 0, fd_obj: new OpenHttpRangeFile(this)};
  }

  fetchSpan(startChunk, numChunks) {
    const startByte = startChunk * this.chunkSize;
    const endByte = Math.min(this.size - 1, (startChunk + numChunks) * this.chunkSize - 1);
    if (startByte > endByte) return;
    let bytes;
    if (this.io && this.fileId >= 0) {
      const {worker, ctrl, payload} = this.io;
      Atomics.store(ctrl, 1, this.fileId);
      Atomics.store(ctrl, 2, startChunk);
      Atomics.store(ctrl, 3, numChunks);
      Atomics.store(ctrl, 0, 1);
      worker.postMessage(0);
      while (Atomics.load(ctrl, 0) === 1) {
        Atomics.wait(ctrl, 0, 1, 200);
      }
      const st = Atomics.load(ctrl, 0);
      const n = Atomics.load(ctrl, 4);
      const status = Atomics.load(ctrl, 5);
      Atomics.store(ctrl, 0, 0);
      if (st !== 2) {
        throw new Error(`Async HTTP Range ${startByte}-${endByte} failed: ${status}`);
      }
      bytes = payload.subarray(0, n);
    } else {
      const xhr = new XMLHttpRequest();
      xhr.open('GET', this.url, false);
      xhr.setRequestHeader('Range', `bytes=${startByte}-${endByte}`);
      try {
        xhr.responseType = 'arraybuffer';
        xhr.send(null);
        if (xhr.status !== 206 && xhr.status !== 200) {
          throw new Error(`HTTP Range ${startByte}-${endByte} failed: ${xhr.status}`);
        }
        bytes = new Uint8Array(xhr.response);
      } catch (err) {
        if (xhr.status === 206 || xhr.status === 200) throw err;
        const x2 = new XMLHttpRequest();
        x2.open('GET', this.url, false);
        x2.setRequestHeader('Range', `bytes=${startByte}-${endByte}`);
        x2.overrideMimeType('text/plain; charset=x-user-defined');
        x2.send(null);
        if (x2.status !== 206 && x2.status !== 200) {
          throw new Error(`HTTP Range ${startByte}-${endByte} failed: ${x2.status}`);
        }
        const txt = x2.responseText;
        bytes = new Uint8Array(txt.length);
        for (let i = 0; i < txt.length; i += 1) bytes[i] = txt.charCodeAt(i) & 0xff;
      }
    }
    this.httpReqs += 1;
    this.bytesFetched += bytes.byteLength;
    for (let i = 0; i < numChunks; i += 1) {
      const off = i * this.chunkSize;
      if (off >= bytes.byteLength) break;
      const slice = bytes.subarray(off, Math.min(bytes.byteLength, off + this.chunkSize));
      const copy = new Uint8Array(slice.length);
      copy.set(slice);
      const cid = startChunk + i;
      if (this.cache.has(cid)) this.cache.delete(cid);
      this.cache.set(cid, copy);
      while (this.cache.size > this.maxChunks) {
        this.cache.delete(this.cache.keys().next().value);
      }
    }
  }

  readRange(offset, length) {
    if (offset < 0 || offset >= this.size || length <= 0) return new Uint8Array(0);
    const actual = Math.min(length, this.size - offset);
    const out = new Uint8Array(actual);
    const firstChunk = Math.floor(offset / this.chunkSize);
    const lastChunk = Math.floor((offset + actual - 1) / this.chunkSize);

    let c = firstChunk;
    while (c <= lastChunk) {
      if (!this.cache.has(c)) {
        // Adaptive coalescing: fetch only needed chunks (typically 1 = 256 KiB)
        // on random ext4 seeks, scaling up to 4 contiguous chunks (1 MiB) once
        // sequential streaming is detected.
        const isSeq = c >= this.lastFetchedEnd - 1 && c <= this.lastFetchedEnd + 2;
        this.seqStreak = isSeq ? Math.min(this.seqStreak + 1, 8) : 0;
        const maxRun = this.seqStreak >= 1 ? 4 : Math.min(4, Math.max(1, lastChunk - c + 1));
        let run = 1;
        while (run < maxRun && !this.cache.has(c + run) && (c + run) * this.chunkSize < this.size) {
          run += 1;
        }
        this.fetchSpan(c, run);
        this.lastFetchedEnd = c + run;
      }
      const chunk = this.cache.get(c);
      if (!chunk) {
        throw new Error(`HttpRangeInode missing chunk ${c}`);
      }
      this.cache.delete(c);
      this.cache.set(c, chunk);
      const chunkStart = c * this.chunkSize;
      const srcOff = Math.max(0, offset - chunkStart);
      const dstOff = Math.max(0, chunkStart - offset);
      const copyLen = Math.min(chunk.length - srcOff, actual - dstOff);
      out.set(chunk.subarray(srcOff, srcOff + copyLen), dstOff);
      c += 1;
    }
    return out;
  }
}
HttpRangeInode.nextIno = 0x100000n;

class OpenHttpRangeFile extends Fd {
  constructor(inode) {
    super();
    this.inode = inode;
    this.file_pos = 0n;
  }

  fd_fdstat_get() {
    return {ret: 0, fdstat: new wasi.Fdstat(wasi.FILETYPE_REGULAR_FILE, 0)};
  }

  fd_filestat_get() {
    return {ret: 0, filestat: this.inode.stat()};
  }

  fd_read(size) {
    const data = this.inode.readRange(Number(this.file_pos), Number(size));
    this.file_pos += BigInt(data.length);
    return {ret: 0, data};
  }

  fd_pread(size, offset) {
    const data = this.inode.readRange(Number(offset), Number(size));
    return {ret: 0, data};
  }

  fd_seek(offset, whence) {
    let next;
    switch (whence) {
      case wasi.WHENCE_SET:
        next = offset;
        break;
      case wasi.WHENCE_CUR:
        next = this.file_pos + offset;
        break;
      case wasi.WHENCE_END:
        next = BigInt(this.inode.size) + offset;
        break;
      default:
        return {ret: wasi.ERRNO_INVAL, offset: 0n};
    }
    if (next < 0n) return {ret: wasi.ERRNO_INVAL, offset: 0n};
    this.file_pos = next;
    return {ret: 0, offset: this.file_pos};
  }

  fd_tell() {
    return {ret: 0, offset: this.file_pos};
  }

  fd_write() {
    return {ret: wasi.ERRNO_BADF, nwritten: 0};
  }

  fd_pwrite() {
    return {ret: wasi.ERRNO_BADF, nwritten: 0};
  }
}

async function startIoPrefetchWorker(httpInodes) {
  const sab = new SharedArrayBuffer(64 + 4 * 262144);
  const ctrl = new Int32Array(sab, 0, 16);
  const payload = new Uint8Array(sab, 64, 4 * 262144);
  const worker = new Worker('tinyarm-io-worker.js' + VERSION_QUERY);
  ioWorker = worker;
  const files = httpInodes.map(inode => ({
    url: new URL(inode.url, self.location.href).href,
    size: inode.size,
  }));
  await new Promise((resolve, reject) => {
    worker.onmessage = ev => {
      if (ev.data && ev.data.type === 'ready') resolve();
    };
    worker.onerror = err => reject(new Error(`io worker failed: ${err.message || err}`));
    worker.postMessage({type: 'init', sab, files});
  });
  const io = {worker, ctrl, payload};
  for (const inode of httpInodes) inode.io = io;
}

function buildRoot(packFiles, httpInodes) {
  const root = new Directory(new Map());
  ensureDirectory(root, 'pack');
  ensureDirectory(root, 'workspace');

  for (const entry of packFiles) {
    const path = normalizePackPath(entry.path || '');
    if (!path) continue;
    if (entry.url && Number.isFinite(entry.size)) {
      addHttpFile(root, path, entry.url, entry.size, httpInodes);
    } else {
      addFile(root, path, entry.buffer, entry.writable);
    }
  }
  return root;
}

function normalizePackPath(path) {
  let clean = path.replaceAll('\\', '/').replace(/^\/+/, '');
  if (!clean || clean.endsWith('/')) return '';
  if (!clean.startsWith('pack/') && !clean.startsWith('workspace/')) clean = `pack/${clean}`;
  return clean;
}

function ensureDirectory(root, path) {
  const parts = path.split('/').filter(Boolean);
  let dir = root;
  for (const part of parts) {
    let child = dir.contents.get(part);
    if (!(child instanceof Directory)) {
      child = new Directory(new Map());
      child.parent = dir;
      dir.contents.set(part, child);
    }
    dir = child;
  }
  return dir;
}

function addFile(root, path, buffer, writable) {
  const parts = path.split('/').filter(Boolean);
  const name = parts.pop();
  if (!name) return;
  const dir = ensureDirectory(root, parts.join('/'));
  dir.contents.set(name, new File(buffer, {readonly: !writable}));
}

function addHttpFile(root, path, url, size, httpInodes) {
  const parts = path.split('/').filter(Boolean);
  const name = parts.pop();
  if (!name) return;
  const dir = ensureDirectory(root, parts.join('/'));
  const fileId = httpInodes ? httpInodes.length : -1;
  const inode = new HttpRangeInode(url, size, fileId);
  if (httpInodes) httpInodes.push(inode);
  dir.contents.set(name, inode);
}

function postBytes(type, bytes) {
  const copy = new Uint8Array(bytes);
  postMessage({type, buffer: copy.buffer}, [copy.buffer]);
}

function postStatus(status, detail, code) {
  postMessage({type: 'status', status, detail, code});
}
