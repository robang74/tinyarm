// host.c for the web build, in node: runs one machine with the files that a page loads,
// which are those of the release that the wasm is from, saves it and resumes it.
//
//   node web.mjs WEB [the arguments of host.c]
//
// WEB is what `zig build web` installs. What it says is what host.c says, and one line more:
//
//   HOST loads: ID FORMAT, ...   what the wasm says of itself, or: nothing about it
import {closeSync, openSync, readFileSync, readSync, writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
import {infoAt, startWorker, wake} from '../web-worker.mjs';

const [web, ...given] = process.argv.slice(2);
const options = {resume: '', save: '', after: '0', copy: '', stop: false, plan: '', limit: '120', config: 'config', arg: []};
while (given.length) {
  const name = given.shift().slice(1);
  if (name === 'stop') options.stop = true;
  else if (name === 'arg') options.arg.push(given.shift());
  else if (name in options) options[name] = given.shift();
  else {
    console.error(`web.mjs: -${name}?`);
    process.exit(2);
  }
}

const now = () => performance.now() / 1000;
const started = now();
const say = text => console.log(`[${(now() - started).toFixed(3).padStart(7)}] ${text}`);
const guest = {ready: false, told: false, tick: 0, ticks: 0, heard: started, first: undefined, last: undefined};
let machine;
let asked;
let stopped;

const [list] = WebAssembly.Module.customSections(new WebAssembly.Module(readFileSync(join(web, 'tinyarm.wasm'))), 'tinyarm.snapshots');
say(`HOST loads: ${list ? new TextDecoder().decode(list).trim().split('\n').join(', ') : 'nothing about it'}`);
// A page has a file for the machine before TinyARM starts.
if (options.save) writeFileSync(options.save, '');

// -- What the machine is told ---------------------------------------------------

const input = new SharedArrayBuffer(8 + 4096);

function send(frame) {
  const ends = new Int32Array(input, 0, 2);
  const ring = new Uint8Array(input, 8);
  let end = ends[1];
  for (const byte of Buffer.from(`\x1eMTMUX1|${frame}\n`)) {
    ring[end] = byte;
    end = (end + 1) % ring.length;
  }
  Atomics.store(ends, 1, end);
  if (machine) wake(machine);
}

const tell = line => send(`I|0|${Buffer.from(line).toString('hex')}`);

/** The machine is to compare itself with what it was before it was saved. */
function tellAfter() {
  guest.told = true;
  tell('after\n');
}

function save() {
  asked = now();
  send(`S|${options.stop ? 1 : 0}|pack/${options.save}`);
}

// -- What it says ------------------------------------------------------------------

function ready() {
  guest.ready = true;
  if (options.save) setTimeout(save, Number(options.after));
  else tellAfter();
}

function heard(line) {
  guest.heard = now();
  const tick = /^tick (\d+)$/.exec(line);
  if (tick) {
    guest.tick = Number(tick[1]);
    if (guest.told) {
      guest.ticks += 1;
      guest.last = {guest: guest.tick / 1000, outside: guest.heard};
      guest.first ??= guest.last;
    }
    if (options.resume && !guest.ready) {
      say(line);
      ready();
      return;
    }
    if (guest.tick % 1000 >= 250) return; // one a second is enough to read
  }
  say(line);
  if (line === 'hello') tell(`plan ${options.plan}\n`);
  if (line.startsWith('READY')) ready();
}

let part = '';
let line = '';

function output(bytes) {
  const frames = (part + Buffer.from(bytes)).split('\n');
  part = frames.pop();
  for (const frame of frames) {
    const hex = /^\x1eMTMUX1\|D\|0\|([0-9a-f]*)$/.exec(frame)?.[1];
    if (!hex) continue;
    const lines = (line + Buffer.from(hex, 'hex')).split('\n');
    line = lines.pop();
    for (const whole of lines) heard(whole.replace(/\r+$/, ''));
  }
}

function saved({status, others}) {
  const took = Math.round((now() - asked) * 1000);
  asked = undefined;
  if (status !== 0) {
    say('HOST WRONG the machine could not be saved');
  } else {
    if (others.length) say(`HOST WRONG ${others.length} pages of RAM are not in the session as they were, the first at ${others[0]}`);
    const id = Buffer.alloc(8);
    const file = openSync(options.save, 'r');
    readSync(file, id, 0, 8, 8);
    closeSync(file);
    say(`HOST saved: ${took} ms, id ${id.reverse().toString('hex')}, tick ${guest.tick}`);
  }
  if (!options.stop) tellAfter();
}

function end(status) {
  if (guest.ticks > 1) say(`HOST clock: guest ${(guest.last.guest - guest.first.guest).toFixed(2)} s, outside ${(guest.last.outside - guest.first.outside).toFixed(2)} s`);
  say(`HOST ended: status ${status}`);
  process.exit(status);
}

// -- The machine ---------------------------------------------------------------------

const args = ['-config', `pack/${options.config}`, ...options.arg];
if (options.resume) args.push('-snapshot', `pack/${options.resume}`);
const worker = startWorker(web, fileURLToPath(new URL('web-files.cjs', import.meta.url)), {
  folder: process.cwd(),
  save: options.save,
  copy: options.copy.split('='),
  // A machine is saved in a page that was open for an hour, and goes on in a new one.
  open: options.resume ? 0 : 3_600_000,
});
worker.on('error', error => {
  say(`HOST WRONG the page's worker failed: ${error.stack ?? error}`);
  end(70);
});
worker.on('message', message => {
  if (message.type === 'machine') machine = message;
  else if (message.type === 'saved') saved(message);
  else if (message.type === 'stdout') output(message.buffer);
  else if (message.type === 'stderr') process.stdout.write(Buffer.from(message.buffer));
  else if (message.type === 'status' && message.status === 'exit') end(message.code);
  else if (message.type === 'status' && message.status === 'error') {
    say(`HOST WRONG ${message.detail}`);
    end(70);
  }
});
worker.postMessage({type: 'boot', args, packFiles: [], stdinBuffer: input, maxMemoryPages: 16384});

// The guest says something four times a second.
setInterval(() => {
  const at = now();
  if (stopped) {
    if (at - stopped < 10) return;
    say('HOST WRONG the engine does not stop either');
    end(99);
  } else if (!asked && at - guest.heard > 20) say('HOST WRONG the guest has said nothing for 20 s');
  else if (at - started > Number(options.limit)) say(`HOST WRONG the guest has not come to an end in ${options.limit} s`);
  else return;
  stopped = at;
  const stop = machine && infoAt(machine).long(48);
  if (!stop) return;
  Atomics.store(new Uint8Array(machine.memory.buffer), stop, 1);
  wake(machine);
}, 50);
