ZIG ?= $(or $(wildcard .tools/zig-x86_64-linux-0.17.0/zig),$(wildcard /opt/zig-0.17.0/zig),zig)
ZIG_BUILD_FLAGS ?=
PREFIX ?= /usr/local
HOST ?= 127.0.0.1
PORT ?= 8000
LAYERS_OUTPUT_DIR ?= $(CURDIR)/zig-out/layers
WEB_OUT_DIR ?= $(CURDIR)/zig-out/web
PACK_AARCH64_DIR ?= $(LAYERS_OUTPUT_DIR)/aarch64/pack
MICROTERM_AARCH64_IMAGE ?= docker.direct/aarch64/alpine/microterm
DOCKER_BUILDX_NETWORK ?= host

.PHONY: all build tinyarm tools microterm-pack-aarch64 wasm wasmtime-wasi web web-serve wasm-serve test simd-bench guest-probes guest-benchmarks microterm-guest-probes acceptance acceptance-aarch64 acceptance-aarch64-wasmtime acceptance-aarch64-userland-tools acceptance-aarch64-bun-host-binary acceptance-aarch64-direct acceptance-aarch64-workspace acceptance-virt microterm-bench-tinyarm microterm-bench-tinyarm-bun microterm-bench-tinyarm-wasmtime microterm-bench-tinyarm-wasmtime-bun fmt install clean

all: build

tinyarm tools: build

build:
	$(ZIG) build $(ZIG_BUILD_FLAGS)

wasm:
	$(ZIG) build wasm $(ZIG_BUILD_FLAGS)

wasmtime-wasi:
	$(ZIG) build wasmtime-wasi $(ZIG_BUILD_FLAGS)

web:
	ZIG="$(ZIG)" \
	ZIG_BUILD_FLAGS="$(ZIG_BUILD_FLAGS)" \
	LAYERS_OUTPUT_DIR="$(LAYERS_OUTPUT_DIR)" \
	WEB_OUT_DIR="$(WEB_OUT_DIR)" \
	MICROTERM_AARCH64_IMAGE="$(MICROTERM_AARCH64_IMAGE)" \
	DOCKER_BUILDX_NETWORK="$(DOCKER_BUILDX_NETWORK)" \
	./scripts/build-web-demo.sh

web-serve: web
	cd "$(WEB_OUT_DIR)" && PYTHONDONTWRITEBYTECODE=1 python3 serve.py --host "$(HOST)" --port "$(PORT)" --pack "$(PACK_AARCH64_DIR)"

wasm-serve: web-serve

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
	$(ZIG) build acceptance -freference-trace

acceptance-aarch64:
	$(ZIG) build acceptance-aarch64 -freference-trace

acceptance-aarch64-wasmtime:
	$(ZIG) build acceptance-aarch64-wasmtime -freference-trace

acceptance-aarch64-userland-tools:
	$(ZIG) build acceptance-aarch64-userland-tools -freference-trace

acceptance-aarch64-bun-host-binary:
	$(ZIG) build acceptance-aarch64-bun-host-binary -freference-trace

acceptance-aarch64-direct:
	$(ZIG) build acceptance-aarch64-direct -freference-trace

acceptance-aarch64-workspace:
	$(ZIG) build acceptance-aarch64-workspace -freference-trace

acceptance-virt:
	$(ZIG) build acceptance-virt -freference-trace

microterm-bench-tinyarm:
	$(ZIG) build microterm-bench-tinyarm -freference-trace

microterm-bench-tinyarm-bun:
	$(ZIG) build microterm-bench-tinyarm-bun -freference-trace

microterm-bench-tinyarm-wasmtime:
	$(ZIG) build microterm-bench-tinyarm-wasmtime -freference-trace

microterm-bench-tinyarm-wasmtime-bun:
	$(ZIG) build microterm-bench-tinyarm-wasmtime-bun -freference-trace

fmt:
	$(ZIG) fmt --check build.zig src/tinyarm/*.zig src/tools/*.zig guest-probes/*.zig guest-benchmarks/*.zig

install:
	$(ZIG) build install --prefix "$(PREFIX)" $(ZIG_BUILD_FLAGS)

clean:
	rm -rf zig-out .zig-cache
