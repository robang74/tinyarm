# TinyARM

TinyARM is a lightweight AArch64 emulator in Zig, seeded from the shared
TinyEMU Zig loader, virtio, 9p, networking, image-converter, and benchmark
plumbing.

The ARM CPU is intentionally separate from the RISC-V CPU in
`/home/xlab/dev/layers/tinyemu-zig`. The baseline RISC-V emulator is used only
by acceptance and benchmark scripts so boot and Node benchmark timings can be
compared against the new AArch64 path.

## Build

```sh
make
```

This writes:

- `zig-out/bin/tinyarm`
- `zig-out/bin/splitimg-zig`
- `zig-out/bin/build_filelist-zig`

## Image Packs

The Docker image converter is copied from TinyEMU Zig and supports both packs:

```sh
make microterm-pack-riscv64
make microterm-pack-aarch64
```

Defaults:

- RISC-V baseline image: `docker.direct/riscv64/alpine/microterm`
- AArch64 TinyARM image: `docker.direct/aarch64/alpine/microterm`

The AArch64 pack now includes a TinyARM config at `pack/config`:

```text
machine: "aarch64"
kernel: "/pack/bzImage"
drive0: { file: "/pack/rootfs.bin" }
```

## Acceptance Gates

RISC-V baseline through the existing TinyEMU Zig emulator:

```sh
make acceptance-riscv64-baseline
```

AArch64 through TinyARM:

```sh
make acceptance-aarch64
```

The npm/curl userland regression gate needs `wsproxy run` listening on
`localhost:8888` unless `TINYARM_NET` is overridden. It is also part of the
aggregate `make acceptance` target:

```sh
make acceptance-aarch64-userland-tools
```

The Bun host-binary regression gate downloads Bun's installer metadata on the
host, fetches the AArch64 musl release artifact, mounts the extracted binary as
guest `/workspace/bun`, copies it to `/usr/bin/bun` with `sudo`, and runs it.
It is also part of the aggregate `make acceptance` target:

```sh
make acceptance-aarch64-bun-host-binary
```

Cold/hot Node benchmark comparison:

```sh
make microterm-compare
```

Override the baseline emulator location with:

```sh
BASELINE_TINYEMU_DIR=/path/to/tinyemu-zig make acceptance-riscv64-baseline
```

## Current CPU Status

`src/temu/aarch64_cpu.zig` has the same run/hook API shape as the TinyEMU Zig
CPU and implements the initial A64 decoder for integer immediates/register ops,
branches, bitfield/extract aliases, conditional select/compare, indexed and
exclusive load/store forms, selected EL1 system registers, ERET, permissive
stage-1 4 KiB translation, and PSCI HVC calls.

The full Linux boot path is not complete yet. The next blockers are fuller
exception delivery, architectural timer behavior, GIC-compatible interrupts,
and broader ARMv8 instruction coverage such as FP/SIMD and LSE atomics. The
local QEMU source tree is only a CPU implementation reference, not an
acceptance target.
