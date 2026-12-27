const std = @import("std");

test {
    _ = @import("config.zig");
    _ = @import("boot.zig");
    _ = @import("devices.zig");
    _ = @import("embed.zig");
    _ = @import("fdt.zig");
    _ = @import("memory.zig");
    _ = @import("profile.zig");
    _ = @import("aarch64_cpu.zig");
    _ = @import("aarch64_fp.zig");
    _ = @import("aarch64_unallocated.zig");
    _ = @import("aarch64_difftest.zig");
    _ = @import("aarch64_golden.zig");
    _ = @import("info.zig");
    _ = @import("main.zig");
    _ = @import("network.zig");
    _ = @import("ninep.zig");
    _ = @import("simd.zig");
    _ = @import("soft_tlb.zig");
    _ = @import("virtio_queue.zig");
    _ = @import("virtio_runtime.zig");
    _ = @import("gicv3.zig");
    _ = @import("host_device.zig");
    _ = @import("smp.zig");
    _ = @import("snapshot.zig");
    _ = @import("guest_view.zig");
    _ = @import("hostwake.zig");
    _ = @import("host_clock.zig");
    _ = @import("virt.zig");
    _ = @import("machine_info.zig");
    _ = @import("wasm_jit/compiler.zig");
    _ = @import("wasm_jit/runtime.zig");
}
