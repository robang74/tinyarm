// The part of web.mjs that runs inside TinyARM's own worker (web-worker.mjs loads it there).
// The machine's files are those of a folder on the disk, read and written in place, as a
// page's are in OPFS. The shared folder is in the page's memory, as always on the web, and
// goes to the disk with a save. When TinyARM says that a machine is saved, the machine
// stands still until this has looked at it.
/* global Directory, Fd, File, PreopenDirectory, wasi */
const fs = require('node:fs');
const {join} = require('node:path');

let options;
let machine;
let workspace;

class DiskFile {
  constructor(path, writable) {
    this.ino = DiskFile.next++;
    this.file = fs.openSync(path, writable ? 'r+' : 'r');
    this.writable = writable;
  }
  get size() { return fs.fstatSync(this.file).size; }
  stat() { return new wasi.Filestat(this.ino, wasi.FILETYPE_REGULAR_FILE, BigInt(this.size)); }
  path_open(flags, rights) {
    const writes = (rights & BigInt(wasi.RIGHTS_FD_WRITE)) !== 0n || (flags & wasi.OFLAGS_TRUNC) !== 0;
    if (writes && !this.writable) return {ret: wasi.ERRNO_PERM, fd_obj: null};
    if (flags & wasi.OFLAGS_TRUNC) fs.ftruncateSync(this.file, 0);
    return {ret: wasi.ERRNO_SUCCESS, fd_obj: openFile(this)};
  }
}
DiskFile.next = 1n << 32n; // apart from the numbers of the files in memory

// Fd is there when TinyARM's scripts are.
function openFile(of) {
  return Object.assign(new class extends Fd {
    fd_fdstat_get() { return {ret: 0, fdstat: new wasi.Fdstat(wasi.FILETYPE_REGULAR_FILE, 0)}; }
    fd_filestat_get() { return {ret: 0, filestat: of.stat()}; }
    fd_filestat_set_size(size) { fs.ftruncateSync(of.file, Number(size)); return 0; }
    fd_pread(size, at) {
      const data = new Uint8Array(size);
      return {ret: 0, data: data.subarray(0, fs.readSync(of.file, data, 0, size, Number(at)))};
    }
    fd_pwrite(data, at) { return {ret: 0, nwritten: fs.writeSync(of.file, data, 0, data.length, Number(at))}; }
    fd_read(size) {
      const read = this.fd_pread(size, this.at);
      this.at += read.data.length;
      return read;
    }
    fd_write(data) {
      const written = this.fd_pwrite(data, this.at);
      this.at += written.nwritten;
      return written;
    }
    fd_seek(offset, whence) {
      const from = whence === wasi.WHENCE_SET ? 0 : whence === wasi.WHENCE_CUR ? this.at : of.size;
      if (from + Number(offset) < 0) return {ret: wasi.ERRNO_INVAL, offset: 0n};
      this.at = from + Number(offset);
      return {ret: 0, offset: BigInt(this.at)};
    }
    fd_tell() { return {ret: 0, offset: BigInt(this.at)}; }
  }(), {at: 0});
}

/** The folder with its files as they are on the disk; only those directly in it can be written. */
function onDisk(folder, writable) {
  const entries = fs.readdirSync(folder).filter(name => name !== 'workspace').map(name => {
    const path = join(folder, name);
    return [name, fs.statSync(path).isDirectory() ? onDisk(path, false) : new DiskFile(path, writable)];
  });
  return new Directory(new Map(entries));
}

function toMemory(folder) {
  const names = fs.existsSync(folder) ? fs.readdirSync(folder) : [];
  return new Directory(new Map(names.map(name => {
    const path = join(folder, name);
    return [name, fs.statSync(path).isDirectory() ? toMemory(path) : new File(fs.readFileSync(path))];
  })));
}

function toDisk(directory, folder) {
  fs.rmSync(folder, {recursive: true, force: true});
  fs.mkdirSync(folder);
  for (const [name, entry] of directory.contents) {
    if (entry instanceof Directory) toDisk(entry, join(folder, name));
    else fs.writeFileSync(join(folder, name), entry.data);
  }
}

/** Every page of the machine's RAM is in the file, and nothing else. Returns the pages where
 *  the two differ. The file has runs of pages that are not zero, each after its place and length. */
function otherPages(path) {
  const info = new DataView(machine.memory.buffer, machine.info);
  const [start, size, host] = [16, 24, 32].map(at => Number(info.getBigUint64(at, true)));
  const ram = Buffer.from(machine.memory.buffer, host, size);
  const file = fs.openSync(path, 'r');
  const read = (length, at) => {
    const bytes = Buffer.alloc(length);
    fs.readSync(file, bytes, 0, length, at);
    return bytes;
  };
  const zeros = Buffer.alloc(4096);
  const others = [];
  const compare = (from, to, saved) => {
    for (let at = from; at < to; at += 4096) {
      const page = saved ? saved.subarray(at - from, at - from + 4096) : zeros;
      if (ram.compare(page, 0, page.length, at, Math.min(at + 4096, to)) !== 0) others.push((start + at).toString(16));
    }
  };
  let at = Number(read(56, 0).readBigUInt64LE(32));
  let done = 0;
  while (true) {
    const run = read(16, at);
    const [offset, length] = [0, 8].map(where => Number(run.readBigUInt64LE(where)));
    if (length === 0) break;
    compare(done, offset);
    done = offset + length;
    compare(offset, done, read(length, at + 16));
    at += 16 + length;
  }
  compare(done, size);
  fs.closeSync(file);
  return others;
}

module.exports = {
  loaded(given) {
    options = given;
    const Preopened = PreopenDirectory;
    globalThis.PreopenDirectory = class extends Preopened {
      constructor(name, contents) {
        contents.set('pack', onDisk(options.folder, true));
        contents.set('workspace', workspace = toMemory(join(options.folder, 'workspace')));
        super(name, contents);
      }
    };
  },
  instantiated(created) {
    machine = created;
  },
  posted(message, port) {
    const status = message.type === 'stdout' && /\x1eMTMUX1\|S\|(-?\d+)/.exec(Buffer.from(message.buffer).toString('latin1'))?.[1];
    if (!status) return;
    const saved = {type: 'saved', status: Number(status)};
    if (saved.status === 0) {
      saved.others = otherPages(join(options.folder, options.save));
      toDisk(workspace, join(options.folder, 'workspace'));
      const [from, to] = options.copy;
      if (from) fs.copyFileSync(join(options.folder, from), join(options.folder, to), fs.constants.COPYFILE_FICLONE);
    }
    port.postMessage(saved);
  },
};
