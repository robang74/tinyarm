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
}
```

RAM (`memory_size`, MiB) starts at `0x4000_0000`, zeroed. Every file of `images`
is read to its guest-physical address, then every 32-bit little-endian word of
`words` is stored. Core 0 starts at `entry` in EL1 with the MMU off, interrupts
masked and all registers 0. There is no device tree and no firmware; the other
cores wait for PSCI `CPU_ON` (HVC or SMC), and `SYSTEM_OFF` ends the VM.
`-smp` overrides `cpus`. Snapshots are not supported (a live request fails and
the machine goes on). The machine needs threads, so the wasm build must be the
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
| 56 | `displays` | 2 × 32 bytes: `addr` u64, `frame_addr` u64, `width`, `height`, `stride`, `format` u32 |
| 120 | `telemetry_magic` u32 | `TCPU` while live per-core counters are published |
| 124 | `cpu_count` u32 | number of cores reported in `cores` (up to 16) |
| 128 | `start_ns` u64 | awake-clock timestamp when the machine started |
| 136 | `now_ns` u64 | latest awake-clock timestamp published by any core |
| 144 | `cores` | 16 × 32 bytes: `idle_ns` u64, `insns` u64, `wfi_sleeps` u64, `active` u32, `jit_blocks` u32 |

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

An idle machine looks at its input every 5 ms. To have it look at once, add 1 to
the word at `wake_host` with `Atomics.add` and call `Atomics.notify` on it. To
end it as `tinyarm_request_stop` does, store 1 in the byte at `stop_host` and
wake it: `_start` then returns with status 78, which a terminated worker does not.

## Checks

`make acceptance-virt` runs `acceptance/virt-guest/guest.zig`, a guest without
an OS that uses everything above but the network, and checks the results from
the host, natively and, where node is installed, in the web build. Other guests
there do what the JITs take shortcuts in. It needs no image pack.
