// Runs the guests of virt-bare-metal.sh on the web build under node: the files a
// page loads (web/tinyarm-worker.js and what it starts), in worker threads
// that look like web workers.
//
//   node virt-web.mjs DIR WEB [FLAG...]
//
// DIR holds the guests (*.bin), hello.bin, the disks (*.img) and the configs.
import {readFileSync} from 'node:fs';
import {join} from 'node:path';
import {Worker} from 'node:worker_threads';

const [dir, web, ...flags] = process.argv.slice(2);
const timeout = 240_000; // The slowest takes 50 s on two busy cores.

// What a web worker has and node's lacks. It also hands out the machine's
// memory, which TinyARM's own worker keeps to itself, and takes the place of
// Math.random, which nothing may use for the guest's entropy.
const worker = `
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
let machine;
const instantiate = WebAssembly.instantiate;
WebAssembly.instantiate = async (module, imports) => {
  const instance = await instantiate(module, imports);
  machine = {memory: imports.env.memory, info: instance.exports.tinyarm_machine_info?.()};
  return instance;
};
globalThis.postMessage = (message, transfer) => {
  if (machine) parentPort.postMessage({type: 'machine', ...machine});
  machine = undefined;
  parentPort.postMessage(message, transfer);
};
importScripts(workerData.name);
parentPort.on('message', data => globalThis.onmessage({data}));
`;

/** Boots `config`; `prompted(machine)` is called when the guest prints "? ".
 *  Resolves with what it printed and its exit status. */
function run(config, files, prompted) {
  return new Promise((resolve, reject) => {
    const thread = new Worker(worker, {eval: true, workerData: {web, worker, name: 'tinyarm-worker.js'}});
    const text = ['', ''];
    let machine;
    let asked = false;
    let line = '';
    let errors = '';
    const input = new SharedArrayBuffer(8 + 4096);
    const end = (settle, value) => {
      clearTimeout(timer);
      thread.terminate();
      settle(value);
    };
    const timer = setTimeout(() => end(reject, new Error(`${config}: no end after ${timeout / 1000} s\n${text[0].slice(-400)}\n${errors}`)), timeout);
    thread.on('error', error => end(reject, error));
    thread.on('message', message => {
      if (message.type === 'machine') machine = message;
      else if (message.type === 'stderr') errors += Buffer.from(message.buffer);
      else if (message.type === 'status' && message.status === 'error') end(reject, new Error(message.detail));
      else if (message.type === 'status' && message.status === 'exit') end(resolve, {text, status: message.code, machine, errors});
      else if (message.type === 'stdout') {
        const lines = (line + Buffer.from(message.buffer)).split('\n');
        line = lines.pop();
        for (const frame of lines) {
          const [, channel, hex] = /^\x1eMTMUX1\|D\|(\d+)\|([0-9a-f]*)$/.exec(frame) ?? [];
          if (channel) text[channel] += Buffer.from(hex, 'hex');
        }
        if (!asked && text[0].endsWith('? ')) {
          asked = true;
          prompted?.({...machine, input});
        }
      }
    });
    const pack = [config, ...files].map(name => ({
      path: name,
      buffer: new Uint8Array(readFileSync(join(dir, name))).buffer,
      writable: name.endsWith('.img') && name !== 'readonly.img',
    }));
    thread.postMessage({type: 'boot', args: [...flags, '-config', `pack/${config}`], packFiles: pack, stdinBuffer: input, maxMemoryPages: 16384});
  });
}

const infoAt = ({memory, info}) => {
  const view = new DataView(memory.buffer);
  return {word: at => view.getUint32(info + at, true), long: at => Number(view.getBigUint64(info + at, true))};
};

function wake(machine) {
  const at = infoAt(machine).long(40) / 4;
  const words = new Int32Array(machine.memory.buffer);
  Atomics.add(words, at, 1);
  Atomics.notify(words, at);
}

function type(machine, text) {
  const ends = new Int32Array(machine.input, 0, 2);
  const frame = Buffer.from(`\x1eMTMUX1|I|0|${Buffer.from(text).toString('hex')}\n`);
  new Uint8Array(machine.input, 8).set(frame);
  Atomics.store(ends, 1, frame.length);
  wake(machine);
}

function requestStop(machine) {
  Atomics.store(new Uint8Array(machine.memory.buffer), infoAt(machine).long(48), 1);
  wake(machine);
}

const failed = [];
function check(name, ok, seen) {
  console.log(`${ok ? 'ok    ' : 'FAIL  '}web: ${name}${ok ? '' : `: ${JSON.stringify(seen)}`}`);
  if (!ok) failed.push(name);
}

const files = ['guest.bin', 'hello.bin', 'disk.img', 'readonly.img'];
let picture;
const [guest, stopped, remap, syscalls, loops, crossing, code1, code2, codeLinux, ...spaces] = await Promise.all([
  run('config', files, machine => {
    const {word, long} = infoAt(machine);
    const bytes = new Uint8Array(machine.memory.buffer);
    const at = address => long(32) + address - long(16);
    const [width, height, stride] = [72, 76, 80].map(word);
    const row = y => Buffer.from(bytes.slice(at(long(56)) + y * stride, at(long(56)) + y * stride + width * 4));
    picture = {state: word(8), displays: word(12), width, height, stride, frame: bytes[at(long(64))], pixel: row(9).readUInt32LE(33 * 4)};
    type(machine, 'yes\r');
  }),
  run('config', files, requestStop),
  run('remap-config', ['remap.bin']),
  run('syscalls-config', ['syscalls.bin']),
  run('loops-config', ['loops.bin']),
  run('crossing-config', ['crossing.bin']),
  run('code1-config', ['code.bin', 'code.img']),
  run('code2-config', ['code.bin', 'code.img']),
  run('code-linux-config', ['code.bin', 'code.img']),
  run('spaces1-config', ['spaces.bin']),
  run('spaces2-config', ['spaces.bin']),
]);

if (guest.status !== 0) console.log(guest.errors.trim() || `ended with status ${guest.status}`);
const field = name => new RegExp(`${name}=(\\S+(?: \\S+)?)`).exec(guest.text[0])?.[1] ?? '';
check('the cores of the config, without -smp', field('cores') === '4', field('cores'));
check('entropy without Math.random', /^64 [0-9a-f]{32}$/.test(field('random')) && !field('random').endsWith('0'.repeat(32)), field('random'));
check('virtio devices in their transports', field('virtio') === `${'0'.repeat(28)}2042`, field('virtio'));
check('disk reads, writes, flushes and refuses', field('disk') === 'DISK' && field('status') === '0001', field('status'));
check('a read-only disk refuses writes and goes on', field('readonly') === '10', field('readonly'));
check('output is not lost when the guest does not look for room', /^\.+$/m.exec(guest.text[0])?.[0].length === 60_000);
check('input wakes the guest', field('answer') === 'yes', field('answer'));
check('the second UART', guest.text[1] === '!', guest.text[1]);
const seen = {state: 1, displays: 1, width: 64, height: 32, stride: 288, frame: 1, pixel: ((33 * 4) << 16) | ((9 * 8) << 8) | 0x55};
check('the framebuffer, seen from the page', JSON.stringify(picture) === JSON.stringify(seen), picture);
check('power-off ends the VM', guest.status === 0, guest.status);
check('the stop byte ends the VM', stopped.status === 78 && !stopped.text[0].includes('answer='), stopped.status);
check('hot pages of code and data are followed when they are remapped', remap.text[0] === ' before=186a0 after=30d40 before=186a0 after=30d40\n', remap.text[0]);
check(`system calls find and leave the flags (${syscalls.text[0].trim()})`, syscalls.text[0] === 'syscalls=493e0 wrong=00000\n', syscalls.text[0]);
check(`copy and fill loops (${loops.text[0].trim()} went wrong)`, loops.text[0] === 'pairs64=0 pairs32=0 copy=0 fill=0 interrupts=many flags=0\n', loops.text[0]);
check(`loads and stores across pages (${crossing.text[0].trim()})`, crossing.text[0] === 'loops=28c crossings=many faults=some wrong=0\n', crossing.text[0]);
for (const [machine, {text}, others] of [['one core', code1, ''], ['two cores', code2, ' other=0'], ['one core, device tree', codeLinux, '']]) {
  check(`code that changes runs after its IC IVAU, ${machine} (${text[0].trim()} went wrong)`, text[0] === `disk=0 loop=0 mapping=0${others}\n`, text[0]);
}
for (const [i, {text}] of spaces.entries()) {
  check(`address spaces that come back (${text[0].trim()})`, text[0] === `cores=${i + 1} faults=some wrong=0\n`, text[0]);
}
console.log(failed.length ? `TINYARM_VIRT_WEB_FAIL: ${failed.join(', ')}` : 'TINYARM_VIRT_WEB_OK');
process.exit(failed.length ? 1 : 0);
