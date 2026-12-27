# The `virt` machine

`machine: "virt"` in the config runs a guest that brings its own loader and
drivers: an seL4 system, another kernel, a bare-metal program. The memory map
is QEMU's `virt` with a GICv3, so images built for `qemu-system-aarch64 -M
virt,gic-version=3 -global virtio-mmio.force-legacy=false` run without changes
if they use only the devices below. The default machine, `aarch64`, stays what
it was: a Linux Image with the devices the packs' init expects.

```text
{
    version: 1,
    machine: "virt",
    memory_size: 1024,
    cpus: 4,
    entry: 0x48000000,
    images: [
        { file: "kernel.bin", addr: 0x48000000 },
        { file: "initfs.cpio", addr: 0x4a000000 },
    ],
    words: [{ addr: 0x4900003c, value: 0x44424c31 }],
    uarts: 2,
    drive0: { file: "data.img", readonly: false, slot: 31 },
    rng: { slot: 30 },
    eth0: { driver: "wsproxy", mac: "52:54:00:12:34:56", slot: 29 },
    displays: [{ addr: 0x79450000, width: 720, height: 1600, frame_addr: 0x798b500c }],
    host0: { device_id: 16, features: "0x10000003", queues: 2, config: [0, 0, 0, 0, 0, 0, 0, 0, 1], slot: 2 },
}
```

RAM (`memory_size`, MiB) starts at `0x4000_0000`, zeroed. Every file of `images`
is read to its guest-physical address, then every 32-bit little-endian word of
`words` is stored. Core 0 starts at `entry` in EL1 with the MMU off, interrupts
masked and all registers 0. There is no device tree and no firmware; the other
cores wait for PSCI `CPU_ON` (HVC or SMC), and `SYSTEM_OFF` ends the VM.
`-smp` overrides `cpus`. The machine needs threads, so the wasm build must be the
multi-core one. `-inspect` checks a config and its files without starting it.

## Devices

| Address | Device | SPI |
| --- | --- | --- |
| `0x0800_0000` | GICv3 distributor | |
| `0x080a_0000` | GICv3 redistributors | |
| `0x0900_0000` | PL011 UART, console channel 0 | 1 |
| `0x0901_0000` | PL031 clock, UTC from the host; no alarm | |
| `0x0904_0000` | PL011 UART, console channel 1 (`uarts: 2`) | 8 |
| `0x0a00_0000` + slot × `0x200` | 32 virtio-mmio transports (version 2) | 16 + slot |

An empty transport reads device ID 0. A device that names no `slot` gets the
lowest free one. Devices:

- `driveN`: virtio-blk. `readonly: false` gives the guest a write cache to flush
  (`VIRTIO_BLK_F_FLUSH`, the host's fsync); `readonly: true` sets
  `VIRTIO_BLK_F_RO`. As on the other machine, `drive0` is read-only unless it
  says otherwise.
- `ethN`: virtio-net. `driver: "none"` is a NIC with nothing at the other end.
- `rng`: virtio-rng, filled from the host's secure random source; `rng: {}`
  leaves the slot open.
- `hostN`, up to 4: any other virtio device, such as a GPU, that the program or
  page around TinyARM serves itself: "Devices the host serves" below.

Every queue takes up to 1024 entries, as QEMU reports. A write to a read-only
drive fails with `VIRTIO_BLK_S_IOERR`.

Output on channel 0 is passed on a line at a time, an unfinished line after
2 ms; output on channel 1 at once. A UART reports itself full (`TXFF`) with 16 KiB
waiting; a guest that does not look, as many written for QEMU, loses bytes only
beyond 1 MiB. Input and output are the channels of
`include/tinyarm.h` (MTMUX frames on stdin and stdout without an embedding host).

The generic timer (`CNTVCT_EL0`, 62.5 MHz) counts the time the host is awake. While the host
sleeps or hibernates it stands still, but for an eighth of a second at most each time. It does
not go back, with one exception: on an AArch64 host whose own counter starts again within the
eighth of a second where it was, as after two hibernations in quick succession, it may lose less
than that (`src/tinyarm/host_clock.zig`). In the browser it is `performance.now()`, which on
Windows also counts the time asleep. The PL031 has the time of day.

EL0 may use the timers that the kernel opens in `CNTKCTL_EL1`.

## Saving it

`tinyarm_snapshot_request` saves the machine while it runs, and `-snapshot FILE`
goes on with it; `-snapshot-save` is for the other machine. The config has to give
the guest the same devices in the same slots. `images` are not loaded again,
`words` are stored again. RAM may be larger than it was, and there may be more
cores, or fewer if those were off: the guest has to be told of them.

The files on the drives are not in the snapshot. Keep a copy of what they were when
it was taken: a guest that goes on with another disk destroys it.

`generation: { addr: 0x7ffff000, irq: 9 }` puts 16 random bytes at `addr`, others
at every start, and raises SPI 9 when a saved machine goes on. A Linux guest with
`microsoft,vmgenid` in its device tree then draws new random numbers, so that two
machines from one file do not share their keys.

With a device that the host serves the machine is saved only if its config says
`resumable: true`, and only while the host owes the guest no answer. What the
host itself knows of the device is not in the file.

The format of these files may still change with every version.

## Displays

TinyARM draws nothing and copies nothing. A guest that keeps a framebuffer in
its RAM is described in `displays`, and the host reads the pixels where they
are:

- `addr`, `width`, `height`; `stride` in bytes (default: `width` × 4 for the
  RGB formats of 32 bits, which others must state);
- `format`: a DRM fourcc (default `XR24`, `0xXXRRGGBB` little-endian, which is
  WebGPU's `bgra8unorm`);
- `frame_addr`: a word the guest changes when it has drawn, so that the host
  need not compare pixels.

Memory that host and guest share for anything else (input rings, audio) works
the same way and needs no config: it is at `ram_host + (address - ram_addr)`.

**Embedders** call `tinyarm_machine_info()` (`include/tinyarm.h`).

**Other processes** read the file given with `-ram-file`, which holds guest RAM
while the machine runs, like QEMU's `memory-backend-file` with `share=on`:

```sh
tinyarm -config config -ram-file ram
```

**Web pages** that use `web/tinyarm-worker.js` pass a file that the config opens
with `readonly: false` with `writable: true`; what the guest writes is lost with
the worker. A page's own worker calls the export of the same name on the core 0 instance before
`_start`. It returns the offset of this struct in the shared memory
(little-endian):

| Offset | Field | |
| --- | --- | --- |
| 0 | `magic` u32 | `TARM` |
| 4 | `version` u32 | 1 |
| 8 | `state` u32 | 1 while the machine runs; the rest is set before |
| 12 | `display_count` u32 | |
| 16 | `ram_addr` u64 | guest-physical |
| 24 | `ram_size` u64 | |
| 32 | `ram_host` u64 | offset of guest RAM in the memory |
| 40 | `wake_host` u64 | offset of a word to wake the machine with |
| 48 | `stop_host` u64 | offset of a byte: 1 asks the machine to stop |
| 56 | `displays` | 2, 32 bytes each: `addr` u64, `frame_addr` u64, `width`, `height`, `stride`, `format` u32 |
| 120 | `cores_magic` u32 | `TCPU` while `cores` is kept up to date |
| 124 | `core_count` u32 | 16 at most |
| 128 | `host_devices` u64 | offset of the first record, below |
| 136 | `host_device_count` u32 | |
| 144 | `cores` | 16, 32 bytes each: `idle_ns`, `insns`, `sleeps` u64, `active`, `jit_blocks` u32 |

```js
const view = new DataView(memory.buffer);
const info = instance.exports.tinyarm_machine_info();
const u64 = offset => Number(view.getBigUint64(info + offset, true));
// once Atomics.load(new Int32Array(memory.buffer), (info + 8) / 4) is 1:
const pixels = u64(32) + u64(56) - u64(16);
const [width, height, stride] = [72, 76, 80].map(at => view.getUint32(info + at, true));
// per frame; WebGPU does not take shared memory, so the rows are copied once
copy.set(new Uint8Array(memory.buffer, pixels, stride * height));
device.queue.writeTexture({ texture }, copy, { bytesPerRow: stride }, [width, height]);
```

For a meter of the cores, read `cores` twice: a core was busy for the time in between
less the difference of its `idle_ns`. One that is off has `active` 0 and no new `insns`.

An idle machine looks at its input every 5 ms. To have it look at once, add 1 to
the word at `wake_host` with `Atomics.add` and call `Atomics.notify` on it. To
end it as `tinyarm_request_stop` does, store 1 in the byte at `stop_host` and
wake it: `_start` then returns with status 78, which a terminated worker does not.

## Devices the host serves

With `hostN` TinyARM is only the transport of a virtio device. The host, which is
the embedding program or a worker of the page, reads and writes the queues in
guest RAM itself, and the way between it and the guest is short: the guest's core
that writes `QueueNotify` wakes the host, and the host wakes the core that takes
the interrupt.

- `device_id`: the virtio device ID, 16 for a GPU.
- `features`: the bits that the host offers, as a number or in a string (JSON
  writers round large numbers). `VIRTIO_F_VERSION_1` is added and required. Only
  split rings; offer `VIRTIO_RING_F_INDIRECT_DESC` (bit 28) if the host follows
  indirect descriptors, and `VIRTIO_RING_F_EVENT_IDX` only if it keeps to it.
- `queues`: 1 to 4 (1); `queue_size`: the largest a driver may make, a power of
  two up to 1024 (256).
- `config`: the first bytes of the config space, up to 64.

Both sides share a record of 256 bytes per device, at `host_devices` of the
machine info, one after the other:

| Offset | Field | Set by | |
| --- | --- | --- | --- |
| 0 | `device_id` u32 | TinyARM | a host that cannot serve stores 0 before the guest looks: the slot is empty |
| 4 | `status` u32 | TinyARM | the virtio status register |
| 8 | `kick` u32 | TinyARM | +1 at every `QueueNotify` and every write to `Status` or the config space |
| 12 | `interrupt` u32 | both | the host sets 1 (used buffers) or 2 (`config` changed), the guest's `InterruptACK` clears; the interrupt is asserted while it is not 0 |
| 16 | `reset_seen` u32 | host | the last reset it has carried out |
| 20 | `resets` u32 | TinyARM | +1 at every reset |
| 24 | `driver_features` u64 | TinyARM | valid from `FEATURES_OK` |
| 32 | `queue_count` u32 | TinyARM | |
| 36 | `config_generation` u32 | host | +1 when it changes `config` |
| 40 | `irq_wake` u64 | TinyARM | web build: offset of the word that wakes a core asleep |
| 48 | `config`, 64 bytes | both | the device's config space |
| 112 | `queues`, 4 of 32 bytes | TinyARM | `ready` u32, `size` u32, `desc`, `avail`, `used` u64, guest-physical |
| 240 | `irq_poll` u64 | TinyARM | web build: offset of the word that a core at work looks at |

A **program** has `tinyarm_host_device_wait`, `_interrupt` and `_reset_done`
(`include/tinyarm.h`); `acceptance/virt-host.c` serves a device with them.

A **page** does it in a worker that gets the memory and the offset of the machine
info, once `state` is 1. `acceptance/virt-host.mjs` is a complete one; its frame:

```js
const words = new Uint32Array(memory.buffer), signed = new Int32Array(memory.buffer);
const word = at => Atomics.load(words, at / 4);
const long = at => word(at) + word(at + 4) * 2 ** 32;
const device = long(info + 128);

function interrupt(bits) {
  Atomics.or(words, (device + 12) / 4, bits);
  Atomics.or(words, long(device + 240) / 4, 8); // a core at work looks at once
  const wake = long(device + 40) / 4; // one that sleeps wakes up
  Atomics.add(words, wake, 1);
  Atomics.notify(signed, wake);
}

let kick = 0;
while (word(info + 8) === 1) {
  const resets = word(device + 20);
  if (resets !== word(device + 16)) {
    forgetQueuesAndRequests();
    Atomics.store(words, (device + 16) / 4, resets);
    Atomics.notify(signed, (device + 16) / 4);
    continue;
  }
  if (serveQueues()) interrupt(1); // those with `ready`, until `avail.idx` stands still
  const waiting = Atomics.waitAsync(signed, (device + 8) / 4, kick);
  if (waiting.async) await waiting.value;
  kick = word(device + 8) | 0;
}
```

What has to be right:

- **The order in `interrupt`**, and both offsets read anew each time: they follow
  the core that the guest gives the interrupt to. In the other order a core may
  fall asleep in between.
- **Resets.** Linux frees the queues' memory as soon as it has written 0 to
  `Status`. That write therefore returns only when `reset_seen` is `resets` (or
  after 2 s, with a warning), and after it the host must not touch what it had
  before. So look at `resets` first, also after every `await`. `ready` is 0 by
  then, the addresses stay until the answer.
- **`avail.idx`, then the entry**, and the used element before `used.idx`, with
  `Atomics` for the two indices. Honour `avail.flags & 1` (no interrupt wanted).
- A host may set `used.flags` to 1 while it works through a queue, which saves
  the guest an exit per notify. It then has to look at `avail.idx` once more after
  setting it back.

Linux gives the interrupt to core 0 unless told otherwise
(`/proc/irq/N/smp_affinity`).

## Checks

`make acceptance-virt` runs `acceptance/virt-guest/guest.zig`, a guest without
an OS that uses everything above but the network, and checks the results from
the host, natively and, where node is installed, in the web build. Other guests
there do what the JITs take shortcuts in, and `host.zig` drives a device that the
host serves: echo, resets with answers on their way, and how long an interrupt
takes to a core that sleeps or works. It needs no image pack.
