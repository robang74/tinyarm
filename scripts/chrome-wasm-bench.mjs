#!/usr/bin/env node
/**
 * Runs TinyARM WebAssembly builds in real headless Chrome (COOP/COEP +
 * SharedArrayBuffer + Web Workers + Wasm JIT + SMP) via CDP and reports
 * wall/VM timings and decoded guest console output.
 *
 * Usage:
 *   node scripts/chrome-wasm-bench.mjs --args '[...]' [--workspace DIR] [--env '["TINYARM_JIT_STATS=1"]']
 */
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

function findChrome() {
  if (process.env.CHROME_BIN && fs.existsSync(process.env.CHROME_BIN)) return process.env.CHROME_BIN;
  const candidates = [
    '/Users/xlab/Library/Caches/ms-playwright/chromium_headless_shell-1259/chrome-headless-shell-mac-arm64/chrome-headless-shell',
    '/Users/xlab/Library/Caches/ms-playwright/chromium_headless_shell-1243/chrome-headless-shell-mac-arm64/chrome-headless-shell',
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  throw new Error('Chrome/Chromium binary not found; set CHROME_BIN');
}

function parseCli(argv) {
  const opts = {
    webDir: path.resolve('zig-out/web'),
    packDir: path.resolve('zig-out/layers/aarch64/pack'),
    workspaceDir: '',
    extraFiles: [],
    guestArgs: ['-config', '/pack/config', '-no-stdin', '-direct', '-smp', '4', '-entrypoint', '/bin/sh', '--', '-c', 'echo CHROME_JIT_SMP_OK; uname -m; nproc'],
    env: [],
    jitEnabled: true,
    port: 18770 + Math.floor(Math.random() * 200),
    cdpPort: 19230 + Math.floor(Math.random() * 200),
    tailLines: 40,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === '--web-dir') opts.webDir = path.resolve(argv[++i]);
    else if (a === '--pack-dir') opts.packDir = path.resolve(argv[++i]);
    else if (a === '--workspace') opts.workspaceDir = path.resolve(argv[++i]);
    else if (a === '--extra-files') opts.extraFiles = JSON.parse(argv[++i]);
    else if (a === '--args') opts.guestArgs = JSON.parse(argv[++i]);
    else if (a === '--env') opts.env = JSON.parse(argv[++i]);
    else if (a === '--no-jit') opts.jitEnabled = false;
    else if (a === '--tail') opts.tailLines = Number(argv[++i]);
  }
  return opts;
}

function waitHttp(url, timeoutMs = 15000) {
  const t0 = Date.now();
  return new Promise((resolve, reject) => {
    const tick = () => {
      http.get(url, res => {
        let data = '';
        res.on('data', c => { data += c; });
        res.on('end', () => resolve(data));
      }).on('error', () => {
        if (Date.now() - t0 > timeoutMs) reject(new Error('timeout waiting for ' + url));
        else setTimeout(tick, 100);
      });
    };
    tick();
  });
}

class CDP {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.ready = new Promise((res, rej) => {
      this.ws.onopen = res;
      this.ws.onerror = rej;
    });
    this.ws.onmessage = (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(JSON.stringify(msg.error)));
        else resolve(msg.result);
      } else if (msg.method === 'Runtime.consoleAPICalled') {
        const txt = msg.params.args.map(a => a.value ?? a.description ?? '').join(' ');
        if (txt.includes('compile failed') || txt.includes('error') || txt.includes('Error')) {
          process.stderr.write('[chrome] ' + txt + '\n');
        }
      }
    };
  }
  async send(method, params = {}) {
    await this.ready;
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  close() { this.ws.close(); }
}

const opts = parseCli(process.argv.slice(2));
const chromeBin = findChrome();

const serveArgs = [path.join(opts.webDir, 'serve.py'), '--host', '127.0.0.1', '--port', String(opts.port), '--pack', opts.packDir];
if (opts.workspaceDir) serveArgs.push('--workspace', opts.workspaceDir);
const server = spawn('python3', serveArgs, { stdio: ['ignore', 'pipe', 'pipe'] });
const chrome = spawn(chromeBin, [
  `--remote-debugging-port=${opts.cdpPort}`,
  '--no-first-run',
  '--disable-gpu',
  '--headless',
  'about:blank',
], { stdio: ['ignore', 'pipe', 'pipe'] });

const cleanup = () => {
  try { chrome.kill('SIGTERM'); } catch {}
  try { server.kill('SIGTERM'); } catch {}
};
process.on('exit', cleanup);
process.on('SIGINT', () => { cleanup(); process.exit(1); });

try {
  await waitHttp(`http://127.0.0.1:${opts.port}/pack/manifest.json`);
  const pages = JSON.parse(await waitHttp(`http://127.0.0.1:${opts.cdpPort}/json/list`));
  const page = pages.find(p => p.type === 'page') || pages[0];
  const cdp = new CDP(page.webSocketDebuggerUrl);
  await cdp.send('Page.enable');
  await cdp.send('Runtime.enable');
  await cdp.send('Page.navigate', { url: `http://127.0.0.1:${opts.port}/index.html` });
  await new Promise(r => setTimeout(r, 600));

  const expr = `(async () => {
    const iso = self.crossOriginIsolated;
    const sab = typeof SharedArrayBuffer !== 'undefined';
    const tFetch0 = performance.now();
    const manifest = await (await fetch('/pack/manifest.json', {cache: 'no-store'})).json();
    const packFiles = [];
    for (const f of manifest.files) {
      const buf = await (await fetch('/pack/' + f, {cache: 'no-store'})).arrayBuffer();
      packFiles.push({ path: f, buffer: buf });
    }
    for (const ef of ${JSON.stringify(opts.extraFiles)}) {
      const buf = await (await fetch(ef.url, {cache: 'no-store'})).arrayBuffer();
      packFiles.push({ path: ef.path, buffer: buf });
    }
    const fetchMs = performance.now() - tFetch0;
    const tRun0 = performance.now();
    let tRunning = 0;
    const dec = new TextDecoder();
    let muxBuf = '';
    let decoded = '';
    let stderrStr = '';
    return await new Promise((resolve, reject) => {
      const w = new Worker('tinyarm-worker.js');
      const transfer = packFiles.map(f => f.buffer);
      w.onerror = e => reject(new Error('worker error: ' + (e.message || e)));
      w.onmessage = ev => {
        const m = ev.data || {};
        if (m.type === 'stdout') {
          const chunk = dec.decode(new Uint8Array(m.buffer), {stream: true});
          muxBuf += chunk;
          let nl;
          while ((nl = muxBuf.indexOf('\\n')) !== -1) {
            const line = muxBuf.slice(0, nl);
            muxBuf = muxBuf.slice(nl + 1);
            const match = line.match(/\\x1eMTMUX1\\|D\\|\\d+\\|([0-9a-fA-F]*)/);
            if (match) {
              const hex = match[1];
              const bytes = new Uint8Array(hex.length / 2);
              for (let i = 0; i < bytes.length; i++) bytes[i] = parseInt(hex.slice(i*2, i*2+2), 16);
              decoded += dec.decode(bytes);
            } else {
              decoded += line + '\\n';
            }
          }
        } else if (m.type === 'stderr') {
          stderrStr += dec.decode(new Uint8Array(m.buffer), {stream: true});
        } else if (m.type === 'status') {
          if (m.status === 'running') tRunning = performance.now();
          if (m.status === 'exit') {
            const tEnd = performance.now();
            w.terminate();
            resolve({
              iso, sab,
              cores: navigator.hardwareConcurrency,
              fetchMs,
              instMs: (tRunning || tEnd) - tRun0,
              vmMs: tEnd - (tRunning || tRun0),
              code: m.code,
              stdout: decoded.replace(/\\r/g, ''),
              stderr: stderrStr,
            });
          } else if (m.status === 'error') {
            w.terminate();
            reject(new Error('worker status error: ' + m.detail));
          }
        }
      };
      w.postMessage({
        type: 'boot',
        wasmUrl: 'tinyarm.wasm',
        programName: 'tinyarm',
        args: ${JSON.stringify(opts.guestArgs)},
        env: ${JSON.stringify(opts.env)},
        packFiles,
        stdinBuffer: null,
        jitEnabled: ${JSON.stringify(opts.jitEnabled)},
      }, transfer);
    });
  })()`;

  const res = await cdp.send('Runtime.evaluate', {
    expression: expr,
    awaitPromise: true,
    returnByValue: true,
  });
  if (res.exceptionDetails) {
    console.error('EXCEPTION:', JSON.stringify(res.exceptionDetails, null, 2));
    process.exit(1);
  }
  const v = res.result.value;
  console.log(`Chrome ${v.iso ? 'COOP/COEP' : 'no-SAB'} cores=${v.cores} fetch=${(v.fetchMs/1000).toFixed(2)}s inst=${(v.instMs/1000).toFixed(2)}s vm=${(v.vmMs/1000).toFixed(3)}s exit=${v.code}`);
  if (v.stderr.trim()) console.log('--- STDERR ---\n' + v.stderr.trim());
  const lines = v.stdout.trim().split('\n');
  console.log(`--- STDOUT (last ${opts.tailLines} lines) ---\n` + lines.slice(-opts.tailLines).join('\n'));
  cdp.close();
  if (v.code !== 0) process.exit(v.code || 1);
} finally {
  cleanup();
}
