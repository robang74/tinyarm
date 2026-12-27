// The web build under node: a thread of node that looks like a web worker to the files
// that a page loads. For virt-web.mjs and resume/web.mjs.
import {Worker} from 'node:worker_threads';

// What a web worker has and node's lacks. It also hands out the machine's
// memory, which TinyARM's own worker keeps to itself, and takes the place of
// Math.random, which nothing may use for the guest's entropy. `also` is a module that
// sees TinyARM's own worker from inside, as resume/web-files.cjs does. `options.open` is
// how long the page has been open, in ms: the machine's clock is performance.now().
const glue = `
const {parentPort, workerData, Worker: Thread} = require('node:worker_threads');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const {runInThisContext} = require('node:vm');
const read = name => readFileSync(join(workerData.web, String(name)));
delete globalThis.module;
delete globalThis.exports;
globalThis.self = globalThis;
globalThis.importScripts = (...names) => names.forEach(name => runInThisContext(read(name), {filename: String(name)}));
globalThis.fetch = async name => new Response(read(name));
globalThis.Worker = class {
  constructor(name) {
    this.thread = new Thread(workerData.worker, {eval: true, workerData: {...workerData, name}});
    this.thread.on('message', data => this.onmessage?.({data}));
    this.thread.on('error', error => this.onerror?.(error));
  }
  postMessage(message, transfer) { this.thread.postMessage(message, transfer); }
  terminate() { this.thread.terminate(); }
};
Math.random = () => { throw new Error('Math.random() is not random enough'); };
const now = performance.now.bind(performance);
Object.defineProperty(performance, 'now', {value: () => now() + (workerData.options?.open ?? 0)});
const also = workerData.also && workerData.name === 'tinyarm-worker.js' ? require(workerData.also) : undefined;
let machine;
const instantiate = WebAssembly.instantiate;
WebAssembly.instantiate = async (module, imports) => {
  const instance = await instantiate(module, imports);
  machine = {memory: imports.env.memory, info: instance.exports.tinyarm_machine_info?.()};
  also?.instantiated(machine);
  return instance;
};
globalThis.postMessage = (message, transfer) => {
  if (machine) parentPort.postMessage({type: 'machine', ...machine});
  machine = undefined;
  also?.posted(message, parentPort);
  parentPort.postMessage(message, transfer);
};
importScripts(workerData.name);
also?.loaded(workerData.options);
parentPort.on('message', data => globalThis.onmessage({data}));
`;

/** TinyARM's worker with the files in the folder `web`. It takes a page's messages; what it posts
 *  comes as `message` events, and {type: 'machine', memory, info} once. */
export function startWorker(web, also, options) {
  return new Worker(glue, {eval: true, workerData: {web, worker: glue, name: 'tinyarm-worker.js', also, options}});
}

/** Reads the machine's info (docs/VIRT.md): `word(offset)` and `long(offset)`. */
export const infoAt = ({memory, info}) => {
  const view = new DataView(memory.buffer);
  return {word: at => view.getUint32(info + at, true), long: at => Number(view.getBigUint64(info + at, true))};
};

/** Has the machine look at its input at once. One with one core looks every few milliseconds. */
export function wake(machine) {
  const at = infoAt(machine).long(40) / 4;
  if (!at) return;
  const words = new Int32Array(machine.memory.buffer);
  Atomics.add(words, at, 1);
  Atomics.notify(words, at);
}
