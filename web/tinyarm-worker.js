/* global WASI, ConsoleStdout, Directory, File, Fd, PreopenDirectory, wasi */

importScripts('./browser_wasi_shim/index.js');

const textEncoder = new TextEncoder();

let started = false;
let stdinFd = null;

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
    postStatus('error', error && error.stack ? error.stack : String(error));
  });
};

async function boot(message) {
  postStatus('loading', 'loading wasm');
  const wasmResponse = await fetch(message.wasmUrl || 'tinyarm.wasm', {cache: 'no-store'});
  if (!wasmResponse.ok) {
    throw new Error(`failed to fetch wasm: ${wasmResponse.status}`);
  }
  const wasm = await wasmResponse.arrayBuffer();

  postStatus('mounting', 'mounting pack');
  const root = buildRoot(message.packFiles || []);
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
  const instance = new WASI(args, env, fds, {debug: false});
  installPollOneoff(instance);

  postStatus('instantiating', 'instantiating wasm');
  const result = await WebAssembly.instantiate(wasm, {
    wasi_snapshot_preview1: instance.wasiImport,
  });

  postStatus('running', `running ${args.join(' ')}`);
  const code = instance.start(result.instance);
  postStatus('exit', `exited with status ${code}`, code);
}

function installPollOneoff(instance) {
  instance.wasiImport.poll_oneoff = (subscriptionsPtr, eventsPtr, subscriptionCount, eventCountPtr) => {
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

function buildRoot(packFiles) {
  const root = new Directory(new Map());
  ensureDirectory(root, 'pack');
  ensureDirectory(root, 'workspace');

  for (const entry of packFiles) {
    const path = normalizePackPath(entry.path || '');
    if (!path) continue;
    addFile(root, path, entry.buffer);
  }
  return root;
}

function normalizePackPath(path) {
  let clean = path.replaceAll('\\', '/').replace(/^\/+/, '');
  if (!clean || clean.endsWith('/')) return '';
  if (!clean.startsWith('pack/')) clean = `pack/${clean}`;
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

function addFile(root, path, buffer) {
  const parts = path.split('/').filter(Boolean);
  const name = parts.pop();
  if (!name) return;
  const dir = ensureDirectory(root, parts.join('/'));
  dir.contents.set(name, new File(buffer, {readonly: true}));
}

function postBytes(type, bytes) {
  const copy = new Uint8Array(bytes);
  postMessage({type, buffer: copy.buffer}, [copy.buffer]);
}

function postStatus(status, detail, code) {
  postMessage({type: 'status', status, detail, code});
}
