// A worker that serves a virtio device of the machine in the page (docs/VIRT.md), for
// virt-guest/host.zig, which says what is asked of it. virt-web.mjs starts it, as a page
// does the worker with its canvas; virt-host.c is the same for a native program. It
// never blocks: it waits for the guest with Atomics.waitAsync.
//
// workerData: {memory, info}. Posts how long the interrupts take to get to the guest.
import {parentPort, workerData} from 'node:worker_threads';

const {memory, info} = workerData;
const words = new Uint32Array(memory.buffer);
const signed = new Int32Array(memory.buffer);
const bytes = new Uint8Array(memory.buffer);
const view = new DataView(memory.buffer);
const word = at => Atomics.load(words, at / 4);
const long = at => Number(view.getBigUint64(at, true));

const running = () => word(info + 8) === 1;
const device = long(info + 128);
const ram = address => long(info + 32) + address - long(info + 16);
const control = ram(0x4a00_0000); // asked, done, taken: Control in host.zig

/** Sets `bits` in the device's `interrupt`, and has the core that takes it look. */
function interrupt(bits) {
  Atomics.or(words, (device + 12) / 4, bits);
  Atomics.or(words, long(device + 240) / 4, 8); // a core at work
  const wake = long(device + 40) / 4; // a core asleep
  Atomics.add(words, wake, 1);
  Atomics.notify(signed, wake);
}

const seen = [0, 0];
let late;

/** Answers what is in queue `index`; the second one's request is left open. */
function serve(index) {
  const queue = device + 112 + index * 32;
  let served = false;
  while (word(queue)) {
    const size = word(queue + 4);
    const [table, available, used] = [8, 16, 24].map(at => ram(long(queue + at)));
    // `idx` and the ring's first entry before it share a word with it.
    if (Atomics.load(new Uint16Array(memory.buffer, available, 2), 1) === seen[index]) break;
    const head = view.getUint16(available + 4 + 2 * (seen[index] % size), true);
    seen[index] = (seen[index] + 1) & 0xffff;
    const next = view.getUint16(table + head * 16 + 14, true);
    const [from, to] = [head, next].map(at => ram(long(table + at * 16)));
    const length = view.getUint32(table + head * 16 + 8, true);
    if (index === 1) {
      late = bytes.subarray(to, to + length);
      late.fill(0xee);
      continue;
    }
    for (let i = 0; i < length; i++) bytes[to + i] = ~bytes[from + i];
    const ring = new Uint16Array(memory.buffer, used, 2);
    view.setUint32(used + 4 + 8 * (ring[1] % size), head, true);
    view.setUint32(used + 8 + 8 * (ring[1] % size), length, true);
    Atomics.add(ring, 1, 1);
    served = true;
  }
  return served;
}

/** Interrupts the guest again and again, and waits for its handler each time. */
async function measure(number) {
  const times = [];
  const taken = (control + 8) / 4;
  for (let i = 0; i < workerData.pings; i++) {
    await new Promise(resolve => setTimeout(resolve, 1 + (i % 4)));
    const before = Atomics.load(words, taken);
    const began = performance.now();
    interrupt(1);
    while (Atomics.load(words, taken) === before) {
      if (performance.now() - began > 5000) throw new Error(`interrupt lost in measure ${number}`);
    }
    times.push(performance.now() - began);
    while (word(device + 12)) {}
  }
  times.sort((a, b) => a - b);
  const at = part => Math.round(times[Math.min(Math.floor(times.length * part), times.length - 1)] * 1000);
  parentPort.postMessage({number, middle: at(0.5), most: at(0.99), slowest: at(1)});
  Atomics.store(words, (control + 4) / 4, number);
  interrupt(1);
}

// node ends a worker that waits for nothing but Atomics.waitAsync.
const awake = setInterval(() => {}, 1000);
let kick = 0;
while (running()) {
  const resets = word(device + 20);
  if (resets !== word(device + 16)) {
    // Slowly, with an answer on its way.
    for (const began = performance.now(); late && performance.now() - began < 10;) late.fill(0xee);
    late = undefined;
    seen.fill(0);
    Atomics.store(words, (device + 16) / 4, resets);
    Atomics.notify(signed, (device + 16) / 4);
    continue;
  }
  let served = false;
  for (let index = 0; index < word(device + 32); index++) served = serve(index) || served;
  if (served) interrupt(1);
  const question = word(device + 48 + 8);
  if (question) {
    Atomics.store(words, (device + 48) / 4, question * 3);
    Atomics.add(words, (device + 36) / 4, 1);
    Atomics.store(words, (device + 48 + 8) / 4, 0);
    interrupt(2);
  }
  const asked = word(control);
  if (asked !== word(control + 4)) await measure(asked);
  const waiting = Atomics.waitAsync(signed, (device + 8) / 4, kick);
  if (waiting.async) await waiting.value;
  kick = word(device + 8) | 0;
}
clearInterval(awake);

