# device-perf: measuring tinyarm on an iPhone

Scripts for the A/B method in `docs/PERFORMANCE.md`.

## Setup

- **Harness:** the tinyarm-ios checkout, `../tinyarm-ios`, or set `TINYARM_IOS`.
- **Guest pack:** pushed to the phone as `vd`: run `scripts/device.sh push-pack DIR vd` in tinyarm-ios, with `DIR` set to vibeduo's `vm/out/pack`. To add guest binaries such as `kinds`, run `scripts/device.sh push-file kinds workspace/kinds`; `Documents/workspace` is the guest's `/workspace`.
- **Device:** `DEVICE=<udid>`, from `xcrun devicectl list devices`.
- **Output:** results, apps and traces go to `.perf-lab/` (git-ignored), or set `TINYARM_PERF_LAB`.
- **Defaults** (`env.sh`): `PACK=vd`, `SMP=6`, `PARTS=vercel` (parts of `/workspace/jit/run.sh`).

## Typical round

```sh
export DEVICE=00008140-...
T=tools/device-perf
AOT=1 REGIONS=../vibeduo/native/tinyarm/aot/regions.zig $T/build-variant.sh base ../tinyarm-master-copy
AOT=1 REGIONS=../vibeduo/native/tinyarm/aot/regions.zig $T/build-variant.sh new .
$T/cc-ab.sh delivery base new base new        # CPU cycles + front-end stalls
AOT=0 $T/build-variant.sh base0 ...; ...       # always check without AOT too
```

## Scripts

| Script | What it does |
|---|---|
| `build-variant.sh NAME DIR` | Builds the harness app from a frozen copy of `DIR` into `$LAB/apps/NAME.app`, build only. Set `AOT=1`, and `REGIONS=FILE` to choose the regions. |
| `cc-ab.sh MODE NAME...` | Installs each app and records CPU Counters (`bottlenecks`, `delivery`, `discarded_sampling`, ...) over the suite, cooled first, then prints totals. Compare the `cycle` totals. Traces are deleted unless `KEEP_TRACES=1`. |
| `ccprof.py TRACE` | Counter totals for the tinyarm process from a CPU Counters trace. |
| `cc-base.json` | Recording options for `cc-ab.sh` (the counting mode is replaced). |
| `abab.sh ROUNDS NAME...` | Interleaved wall-time runs of the suite. Results go to `$LAB/res/NAME.tsv`; compare them with `ab-compare.py BASE.tsv OTHER.tsv...`. |
| `kinds-ab.sh ROUNDS NAME...` | Per-form microbenchmark on one core (`micro/gen-kinds.py`). |
| `tprof.py TRACE` | Summary of a Time Profiler trace: threads, leaf functions, tinyarm categories. |
| `handler-kinds.sh DWARF N...` | Executors inlined into threaded handler `N` (from DWARF). |
| `kind-effects.py [aarch64_cpu.zig]` | Per decoded kind, whether its executor reads the pc or changes the exit-check state. |
| `dis.sh WORD...` | Disassembles A64 words. |
| `micro/` | Guest microbenchmarks: `gen-kinds.py` writes `kinds.c` (one form repeated); `regbench.c` and `regcost.c` measure register-operand costs. Build with `zig cc -target aarch64-linux-musl -O2 -static`. |
| `aot-attribution/` | AOT code bytes per guest instruction form: `gen.py REGIONS OUT`, `build.sh TINYARM_DIR OUT`, `report.py OUT`. |

For superinstruction pair lists, see `tools/gen-superinsn-pairs.py`. The
vibeduo app e2e A/B lives in vibeduo, at `scripts/e2e-ab.sh`.
