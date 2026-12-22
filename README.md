<h1 align="center">TinyARM</h1>

<p align="center">
  <b>An AArch64 emulator built to be the fastest and the most correct.</b><br>
  Lightweight, embeddable, written in Zig.
</p>

<p align="center">
  <a href="https://microterm.dev/"><b>Try it in your browser</b></a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#embed-it">Embed it</a> ·
  <a href="docs/GUIDE.md">Guide</a> ·
  <a href="https://trylle.com/xlab/tinyarm/releases">Releases</a>
</p>

<p align="center">
  Made by <a href="https://x.com/its_xlab">@its_xlab</a>
</p>

TinyARM boots unmodified ARM64 Linux on macOS, Linux, iOS and in the browser.

- **Fast.** JIT compilers for ARM64, x86-64 and WebAssembly, and up to 64 cores.
- **Correct.** Fuzzed against AWS Graviton4 with no unexpected differences.
- **Lightweight.** A 5.6 MB binary, or 0.5 MB of gzipped WebAssembly. No
  third-party Zig packages.
- **Quick to start.** Boots Linux, runs a command and exits in 0.47 s on an M1
  Max, or 0.30 s from a snapshot.
- **Embeddable.** One static library, one C header.

## Fast

<p align="center">
  <img src="docs/assets/geekbench-unkernel.svg" width="820" alt="Geekbench 6 in the browser, higher is better. Single-core: TinyARM 257, unkernel 160. Multi-core with 8 cores: TinyARM 1,097, unkernel 638.">
</p>

In the browser, TinyARM beats [unkernel](https://github.com/pithings/unkernel)
and its [kwemu](https://github.com/pithings/unkernel/tree/main/src/emu) CPU
emulator in all 16 Geekbench 6 workloads, on one core and on eight. See the
results for [TinyARM](https://browser.geekbench.com/v6/cpu/19624954) and
[unkernel](https://browser.geekbench.com/v6/cpu/19625031), and the
[full table](https://trylle.com/xlab/tinyarm/releases/tag/v1.6.0).

## Correct

<p align="center">
  <img src="docs/assets/graviton4.svg" width="820" alt="Tests generated from Arm's A64 specification run on an AWS Graviton4 CPU and on TinyARM. Result: 0 unexpected differences across 6.8 million instructions and 500,000 instruction streams.">
</p>

We fuzz TinyARM against AWS Graviton CPUs, using the method of the
[Examiner paper](https://arxiv.org/abs/2105.14273) (ASPLOS 2022). Random
instructions mostly miss the interesting cases, so the tests are generated from
Arm's own machine-readable specification. TinyARM passes on ARM64, on x86-64 and
in the browser, with and without the JIT.

Expected differences are behavior Arm leaves open, CPU features TinyARM does not
offer, and the floating-point exception flags (`FPSR`), which it does not model.
See the [full results](https://trylle.com/xlab/tinyarm/releases/tag/v1.7.1) and
[how the fuzzer works](docs/isa-diff/README.md).

## Quick start

You need [Zig 0.17.0](https://ziglang.org/download/), and Docker to build the
guest image.

```sh
make                          # builds zig-out/bin/tinyarm
make microterm-pack-aarch64   # Alpine with a Linux 7.4 kernel

zig-out/bin/tinyarm -config zig-out/layers/aarch64/pack/config \
  -entrypoint /bin/uname -- -a
```

Add `-smp 4` for four cores, or run `make web-serve` for the browser version. The
[guide](docs/GUIDE.md) covers configuration, shared folders, terminals, snapshots
and WASI.

## Embed it

`zig build lib` writes `libtinyarm.a` and `tinyarm.h` to `zig-out`. This is a
complete program that boots Linux:

```c
#include <stdio.h>
#include "tinyarm.h"

static void on_output(void *ctx, int channel, const uint8_t *data, size_t len) {
    fwrite(data, 1, len, stdout);
}

int main(void) {
    const char *argv[] = {"tinyarm", "-config",
                          "zig-out/layers/aarch64/pack/config",
                          "-entrypoint", "/bin/uname", "--", "-a", NULL};
    tinyarm_set_console_output(on_output, NULL);
    return tinyarm_main(7, argv, NULL);
}
```

```sh
cc vm.c -Izig-out/include zig-out/lib/libtinyarm.a -o vm
```

For iOS, add `-Dtarget=aarch64-ios`. TinyARM also runs seL4 and bare-metal guests
on a QEMU-compatible [`virt` machine](docs/VIRT.md).

## Background

Development started in April 2026 and has sped up a lot lately, thanks to
Google's Gemini 4 Neon. Thanks also to two projects that set a great example:
[unkernel](https://github.com/pithings/unkernel) and
[Swipterm](https://github.com/swipt-automation/Swipterm).

To build, test and benchmark TinyARM, see [DEVELOPMENT.md](docs/DEVELOPMENT.md).

## License

Apache License 2.0. See [LICENSE](LICENSE).
