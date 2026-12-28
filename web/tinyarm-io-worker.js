/* TinyARM Async HTTP-Range I/O & Prefetch Worker
 * Replaces WebKit/Safari's broken sync-XHR `charCodeAt` fallback with native
 * zero-copy async `fetch()` + `arrayBuffer()` + pipelined sequential read-ahead,
 * communicating with `tinyarm-worker.js` via a 1 MiB SharedArrayBuffer mailbox.
 */

const CHUNK_SIZE = 262144; // 256 KiB
const SPAN_CHUNKS = 4; // 1 MiB per HTTP Range request
const MAX_PREFETCH_CHUNKS = 32; // 8 MiB prefetch buffer (evicted immediately on handoff)

// Safari frees code that the cores replaced when this thread has collected too.
let moved = null;
try {
  new BroadcastChannel('tinyarm-collect').onmessage = () => {
    try {
      moved ??= new ArrayBuffer(1 << 25);
      for (let i = 0; i < 8; i += 1) moved = moved.transfer();
    } catch (_) {}
  };
} catch (_) {}

let ctrl = null;
let payload = null;
let files = [];

function putPrefetchChunk(f, cid, bytes) {
  if (f.prefetch.has(cid)) f.prefetch.delete(cid);
  f.prefetch.set(cid, bytes);
  while (f.prefetch.size > MAX_PREFETCH_CHUNKS) {
    f.prefetch.delete(f.prefetch.keys().next().value);
  }
}

function fetchSpanAsync(f, startChunk, numChunks) {
  const maxChunk = Math.ceil(f.size / CHUNK_SIZE);
  const actualChunks = Math.min(numChunks, maxChunk - startChunk);
  if (actualChunks <= 0) return Promise.resolve(true);

  const startByte = startChunk * CHUNK_SIZE;
  const endByte = Math.min(f.size - 1, (startChunk + actualChunks) * CHUNK_SIZE - 1);
  if (startByte > endByte) return Promise.resolve(true);

  const p = (async () => {
    const res = await fetch(f.url, {
      headers: {Range: `bytes=${startByte}-${endByte}`},
      cache: 'no-store',
    });
    if (res.status !== 206 && res.status !== 200) {
      const err = new Error(`HTTP Range ${startByte}-${endByte} failed: ${res.status}`);
      err.httpStatus = res.status;
      throw err;
    }
    const buf = new Uint8Array(await res.arrayBuffer());
    for (let i = 0; i < actualChunks; i += 1) {
      const off = i * CHUNK_SIZE;
      if (off >= buf.byteLength) break;
      const end = Math.min(buf.byteLength, off + CHUNK_SIZE);
      putPrefetchChunk(f, startChunk + i, buf.slice(off, end));
    }
    return true;
  })();

  for (let i = 0; i < actualChunks; i += 1) {
    const cid = startChunk + i;
    f.inflight.set(cid, p);
  }
  p.finally(() => {
    for (let i = 0; i < actualChunks; i += 1) {
      const cid = startChunk + i;
      if (f.inflight.get(cid) === p) f.inflight.delete(cid);
    }
  });
  return p;
}

function schedulePrefetch(f, nextChunk, spans) {
  const maxChunk = Math.ceil(f.size / CHUNK_SIZE);
  let c = nextChunk;
  for (let s = 0; s < spans && c < maxChunk; s += 1) {
    // Advance past chunks already cached or in flight
    while (c < maxChunk && (f.prefetch.has(c) || f.inflight.has(c))) c += 1;
    if (c >= maxChunk) break;
    let run = 0;
    while (run < SPAN_CHUNKS && c + run < maxChunk && !f.prefetch.has(c + run) && !f.inflight.has(c + run)) {
      run += 1;
    }
    if (run > 0) {
      fetchSpanAsync(f, c, run).catch(() => {});
      c += run;
    }
  }
}

async function handleRequest() {
  if (!ctrl || !payload) return;
  if (Atomics.load(ctrl, 0) !== 1) return;

  const fileId = Atomics.load(ctrl, 1);
  const startChunk = Atomics.load(ctrl, 2);
  const numChunks = Math.max(1, Math.min(SPAN_CHUNKS, Atomics.load(ctrl, 3)));
  const f = files[fileId];
  if (!f) {
    Atomics.store(ctrl, 5, 404);
    Atomics.store(ctrl, 0, 3);
    Atomics.notify(ctrl, 0, 1);
    return;
  }

  try {
    // Pop any already-cached chunks in [startChunk, endChunk) before awaiting
    // missing fetches so putPrefetchChunk LRU eviction cannot drop an earlier
    // chunk mid-request and truncate the response.
    const maxChunk = Math.ceil(f.size / CHUNK_SIZE);
    const actualChunks = Math.max(0, Math.min(numChunks, maxChunk - startChunk));
    const spanChunks = new Array(actualChunks).fill(null);
    const waits = [];
    let i = 0;
    while (i < actualChunks) {
      const c = startChunk + i;
      if (f.prefetch.has(c)) {
        spanChunks[i] = f.prefetch.get(c);
        f.prefetch.delete(c);
        i += 1;
      } else if (f.inflight.has(c)) {
        const p = f.inflight.get(c);
        if (!waits.includes(p)) waits.push(p);
        i += 1;
      } else {
        let run = 1;
        while (i + run < actualChunks && !f.prefetch.has(c + run) && !f.inflight.has(c + run)) {
          run += 1;
        }
        waits.push(fetchSpanAsync(f, c, run));
        i += run;
      }
    }
    if (waits.length > 0) {
      await Promise.all(waits);
    }

    for (let j = 0; j < actualChunks; j += 1) {
      if (!spanChunks[j]) {
        const cid = startChunk + j;
        let chunk = f.prefetch.get(cid);
        if (!chunk) {
          await fetchSpanAsync(f, cid, 1);
          chunk = f.prefetch.get(cid);
        }
        if (!chunk) {
          throw new Error(`Missing prefetched chunk ${cid}`);
        }
        f.prefetch.delete(cid);
        spanChunks[j] = chunk;
      }
    }

    // Copy chunks into shared payload (zero duplicate RAM).
    let totalBytes = 0;
    for (let j = 0; j < actualChunks; j += 1) {
      const chunk = spanChunks[j];
      payload.set(chunk, totalBytes);
      totalBytes += chunk.byteLength;
    }

    Atomics.store(ctrl, 4, totalBytes);
    Atomics.store(ctrl, 5, 206);
    Atomics.store(ctrl, 0, 2);
    Atomics.notify(ctrl, 0, 1);

    // Only schedule background read-ahead on genuine sequential streams (3+
    // contiguous spans in a row) so random ext4 inode reads over Wi-Fi/WAN never
    // waste bandwidth on unneeded blocks.
    const isSeq = startChunk >= f.lastEndChunk - 1 && startChunk <= f.lastEndChunk + 2;
    f.seqStreak = isSeq ? Math.min(f.seqStreak + 1, 8) : 0;
    f.lastEndChunk = startChunk + numChunks;
    if (f.seqStreak >= 2) {
      schedulePrefetch(f, startChunk + numChunks, 1);
    }
  } catch (err) {
    Atomics.store(ctrl, 4, 0);
    Atomics.store(ctrl, 5, (err && err.httpStatus) || 500);
    Atomics.store(ctrl, 0, 3);
    Atomics.notify(ctrl, 0, 1);
  }
}

self.onmessage = ev => {
  const m = ev.data;
  if (m === 0) {
    handleRequest();
    return;
  }
  if (m && m.type === 'init') {
    ctrl = new Int32Array(m.sab, 0, 16);
    payload = new Uint8Array(m.sab, 64, SPAN_CHUNKS * CHUNK_SIZE);
    files = (m.files || []).map(info => ({
      url: info.url,
      size: info.size,
      prefetch: new Map(),
      inflight: new Map(),
      lastEndChunk: -1,
      seqStreak: 0,
    }));
    postMessage({type: 'ready'});
  }
};
