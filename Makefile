ZIG ?= $(or $(wildcard .tools/zig-x86_64-linux-0.16.0/zig),$(wildcard /opt/zig0.16.0/zig),zig)
ZIG_BUILD_FLAGS ?=
PREFIX ?= /usr/local
HOST ?= 127.0.0.1
PORT ?= 8000
BASELINE_TINYEMU_DIR ?= /home/xlab/dev/layers/tinyemu-zig
LAYERS_OUTPUT_DIR ?= $(CURDIR)/zig-out/layers
MICROTERM_RISCV64_IMAGE ?= docker.direct/riscv64/alpine/microterm
MICROTERM_AARCH64_IMAGE ?= docker.direct/aarch64/alpine/microterm

.PHONY: all build tinyarm tools microterm-pack-riscv64 microterm-pack-aarch64 wasm wasm-serve test simd-bench guest-probes guest-benchmarks microterm-guest-probes acceptance acceptance-aarch64 acceptance-aarch64-userland-tools acceptance-aarch64-bun-host-binary acceptance-riscv64-baseline microterm-bench-tinyarm microterm-bench-riscv64-baseline microterm-compare fmt install clean

all: build

tinyarm tools: build

build:
	$(ZIG) build $(ZIG_BUILD_FLAGS)

wasm:
	$(ZIG) build wasm $(ZIG_BUILD_FLAGS)

wasm-serve: wasm
	cd zig-out/web && PYTHONDONTWRITEBYTECODE=1 python3 serve.py --host "$(HOST)" --port "$(PORT)" --pack "$${PACK_DIR:-$(LAYERS_OUTPUT_DIR)/aarch64/pack}"

microterm-pack-riscv64:
	layers-converter/create-images.sh "$(MICROTERM_RISCV64_IMAGE)" "$(LAYERS_OUTPUT_DIR)/riscv64" riscv64

microterm-pack-aarch64:
	layers-converter/create-images.sh "$(MICROTERM_AARCH64_IMAGE)" "$(LAYERS_OUTPUT_DIR)/aarch64" aarch64

test:
	$(ZIG) build test -freference-trace

simd-bench:
	$(ZIG) build simd-bench

guest-probes:
	$(ZIG) build guest-probes

guest-benchmarks:
	$(ZIG) build guest-benchmarks

microterm-guest-probes:
	$(ZIG) build microterm-guest-probes -freference-trace

acceptance:
	BASELINE_TINYEMU_DIR="$(BASELINE_TINYEMU_DIR)" $(ZIG) build acceptance -freference-trace

acceptance-aarch64:
	$(ZIG) build acceptance-aarch64 -freference-trace

acceptance-aarch64-userland-tools:
	$(ZIG) build acceptance-aarch64-userland-tools -freference-trace

acceptance-aarch64-bun-host-binary:
	$(ZIG) build acceptance-aarch64-bun-host-binary -freference-trace

acceptance-riscv64-baseline:
	BASELINE_TINYEMU_DIR="$(BASELINE_TINYEMU_DIR)" $(ZIG) build acceptance-riscv64-baseline -freference-trace

microterm-bench-tinyarm:
	$(ZIG) build microterm-bench-tinyarm -freference-trace

microterm-bench-riscv64-baseline:
	BASELINE_TINYEMU_DIR="$(BASELINE_TINYEMU_DIR)" $(ZIG) build microterm-bench-riscv64-baseline -freference-trace

microterm-compare:
	BASELINE_TINYEMU_DIR="$(BASELINE_TINYEMU_DIR)" $(ZIG) build microterm-compare -freference-trace

fmt:
	$(ZIG) fmt --check build.zig src/temu/*.zig src/tools/*.zig guest-probes/*.zig guest-benchmarks/*.zig

install:
	$(ZIG) build install --prefix "$(PREFIX)" $(ZIG_BUILD_FLAGS)

clean:
	rm -rf zig-out .zig-cache
