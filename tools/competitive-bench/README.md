# Same-device TinyARM / SwiptermKit benchmarks

This drives the same guest commands through `tinyarm-ios` and
`../SwiptermKit/BenchmarkHarness`, using VibeDuo's `WL name rc=N secs=S`
protocol. Runtime JIT is outside this comparison: the SwiptermKit harness sets
`isJITEnabled = false` and the parser rejects a run without `jitActive: false`.
TinyARM may still use its production build-time static AOT; label each app name
accordingly (for example `aot96` and `aot-off`).

## Prepare the shared inputs

Build SwiptermKit and its benchmark harness, import the VibeDuo inner
`oci/rootfs` plus the matching Alpine `linux-virt` package, then install the
TinyARM app and push the corresponding raw VibeDuo pack:

```sh
export DEVICE=<XlabDuo UDID>
tools/competitive-bench/prepare-device.sh .perf-lab/apps/current-96k.app
```

Recreate the SwiptermKit import inputs from VibeDuo's pack, then push/import
as described in `../SwiptermKit/BenchmarkHarness/README.md`:

```sh
tools/competitive-bench/prepare-root.sh
# Produces .perf-lab/swip-root/root.tar.zst and kernel.apk
```

`prepare-root.sh` also decompresses the pack for TinyARM when needed. It strips
`oci/rootfs/` while retaining uid/gid/modes, and resolves the Alpine
`linux-virt` package from the guest release's package index. Both sides run
managed/direct commands with no boot snapshot. `/tmp` is mounted
as a 512 MiB tmpfs for both, and wall timings inside `run.sh` exclude boot,
resource upload and guest preparation outside `t`. Use the same core count;
`SMP=1` is the default. `WORKLOADS` defaults to
`node-basic claude-offline codex-offline image`.

## Run interleaved

```sh
tools/competitive-bench/run.sh .perf-lab/compare-aot96 \
  aot96=.perf-lab/apps/current-96k.app swip \
  aot96=.perf-lab/apps/current-96k.app swip
SMP=6 tools/competitive-bench/run.sh .perf-lab/compare-aot96-smp6 \
  aot96=.perf-lab/apps/current-96k.app swip
```

The script captures every variant in order, so use A B A B over at least two
rounds for a first comparison and more rounds when timing variance is material.
Cooldown is opt-in with `COOL=1`; the default iterates quickly and records the
start/end thermal states instead of waiting for nominal. This is suitable for
the several-fold interpreter comparison, not for conclusions about small
thermal-sensitive deltas. `report.txt` prints medians by `WL` step, the number
of failures, and `B time vs A`: negative values mean B takes less time. Raw logs
and device/JIT/thermal metadata remain beside it.

## Out-of-sample validation

`WORKLOADS=out-of-sample` exercises work outside the production profiling set:
fixed-work hashes and AES round trips, Node zlib/HMAC, new image transforms,
shell traversal, exact SQLite arithmetic, and a local git commit. No agent
credentials or model/network calls are needed:

```sh
DEVICE=<udid> WORKLOADS=out-of-sample COOL=0 QOS=interactive \
  tools/competitive-bench/run.sh .perf-lab/oos \
  old=.perf-lab/apps/baseline-noaot.app swip \
  old=.perf-lab/apps/baseline-noaot.app swip
```

Every expected `WL` step must return `rc=0`; empty or failed samples are
rejected instead of contributing a fast median. Both harnesses receive the same
helper and fixture scripts. Set `REQUIRED_WL="name ..."` for custom label sets.
Keep per-step guest seconds separate from app boot and network/model latency;
SwiptermKit must explicitly record all three JIT fields as false.

## Profile unseen work without changing production regions

From the TinyARM checkout, collect an isolated profile and generate an
analysis-only region list. `AOT_PROFILE_DIR` and `AOT_OUTPUT` deliberately keep
these inputs and outputs outside VibeDuo's normal profile inputs and production
`native/tinyarm/aot/regions.zig`:

```sh
LAB="$PWD/.perf-lab/oos-profile"
WORKLOADS=out-of-sample AOT_PROFILE_DIR="$LAB/profiles" \
  AOT_OUTPUT="$LAB/regions-experiment.zig" \
  ../vibeduo/scripts/aot-profile.sh > "$LAB/run.log" 2>&1
python3 tools/competitive-bench/report.py --check "$LAB/run.log" \
  out-shell out-node out-image out-crypto out-sqlite out-git
python3 tools/competitive-bench/profile-coverage.py \
  "$LAB/profiles/out-of-sample.prof" \
  --regions ../vibeduo/native/tinyarm/aot/regions.zig \
  --top 12 --json "$LAB/coverage.json"
```

The coverage tool splits grouped AOT regions at their block entries and matches
exact exception levels and instruction words, rather than guest addresses. It
reports shares of executed instructions and distinct blocks, plus hot uncovered
blocks. Region files do not retain entries' user/general dispatch metadata, so
this is a candidate-pattern upper bound. Actual eligibility also requires
execution-class and surrounding-region matching. These are not measured AOT
hits or a prediction of wall-time speedup. Keep the generated experiment region list as a
discovery artifact; do not copy it over the production list merely because it
ranks these benchmark blocks highly.

The tool's focused unit tests are `tools/competitive-bench/test_profile_coverage.py`.
