const std = @import("std");
const oma_build = @import("oma");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const requested_optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimize installed TinyARM tools");
    const release_optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast,
    });
    const optimize = requested_optimize orelse if (release_optimize == .Debug) .ReleaseFast else release_optimize;
    const test_optimize = b.option(std.builtin.OptimizeMode, "test-optimize", "Optimize Zig unit tests") orelse .Debug;
    const bench_optimize = b.option(std.builtin.OptimizeMode, "bench-optimize", "Optimize Zig microbenchmarks") orelse .ReleaseFast;
    const cpu_profile_enabled = b.option(bool, "cpu-profile", "Compile optional CPU instruction mix profiler") orelse false;
    const decode_cache_enabled = b.option(bool, "decode-cache", "Compile the AArch64 decoded basic-block cache") orelse true;
    const trace_fusion_enabled = b.option(bool, "trace-fusion", "Compile AArch64 decoded trace/superinstruction fusions") orelse true;
    const helper_trace_fusion_enabled = b.option(bool, "helper-trace-fusion", "Compile helper-style AArch64 decoded trace fusions") orelse false;
    const kernel_trace_fusion_enabled = b.option(bool, "kernel-trace-fusion", "Compile experimental exact kernel helper trace fusions") orelse false;
    const kernel_helper_fastpath_enabled = b.option(bool, "kernel-helper-fastpath", "Compile semantic fast path for the hot kernel preemption helper") orelse true;
    const page_fast_slots_enabled = b.option(bool, "page-fast-slots", "Compile experimental last-page read/write fast slots") orelse false;
    const runtime_profile_enabled = b.option(bool, "runtime-profile", "Compile optional runtime memory/device profiling counters") orelse false;
    const runtime_debug_trace_enabled = b.option(bool, "runtime-debug-trace", "Compile optional TinyARM runtime trace/debug hooks") orelse false;
    const cpu_profile_options = b.addOptions();
    cpu_profile_options.addOption(bool, "enabled", cpu_profile_enabled);
    cpu_profile_options.addOption(bool, "decode_cache_enabled", decode_cache_enabled);
    cpu_profile_options.addOption(bool, "trace_fusion_enabled", trace_fusion_enabled);
    cpu_profile_options.addOption(bool, "helper_trace_fusion_enabled", helper_trace_fusion_enabled);
    cpu_profile_options.addOption(bool, "kernel_trace_fusion_enabled", kernel_trace_fusion_enabled);
    cpu_profile_options.addOption(bool, "kernel_helper_fastpath_enabled", kernel_helper_fastpath_enabled);
    cpu_profile_options.addOption(bool, "page_fast_slots_enabled", page_fast_slots_enabled);
    cpu_profile_options.addOption(bool, "runtime_profile_enabled", runtime_profile_enabled);
    cpu_profile_options.addOption(bool, "runtime_debug_trace_enabled", runtime_debug_trace_enabled);
    const embedded_pack_module = createEmbeddedPackModule(b);
    const oma_dep = b.dependency("oma", .{
        .target = target,
        .optimize = optimize,
    });
    const target_supports_oma_simd = supportsOmaSimdTarget(target.result.cpu.arch);

    const tools = .{
        .{ "tinyarm", "src/tinyarm/main.zig" },
        .{ "splitimg-zig", "src/tools/splitimg.zig" },
        .{ "build_filelist-zig", "src/tools/build_filelist.zig" },
    };

    const target_is_wasi = target.result.os.tag == .wasi;
    inline for (tools) |tool| {
        if (!target_is_wasi or std.mem.eql(u8, tool[0], "tinyarm")) {
            const tool_uses_oma_simd = target_supports_oma_simd and std.mem.eql(u8, tool[0], "tinyarm");
            const root_module = if (tool_uses_oma_simd) b.createModule(.{
                .root_source_file = b.path(tool[1]),
                .target = target,
                .optimize = optimize,
                .link_libc = false,
                .imports = &.{
                    .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
                    .{ .name = "oma", .module = oma_dep.module("oma") },
                },
            }) else b.createModule(.{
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
            }
            const exe = b.addExecutable(.{
                .name = tool[0],
                .root_module = root_module,
            });
            if (tool_uses_oma_simd) {
                addAarch64SimdBypassKernels(b, oma_dep, exe);
            }
            b.installArtifact(exe);
        }
    }

    const wasi_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .cpu_model = .baseline,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
        .os_tag = .wasi,
    });
    const wasi_optimize = b.option(std.builtin.OptimizeMode, "wasm-optimize", "Optimize tinyarm WASI build") orelse .ReleaseFast;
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
    const wasi_tinyarm = b.addExecutable(.{
        .name = "tinyarm",
        .root_module = wasi_tinyarm_module,
    });
    wasi_tinyarm.rdynamic = true;
    const install_wasi_tinyarm = b.addInstallArtifact(wasi_tinyarm, .{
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
    const wasm_step = b.step("wasm", "Build tinyarm for wasm32-wasi and install the web wrapper");
    wasm_step.dependOn(&install_wasi_tinyarm.step);
    wasm_step.dependOn(&install_wasmtime_tinyarm.step);
    wasm_step.dependOn(&install_web_assets.step);
    const wasmtime_wasi_step = b.step("wasmtime-wasi", "Build tinyarm wasm32-wasi for Wasmtime");
    wasmtime_wasi_step.dependOn(&install_wasmtime_tinyarm.step);

    const guest_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const guest_probe_optimize = b.option(std.builtin.OptimizeMode, "guest-probe-optimize", "Optimize guest probe binaries") orelse .ReleaseSmall;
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

    const guest_benchmark_optimize = b.option(std.builtin.OptimizeMode, "guest-benchmark-optimize", "Optimize guest benchmark binaries") orelse .ReleaseFast;
    const guest_benchmarks = .{
        .{ "tinyarm-net-bench", "guest-benchmarks/net_bench.zig" },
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

    const tinyarm_tests_module = if (target_supports_oma_simd) b.createModule(.{
        .root_source_file = b.path("src/tinyarm/tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = false,
        .imports = &.{
            .{ .name = "cpu_profile_options", .module = cpu_profile_options.createModule() },
            .{ .name = "oma", .module = oma_dep.module("oma") },
        },
    }) else b.createModule(.{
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
    if (target_supports_oma_simd) {
        addAarch64SimdBypassKernels(b, oma_dep, tinyarm_tests);
    }
    tinyarm_tests.root_module.addImport("embedded_pack", embedded_pack_module);

    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&b.addRunArtifact(fs_utils_tests).step);
    test_step.dependOn(&b.addRunArtifact(tinyarm_tests).step);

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

    const acceptance_step = b.step("acceptance", "Run TinyARM AArch64 boot gates");
    acceptance_step.dependOn(&acceptance_aarch64.step);
    acceptance_step.dependOn(&acceptance_aarch64_userland_tools.step);
    acceptance_step.dependOn(&acceptance_aarch64_bun_host_binary.step);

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

fn supportsOmaSimdTarget(arch: std.Target.Cpu.Arch) bool {
    return switch (arch) {
        .x86_64, .aarch64 => true,
        else => false,
    };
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

fn addAarch64SimdBypassKernels(
    b: *std.Build,
    oma_dep: *std.Build.Dependency,
    compile: *std.Build.Step.Compile,
) void {
    const arch = compile.root_module.resolved_target.?.query.cpu_arch orelse @import("builtin").cpu.arch;
    oma_build.addMultiVersion(oma_dep, compile, .{
        .source = b.path("src/tinyarm/aarch64_simd_bypass_kernels.zig"),
        .levels = switch (arch) {
            .aarch64 => &.{.aarch64},
            else => null,
        },
    });
}
