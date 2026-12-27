const std = @import("std");

pub fn build(b: *std.Build) void {
    var target_query = b.standardTargetOptionsQueryOnly(.{});
    // Default iOS device builds to Apple A15 (iPhone 13 / SE 3+, ARMv8.6-A + LSE)
    // instead of Zig's baseline apple_a7 unless -Dcpu is explicitly provided.
    if (target_query.cpu_arch == .aarch64 and
        target_query.os_tag == .ios and
        target_query.abi != .simulator and
        target_query.cpu_model == .determined_by_arch_os)
    {
        target_query.cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_a15 };
    }
    const target = b.resolveTargetQuery(target_query);
    const requested_optimize = b.option(std.lang.Optimize, "optimize", "Optimize installed TinyARM tools");
    const release_optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .fast,
    });
    const optimize = requested_optimize orelse if (release_optimize == .debug) .fast else release_optimize;
    // Threaded handlers are tiny; a frame record in each costs ~3-5%.
    const frame_pointers = b.option(bool, "frame-pointers", "Keep frame pointers in optimized tinyarm builds (whole call stacks in profilers)") orelse false;
    const omit_frame_pointer: ?bool = if (optimize == .debug or frame_pointers) null else true;
    const test_optimize = b.option(std.lang.Optimize, "test-optimize", "Optimize Zig unit tests") orelse .debug;
    const bench_optimize = b.option(std.lang.Optimize, "bench-optimize", "Optimize Zig microbenchmarks") orelse .fast;
    const cpu_profile_enabled = b.option(bool, "cpu-profile", "Compile optional CPU instruction mix profiler") orelse false;
    const decode_cache_enabled = b.option(bool, "decode-cache", "Compile the AArch64 decoded basic-block cache") orelse true;
    const trace_fusion_enabled = b.option(bool, "trace-fusion", "Compile AArch64 decoded trace/superinstruction fusions") orelse true;
    const threaded_dispatch_enabled = b.option(bool, "threaded-dispatch", "Run user-mode scalar blocks as threaded code (tail-calling handlers)") orelse true;
    const aot_profile_enabled = b.option(bool, "aot-profile", "Count block executions for choosing AOT blocks (TINYARM_AOT_PROFILE=path)") orelse false;
    const helper_trace_fusion_enabled = b.option(bool, "helper-trace-fusion", "Compile helper-style AArch64 decoded trace fusions") orelse false;
    const kernel_trace_fusion_enabled = b.option(bool, "kernel-trace-fusion", "Compile experimental exact kernel helper trace fusions") orelse false;
    const kernel_helper_fastpath_enabled = b.option(bool, "kernel-helper-fastpath", "Compile semantic fast path for the hot kernel preemption helper") orelse true;
    const page_fast_slots_enabled = b.option(bool, "page-fast-slots", "Compile experimental last-page read/write fast slots") orelse false;
    const runtime_profile_enabled = b.option(bool, "runtime-profile", "Compile optional runtime memory/device profiling counters") orelse false;
    const runtime_debug_trace_enabled = b.option(bool, "runtime-debug-trace", "Compile optional TinyARM runtime trace/debug hooks") orelse false;
    const arm64_fast_enabled = b.option(bool, "arm64-fast", "Compile native AArch64-on-AArch64 assembly fast engine") orelse (target.result.cpu.arch == .aarch64);
    const fast_stats_enabled = b.option(bool, "fast-stats", "Collect FastEngine resolve/cold/TLB profiling stats without disabling FastEngine") orelse false;
    // Optional native JIT (`Arm64Jit` on macOS/Linux aarch64, `X86Jit` on Linux/macOS x86_64):
    // enabled by default on desktop/server hosts, DISABLED by default on iOS (App Store builds link zero MAP_JIT symbols).
    const native_jit_default = (target.result.cpu.arch == .aarch64 or target.result.cpu.arch == .x86_64) and target.result.os.tag != .ios;
    const native_jit_enabled = b.option(bool, "jit", "Compile native host JIT engine (default: true on macOS/Linux aarch64 & x86_64, false on iOS)") orelse native_jit_default;
    const wasm_jit_opt = b.option(bool, "wasm-jit", "Compile browser WebAssembly JIT engine into web/tinyarm.wasm") orelse true;
    const jit_names = b.option(bool, "jit-names", "Name each region of the browser JIT after its guest address, for the browser's profiler") orelse false;
    const jit_hot_test = b.option(bool, "jit-hot-test", "Build every region of the browser JIT as one of a hot loop, with random places to enter it: for tests") orelse false;
    const use_arm64_fast = target.result.cpu.arch == .aarch64 and arm64_fast_enabled;
    const cpu_profile_options = b.addOptions();
    cpu_profile_options.addOption(bool, "enabled", cpu_profile_enabled);
    cpu_profile_options.addOption(bool, "decode_cache_enabled", decode_cache_enabled);
    cpu_profile_options.addOption(bool, "trace_fusion_enabled", trace_fusion_enabled);
    cpu_profile_options.addOption(bool, "threaded_dispatch_enabled", threaded_dispatch_enabled);
    cpu_profile_options.addOption(bool, "aot_profile_enabled", aot_profile_enabled);
    cpu_profile_options.addOption(bool, "helper_trace_fusion_enabled", helper_trace_fusion_enabled);
    cpu_profile_options.addOption(bool, "kernel_trace_fusion_enabled", kernel_trace_fusion_enabled);
    cpu_profile_options.addOption(bool, "kernel_helper_fastpath_enabled", kernel_helper_fastpath_enabled);
    cpu_profile_options.addOption(bool, "page_fast_slots_enabled", page_fast_slots_enabled);
    cpu_profile_options.addOption(bool, "runtime_profile_enabled", runtime_profile_enabled);
    cpu_profile_options.addOption(bool, "runtime_debug_trace_enabled", runtime_debug_trace_enabled);
    cpu_profile_options.addOption(bool, "arm64_fast_enabled", arm64_fast_enabled);
    cpu_profile_options.addOption(bool, "fast_stats_enabled", fast_stats_enabled);
    cpu_profile_options.addOption(bool, "native_jit_enabled", native_jit_enabled);
    cpu_profile_options.addOption(bool, "wasm_jit_enabled", false);
    cpu_profile_options.addOption(bool, "jit_names", false);
    cpu_profile_options.addOption(bool, "jit_hot_test", false);

    const web_cpu_profile_options = b.addOptions();
    web_cpu_profile_options.addOption(bool, "enabled", cpu_profile_enabled);
    web_cpu_profile_options.addOption(bool, "decode_cache_enabled", decode_cache_enabled);
    // Hardcoded Linux 6.x / musl trace-fusion micro-patterns are disabled on
    // WebAssembly so `DecodedBlock` uses the compact variable-length op arena
    // (65,536 blocks, 48-insn superblocks, 6 MiB less RAM per core) and avoids
    // running 15 pattern checks on every cold block fill.
    web_cpu_profile_options.addOption(bool, "trace_fusion_enabled", false);
    // Threaded dispatch tail-calls through __indirect_function_table on every
    // interpreted instruction, which bloats tinyarm.wasm (+50%) and slows down
    // wasm32 cold/non-JIT execution by 6-14% in V8/JSC compared to the tight
    // single-function decoded block loop (JIT still uses tail_call for chaining).
    web_cpu_profile_options.addOption(bool, "threaded_dispatch_enabled", false);
    web_cpu_profile_options.addOption(bool, "aot_profile_enabled", aot_profile_enabled);
    web_cpu_profile_options.addOption(bool, "helper_trace_fusion_enabled", false);
    web_cpu_profile_options.addOption(bool, "kernel_trace_fusion_enabled", false);
    web_cpu_profile_options.addOption(bool, "kernel_helper_fastpath_enabled", false);
    web_cpu_profile_options.addOption(bool, "page_fast_slots_enabled", page_fast_slots_enabled);
    web_cpu_profile_options.addOption(bool, "runtime_profile_enabled", runtime_profile_enabled);
    web_cpu_profile_options.addOption(bool, "runtime_debug_trace_enabled", runtime_debug_trace_enabled);
    web_cpu_profile_options.addOption(bool, "arm64_fast_enabled", false);
    web_cpu_profile_options.addOption(bool, "fast_stats_enabled", false);
    web_cpu_profile_options.addOption(bool, "native_jit_enabled", false);
    web_cpu_profile_options.addOption(bool, "wasm_jit_enabled", wasm_jit_opt);
    web_cpu_profile_options.addOption(bool, "jit_names", jit_names);
    web_cpu_profile_options.addOption(bool, "jit_hot_test", jit_hot_test);
    const embedded_pack_module = createEmbeddedPackModule(b);
    const aot_blocks_path = b.option([]const u8, "aot-blocks", "Zig file listing hot guest code regions to compile ahead of time (format: src/tinyarm/aot_blocks_none.zig)");
    const aot_blocks_module = if (aot_blocks_path) |path|
        b.createModule(.{ .root_source_file = .{ .cwd_relative = path } })
    else
        b.createModule(.{ .root_source_file = b.path("src/tinyarm/aot_blocks_none.zig") });
    // LLVM's time grows faster than linearly with module size; AOT regions
    // compile as separate objects, in parallel.
    const aot_shards = b.option(u32, "aot-shards", "Compile AOT regions as this many separate objects (default 8 with -Daot-blocks, 0 = in the main module)") orelse
        if (aot_blocks_path != null) @as(u32, 8) else 0;
    const aot_main_options = aotOptionsModule(b, aot_shards, -1);
    // Random AArch64 program generator shared by the differential tests and
    // the test build's AOT block list.
    const progen_module = b.createModule(.{ .root_source_file = b.path("src/tinyarm/aarch64_progen.zig") });

    const tools = .{
        .{ "tinyarm", "src/tinyarm/main.zig" },
        .{ "splitimg-zig", "src/tools/splitimg.zig" },
        .{ "build_filelist-zig", "src/tools/build_filelist.zig" },
        .{ "aot-regions", "src/tools/aot_regions.zig" },
    };

    const target_is_wasi = target.result.os.tag == .wasi;
    inline for (tools) |tool| {
        if (!target_is_wasi or std.mem.eql(u8, tool[0], "tinyarm")) {
            const root_module = b.createModule(.{
                .root_source_file = b.path(tool[1]),
                .target = target,
                .optimize = optimize,
                .link_libc = false,
                .imports = &.{
                    .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
                },
            });
            if (std.mem.eql(u8, tool[0], "tinyarm")) {
                root_module.addImport("embedded_pack", embedded_pack_module);
                root_module.addImport("aot_blocks", aot_blocks_module);
                root_module.addImport("aot_options", aot_main_options);
                root_module.omit_frame_pointer = omit_frame_pointer;
                if (use_arm64_fast) {
                    root_module.addIncludePath(b.path("src/tinyarm"));
                    root_module.addAssemblyFile(b.path("src/tinyarm/aarch64_fast.S"));
                }
                addAotShards(b, root_module, aot_shards, .{
                    .target = target,
                    .optimize = optimize,
                    .omit_frame_pointer = omit_frame_pointer,
                    .cpu_profile_options = cpu_profile_options,
                    .embedded_pack = embedded_pack_module,
                    .aot_blocks = aot_blocks_module,
                });
            }
            const exe = b.addExecutable(.{
                .name = tool[0],
                .root_module = root_module,
            });
            b.installArtifact(exe);
        }
    }

    // Static library with a C ABI (include/tinyarm.h) for embedding, e.g.
    // `zig build lib -Dtarget=aarch64-ios`. Same code path as the CLI.
    const lib_module = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/lib.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .link_libc = true,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
            .{ .name = "embedded_pack", .module = embedded_pack_module },
            .{ .name = "aot_blocks", .module = aot_blocks_module },
            .{ .name = "aot_options", .module = aot_main_options },
        },
    });
    if (use_arm64_fast) {
        lib_module.addIncludePath(b.path("src/tinyarm"));
        lib_module.addAssemblyFile(b.path("src/tinyarm/aarch64_fast.S"));
    }
    addAotShards(b, lib_module, aot_shards, .{
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .cpu_profile_options = cpu_profile_options,
        .embedded_pack = embedded_pack_module,
        .aot_blocks = aot_blocks_module,
    });
    const tinyarm_lib = b.addLibrary(.{
        .name = "tinyarm",
        .linkage = .static,
        .root_module = lib_module,
    });
    tinyarm_lib.bundle_compiler_rt = true;
    const lib_step = b.step("lib", "Build the embeddable tinyarm static library and C header");
    lib_step.dependOn(&b.addInstallArtifact(tinyarm_lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/tinyarm.h"), "tinyarm.h").step);

    const wasi_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .cpu_model = .baseline,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
        .os_tag = .wasi,
    });
    const web_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .cpu_model = .baseline,
        .cpu_features_add = std.Target.wasm.featureSet(&.{
            .atomics,
            .bulk_memory,
            .simd128,
            .tail_call,
            .nontrapping_fptoint,
            .sign_ext,
            .mutable_globals,
        }),
        .os_tag = .wasi,
    });
    const wasi_optimize = b.option(std.lang.Optimize, "wasm-optimize", "Optimize tinyarm WASI build") orelse .fast;
    const wasi_tinyarm_module = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/main.zig"),
        .target = wasi_target,
        .optimize = wasi_optimize,
        .link_libc = false,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
        },
    });
    wasi_tinyarm_module.addImport("embedded_pack", embedded_pack_module);
    wasi_tinyarm_module.addImport("aot_blocks", aot_blocks_module);
    wasi_tinyarm_module.addImport("aot_options", aotOptionsModule(b, 0, -1));
    const wasi_tinyarm = b.addExecutable(.{
        .name = "tinyarm",
        .root_module = wasi_tinyarm_module,
    });
    wasi_tinyarm.max_memory = 4096 * 1024 * 1024;
    wasi_tinyarm.rdynamic = true;

    const web_tinyarm_module = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/main.zig"),
        .target = web_target,
        .optimize = wasi_optimize,
        .single_threaded = false,
        .strip = wasi_optimize != .debug,
        .link_libc = false,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = web_cpu_profile_options.createModule() },
        },
    });
    web_tinyarm_module.addImport("embedded_pack", embedded_pack_module);
    web_tinyarm_module.addImport("aot_blocks", aot_blocks_module);
    web_tinyarm_module.addImport("aot_options", aotOptionsModule(b, 0, -1));
    const web_tinyarm = b.addExecutable(.{
        .name = "tinyarm",
        .root_module = web_tinyarm_module,
    });
    web_tinyarm.import_memory = true;
    web_tinyarm.shared_memory = true;
    web_tinyarm.stack_size = 2 * 1024 * 1024;
    web_tinyarm.initial_memory = 4 * 1024 * 1024;
    web_tinyarm.max_memory = 4096 * 1024 * 1024;
    web_tinyarm.export_table = true;
    web_tinyarm.growable_table = true;
    web_tinyarm.rdynamic = true;

    const install_web_tinyarm = b.addInstallArtifact(web_tinyarm, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    });
    const install_wasmtime_tinyarm = b.addInstallArtifact(wasi_tinyarm, .{
        .dest_dir = .{ .override = .{ .custom = "wasmtime" } },
    });
    const install_web_assets = b.addInstallDirectory(.{
        .source_dir = b.path("web"),
        .install_dir = .prefix,
        .install_subdir = "web",
    });
    const wasm_step = b.step("wasm", "Build tinyarm for wasm32-wasi (standalone + shared-memory web SMP) and install the web wrapper");
    wasm_step.dependOn(&install_web_tinyarm.step);
    wasm_step.dependOn(&install_wasmtime_tinyarm.step);
    wasm_step.dependOn(&install_web_assets.step);
    const web_step = b.step("web", "Build shared-memory web SMP/JIT tinyarm.wasm and install web assets");
    web_step.dependOn(&install_web_tinyarm.step);
    web_step.dependOn(&install_web_assets.step);
    const wasmtime_wasi_step = b.step("wasmtime-wasi", "Build tinyarm wasm32-wasi for Wasmtime / clever-wasm");
    wasmtime_wasi_step.dependOn(&install_wasmtime_tinyarm.step);

    const guest_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const guest_probe_optimize = b.option(std.lang.Optimize, "guest-probe-optimize", "Optimize guest probe binaries") orelse .small;
    const guest_probes = .{
        .{ "tinyarm-probe-smoke", "guest-probes/smoke.zig" },
        .{ "tinyarm-probe-9p", "guest-probes/ninep.zig" },
        .{ "tinyarm-probe-9p-errors", "guest-probes/ninep_errors.zig" },
        .{ "tinyarm-probe-9p-write", "guest-probes/ninep_write.zig" },
        .{ "tinyarm-probe-console", "guest-probes/console.zig" },
        .{ "tinyarm-probe-timer", "guest-probes/timer.zig" },
        .{ "tinyarm-probe-fd-arith", "guest-probes/fd_arith.zig" },
    };
    const guest_probes_step = b.step("guest-probes", "Build aarch64 Linux guest probe binaries");
    inline for (guest_probes) |probe| {
        const guest_probe = b.addExecutable(.{
            .name = probe[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(probe[1]),
                .target = guest_target,
                .optimize = guest_probe_optimize,
                .link_libc = false,
            }),
        });
        const install_guest_probe = b.addInstallArtifact(guest_probe, .{
            .dest_dir = .{ .override = .{ .custom = "guest-probes" } },
        });
        guest_probes_step.dependOn(&install_guest_probe.step);
    }

    const guest_benchmark_optimize = b.option(std.lang.Optimize, "guest-benchmark-optimize", "Optimize guest benchmark binaries") orelse .fast;
    const guest_benchmarks = .{
        .{ "tinyarm-net-bench", "guest-benchmarks/net_bench.zig" },
        .{ "tinyarm-dispatch-bench", "guest-benchmarks/dispatch_bench.zig" },
    };
    const guest_benchmarks_step = b.step("guest-benchmarks", "Build aarch64 Linux guest benchmark binaries");
    inline for (guest_benchmarks) |benchmark| {
        const guest_benchmark = b.addExecutable(.{
            .name = benchmark[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(benchmark[1]),
                .target = guest_target,
                .optimize = guest_benchmark_optimize,
                .link_libc = false,
            }),
        });
        const install_guest_benchmark = b.addInstallArtifact(guest_benchmark, .{
            .dest_dir = .{ .override = .{ .custom = "guest-benchmarks" } },
        });
        guest_benchmarks_step.dependOn(&install_guest_benchmark.step);
    }

    const fs_utils_tests = b.addTest(.{
        .name = "fs_utils_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/fs_utils.zig"),
            .target = target,
            .optimize = test_optimize,
            .link_libc = false,
            .imports = &.{
                .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
            },
        }),
    });

    const tinyarm_tests_module = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = false,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
        },
    });
    const tinyarm_tests = b.addTest(.{
        .name = "tinyarm_tests",
        .root_module = tinyarm_tests_module,
    });
    tinyarm_tests.root_module.addImport("embedded_pack", embedded_pack_module);
    tinyarm_tests.root_module.addImport("aarch64_progen", progen_module);
    // Tests compile the first differential-test programs as AOT blocks so the
    // AOT engine is checked against the interpreter on them.
    // They are compiled as separate shard objects, like release builds.
    const test_aot_shards = b.option(u32, "test-aot-shards", "AOT shard objects in the test build (default 2; 0 = in the test module)") orelse 2;
    const test_aot_blocks = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/aot_blocks_difftest.zig"),
        .imports = &.{.{ .name = "aarch64_progen", .module = progen_module }},
    });
    tinyarm_tests.root_module.addImport("aot_options", aotOptionsModule(b, test_aot_shards, -1));
    tinyarm_tests.root_module.addImport("aot_blocks", test_aot_blocks);
    if (use_arm64_fast) {
        tinyarm_tests.root_module.addIncludePath(b.path("src/tinyarm"));
        tinyarm_tests.root_module.addAssemblyFile(b.path("src/tinyarm/aarch64_fast.S"));
    }
    addAotShards(b, tinyarm_tests.root_module, test_aot_shards, .{
        .target = target,
        .optimize = test_optimize,
        .omit_frame_pointer = null,
        .cpu_profile_options = cpu_profile_options,
        .embedded_pack = embedded_pack_module,
        .aot_blocks = test_aot_blocks,
    });

    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&b.addRunArtifact(fs_utils_tests).step);
    test_step.dependOn(&b.addRunArtifact(tinyarm_tests).step);

    // Differential testing against hardware (tools/isa-diff): runs generated
    // instruction cases on the emulator and writes the resulting states.
    // With -Daot-blocks (e.g. tools/isa-diff/aot.py's streams), `--engine
    // aot` runs those regions as compiled code.
    const isa_diff_module = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/isa_diff_runner.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
            .{ .name = "aot_blocks", .module = aot_blocks_module },
            .{ .name = "aot_options", .module = aot_main_options },
        },
    });
    if (use_arm64_fast) {
        isa_diff_module.addIncludePath(b.path("src/tinyarm"));
        isa_diff_module.addAssemblyFile(b.path("src/tinyarm/aarch64_fast.S"));
    }
    addAotShards(b, isa_diff_module, aot_shards, .{
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .cpu_profile_options = cpu_profile_options,
        .embedded_pack = embedded_pack_module,
        .aot_blocks = aot_blocks_module,
    });
    const isa_diff_runner = b.addExecutable(.{
        .name = "isa-diff-runner",
        .root_module = isa_diff_module,
    });
    const isa_diff_step = b.step("isa-diff", "Build the isa-diff emulator runner (tools/isa-diff)");
    isa_diff_step.dependOn(&b.addInstallArtifact(isa_diff_runner, .{}).step);

    const web_isa_diff_module = b.createModule(.{
        .root_source_file = b.path("src/tinyarm/isa_diff_runner.zig"),
        .target = web_target,
        .optimize = wasi_optimize,
        .single_threaded = false,
        .strip = wasi_optimize != .debug,
        .link_libc = false,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = web_cpu_profile_options.createModule() },
            .{ .name = "aot_blocks", .module = aot_blocks_module },
            .{ .name = "aot_options", .module = aotOptionsModule(b, 0, -1) },
        },
    });
    const web_isa_diff = b.addExecutable(.{
        .name = "isa-diff-runner",
        .root_module = web_isa_diff_module,
    });
    web_isa_diff.import_memory = true;
    web_isa_diff.shared_memory = true;
    web_isa_diff.initial_memory = 64 * 1024 * 1024;
    web_isa_diff.max_memory = 4096 * 1024 * 1024;
    web_isa_diff.export_table = true;
    web_isa_diff.growable_table = true;
    web_isa_diff.rdynamic = true;
    const install_web_isa_diff = b.addInstallArtifact(web_isa_diff, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    });
    const isa_diff_web_step = b.step("isa-diff-web", "Build the browser WebAssembly SMP + WasmJit isa-diff runner");
    isa_diff_web_step.dependOn(&install_web_isa_diff.step);
    isa_diff_web_step.dependOn(&install_web_assets.step);

    const simd_helper_bench = b.addExecutable(.{
        .name = "simd-helper-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/simd_helper_bench.zig"),
            .target = target,
            .optimize = bench_optimize,
            .link_libc = false,
            .imports = &.{
                .{
                    .name = "tinyarm-simd",
                    .module = b.createModule(.{
                        .root_source_file = b.path("src/tinyarm/simd.zig"),
                        .target = target,
                        .optimize = bench_optimize,
                        .link_libc = false,
                    }),
                },
            },
        }),
    });
    const simd_helper_bench_run = b.addRunArtifact(simd_helper_bench);
    const simd_helper_bench_step = b.step("simd-bench", "Run host SIMD helper microbenchmark");
    simd_helper_bench_step.dependOn(&simd_helper_bench_run.step);

    const acceptance_aarch64 = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-tinyarm.sh" });
    acceptance_aarch64.step.dependOn(b.getInstallStep());
    const acceptance_aarch64_step = b.step("acceptance-aarch64", "Boot the AArch64 microterm pack with tinyarm");
    acceptance_aarch64_step.dependOn(&acceptance_aarch64.step);

    const acceptance_aarch64_snapshot = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-snapshot.sh" });
    acceptance_aarch64_snapshot.step.dependOn(b.getInstallStep());
    const acceptance_aarch64_snapshot_step = b.step("acceptance-aarch64-snapshot", "Save a machine snapshot and pass the boot gate from it");
    acceptance_aarch64_snapshot_step.dependOn(&acceptance_aarch64_snapshot.step);

    const acceptance_aarch64_wasmtime = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-tinyarm-wasmtime.sh" });
    acceptance_aarch64_wasmtime.step.dependOn(wasmtime_wasi_step);
    const acceptance_aarch64_wasmtime_step = b.step("acceptance-aarch64-wasmtime", "Boot the AArch64 microterm pack with tinyarm under Wasmtime");
    acceptance_aarch64_wasmtime_step.dependOn(&acceptance_aarch64_wasmtime.step);

    const acceptance_aarch64_userland_tools = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-userland-tools.sh" });
    acceptance_aarch64_userland_tools.step.dependOn(b.getInstallStep());
    const acceptance_aarch64_userland_tools_step = b.step("acceptance-aarch64-userland-tools", "Run npm and curl userland gates with tinyarm");
    acceptance_aarch64_userland_tools_step.dependOn(&acceptance_aarch64_userland_tools.step);

    const acceptance_aarch64_bun_host_binary = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-bun-host-binary.sh" });
    acceptance_aarch64_bun_host_binary.step.dependOn(b.getInstallStep());
    const acceptance_aarch64_bun_host_binary_step = b.step("acceptance-aarch64-bun-host-binary", "Run a host-mounted AArch64 Bun binary with tinyarm");
    acceptance_aarch64_bun_host_binary_step.dependOn(&acceptance_aarch64_bun_host_binary.step);

    const acceptance_aarch64_direct = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-direct.sh" });
    acceptance_aarch64_direct.step.dependOn(b.getInstallStep());
    const acceptance_aarch64_direct_step = b.step("acceptance-aarch64-direct", "Run the guest command without runc: pivot_root, user namespaces, ptys");
    acceptance_aarch64_direct_step.dependOn(&acceptance_aarch64_direct.step);

    const acceptance_aarch64_workspace = b.addSystemCommand(&.{ "bash", "acceptance/microterm-aarch64-workspace.sh" });
    acceptance_aarch64_workspace.step.dependOn(b.getInstallStep());
    const acceptance_aarch64_workspace_step = b.step("acceptance-aarch64-workspace", "Use a workspace share owned by uid 1000 as that user (mapped security model)");
    acceptance_aarch64_workspace_step.dependOn(&acceptance_aarch64_workspace.step);

    // Zig as an argument: setEnvironmentVariable would keep all of the environment
    // that the first `zig build` had, and with it a PATH without node.
    const acceptance_virt = b.addSystemCommand(&.{ "bash", "acceptance/virt-bare-metal.sh", b.graph.zig_exe });
    acceptance_virt.step.dependOn(b.getInstallStep());
    acceptance_virt.step.dependOn(lib_step);
    acceptance_virt.step.dependOn(web_step);
    const acceptance_virt_step = b.step("acceptance-virt", "Run a guest without an OS on the virt machine");
    acceptance_virt_step.dependOn(&acceptance_virt.step);

    const acceptance_step = b.step("acceptance", "Run TinyARM AArch64 boot gates");
    acceptance_step.dependOn(&acceptance_virt.step);
    acceptance_step.dependOn(&acceptance_aarch64.step);
    acceptance_step.dependOn(&acceptance_aarch64_snapshot.step);
    acceptance_step.dependOn(&acceptance_aarch64_userland_tools.step);
    acceptance_step.dependOn(&acceptance_aarch64_bun_host_binary.step);
    acceptance_step.dependOn(&acceptance_aarch64_direct.step);
    acceptance_step.dependOn(&acceptance_aarch64_workspace.step);

    const bench_tinyarm = b.addSystemCommand(&.{ "bash", "bench/microterm-bench-aarch64-tinyarm.sh" });
    bench_tinyarm.step.dependOn(b.getInstallStep());
    const bench_tinyarm_step = b.step("microterm-bench-tinyarm", "Run the microterm Node benchmark with tinyarm");
    bench_tinyarm_step.dependOn(&bench_tinyarm.step);

    const bench_tinyarm_bun = b.addSystemCommand(&.{ "bash", "bench/microterm-bench-aarch64-tinyarm-bun.sh" });
    bench_tinyarm_bun.step.dependOn(b.getInstallStep());
    const bench_tinyarm_bun_step = b.step("microterm-bench-tinyarm-bun", "Run the microterm Bun benchmark with tinyarm");
    bench_tinyarm_bun_step.dependOn(&bench_tinyarm_bun.step);

    const bench_tinyarm_wasmtime = b.addSystemCommand(&.{ "bash", "bench/microterm-bench-aarch64-tinyarm-wasmtime.sh" });
    bench_tinyarm_wasmtime.step.dependOn(wasmtime_wasi_step);
    const bench_tinyarm_wasmtime_step = b.step("microterm-bench-tinyarm-wasmtime", "Run the microterm Node benchmark with tinyarm under Wasmtime");
    bench_tinyarm_wasmtime_step.dependOn(&bench_tinyarm_wasmtime.step);

    const bench_tinyarm_wasmtime_bun = b.addSystemCommand(&.{ "bash", "bench/microterm-bench-aarch64-tinyarm-wasmtime-bun.sh" });
    bench_tinyarm_wasmtime_bun.step.dependOn(wasmtime_wasi_step);
    const bench_tinyarm_wasmtime_bun_step = b.step("microterm-bench-tinyarm-wasmtime-bun", "Run the microterm Bun benchmark with tinyarm under Wasmtime");
    bench_tinyarm_wasmtime_bun_step.dependOn(&bench_tinyarm_wasmtime_bun.step);

    const microterm_guest_probes = b.addSystemCommand(&.{ "bash", "guest-probes/microterm-probes-tinyarm.sh" });
    microterm_guest_probes.step.dependOn(b.getInstallStep());
    microterm_guest_probes.step.dependOn(guest_probes_step);
    const microterm_guest_probes_step = b.step("microterm-guest-probes", "Boot AArch64 microterm and run mounted guest probe binaries");
    microterm_guest_probes_step.dependOn(&microterm_guest_probes.step);
}

fn aotOptionsModule(b: *std.Build, shards: u32, shard: i32) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(usize, "shards", shards);
    options.addOption(i32, "shard", shard);
    return options.createModule();
}

const AotShardConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    omit_frame_pointer: ?bool,
    cpu_profile_options: *std.Build.Step.Options,
    embedded_pack: *std.Build.Module,
    aot_blocks: *std.Build.Module,
};

/// Adds the AOT shard objects (src/tinyarm/aot_shard.zig, one per shard) to
/// a module whose aot_options name `shards` shards.
fn addAotShards(b: *std.Build, module: *std.Build.Module, shards: u32, config: AotShardConfig) void {
    for (0..shards) |k| {
        const shard = b.addObject(.{
            .name = b.fmt("tinyarm-aot-{d}", .{k}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tinyarm/aot_shard.zig"),
                .target = config.target,
                .optimize = config.optimize,
                .omit_frame_pointer = config.omit_frame_pointer,
                .link_libc = module.link_libc,
                .imports = &.{
                    .{ .name = "cpu_profile_options", .module = config.cpu_profile_options.createModule() },
                    .{ .name = "embedded_pack", .module = config.embedded_pack },
                    .{ .name = "aot_blocks", .module = config.aot_blocks },
                    .{ .name = "aot_options", .module = aotOptionsModule(b, shards, @intCast(k)) },
                },
            }),
        });
        module.addObject(shard);
    }
}

fn createEmbeddedPackModule(b: *std.Build) *std.Build.Module {
    const pack_path = b.option([]const u8, "embedded-pack", "Embed a TinyARM pack directory into the tinyarm executable") orelse {
        return b.createModule(.{
            .root_source_file = b.path("src/tinyarm/embedded_pack_none.zig"),
        });
    };

    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ pack_path, "config" }) }, "pack/config");
    _ = wf.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ pack_path, "bzImage" }) }, "pack/bzImage");
    _ = wf.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ pack_path, "rootfs.bin" }) }, "pack/rootfs.bin");
    const root_source = wf.add("embedded_pack.zig",
        \\const std = @import("std");
        \\
        \\const config = @embedFile("pack/config");
        \\const bz_image = @embedFile("pack/bzImage");
        \\const rootfs = @embedFile("pack/rootfs.bin");
        \\
        \\pub fn file(path: []const u8) ?[]const u8 {
        \\    var p = path;
        \\    while (std.mem.startsWith(u8, p, "/")) p = p[1..];
        \\    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
        \\    if (std.mem.eql(u8, p, "pack/config")) return config;
        \\    if (std.mem.eql(u8, p, "pack/bzImage")) return bz_image;
        \\    if (std.mem.eql(u8, p, "pack/rootfs.bin")) return rootfs;
        \\    return null;
        \\}
        \\
    );
    return b.createModule(.{
        .root_source_file = root_source,
    });
}
