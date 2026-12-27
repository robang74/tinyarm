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

## Saved Machines

People keep saved machines (snapshots) over an update of TinyARM. A version goes on with those
of earlier versions, or refuses them and the product boots the machine anew. What must not
happen is that it takes one and misreads it.

A file has an id at offset 8: a hash of `machine_format` and of how the saved structs are laid
out. `released_ids` in `src/tinyarm/snapshot.zig` has the ids of every format that a version
loads, for each kind of build. The web build tells them to the page (section
`tinyarm.snapshots`), the library through `tinyarm_snapshot_loads`.

**Raise `machine_format`** when a guest that goes on, or the file, can notice the change:

- a line of `src/tinyarm/guest-view.txt` is another one: ID registers, device tree, addresses,
  interrupts, virtio features, firmware calls, the order of the saved state;
- the state has more in it, or something else;
- a saved field means something else, or the code that saves or restores works differently;
- the build can save a state that earlier ones never wrote.

It costs nothing: the older formats stay in the list. A number is final as soon as a build with
it has run on another machine than yours. After that a change takes the next one.

**Which older formats stay** in `released_ids`:

| The change | Older formats |
| --- | --- |
| more in the state, engine features that the guest does not see, new states that can be saved | stay |
| an ID register changes, also if a feature is only added | stay if a machine from an older file keeps the values it had, otherwise all go |
| timer frequency, device addresses, interrupts, answers of the firmware, a feature is taken away | all go |
| a version has saved damaged machines | all go |

Only all of them can go, never one in the middle: a machine from a file of format 4 that was
saved again is a file of the newest format. Linux compares the ID registers whenever a core comes
on, and says "SANITY CHECK" when they are not what they were.

**How to change what is saved.** The build stops when the ids of the table are not those of the
code, and says which are new.

- A counter, a cache or a setting of the engine: into `DecodedCacheStorage`, which each core
  reaches as `cpu.decoded_cache`. It is not saved, and no id changes.
- A new register or other state of the guest: there too. Write it at the end of the state
  (`writeState`) from the new format on, and give it a value in files of older ones (`restore`
  knows the file's format).
- Another order or type of what is there: keep the old struct as a type that only the file uses,
  and copy it field by field at save and restore.
- For a new format, put a row at the top of `released_ids`. Each of these says one id:
  `zig build web`, `zig build lib -Djit=false`, `zig build lib -Dtarget=aarch64-linux`,
  `zig build lib -Dtarget=x86_64-linux`.
- To give formats up, delete their rows.

**`guest-view.txt`** is written by a unit test from the running code. When it differs, `make test`
fails, shows the first line, and puts the new text into `.zig-cache/guest-view.txt`. If the change
is meant, raise `machine_format`, run the tests again and copy that file over the old one.
`scripts/check-guest-view.sh` compares it with the commit where the branch began, and is red when it
has changed and the number has not. CI runs it. When master took the same number in the meantime,
merge and take the next one.

**`acceptance/resume/resume-from.txt`** says of every release whether its machines load here. Its line
belongs in the commit that gets the tag: the resume test below is red when the newest release has none.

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

Saved machines after an update. Earlier releases are built from their tags, once, and save a
machine in the middle of its work; this tree's engine resumes it: with the JIT, without it and, where
node is installed, the web build. CI does this for each pull request and, with `--release`, for a tag.
`--chain` is for a Mac, before a tag: there a resumed machine is saved as on an iPhone, as a clone of
its file with only the changed pages written, and Linux never does that. The script says at its top
what else it takes, and how to add the small Linux guest, which `acceptance/resume/linux/build-pack.sh`
makes:

```sh
acceptance/resume.sh
acceptance/resume.sh --release
acceptance/resume.sh --chain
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
