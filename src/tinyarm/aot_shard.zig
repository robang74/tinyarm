//! Root of an AOT shard object (see build.zig `-Daot-shards`): compiles one
//! shard of the regions in the aot_blocks module and exports its handler
//! table and the layout it was built against for the main module.
const cpu = @import("aarch64_cpu.zig");
const options = @import("aot_options");

const shard: usize = @intCast(options.shard);
const table = cpu.aotShardTable(shard);
const abi: u64 = cpu.aot_abi_hash;

comptime {
    @export(&table, .{ .name = cpu.aotShardSymbolName(shard) });
    @export(&abi, .{ .name = cpu.aotShardSymbolName(shard) ++ "_abi" });
}
