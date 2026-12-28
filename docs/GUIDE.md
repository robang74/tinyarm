# TinyARM guide

How to run, configure and embed TinyARM. The [README](../README.md) has the
overview, [DEVELOPMENT.md](DEVELOPMENT.md) the tests and benchmarks.

- [Image packs](#image-packs)
- [Multi-core](#multi-core)
- [Time](#time)
- [Snapshots](#snapshots)
- [Embedding](#embedding)
- [Browser demo](#browser-demo)
- [WASI](#wasi)

## Image Packs

Build the AArch64 microterm image pack:

```sh
make microterm-pack-aarch64
```

The default source image is `docker.direct/aarch64/alpine/microterm`.
The default kernel is Linux 7.4, built from the kernel.org release tarball with
`layers-converter/assets/config/tinyarm/linux_arm64_config` and the patches in
`layers-converter/assets/patches/linux/`, which are for the shared folders.

The pack includes a TinyARM config at `pack/config`:

```text
machine: "aarch64"
kernel: "bzImage"
drive0: { file: "rootfs.bin" }
```

Relative paths resolve against the config file's directory, so a pack can be
used in place (`tinyarm -config path/to/pack/config`) or mounted at `/pack`.

### Consoles and ports

The guest's byte streams to the host are channels (`include/tinyarm.h`):

- `consoles: N` (default 8, at most 16): single-port virtio consoles,
  `/dev/hvc0`.. in the guest, channels 0..N-1. hvc0 is the kernel console.
  Stock Linux has 8 hvc lines, so more than 8 needs a patched kernel.
- `ports: N` (default 0, at most 64): a multiport virtio console whose ports
  the host adds and removes while the guest runs (`tinyarm_port_open`,
  `tinyarm_port_close`, or `O` and `C` MTMUX frames on stdin), channels
  `64 + n`. In the guest a port is `/dev/vportXpN`, found by name in
  `/sys/class/virtio-ports/*/name`; a terminal runs a shell on a pty and
  copies its bytes to and from the port. Ports appear in the VM's devtmpfs,
  so they need the runc-free direct path (or a devtmpfs `/dev`).

```text
consoles: 3,
ports: 64,
```

### 9p shares

The guest mounts three 9p shares from the VM's working directory: `wasi0`
(the host root), `wasi1` (`./pack`) and `wasi2` (`./workspace`, at
`/workspace` when the directory exists). `fsN` in the config sets how share
`wasiN` presents ownership and permissions:

```text
fs2: { uid: 1000, gid: 1000, security_model: "mapped" }
```

`./workspace` may be a symlink to a directory elsewhere on the host. Symlinks
inside the share are the guest's: the host follows none of them, neither at the
end of a path nor on the way to it.

The host may change the workspace while the guest runs. The guest caches
nothing of it, so `stat`, `open`, `read` and `readdir` show each change at once
and a file replaced under an open descriptor is the old one, as on a local
disk. What differs:

- inotify in the guest only reports what the guest did (with a stock kernel not
  even that, below the share's root);
- a memory mapping keeps the pages it has read;
- a process that stands in a folder which the host replaced goes on in the new
  one: only open files are held, a folder is found by its path;
- a name whose folder became a file on the host keeps the old kind until no
  process stands in the folder;
- with a stock kernel, a name that the host deleted cannot be made again while a
  process has the file open or stands in the folder, and while a process has a
  file open that the host replaced, `stat` mixes the old one and the new one
  (`tail -F` does not notice the new one).

On a host that takes several spellings for one name (Apple's file systems:
composed and decomposed letters; a Mac also upper and lower case) the guest has a
file by each of them, as programs on the host do.

A saved machine resumes when files it had open were changed, moved or deleted
meanwhile. A descriptor goes on with its own file (the same inode number at the
path it had); if that was deleted, moved or replaced by another, reading and
writing fail with `ESTALE`. If the whole folder is another one, as when the
snapshot and its folder were copied together, a file of the same size and time of
the last change counts as the same: copy the times too (`clonefile`, `cp -Rp`).
Snapshots of v1.7.14 and before do not have these numbers: a file that was open
for reading only is opened by its path, and a descriptor that was open for
writing fails with `ESTALE`, as it could damage another file that has the name by
now. The program has to open its file again.

- `attach` (the default): every file shows as owned by whichever guest user
  asks. The guest kernel caches one owner per file, so after root has looked
  at a file an unprivileged user sees it as root's (and gets `EACCES`).
  Modes set on the workspace are kept in `.tinyarm-9p-meta/`.
- `mapped`: files are owned by `uid`:`gid`, except those the guest made
  someone else's: created by another user, or chowned. That, and modes the
  host permissions cannot carry (bits the host user must keep: read and write,
  plus search on directories; setuid, setgid, sticky), live in the host file's
  `user.tinyarm.attr` extended attribute (16 bytes; like QEMU's
  `security_model=mapped-xattr`). Host files stay readable and writable by the
  host user, so the host can read and change what the guest makes. On a host
  without extended attributes the default owner and the host permissions show.
- `none`: files are always owned by `uid`:`gid`; chown is accepted and has no
  effect. Modes are the host permissions (with the host user's read and write
  bits).

Giving only `uid`/`gid` selects `mapped`. Under `mapped` and `none` the
`attach` model's mode file is folded into the host files on first use and
removed. Share options are host policy, not machine state: they are left out
of a snapshot's pack identity, so a snapshot resumes under different ones.

## Multi-core

By default tinyarm emulates one core on one host thread. `-smp N` emulates a
chip with N cores (up to 64), each on its own host thread, sharing guest RAM;
the guest sees one socket with N cores. Embedders pass the same flag in
`tinyarm_main`'s argv.

```sh
tinyarm -smp 10 -config pack/config -entrypoint /usr/bin/nproc
```

A multi-core machine gets a GICv3 (GICv2 addresses at most 8 cores), PSCI
CPU_ON/CPU_OFF (CPU hotplug works) and per-core timers. Guest atomics, both
LSE and exclusive load/store loops, run as host atomics, and barriers as host
barriers. Broadcast TLB invalidations reach the other cores, and code that
one core writes is seen by the others after an ISB, as on hardware.

- `-host-qos interactive|initiated|default|utility|background` sets the Darwin
  QoS class of the core threads. iOS and macOS offer no CPU affinity, so this
  is the only control over performance and efficiency cores: `background`
  keeps threads on the efficiency cores, and the higher classes prefer the
  performance cores.
- `TINYARM_SMP_STATS=1` prints per-core statistics at exit: instructions,
  busy time, interrupts, TLB shootdowns and waits, and which host CPUs ran
  each core's thread; a `-Druntime-profile=true` build adds the decoded-block
  cache refills and how many of them evicted another block.

## Time

The guest's timers count the time the host is awake. While the host sleeps or hibernates the
guest's clock stops, and then goes on where it was, so a guest that keeps the time of day by it
is behind by that long until the time is set again. In a browser on Windows it does not stop.

## Snapshots

A snapshot holds the whole machine (CPU, devices, guest RAM), so a guest
resumes instead of booting:

```sh
tinyarm -config pack/config -snapshot-save vm.snap
tinyarm -config pack/config -snapshot vm.snap -entrypoint /bin/uname -- -a
```

Guest RAM is stored sparsely and mapped copy-on-write, so one file can be
resumed any number of times. It loads only with the same pack. A multi-core
snapshot resumes with the core count it was saved with. `include/tinyarm.h`
documents live snapshots of a running VM, which the [`virt` machine](VIRT.md#saving-it)
has too.

After an update of TinyARM saved machines go on: a version loads the snapshots of
earlier ones, here back to v1.7.10. The other way round it refuses those of a format
it does not know. Builds for arm64 with JIT, x86-64 with JIT, both without JIT (iOS),
and the web each have their own files. When a snapshot is refused, boot the machine.

To know beforehand, compare the file with what the build loads:

- `tinyarm_snapshot_loads(path)` in the library: 1 yes, 0 no, -1 not a snapshot.
- On the web, the custom section `tinyarm.snapshots` of `tinyarm.wasm`. It has a line for
  each format, the id that a file has at offset 8 and the format's number:

```js
const [section] = WebAssembly.Module.customSections(module, "tinyarm.snapshots");
const ids = new TextDecoder().decode(section).trim().split("\n").map((line) => line.split(" ")[0]);
const id = new DataView(fileStart).getBigUint64(8, true).toString(16).padStart(16, "0");
const goesOn = ids.includes(id);
```

## Embedding

`zig build lib` produces `zig-out/lib/libtinyarm.a` and
`zig-out/include/tinyarm.h`. The library exposes the CLI as one C function,
`tinyarm_main(argc, argv, envp)`, which runs a VM to completion and returns
the exit status instead of exiting the host process. Cross-compile it with
`-Dtarget`, e.g. `-Dtarget=aarch64-ios` (defaults to `-Dcpu=apple_a15` for iOS
devices; pass `-Dcpu=...` to override).

`include/tinyarm.h` documents every function. A process runs at most one VM at
a time; run `tinyarm_main` on a background thread.

| Function | Use |
| --- | --- |
| `tinyarm_main` | Run a VM until the guest powers down |
| `tinyarm_request_stop` | Stop the running VM |
| `tinyarm_set_console_output`, `tinyarm_console_input` | Guest consoles as raw bytes |
| `tinyarm_port_open`, `tinyarm_port_close` | Add and remove terminals while the guest runs |
| `tinyarm_snapshot_save`, `tinyarm_snapshot_request` | Save a booted or a running machine |
| `tinyarm_snapshot_loads` | Ask whether this build can resume a saved machine |
| `tinyarm_machine_info` | Read guest RAM and framebuffers in place |

On iOS the JIT is left out by default, so the library links no `MAP_JIT`
symbols; `-Djit=true` adds it.

## Browser demo

Build a deployable browser bundle:

```sh
make web
```

This rebuilds:

- `zig-out/layers/aarch64/pack` from `docker.direct/aarch64/alpine/microterm`
- `zig-out/web/tinyarm.wasm` from this repo

It also copies the pack into `zig-out/web/pack` with a static manifest, so
`zig-out/web` can be served as a standalone demo directory. `tinyarm.wasm` and the
scripts in `web` only work with files of the same version. Browsers may keep scripts for
hours, so a page should start its worker by a versioned address, such as
`tinyarm-worker.js?v=1.7.11`; the worker loads the other files by the same query. A page
that passes its own `wasmUrl` versions that too. A new `tinyarm.wasm` with older scripts does
not start; an older one with new scripts runs, but on V8 never collects its dead modules.

Every page gives these lines to its main thread and to each worker of its own, such as one for the
network or a service worker. Without them Safari keeps machine code that the cores replaced, and a
long session gets slow. One thread without them is enough for that:

```js
const rounds = 8;
let moved; // nobody writes to it, so it takes no memory
try {
  new BroadcastChannel('tinyarm-collect').onmessage = () => {
    try {
      moved ??= new ArrayBuffer(1 << 25);
      for (let i = 0; i < rounds; i++) moved = moved.transfer();
    } catch {}
  };
} catch {} // a browser that gives the page no storage may refuse the channel
```

A thread that has the guest's memory, for example to read its pictures in place, needs more rounds,
256 for each GiB: `Math.max(8, memory.buffer.byteLength / 2 ** 22)`. An audio worklet has no
`BroadcastChannel`: the page passes the message on through the node's `port`, and the processor
makes the 8 rounds.

Start the localhost server with COOP/COEP headers for live terminal input:

```sh
make web-serve
```

Then open `http://127.0.0.1:8000/`. `make wasm-serve` is an alias for the full
web demo serve path. Use `HOST=0.0.0.0 PORT=8080 make web-serve` to bind a
different address, or override `MICROTERM_AARCH64_IMAGE` for an alternate
image. `DOCKER_BUILDX_NETWORK` defaults to `host` and can be overridden if your
Docker setup needs a different Buildx network mode.

This demo intentionally does not enable wsproxy or guest networking.

## WASI

Build only the Wasmtime-oriented WASI artifact:

```sh
make wasmtime-wasi
```

This writes `zig-out/wasmtime/tinyarm.wasm`. The WASI build targets
`wasm32-wasi` with WebAssembly `simd128` and `ReleaseFast` enabled by default.
The Wasmtime gates require a `wasmtime` CLI on `PATH`, or
`WASMTIME=/path/to/wasmtime`.

### WASI networking fd layout

TinyARM has two network adapter families:

- Native TinyARM uses `wsproxy`/`layers-net` directly, for example
  `-net wsproxy=127.0.0.1:8888`. The `socket=listenfd=<fd>` backend is WASI
  only and is not available in the native binary.
- Browser-style WASI hosts should keep the preopened pack filesystem at fd `3`
  and pass the network listener as fd `4`, then run TinyARM with
  `--net=socket=listenfd=4`.
- Wasmtime's legacy WASI listen-fd support (`-S preview2=false -S listenfd=y`)
  follows the systemd convention and exposes the inherited listener at fd `3`.
  In that mode, run TinyARM with `--net=socket=listenfd=3`; TinyARM shifts its
  WASI cwd/preopen access to fd `4` so `/pack/config`, `/pack/bzImage`, and
  `/pack/rootfs.bin` still resolve through the `--dir ...::.` preopen.

This fd split is intentional: it preserves browser compatibility while making
the same WASI socket backend usable under Wasmtime.
