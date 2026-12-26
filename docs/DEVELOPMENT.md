# Development

## Build

```sh
make
```

This writes:

- `zig-out/bin/tinyarm`
- `zig-out/bin/splitimg-zig`
- `zig-out/bin/build_filelist-zig`

`zig build lib` builds the library, `zig build wasm` the browser module and
`zig build wasmtime-wasi` the WASI one. Zig 0.17.0 is required.

## Tests

```sh
make test
```

This runs the unit tests, the golden instruction tables recorded on AArch64
hardware, and the differential tests that compare the engines on random
programs. [isa-diff](isa-diff/README.md) compares TinyARM with real CPUs.

`guest-probes/smp-torture.c` (built by `guest-probes/build-smp-torture.sh`)
checks the guest-visible guarantees: atomics, memory ordering, TLB
shootdown, cross-modifying code and fork under load. `smp-stress.sh` runs
stress-ng with `--verify`, and `smp-bench.sh` runs thread-scaling
benchmarks. `TINYARM_SMP=N` runs the acceptance gates multi-core.

## Acceptance Gates

AArch64 through TinyARM:

```sh
make acceptance-aarch64
```

AArch64 through the TinyARM WASI artifact under Wasmtime:

```sh
make acceptance-aarch64-wasmtime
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

The `virt` machine, with guests without an OS (no image pack needed). It runs them
on the native build and, where node is installed, on the web build, whose JIT the
unit tests do not run. CI does this too, on arm64 and x86-64. A change to a JIT,
to code invalidation or to anything between cores needs it:

```sh
make acceptance-virt
```

A workspace share owned by uid 1000 (`mapped`), used as that user after root
(mkdir, create, chmod, rename, rm, symlinks, `git init` and commit), while the
host moves and deletes folders and files in use, with the results checked on
the host:

```sh
make acceptance-aarch64-workspace
```

Node benchmark:

```sh
make microterm-bench-tinyarm
```

Native Bun benchmark:

```sh
make microterm-bench-tinyarm-bun
```

Node benchmark through Wasmtime:

```sh
make microterm-bench-tinyarm-wasmtime
```

[PERFORMANCE.md](PERFORMANCE.md) records the optimization work.
