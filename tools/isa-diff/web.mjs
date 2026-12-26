// Runs a case file on the browser build in node, on its WebAssembly JIT and on its
// interpreter, and compares the results.
//
//   zig build isa-diff-web -Dwasm-jit=true
//   node --experimental-wasm-branch-hinting tools/isa-diff/web.mjs CASES [--web DIR]
//     [--from N] [--count N] [--workers N] [--user-agent TEXT] [--without-fma]
//
// The engine emits other code for Safari and for Firefox than for Chrome: a user agent
// of theirs selects it. Node's V8 runs that too, so that all of it can be tested here.
// `--without-fma` hides relaxed SIMD from it, which Safari has only since 27.3.
import {closeSync, fstatSync, openSync, readFileSync, readSync} from 'node:fs';
import {createRequire} from 'node:module';
import {dirname, join} from 'node:path';
import {fileURLToPath} from 'node:url';
import {parseArgs} from 'node:util';
import {isMainThread, parentPort, Worker, workerData} from 'node:worker_threads';

const RESULT_SIZE = 848;
const BATCH = 16384;
const SHOWN = 12;
/** `sig` of a result: the program was still running at the engine's limit of steps. */
const ENDLESS = 14;
/** `cap_relaxed_fma` of src/tinyarm/wasm_jit/runtime.zig. */
const CAP_RELAXED_FMA = 1 << 3;

if (isMainThread) await compare();
else serve(workerData);

/** One worker of one engine: answers each {call, args} with the result of that export. */
function serve({module, memory, index, jit, web, userAgent, withoutFma}) {
  if (userAgent) Object.defineProperty(globalThis, 'navigator', {value: {userAgent, platform: ''}, configurable: true});
  const {TinyArmJitHost} = createRequire(import.meta.url)(join(web, 'tinyarm-jit.js'));
  const host = new TinyArmJitHost({memory, cpuIndex: index, enabled: jit, maxTouchPoints: 0});
  const wasi = Object.fromEntries(WebAssembly.Module.imports(module)
    .filter(({module}) => module === 'wasi_snapshot_preview1').map(({name}) => [name, () => 0]));
  wasi.clock_time_get = (_id, _precision, at) => {
    new DataView(memory.buffer).setBigUint64(at, process.hrtime.bigint(), true);
    return 0;
  };
  const imports = host.imports();
  if (withoutFma) {
    const caps = imports.tinyarm_jit_caps;
    imports.tinyarm_jit_caps = () => caps() & ~CAP_RELAXED_FMA;
  }
  const {exports} = new WebAssembly.Instance(module, {env: {memory}, tinyarm_host: imports, wasi_snapshot_preview1: wasi});
  host.table = exports.__indirect_function_table;
  parentPort.on('message', ({call, args}) => {
    if (call === 'worker_thread_init') exports.__stack_pointer.value = exports.wasm_isadiff_worker_stack_top(index);
    parentPort.postMessage(exports[`wasm_isadiff_${call}`](...args));
  });
}

async function compare() {
  const {values, positionals: [cases]} = parseArgs({allowPositionals: true, options: {
    web: {type: 'string', default: join(dirname(fileURLToPath(import.meta.url)), '../../zig-out/web')},
    from: {type: 'string', default: '0'},
    count: {type: 'string', default: 'Infinity'},
    workers: {type: 'string', default: '4'},
    'user-agent': {type: 'string', default: ''},
    'without-fma': {type: 'boolean', default: false},
  }});
  if (!cases) throw new Error('usage: web.mjs CASES [--web DIR] [--from N] [--count N] [--workers N] [--user-agent TEXT] [--without-fma]');
  const {web, 'user-agent': userAgent, 'without-fma': withoutFma} = values;
  const workers = Number(values.workers);
  const module = new WebAssembly.Module(readFileSync(join(web, 'isa-diff-runner.wasm')));
  const file = openSync(cases, 'r');
  const size = fstatSync(file).size;
  const header = Buffer.alloc(16);
  readSync(file, header, 0, 16, 0);
  const total = header.readUInt32LE(12);

  const call = (thread, name, ...args) => new Promise((resolve, reject) => {
    const settle = done => value => {
      thread.off('message', ok);
      thread.off('error', failed);
      done(value);
    };
    const ok = settle(resolve);
    const failed = settle(reject);
    thread.on('message', ok);
    thread.on('error', failed);
    thread.postMessage({call: name, args});
  });

  /** All workers of one engine with the cases in their memory. */
  async function start(jit) {
    const memory = new WebAssembly.Memory({initial: 1024, maximum: 65536, shared: true});
    const threads = Array.from({length: workers}, (_, index) =>
      new Worker(new URL(import.meta.url), {workerData: {module, memory, index, jit, web, userAgent, withoutFma}}));
    const [first] = threads;
    if (await call(first, 'alloc_shared', size, total, BATCH, workers)) throw new Error('no memory for the cases');
    const at = await call(first, 'cases_ptr') >>> 0;
    const chunk = Buffer.alloc(1 << 24);
    for (let done = 0, n; done < size; done += n) {
      n = readSync(file, chunk, 0, chunk.length, done);
      new Uint8Array(memory.buffer, at + done, n).set(chunk.subarray(0, n));
    }
    for (const [index, thread] of threads.entries()) {
      if (await call(thread, 'worker_thread_init', index, Number(jit)) < 0) throw new Error('a worker did not start');
    }
    if (await call(first, 'load_suite', size) <= 0) throw new Error('not a case file');
    return {memory, threads, results: await call(first, 'results_ptr') >>> 0};
  }

  const engines = await Promise.all([start(true), start(false)]);
  closeSync(file);
  const from = Number(values.from);
  const end = Math.min(total, from + Number(values.count));
  let differ = 0;
  let endless = 0;
  for (let at = from; at < end; at += BATCH) {
    const to = Math.min(at + BATCH, end);
    const [compiled, interpreted] = await Promise.all(engines.map(async ({memory, threads, results}) => {
      await call(threads[0], 'prepare_batch', at, to);
      await Promise.all(threads.map((thread, index) => call(thread, 'worker_run_batch', index)));
      return Buffer.from(memory.buffer, results, (to - at) * RESULT_SIZE);
    }));
    if (compiled.equals(interpreted)) continue;
    for (let i = 0; i < to - at; i++) {
      const [a, b] = [compiled, interpreted].map(all => all.subarray(i * RESULT_SIZE, (i + 1) * RESULT_SIZE));
      if (a.equals(b)) continue;
      // The engines have different limits: they leave a program that never ends at different points.
      if (a[6] === ENDLESS && b[6] === ENDLESS) {
        endless++;
        continue;
      }
      if (++differ > SHOWN) continue;
      const fields = [];
      for (let o = 0; o < RESULT_SIZE; o += 8) {
        const [x, y] = [a, b].map(one => one.readBigUInt64LE(o));
        if (x !== y) fields.push(`${o}: ${x.toString(16)} not ${y.toString(16)}`);
      }
      console.log(`case ${at + i}, first word ${a.readUInt32LE(0).toString(16)}, state ${a.readUInt16LE(4)}: ${fields.slice(0, 6).join(', ')}`);
    }
  }
  const sum = async name => (await Promise.all(engines[0].threads.map((thread, index) => call(thread, name, index)))).reduce((a, b) => a + b, 0n);
  console.log(`${end - from} cases, ${differ} differ${endless ? `, ${endless} never end` : ''}; ${await sum('worker_jit_compiles')} regions compiled (${await sum('worker_jit_fails')} refused), ${await sum('worker_jit_insns')} instructions in them`);
  process.exit(differ ? 1 : 0);
}
