const std = @import("std");
const builtin = @import("builtin");
const boot = @import("boot.zig");
const cpu_profile_options = @import("cpu_profile_options");
const devices = @import("devices.zig");
const memory = @import("memory.zig");
const profile = @import("profile.zig");
const simd_bypass = @import("aarch64_simd_bypass.zig");
const fp = @import("aarch64_fp.zig");
const unallocated = @import("aarch64_unallocated.zig");
const smp = @import("smp.zig");
const hostwake = @import("hostwake.zig");
const gicv3 = @import("gicv3.zig");
const fast_engine = @import("aarch64_fast.zig");

const flag_n: u32 = 1 << 31;
const flag_z: u32 = 1 << 30;
const flag_c: u32 = 1 << 29;
const flag_v: u32 = 1 << 28;
const hot_chunk_limit: u64 = 4096;
const sctlr_m: u64 = 1 << 0;
// EL0 access controls (Linux sets DZE, UCT and UCI and leaves UMA clear).
const sctlr_sa: u64 = 1 << 3;
const sctlr_sa0: u64 = 1 << 4;
const sctlr_uma: u64 = 1 << 9;
const sctlr_dze: u64 = 1 << 14;
const sctlr_uct: u64 = 1 << 15;
const sctlr_uci: u64 = 1 << 26;
const pte_valid: u64 = 1 << 0;
const pte_table: u64 = 1 << 1;
const pte_ap_unprivileged: u64 = 1 << 6;
const pte_ap_read_only: u64 = 1 << 7;
const pte_af: u64 = 1 << 10;
const pte_uxn: u64 = 1 << 54;
const pte_pxn: u64 = 1 << 53;
const pte_addr_mask: u64 = 0x0000_ffff_ffff_f000;
const min_page_size: u64 = 4096;
const min_page_mask: u64 = min_page_size - 1;
const page_shift: u6 = 12;
const tlb_size = 256;
const tlb_invalid_tag = std.math.maxInt(u64);
const page_cache_size = 1024;
const page_fast_slots = if (cpu_profile_options.page_fast_slots_enabled) 2 else 0;
const decoded_block_cache_sets = if (cpu_profile_options.decode_cache_enabled) 16384 else 1;
const decoded_block_cache_ways = 2;
const decoded_block_cache_size = decoded_block_cache_sets * decoded_block_cache_ways;
const decoded_code_write_slots = if (cpu_profile_options.decode_cache_enabled) 65536 else 1;

inline fn codeWriteSlot(paddr: u64) usize {
    return @intCast((paddr >> page_shift) & (decoded_code_write_slots - 1));
}
const decoded_vpage_bits: usize = if (cpu_profile_options.decode_cache_enabled) 1 << 20 else 64;
const decoded_block_max_insns = if (cpu_profile_options.decode_cache_enabled) 16 else 1;
/// Physical pages tracked for "holds decoded code": everything below
/// ram_base plus up to 16 GiB of RAM, one bit per page (~0.6 MiB).
const decoded_code_page_limit: u64 = if (cpu_profile_options.decode_cache_enabled) (boot.ram_base_addr + (16 << 30)) >> page_shift else 64;
const hot_kernel_preempt_helper_pc: u64 = 0xffff_ffc0_085b_f45c;
const hot_kernel_preempt_helper_percpu_base: u64 = 0xffff_ffc0_0871_4008;
const hot_kernel_preempt_helper_ret_pc: u64 = hot_kernel_preempt_helper_pc + 0x100;
const hot_kernel_preempt_helper_steps: u64 = 22;
const hot_kernel_preempt_wrapper_two_arg_pc: u64 = 0xffff_ffc0_085b_f568;
const hot_kernel_preempt_wrapper_two_arg_ret_pc: u64 = 0xffff_ffc0_085b_f590;
const hot_kernel_preempt_wrapper_two_arg_steps: u64 = 33;
const hot_kernel_preempt_wrapper_one_arg_pc: u64 = 0xffff_ffc0_085b_f594;
const hot_kernel_preempt_wrapper_one_arg_ret_pc: u64 = 0xffff_ffc0_085b_f5b8;
const hot_kernel_preempt_wrapper_one_arg_steps: u64 = 32;
const hot_kernel_preempt_helper_insns = [_]u32{
    0xd503_233f, 0xa9bc_7bfd, 0xb000_0aa3, 0x9100_03fd, 0xa901_53f3,
    0x9100_2063, 0xa902_5bf5, 0xaa00_03f5, 0xaa01_03f6, 0xf900_1bf7,
    0xd538_d080, 0xb860_6877, 0xd538_4100, 0xb940_0801, 0x3500_0581,
};
const hot_kernel_preempt_wrapper_two_arg_insns = [_]u32{
    0xd503_233f, 0xa9bf_7bfd, 0xd000_0481, 0x9100_03fd,
    0x9110_b821, 0xd000_0480, 0x9123_fc00, 0x97ff_ffb6,
};
const hot_kernel_preempt_wrapper_one_arg_insns = [_]u32{
    0xd503_233f, 0xa9bf_7bfd, 0xaa00_03e1, 0x9100_03fd,
    0xb000_0540, 0x9112_5400, 0x97ff_ffac,
};
const esr_ec_unknown: u64 = 0x00;
const esr_ec_fp_asimd: u64 = 0x07;
const esr_il: u64 = 1 << 25;
const fpcr_writable: u64 = 0x07c0_0000;
/// The exclusives reservation granule, 2^ERG words with CTR_EL0.ERG = 4.
const exclusive_granule_shift: u6 = 6;
const fpsr_writable: u64 = 0x0800_009f;
const esr_ec_svc64: u64 = 0x15;
const esr_ec_sys64: u64 = 0x18;
const esr_ec_sp_alignment: u64 = 0x26;
const esr_ec_pc_alignment: u64 = 0x22;
const esr_ec_iabort_current_el: u64 = 0x21;
const esr_ec_iabort_lower_el: u64 = 0x20;
const esr_ec_dabort_current_el: u64 = 0x25;
const esr_ec_dabort_lower_el: u64 = 0x24;
const esr_ec_brk64: u64 = 0x3c;
pub const debug_user_trace_len: usize = 16;
pub const debug_lower_trace_len: usize = 8;
const gic_default_irq_priority: u8 = 0xa0;
const gic_intid_phys_timer: u32 = 16 + 14;
const gic_intid_virt_timer: u32 = 16 + 11;
const sys_currentel: u16 = 0xc212;
const sys_midr_el1: u16 = 0xc000;
const sys_mpidr_el1: u16 = 0xc005;
const sys_id_aa64pfr0_el1: u16 = 0xc020;
const sys_id_aa64pfr1_el1: u16 = 0xc021;
const sys_id_aa64dfr0_el1: u16 = 0xc028;
const sys_id_aa64isar0_el1: u16 = 0xc030;
const sys_id_aa64isar1_el1: u16 = 0xc031;
const sys_id_aa64isar2_el1: u16 = 0xc032;
const sys_id_aa64mmfr0_el1: u16 = 0xc038;
const sys_id_aa64mmfr1_el1: u16 = 0xc039;
const sys_id_aa64mmfr2_el1: u16 = 0xc03a;
const sys_spsr_el1: u16 = 0xc200;
const sys_elr_el1: u16 = 0xc201;
const sys_sp_el0: u16 = 0xc208;
const sys_sctlr_el1: u16 = 0xc080;
const sys_ttbr0_el1: u16 = 0xc100;
const sys_ttbr1_el1: u16 = 0xc101;
const sys_tcr_el1: u16 = 0xc102;
const sys_esr_el1: u16 = 0xc290;
const sys_far_el1: u16 = 0xc300;
const sys_par_el1: u16 = 0xc3a0;
const sys_mair_el1: u16 = 0xc288;
const sys_vbar_el1: u16 = 0xc600;
const sys_contextidr_el1: u16 = 0xc681;
const sys_tpidr_el1: u16 = 0xc684;
const sys_cpacr_el1: u16 = 0xc082;
const sys_csselr_el1: u16 = 0xd000;
const sys_ctr_el0: u16 = 0xd801;
const sys_dczid_el0: u16 = 0xd807;
const sys_nzcv: u16 = 0xda10;
const sys_daif: u16 = 0xda11;
const sys_dit: u16 = 0xda15;
const pstate_dit_bit: u64 = 1 << 24;
const sys_icc_pmr_el1: u16 = 0xc230;
// GICv3 CPU interface (multi-core machines).
const sys_icc_iar1_el1: u16 = 0xc660;
const sys_icc_eoir1_el1: u16 = 0xc661;
const sys_icc_hppir1_el1: u16 = 0xc662;
const sys_icc_bpr1_el1: u16 = 0xc663;
const sys_icc_ctlr_el1: u16 = 0xc664;
const sys_icc_sre_el1: u16 = 0xc665;
const sys_icc_igrpen1_el1: u16 = 0xc667;
const sys_icc_dir_el1: u16 = 0xc659;
const sys_icc_rpr_el1: u16 = 0xc65b;
const sys_icc_sgi1r_el1: u16 = 0xc65d;
const sys_fpcr: u16 = 0xda20;
const sys_fpsr: u16 = 0xda21;
const sys_tpidr_el0: u16 = 0xde82;
const sys_tpidrro_el0: u16 = 0xde83;
const sys_cntfrq_el0: u16 = 0xdf00;
const sys_cntpct_el0: u16 = 0xdf01;
const sys_cntvct_el0: u16 = 0xdf02;
const sys_cntp_tval_el0: u16 = 0xdf10;
const sys_cntp_ctl_el0: u16 = 0xdf11;
const sys_cntp_cval_el0: u16 = 0xdf12;
const sys_cntv_tval_el0: u16 = 0xdf18;
const sys_cntv_ctl_el0: u16 = 0xdf19;
const sys_cntv_cval_el0: u16 = 0xdf1a;

fn hostSleepNanos(ns: u64) void {
    if (ns == 0) return;
    if (builtin.target.os.tag == .linux) {
        const sec = ns / std.time.ns_per_s;
        const nsec = ns % std.time.ns_per_s;
        var req: std.os.linux.timespec = .{
            .sec = @intCast(sec),
            .nsec = @intCast(nsec),
        };
        _ = std.os.linux.nanosleep(&req, null);
    } else if (comptime builtin.target.os.tag.isDarwin()) {
        var req: std.c.timespec = .{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
        _ = std.c.nanosleep(&req, null);
    } else if (builtin.target.os.tag == .wasi) {
        const wasi = std.os.wasi;
        var subscription: wasi.subscription_t = .{
            .userdata = 0,
            .u = .{
                .tag = .CLOCK,
                .u = .{
                    .clock = .{
                        .id = .MONOTONIC,
                        .timeout = ns,
                        .precision = 0,
                        .flags = 0,
                    },
                },
            },
        };
        var event: wasi.event_t = undefined;
        var nevents: usize = 0;
        _ = wasi.poll_oneoff(&subscription, &event, 1, &nevents);
    }
}

/// Longest WFI sleep before the run loop polls its devices again, for hooks
/// without an idle_wait (event-driven waits take hostwake.max_idle_ns).
/// Darwin hosts used to busy-poll (hostSleepNanos had no Darwin sleep), so
/// they keep latency close to that with 1 ms.
const wfi_poll_sleep_max_ns = if (builtin.target.os.tag.isDarwin()) std.time.ns_per_ms else 10 * std.time.ns_per_ms;

const FloatToIntRound = enum {
    nearest_even,
    nearest_away,
    minus,
    plus,
    zero,
};

const TlbEntry = struct {
    tag: u64 = tlb_invalid_tag,
    paddr_base: u64 = 0,
    mask: u64 = 0,
    el: u2 = 0,
};

const PageCacheEntry = struct {
    tag: u64 = tlb_invalid_tag,
    paddr_base: u64 = 0,
    page_ptr: [*]u8 = undefined,
    epoch: u64 = 0,
};

const PageCacheSlot = struct {
    read: PageCacheEntry = .{},
    write: PageCacheEntry = .{},
};

/// A decoded kind's name, for profile reports.
pub fn decodedKindName(kind: u8) []const u8 {
    if (kind >= std.enums.values(DecodedKind).len) return "unknown";
    return @tagName(@as(DecodedKind, @enumFromInt(kind)));
}

const DecodedKind = enum(u32) {
    generic,
    nop,
    adr,
    add_sub_immediate,
    move_wide,
    logical_immediate,
    bitfield_immediate,
    extract_register,
    logical_shifted_register,
    add_sub_extended_register,
    add_sub_shifted_register,
    data_processing_register,
    load_store_unsigned,
    str_u8_unsigned,
    str_u16_unsigned,
    str_u32_unsigned,
    str_u64_unsigned,
    ldr_u8_unsigned,
    ldr_u16_unsigned,
    ldr_u32_unsigned,
    ldr_u64_unsigned,
    load_store_indexed,
    load_store_register_offset,
    str_u8_register_offset,
    str_u16_register_offset,
    str_u32_register_offset,
    str_u64_register_offset,
    ldr_u8_register_offset,
    ldr_u16_register_offset,
    ldr_u32_register_offset,
    ldr_u64_register_offset,
    load_store_pair,
    stp_u32,
    stp_u64,
    ldp_u32,
    ldp_u64,
    load_literal,
    load_store_exclusive,
    atomic_memory,
    branch_unconditional,
    branch_conditional,
    branch_compare,
    branch_test,
    branch_register,
    branch_link_register,
    branch_return,
    wfi,
    clear_exclusive_monitor,
    barrier,
    psci_call,
    supervisor_call,
    breakpoint,
    sysreg_read,
    sysreg_read_sp_el0,
    sysreg_read_tpidr_el1,
    sysreg_write,
    system_instruction,
    vector_multiple_structure,
    vector_single_structure,
    vector_ld1_1,
    vector_ld1_2,
    vector_ld4r,
    vector_ld1r,
    vector_ld4r_post,
    vector_ld1_1_post,
    vector_ld1_2_post,
    vector_load_store_unsigned,
    vector_load_store_unscaled,
    vector_load_store_register_offset,
    vector_load_store_pair,
    vector_and,
    vector_bic,
    vector_orr,
    vector_orn,
    vector_eor,
    vector_bit,
    vector_bsl,
    vector_bif,
    add_imm64,
    sub_imm64,
    and_imm64,
    orr_imm64,
    eor_imm64,
    ands_imm64,
    branch_conditional_eq,
    branch_conditional_ne,
    branch_conditional_hs,
    branch_conditional_lo,
    branch_conditional_hi,
    branch_conditional_ls,
    mov_reg32,
    mov_reg64,
    cmp_shifted32,
    cmp_shifted64,
    branch_compare_zero32,
    branch_compare_nonzero32,
    branch_compare_zero64,
    branch_compare_nonzero64,
    lsl_imm64,
    lsr_imm64,
    asr_imm64,
    sxtb32,
    ldr_u64_indexed,
    str_u64_indexed,
    ldr_u8_indexed,
    ldrsw_indexed,
    add_reg64,
    sub_reg64,
    adds_reg64,
    add_lsl_reg32,
    /// Vector forms with their own executors, picked at decode time instead
    /// of by the full decoder's long chain of encoding tests.
    vector_add,
    vector_sub,
    vector_sshl,
    vector_ushl,
    vector_cmgt,
    vector_cmge,
    vector_cmhi,
    vector_cmhs,
    vector_cmeq,
    vector_dup_general,
    /// Executed like `generic` (by the full decoder), from an encoding class
    /// that never changes the pc or the exception level: data processing,
    /// FP/SIMD and loads/stores. Unlike `generic` it does not end its block.
    generic_inline,
    /// FP/SIMD data processing (op0 0b0111 or 0b1111) without a kind of its
    /// own: executeFpSimd, which skips the full decoder's validity check
    /// (done once, when the block was decoded) and the checks for the other
    /// encoding classes. Stays in its block, like generic_inline.
    fp_simd,
    // Compile-time specialized forms of hot generic kinds (decodeInsnPayload
    // picks them; the generic kinds keep the rest).
    /// ADD/SUB (immediate) by width and flags: CMP/CMN (Rd = ZR), ADDS/SUBS,
    /// and 32-bit ADD/SUB. op0 = immediate (shifted), op1: rd, rn.
    cmp_imm64,
    cmp_imm32,
    cmn_imm64,
    cmn_imm32,
    subs_imm64,
    subs_imm32,
    adds_imm64,
    adds_imm32,
    add_imm32,
    sub_imm32,
    /// UBFM/SBFM other than the dedicated shifts, as (x << a) >> b, then << c
    /// (arithmetic >> for SBFM). op0: a | b << 8 | c << 16 | width64 << 24.
    ubfm_shift,
    sbfm_shift,
    /// AND/ORR/EOR/ANDS (shifted register), LSL only, no inversion.
    /// op0 = shift amount; op1: rd, rn, rm.
    and_lsl64,
    orr_lsl64,
    eor_lsl64,
    ands_lsl64,
    and_lsl32,
    orr_lsl32,
    eor_lsl32,
    ands_lsl32,
    /// MOVZ/MOVN: op0 = the value written. op1: rd.
    mov_const,
    /// MOVK: op0 = imm16 << shift; op1: rd, shift << 5, width64 << 11.
    movk,
    /// ADD/SUB (shifted register, LSL, no flags): op0 = amount; op1: rd, rn, rm.
    add_lsl64,
    sub_lsl64,
    sub_lsl32,
    /// SUBS (shifted register, no shift) with Rd other than ZR.
    subs_reg64,
    /// ADD/SUB (extended register, 64-bit, no flags; Rd, Rn may be SP):
    /// op0 = amount; op1: rd, rn, rm, option << 15.
    add_ext64,
    sub_ext64,
    /// CSEL/CSINC/CSINV/CSNEG, MADD/MSUB, LSLV/LSRV/ASRV/RORV: the
    /// data_processing_register forms with decoded operands (same op1).
    cond_select,
    mul_add,
    shift_var,
    /// AND/ORR/EOR/ANDS (immediate), 32-bit: op0 = the decoded mask.
    and_imm32,
    orr_imm32,
    eor_imm32,
    ands_imm32,
};

const decoded_operand_mask: u32 = 0x00ff_ffff;

const DecodedInsn = struct {
    op0: u64 = 0,
    insn: u32 = 0,
    op1: u32 = @as(u32, @backingInt(DecodedKind.generic)) << 24,

    inline fn kind(self: DecodedInsn) DecodedKind {
        return @fromBackingInt(@intCast(self.op1 >> 24));
    }

    inline fn operand(self: DecodedInsn) u32 {
        return self.op1 & decoded_operand_mask;
    }
};

const DecodedTraceKind = enum(u8) {
    none,
    load_return_3,
    logical_load_return_7,
    user_adr_loads_cmp_7,
    user_stack_check_12,
    user_epilogue_4,
    user_exclusive_cmp_4,
    user_adr_ldrb_cmp_3,
    user_ldp_byte_loop_7,
    user_exclusive_branch_2,
    user_add_cmp_2,
    user_byte_compare_5,
    user_two_ldrb_cmp_4,
    user_byte_compare_loop_6,
    user_pair_store_loop_6,
    user_u32_decimal_loop_12,
    kernel_prologue_15,
    store_branch_7,
    store_branch_8,
};

const DecodedExecKind = enum(u8) {
    general,
    user_scalar,
};

/// How runDecodedBlockOnceHot executes a block, decided once when the block
/// is filled instead of re-checked every time it runs.
const DecodedBlockDispatch = enum(u8) {
    empty,
    kernel_preempt_helper,
    kernel_preempt_wrapper_one_arg,
    kernel_preempt_wrapper_two_arg,
    trace,
    user_scalar,
    general,
};

const LogicalImm64Op = enum {
    @"and",
    orr,
    eor,
    ands,
};

const DecodedBlock = struct {
    tag: u64 = tlb_invalid_tag,
    cache_epoch: u64 = 0,
    decoded_epoch: u64 = 0,
    /// Cpu.block_validity when the block was filled or last revalidated.
    validity: u64 = 0,
    current_el: u2 = 0,
    len: u8 = 0,
    trace_kind: DecodedTraceKind = .none,
    exec_kind: DecodedExecKind = .general,
    dispatch: DecodedBlockDispatch = .empty,
    /// True when handlers[0] points to an AOT-compiled block/region.
    is_aot: bool = false,
    /// True when an EL0 block contains FP/SIMD instructions preferred for hardware FastEngine.
    is_hw_simd: bool = false,
    /// Successor hints (see BlockLinks).
    links: BlockLinks = .{},
    /// AotProfile slot when profiling (-Daot-profile).
    profile_slot: u32 = 0,
    /// Physical address the block was decoded from (see revalidateDecodedBlock).
    paddr: u64 = 0,
    insns: [decoded_block_max_insns]DecodedInsn = @splat(.{}),
    /// Threaded code for user-scalar blocks: one handler per instruction plus
    /// a block-end handler at index `len`. Unset for other dispatch kinds.
    handlers: [if (threaded_dispatch) decoded_block_max_insns + 1 else 0]ThreadedHandler = undefined,
};

const threaded_dispatch = cpu_profile_options.threaded_dispatch_enabled and
    cpu_profile_options.decode_cache_enabled and
    !cpu_profile_options.enabled and
    !cpu_profile_options.runtime_debug_trace_enabled and
    targetHasGuaranteedTailCalls();

/// Threaded code needs guaranteed tail calls; WebAssembly only has them with
/// the tail_call feature (the default wasm build keeps the interpreter loop).
fn targetHasGuaranteedTailCalls() bool {
    const target = builtin.target;
    if (target.cpu.arch.isWasm()) return std.Target.wasm.featureSetHas(target.cpu.features, .tail_call);
    return true;
}

/// Result of running a threaded block: how far it got and why it stopped.
/// Returned in a register, like the run state handlers pass each other
/// (`left`), so moving between blocks touches no Cpu fields.
const ThreadedExit = packed struct(u64) {
    /// .done: instructions completed. .fault: index of the faulting one.
    index: u8,
    status: Status,
    _pad: u16 = 0,
    /// Step budget left when the block that `index` counts in started.
    left: u32,

    /// fault: the fault is at index `index` of cpu.threaded_block.
    /// fault_at: at cpu.threaded_fault_pc (AOT regions), after `index`
    /// instructions of the current region block.
    const Status = enum(u8) { done, fault, fault_at };
};

/// `left`: the step budget left when `block` started; a successor only runs
/// if it fits. On a .done exit a handler stores the links of the block it was
/// in (cpu.threaded_links, for the run loop to link from); on .fault it
/// stores the block itself (cpu.threaded_block). The run loop reads
/// threaded_links only after .done.
const ThreadedHandler = *const fn (cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit;

/// Handlers tail-call one another and return to the dispatch loop only at the
/// end of a chain: preserve_none keeps them from saving and restoring the
/// callee-saved registers in every prologue and exit (AOT region code exits
/// in many places), and passes the arguments in registers that survive the
/// calls a handler makes.
const handler_cc: std.builtin.CallingConvention = if (builtin.cpu.arch == .aarch64) .{ .aarch64_preserve_none = .{} } else .auto;

/// One handler per DecodedKind, indexed by its backing integer. Each is the
/// user-scalar executor specialized for that kind, ending in a tail call to
/// the next instruction's handler.
const threaded_handler_table = blk: {
    @setEvalBranchQuota(100_000);
    const kinds = std.enums.values(DecodedKind);
    var table: [kinds.len]ThreadedHandler = undefined;
    for (kinds) |kind| table[@backingInt(kind)] = threadedHandlerFor(kind);
    break :blk table;
};

/// The .full variants of the user-scalar handlers (see threadedUserHandler).
/// A var, read with a volatile load, so neither Zig nor LLVM resolves (and
/// then inlines) the handler at the call site.
var threaded_full_handler_table = blk: {
    @setEvalBranchQuota(100_000);
    const kinds = std.enums.values(DecodedKind);
    var table: [kinds.len]ThreadedHandler = undefined;
    for (kinds) |kind| table[@backingInt(kind)] = if (Cpu.decodedKindIsUserScalarHot(kind)) threadedUserHandler(kind, .full) else &threadedUnreachable;
    break :blk table;
};

fn threadedHandlerFor(comptime kind: DecodedKind) ThreadedHandler {
    if (!Cpu.decodedKindIsUserScalarHot(kind)) return &threadedUnreachable;
    return threadedUserHandler(kind, .fast);
}

/// `path` .fast: memory accesses that miss the page caches (or cross a page)
/// hand over to the .full handler, which re-runs the instruction. The common
/// path then makes no calls, so it needs no stack frame or register spills.
fn threadedUserHandler(comptime kind: DecodedKind, comptime path: Cpu.MemPath) ThreadedHandler {
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
            const decoded = block.insns[index];
            const pc_before = block.tag +% @as(u64, index) * 4;
            const terminates = comptime Cpu.decodedKindTerminates(kind);
            // Branches read the fall-through pc (BL) or overwrite it.
            if (terminates) cpu.pc = pc_before +% 4;
            const may_invalidate = cpu.executeDecodedUserScalar(path, mem, kind, decoded, pc_before) catch |err| {
                if (comptime path == .fast) {
                    if (err == error.ThreadedSlowPath) {
                        // A direct call would be inlined, bringing the calls
                        // (and their spills) back into this handler.
                        const full = @as(*const volatile ThreadedHandler, &threaded_full_handler_table[@backingInt(kind)]).*;
                        return @call(.always_tail, full, .{ cpu, mem, block, index, left });
                    }
                }
                return threadedFault(cpu, block, err, index, left);
            };
            if (terminates) return threadedNextBlock(cpu, mem, &block.links, index + 1, left, true);
            if (may_invalidate and
                (cpu.cache_epoch != block.cache_epoch or cpu.decoded_epoch != block.decoded_epoch))
            {
                cpu.pc = pc_before +% 4;
                return threadedDone(cpu, &block.links, index + 1, left);
            }
            return @call(.always_tail, block.handlers[index + 1], .{ cpu, mem, block, index + 1, left });
        }
    }.run;
}

/// Superinstructions: frequent adjacent kind pairs (superinsn_pairs.zig) of
/// user-scalar blocks run as one handler, so the pair costs one dispatch.
/// Installed by fillDecodedBlock, left to right, over handlers[i]; the single
/// handler at i + 1 stays for slow paths.
const superinstructions = threaded_dispatch;
const superinsn_pairs = @import("superinsn_pairs.zig").pairs;

/// fused_pair_index[a][b]: 1 + index into fused_handlers, or 0.
const fused_pair_index = blk: {
    @setEvalBranchQuota(1_000_000);
    const n = std.enums.values(DecodedKind).len;
    var table: [n][n]u16 = @splat(@splat(0));
    for (superinsn_pairs, 0..) |pair, i| {
        const a: DecodedKind = pair[0];
        const b: DecodedKind = pair[1];
        if (!Cpu.decodedKindIsUserScalarHot(a) or !Cpu.decodedKindIsUserScalarHot(b) or Cpu.decodedKindTerminates(a))
            @compileError("superinstruction pair needs two user-scalar kinds, the first not ending a block");
        table[@backingInt(a)][@backingInt(b)] = i + 1;
    }
    break :blk table;
};

const fused_handlers = blk: {
    @setEvalBranchQuota(1_000_000);
    var handlers: [superinsn_pairs.len]ThreadedHandler = undefined;
    for (superinsn_pairs, 0..) |pair, i| handlers[i] = threadedFusedHandler(pair[0], pair[1]);
    break :blk handlers;
};

/// Runs `a` at `index` and `b` at `index + 1` as the two single handlers
/// would, with one dispatch: a store into code after `a` still leaves the
/// block, a slow path continues in the .full single handler of the
/// instruction that needs it, and a fault reports that instruction.
fn threadedFusedHandler(comptime a: DecodedKind, comptime b: DecodedKind) ThreadedHandler {
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
            const pc_a = block.tag +% @as(u64, index) * 4;
            const invalidate_a = cpu.executeDecodedUserScalar(.fast, mem, a, block.insns[index], pc_a) catch |err| {
                if (err == error.ThreadedSlowPath) {
                    const full = @as(*const volatile ThreadedHandler, &threaded_full_handler_table[@backingInt(a)]).*;
                    return @call(.always_tail, full, .{ cpu, mem, block, index, left });
                }
                return threadedFault(cpu, block, err, index, left);
            };
            if (invalidate_a and
                (cpu.cache_epoch != block.cache_epoch or cpu.decoded_epoch != block.decoded_epoch))
            {
                cpu.pc = pc_a +% 4;
                return threadedDone(cpu, &block.links, index + 1, left);
            }
            const index_b = index + 1;
            const pc_b = pc_a +% 4;
            const terminates = comptime Cpu.decodedKindTerminates(b);
            if (terminates) cpu.pc = pc_b +% 4;
            const invalidate_b = cpu.executeDecodedUserScalar(.fast, mem, b, block.insns[index_b], pc_b) catch |err| {
                if (err == error.ThreadedSlowPath) {
                    const full = @as(*const volatile ThreadedHandler, &threaded_full_handler_table[@backingInt(b)]).*;
                    return @call(.always_tail, full, .{ cpu, mem, block, index_b, left });
                }
                return threadedFault(cpu, block, err, index_b, left);
            };
            if (terminates) return threadedNextBlock(cpu, mem, &block.links, index_b + 1, left, true);
            if (invalidate_b and
                (cpu.cache_epoch != block.cache_epoch or cpu.decoded_epoch != block.decoded_epoch))
            {
                cpu.pc = pc_b +% 4;
                return threadedDone(cpu, &block.links, index_b + 1, left);
            }
            return @call(.always_tail, block.handlers[index_b + 1], .{ cpu, mem, block, index_b + 1, left });
        }
    }.run;
}

/// Superinstructions for general blocks (kernel code): pairs from
/// superinsn_pairs.general_pairs, installed like the user-scalar ones.
const general_superinsn_pairs = @import("superinsn_pairs.zig").general_pairs;

const general_fused_pair_index = blk: {
    @setEvalBranchQuota(1_000_000);
    const n = std.enums.values(DecodedKind).len;
    var table: [n][n]u16 = @splat(@splat(0));
    for (general_superinsn_pairs, 0..) |pair, i| {
        const a: DecodedKind = pair[0];
        if (Cpu.decodedKindTerminates(a)) @compileError("superinstruction pair: the first kind must not end a block");
        table[@backingInt(a)][@backingInt(@as(DecodedKind, pair[1]))] = i + 1;
    }
    break :blk table;
};

const general_fused_handlers = blk: {
    @setEvalBranchQuota(1_000_000);
    var handlers: [general_superinsn_pairs.len]ThreadedHandler = undefined;
    for (general_superinsn_pairs, 0..) |pair, i| handlers[i] = threadedFusedGeneralHandler(pair[0], pair[1]);
    break :blk handlers;
};

/// threadedGeneralHandler for `a` then `b` with one dispatch: each writes the
/// pc and checks power_down, irq_window and the epochs exactly where its own
/// general handler would.
fn threadedFusedGeneralHandler(comptime a: DecodedKind, comptime b: DecodedKind) ThreadedHandler {
    const writes_pc_a = comptime !Cpu.decodedKindIgnoresPc(a);
    const checks_a = comptime Cpu.decodedKindMayChangeExecState(a);
    const terminates_b = comptime Cpu.decodedKindTerminates(b);
    const writes_pc_b = comptime terminates_b or !Cpu.decodedKindIgnoresPc(b);
    const checks_b = comptime terminates_b or Cpu.decodedKindMayChangeExecState(b);
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
            const pc_a = block.tag +% @as(u64, index) * 4;
            if (writes_pc_a) cpu.pc = pc_a +% 4;
            cpu.executeDecoded(.fast, mem, a, block.insns[index], pc_a) catch |err| {
                if (err == error.ThreadedSlowPath) {
                    const full = @as(*const volatile ThreadedHandler, &threaded_general_full_handler_table[@backingInt(a)]).*;
                    return @call(.always_tail, full, .{ cpu, mem, block, index, left });
                }
                return threadedFault(cpu, block, err, index, left);
            };
            if (checks_a and (cpu.power_down or cpu.irq_window or cpu.cache_epoch != block.cache_epoch or cpu.decoded_epoch != block.decoded_epoch)) {
                cpu.pc = pc_a +% 4;
                return threadedDone(cpu, &block.links, index + 1, left);
            }
            const index_b = index + 1;
            const pc_b = pc_a +% 4;
            if (writes_pc_b) cpu.pc = pc_b +% 4;
            cpu.executeDecoded(.fast, mem, b, block.insns[index_b], pc_b) catch |err| {
                if (err == error.ThreadedSlowPath) {
                    const full = @as(*const volatile ThreadedHandler, &threaded_general_full_handler_table[@backingInt(b)]).*;
                    return @call(.always_tail, full, .{ cpu, mem, block, index_b, left });
                }
                return threadedFault(cpu, block, err, index_b, left);
            };
            if (terminates_b) return threadedNextBlock(cpu, mem, &block.links, index_b + 1, left, false);
            if (checks_b and (cpu.power_down or cpu.irq_window or cpu.cache_epoch != block.cache_epoch or cpu.decoded_epoch != block.decoded_epoch)) {
                cpu.pc = pc_b +% 4;
                return threadedDone(cpu, &block.links, index_b + 1, left);
            }
            return @call(.always_tail, block.handlers[index_b + 1], .{ cpu, mem, block, index_b + 1, left });
        }
    }.run;
}

/// Handlers for general blocks (kernel code, or user blocks with system,
/// FP/SIMD or generic instructions). They keep the interpreter loop's rules:
/// pc written before every instruction, and an exit after any instruction
/// that powers down or changes the cache epochs.
const threaded_general_handler_table = blk: {
    @setEvalBranchQuota(100_000);
    const kinds = std.enums.values(DecodedKind);
    var table: [kinds.len]ThreadedHandler = undefined;
    for (kinds) |kind| table[@backingInt(kind)] = threadedGeneralHandler(kind, .fast);
    break :blk table;
};

/// The .full variants of the general handlers (see threadedUserHandler).
var threaded_general_full_handler_table = blk: {
    @setEvalBranchQuota(100_000);
    const kinds = std.enums.values(DecodedKind);
    var table: [kinds.len]ThreadedHandler = undefined;
    for (kinds) |kind| table[@backingInt(kind)] = threadedGeneralHandler(kind, .full);
    break :blk table;
};

fn threadedGeneralHandler(comptime kind: DecodedKind, comptime path: Cpu.MemPath) ThreadedHandler {
    // Plain data processing, loads and plain stores neither read the pc nor
    // (but for stores' code writes) change what the checks after an
    // instruction look at, so their handlers skip both; a fault or an exit
    // computes the pc from the index.
    const writes_pc = comptime Cpu.decodedKindTerminates(kind) or !Cpu.decodedKindIgnoresPc(kind);
    const checks = comptime Cpu.decodedKindTerminates(kind) or Cpu.decodedKindMayChangeExecState(kind);
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
            const decoded = block.insns[index];
            const pc_before = block.tag +% @as(u64, index) * 4;
            if (writes_pc) cpu.pc = pc_before +% 4;
            cpu.executeDecoded(path, mem, kind, decoded, pc_before) catch |err| {
                if (comptime path == .fast) {
                    if (err == error.ThreadedSlowPath) {
                        const full = @as(*const volatile ThreadedHandler, &threaded_general_full_handler_table[@backingInt(kind)]).*;
                        return @call(.always_tail, full, .{ cpu, mem, block, index, left });
                    }
                }
                return threadedFault(cpu, block, err, index, left);
            };
            if (comptime Cpu.decodedKindTerminates(kind)) return threadedNextBlock(cpu, mem, &block.links, index + 1, left, false);
            if (checks and (cpu.power_down or cpu.irq_window or cpu.cache_epoch != block.cache_epoch or cpu.decoded_epoch != block.decoded_epoch)) {
                cpu.pc = pc_before +% 4;
                return threadedDone(cpu, &block.links, index + 1, left);
            }
            return @call(.always_tail, block.handlers[index + 1], .{ cpu, mem, block, index + 1, left });
        }
    }.run;
}

// ---------------------------------------------------------------------------
// Ahead-of-time (AOT) regions.
//
// Hot guest code listed in the aot_blocks module is compiled into the binary.
// Each region is a run of contiguous guest instructions; at compile time it is
// split into blocks exactly as the decoder splits code at run time (up to a
// terminator or 16 instructions), starting from its entries and following
// fall-throughs and direct branch targets. Each region becomes one native
// function that runs the same per-instruction executors as threaded code, but
// with every kind and operand a compile-time constant. Moving between blocks
// inside the region is a plain conditional jump with a known target, so loops
// and small CFGs run without dispatch, link validation or indirect branches.
//
// At run time a decoded block whose words and execution class match a block
// of a region gets that region (entered at that block) as its first handler,
// but only after the whole region's words were checked in guest memory, so a
// jump inside the region can never land in different code. Faults report
// their exact pc and instruction; leaving the region falls back to threaded
// linking. A miss or mismatch only costs speed.
// ---------------------------------------------------------------------------

const aot_source = @import("aot_blocks");

/// Where the region code is compiled. LLVM's time grows faster than linearly
/// with module size, so large region lists are split into `shards` separate
/// objects that build in parallel (see build.zig `-Daot-shards`):
///   shards == 0: compiled into this module.
///   shard == null: this is the main module; handlers come from the shards'
///     exported tables.
///   shard == k: this module is shard k and only compiles its regions.
const aot_options = @import("aot_options");
const aot_sharded = aot_options.shards > 0;

const AotBlock = struct {
    hash: u64,
    /// This block's words: the lookup key.
    words: []const u32,
    /// Compiled for the user-scalar class; otherwise for the general class.
    user: bool,
    /// Exception level the region was compiled for. Its general blocks run
    /// at either level, but moving on to a user-scalar block assumes EL0.
    el: u2,
    /// Global block index: its handlers (see aotHandlers) and per-CPU links.
    index: u32,
    /// The whole region, and this block's offset in it (in instructions).
    region_words: []const u32,
    offset: u16,
};

/// A compiled block's two entry points. Exported across objects, hence the
/// extern layout and type-erased pointers.
const AotHandlers = extern struct {
    /// Enters the region at this block.
    region: *const anyopaque,
    /// Runs only this block (used when the region around it does not match).
    standalone: *const anyopaque,
};

fn aotHash(words: []const u32) u64 {
    return std.hash.Wyhash.hash(0x7a1c_aa07, std.mem.sliceAsBytes(words));
}

fn aotIsDirectBranch(kind: DecodedKind) bool {
    return switch (kind) {
        .branch_unconditional,
        .branch_conditional,
        .branch_conditional_eq,
        .branch_conditional_ne,
        .branch_conditional_hs,
        .branch_conditional_lo,
        .branch_conditional_hi,
        .branch_conditional_ls,
        .branch_compare,
        .branch_compare_zero32,
        .branch_compare_nonzero32,
        .branch_compare_zero64,
        .branch_compare_nonzero64,
        .branch_test,
        => true,
        else => false,
    };
}

/// Length of the block that starts at `start`, following the run-time rule:
/// up to and including the first terminator, at most decoded_block_max_insns.
fn aotBlockLen(comptime words: []const u32, start: usize) usize {
    var i = start;
    while (i < words.len and i - start < decoded_block_max_insns) {
        const kind = Cpu.decodeInsnPayload(words[i]).kind();
        i += 1;
        if (Cpu.decodedKindTerminates(kind)) break;
    }
    return i - start;
}

/// Offset (in instructions) of a block's direct branch target, if inside.
fn aotBranchTarget(comptime words: []const u32, start: usize) ?usize {
    const end = start + aotBlockLen(words, start);
    const last = Cpu.decodeInsnPayload(words[end - 1]);
    if (!aotIsDirectBranch(last.kind())) return null;
    const target = @as(i64, @intCast(end - 1)) + @divExact(@as(i64, @bitCast(last.op0)), 4);
    return if (target >= 0 and target < words.len) @intCast(target) else null;
}

/// Block starts in a region: its entries, every fall-through after a block,
/// and every direct branch target inside the region (to a fixpoint).
fn aotBlockStarts(comptime words: []const u32, comptime entries: []const u16) [words.len]bool {
    var is_start: [words.len]bool = @splat(false);
    // Read through a pointer: indexing a comptime var array copies it (see
    // aot_lookup).
    const starts = &is_start;
    for (entries) |entry| starts[entry] = true;
    var changed = true;
    while (changed) {
        changed = false;
        for (0..words.len) |start| {
            if (!starts[start]) continue;
            const end = start + aotBlockLen(words, start);
            const next = [2]?usize{ if (end < words.len) end else null, aotBranchTarget(words, start) };
            for (next) |maybe| if (maybe) |n| if (!starts[n]) {
                starts[n] = true;
                changed = true;
            };
        }
    }
    return is_start;
}

/// A region's blocks, by ordinal: offset, length and class.
fn AotLayout(comptime count: usize) type {
    return struct {
        offsets: [count]u16,
        lens: [count]u8,
        user: [count]bool,

        fn ordinalOf(self: @This(), offset: usize) ?u8 {
            for (self.offsets, 0..) |o, ord| if (o == offset) return @intCast(ord);
            return null;
        }
    };
}

fn aotBlockCount(comptime words: []const u32, comptime entries: []const u16) usize {
    var count: usize = 0;
    for (aotBlockStarts(words, entries)) |is_start| count += @intFromBool(is_start);
    return count;
}

fn aotLayout(comptime el: u2, comptime words: []const u32, comptime entries: []const u16) AotLayout(aotBlockCount(words, entries)) {
    var layout: AotLayout(aotBlockCount(words, entries)) = undefined;
    var n: usize = 0;
    for (aotBlockStarts(words, entries), 0..) |is_start, start| {
        if (!is_start) continue;
        const len = aotBlockLen(words, start);
        var user = el == 0;
        for (words[start..][0..len]) |word| user = user and Cpu.decodedKindIsUserScalarHot(Cpu.decodeInsnPayload(word).kind());
        layout.offsets[n] = start;
        layout.lens[n] = len;
        layout.user[n] = user;
        n += 1;
    }
    return layout;
}

/// The region function. Entered with the matched block's DecodedBlock and the
/// block's ordinal in the region; runs blocks until it leaves the region.
/// Entry argument flag: the region around the entry block was not verified,
/// so run only the entry block and leave (standalone, like per-block AOT).
const aot_standalone: u8 = 0x80;

fn aotRegionBody(comptime el: u2, comptime words: []const u32, comptime entries: []const u16, comptime first_index: usize) ThreadedHandler {
    const layout = comptime aotLayout(el, words, entries);
    if (layout.offsets.len > aot_standalone) @compileError("AOT region has too many blocks");
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, entry: *const DecodedBlock, entry_arg: u8, entry_left: u32) callconv(handler_cc) ThreadedExit {
            // Every instruction of a large region is expanded inline.
            @setEvalBranchQuota(10_000_000);
            // Budget left when the current region block started.
            var left = entry_left;
            const entry_ordinal = entry_arg & ~aot_standalone;
            const standalone = entry_arg & aot_standalone != 0;
            const base = entry.tag -% @as(u64, layout.offsets[entry_ordinal]) * 4;
            blocks: switch (entry_ordinal) {
                inline 0...layout.offsets.len - 1 => |ord| {
                    const offset = comptime layout.offsets[ord];
                    const len = comptime layout.lens[ord];
                    const user = comptime layout.user[ord];
                    inline for (0..len) |i| {
                        const decoded = comptime Cpu.decodeInsnPayload(words[offset + i]);
                        const kind = comptime decoded.kind();
                        const terminates = comptime Cpu.decodedKindTerminates(kind);
                        const pc_before = base +% @as(u64, offset + i) * 4;
                        const site = comptime &AotSlowSite{ .decoded = decoded, .word = offset + i, .index = i, .terminates = terminates };
                        // A region only runs at the EL it was compiled for
                        // (findAotHandler), and an EL change ends it: the
                        // optimizer may fold current_el (SP choice, page-cache
                        // tags) into constants.
                        std.debug.assert(cpu.current_el == el);
                        if (user) {
                            // Branches read the fall-through pc (BL) or overwrite it.
                            if (terminates) cpu.pc = pc_before +% 4;
                            // Only the .fast path is expanded here; anything it
                            // cannot do runs out of line (aotSlowUser), which
                            // keeps region code small.
                            const may_invalidate = cpu.executeDecodedUserScalar(.fast, mem, kind, decoded, pc_before) catch |err| slow: {
                                @branchHint(.cold);
                                // One call per site for every slow edge: no
                                // per-edge constant the call would depend on.
                                const exit = if (err == error.ThreadedSlowPath) aotSlowUser(cpu, mem, site, base, entry, left) else aotSiteFault(cpu, site, base, left, err);
                                if (@as(u64, @bitCast(exit)) != 0) return exit;
                                break :slow false;
                            };
                            // A .fast plain store changes at most decoded_epoch,
                            // which the next block transition checks: no exit
                            // here (fast_store, below).
                            const fast_store = comptime Cpu.decodedKindIsPlainStore(kind);
                            if (!terminates and !fast_store and may_invalidate and
                                (cpu.cache_epoch != entry.cache_epoch or cpu.decoded_epoch != entry.decoded_epoch))
                            {
                                cpu.pc = pc_before +% 4;
                                return threadedDone(cpu, &entry.links, i + 1, left);
                            }
                        } else {
                            // As in threadedGeneralHandler: the pc only for
                            // kinds that read it, the checks only after kinds
                            // that can change what they look at.
                            const writes_pc = comptime terminates or !Cpu.decodedKindIgnoresPc(kind);
                            const checks = comptime Cpu.decodedKindMayChangeExecState(kind);
                            // On the .fast path a plain load or store only
                            // touches RAM: a write to decoded code (the decoded
                            // epoch) is all it can change, and the region need
                            // not stop for it. With CTR_EL0.DIC and IDC clear,
                            // the guest runs IC IVAU and an ISB before it may
                            // rely on new code, and an ISB ends a block; region
                            // block transitions and exits check decoded_epoch.
                            const fast_store = comptime Cpu.decodedKindIsPlainStore(kind);
                            if (writes_pc) cpu.pc = pc_before +% 4;
                            cpu.executeDecoded(.fast, mem, kind, decoded, pc_before) catch |err| {
                                @branchHint(.cold);
                                const exit = if (err == error.ThreadedSlowPath) aotSlowGeneral(cpu, mem, site, base, entry, left) else aotSiteFault(cpu, site, base, left, err);
                                if (@as(u64, @bitCast(exit)) != 0) return exit;
                            };
                            if (!terminates and checks and !fast_store and
                                (cpu.power_down or cpu.irq_window or cpu.cache_epoch != entry.cache_epoch or cpu.decoded_epoch != entry.decoded_epoch))
                            {
                                cpu.pc = pc_before +% 4;
                                return threadedDone(cpu, &entry.links, i + 1, left);
                            }
                        }
                    }
                    const end = offset + len;
                    const last_terminates = comptime Cpu.decodedKindTerminates(Cpu.decodeInsnPayload(words[end - 1]).kind());
                    if (!last_terminates) cpu.pc = base +% @as(u64, end) * 4;
                    // Successors inside the region: the fall-through and the
                    // direct branch target, when they are block starts.
                    const successors = comptime [2]?u8{
                        if (end < words.len) layout.ordinalOf(end) else null,
                        if (aotBranchTarget(words, offset)) |target| layout.ordinalOf(target) else null,
                    };
                    inline for (successors) |maybe_next| if (maybe_next) |next| {
                        if (!standalone and cpu.pc == base +% @as(u64, layout.offsets[next]) * 4) {
                            if (layout.lens[next] + len <= left and
                                cpu.decoded_epoch == entry.decoded_epoch and
                                (user or (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and cpu.cache_epoch == entry.cache_epoch)))
                            {
                                left -= len;
                                continue :blocks next;
                            }
                        }
                    };
                    // Leaving the region (or standalone). The entry block is a real
                    // DecodedBlock with its own links; the others use their
                    // per-CPU region link slots.
                    const links = if (ord == entry_ordinal) &entry.links else &cpu.decoded_cache.aot_links[first_index + ord];
                    // One shared exit (threadedNextBlock) for every region.
                    cpu.aot_exit_links = links;
                    const exit = @as(*const volatile ThreadedHandler, if (user) &aot_exit_user else &aot_exit_general).*;
                    return @call(.always_tail, exit, .{ cpu, mem, entry, len, left });
                },
                else => unreachable,
            }
        }
    }.run;
}

/// Region exits: the successor lookup of threadedNextBlock, shared by every
/// region (the links come in cpu.aot_exit_links). Vars, read with volatile
/// loads, so the calls are not inlined back into each region.
var aot_exit_user: ThreadedHandler = aotRegionExit(true);
var aot_exit_general: ThreadedHandler = aotRegionExit(false);

fn aotRegionExit(comptime user: bool) ThreadedHandler {
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
            _ = block;
            return threadedNextBlock(cpu, mem, cpu.aot_exit_links, index, left, user);
        }
    }.run;
}

/// An instruction of AOT region code, for its out-of-line slow path.
const AotSlowSite = struct {
    decoded: DecodedInsn,
    /// Index in the region (its pc is the region base + 4 * word).
    word: u16,
    /// Index in its region block.
    index: u8,
    terminates: bool,
};

/// The rest of an AOT region instruction whose .fast path gave up
/// (ThreadedSlowPath, raised before any guest state changes): its .full
/// path. Out of line, one copy for every region instead
/// of a memory path and its fault handling inlined per access. Returns the
/// region's exit, or all zeros (never an exit) to go on with the region.
noinline fn aotSlowUser(cpu: *Cpu, mem: *memory.MachineMemory, site: *const AotSlowSite, base: u64, entry: *const DecodedBlock, left: u32) ThreadedExit {
    @setEvalBranchQuota(1_000_000);
    const pc_before = base +% @as(u64, site.word) * 4;
    if (cpu_profile_options.runtime_profile_enabled) cpu.aot_slow_steps +%= 1;
    cpu.pc = pc_before +% 4;
    const may_invalidate = switch (site.decoded.kind()) {
        inline else => |kind| if (comptime Cpu.decodedKindIsUserScalarHot(kind))
            cpu.executeDecodedUserScalar(.full, mem, kind, site.decoded, pc_before) catch |full_err| {
                return aotFault(cpu, full_err, pc_before, site.decoded.insn, site.index, left);
            }
        else
            unreachable,
    };
    // The checks of the inline path.
    if (!site.terminates and may_invalidate and (cpu.cache_epoch != entry.cache_epoch or cpu.decoded_epoch != entry.decoded_epoch)) {
        return threadedDone(cpu, &entry.links, site.index + 1, left);
    }
    return @bitCast(@as(u64, 0));
}

/// A fault of an AOT region instruction's .fast path.
noinline fn aotSiteFault(cpu: *Cpu, site: *const AotSlowSite, base: u64, left: u32, err: anyerror) ThreadedExit {
    @branchHint(.cold);
    const pc_before = base +% @as(u64, site.word) * 4;
    return aotFault(cpu, err, pc_before, site.decoded.insn, site.index, left);
}

/// As aotSlowUser, for general blocks.
noinline fn aotSlowGeneral(cpu: *Cpu, mem: *memory.MachineMemory, site: *const AotSlowSite, base: u64, entry: *const DecodedBlock, left: u32) ThreadedExit {
    @setEvalBranchQuota(1_000_000);
    const pc_before = base +% @as(u64, site.word) * 4;
    if (cpu_profile_options.runtime_profile_enabled) cpu.aot_slow_steps +%= 1;
    // The full path may read the pc.
    cpu.pc = pc_before +% 4;
    switch (site.decoded.kind()) {
        inline else => |kind| cpu.executeDecoded(.full, mem, kind, site.decoded, pc_before) catch |full_err| {
            return aotFault(cpu, full_err, pc_before, site.decoded.insn, site.index, left);
        },
    }
    if (!site.terminates and (cpu.power_down or cpu.irq_window or cpu.cache_epoch != entry.cache_epoch or cpu.decoded_epoch != entry.decoded_epoch)) {
        return threadedDone(cpu, &entry.links, site.index + 1, left);
    }
    return @bitCast(@as(u64, 0));
}

/// Reports a fault at an exact pc: blocks inside a region have no
/// DecodedBlock of their own to recover it from.
inline fn aotFault(cpu: *Cpu, err: anyerror, pc_before: u64, insn: u32, completed: usize, left: u32) ThreadedExit {
    cpu.setThreadedError(err);
    cpu.threaded_fault_pc = pc_before;
    cpu.threaded_fault_insn = insn;
    return .{ .index = @intCast(completed), .status = .fault_at, .left = left };
}

/// Stops at `index` of the current block, which ran `index` instructions.
inline fn threadedDone(cpu: *Cpu, links: *const BlockLinks, index: u8, left: u32) ThreadedExit {
    cpu.threaded_links = @constCast(links);
    return .{ .index = index, .status = .done, .left = left };
}

inline fn threadedFault(cpu: *Cpu, block: *const DecodedBlock, err: anyerror, index: u8, left: u32) ThreadedExit {
    cpu.setThreadedError(err);
    cpu.threaded_block = @constCast(block);
    return .{ .index = index, .status = .fault, .left = left };
}

fn aotEntryHandler(comptime body: ThreadedHandler, comptime ordinal: u8) ThreadedHandler {
    return &struct {
        fn run(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
            _ = index;
            return @call(.always_tail, body, .{ cpu, mem, block, ordinal, left });
        }
    }.run;
}

fn aotRegionEntries(comptime region: anytype) []const u16 {
    return if (@hasField(@TypeOf(region), "entries")) region.entries else &.{0};
}

/// Lookup data for a region's blocks; compiles no code.
fn aotRegionBlocks(comptime el: u2, comptime words: []const u32, comptime entries: []const u16, comptime first_index: usize) [aotBlockCount(words, entries)]AotBlock {
    const layout = aotLayout(el, words, entries);
    var out: [layout.offsets.len]AotBlock = undefined;
    for (&out, 0..) |*block, ord| {
        const block_words = words[layout.offsets[ord]..][0..layout.lens[ord]];
        block.* = .{
            .hash = aotHash(block_words),
            .words = block_words,
            .user = layout.user[ord],
            .el = el,
            .index = first_index + ord,
            .region_words = words,
            .offset = layout.offsets[ord],
        };
    }
    return out;
}

/// Compiles a region and returns its blocks' entry points, by ordinal.
fn aotRegionHandlers(comptime el: u2, comptime words: []const u32, comptime entries: []const u16, comptime first_index: usize) [aotBlockCount(words, entries)]AotHandlers {
    const body = aotRegionBody(el, words, entries, first_index);
    var out: [aotBlockCount(words, entries)]AotHandlers = undefined;
    for (&out, 0..) |*handlers, ord| handlers.* = .{
        .region = @ptrCast(aotEntryHandler(body, ord)),
        .standalone = @ptrCast(aotEntryHandler(body, ord | aot_standalone)),
    };
    return out;
}

/// Comptime budget of the loops over all regions: 48,000 blocks (29,000
/// regions) took under 100 million branches, 96,000 more.
const aot_eval_quota = 100_000_000 + aot_source.regions.len * 10_000;

/// First global block index of each region, and the total at the end.
const aot_region_first_block: [aot_source.regions.len + 1]usize = if (!threaded_dispatch) @splat(0) else blk: {
    @setEvalBranchQuota(aot_eval_quota);
    var first: [aot_source.regions.len + 1]usize = undefined;
    var count: usize = 0;
    for (aot_source.regions, 0..) |region, i| {
        first[i] = count;
        count += aotBlockCount(region.words, aotRegionEntries(region));
    }
    first[aot_source.regions.len] = count;
    break :blk first;
};

/// Number of AOT blocks, computed without compiling them (sizes per-CPU state).
const aot_block_count: usize = aot_region_first_block[aot_source.regions.len];

/// Filled in place at each region's first block (appending with `++` copied
/// everything so far once per region).
const aot_blocks_array: [aot_block_count]AotBlock = if (!threaded_dispatch) .{} else blk: {
    @setEvalBranchQuota(aot_eval_quota);
    var out: [aot_block_count]AotBlock = undefined;
    for (aot_source.regions, 0..) |region, i| {
        if (region.words.len > min_page_size / 4) @compileError("AOT region larger than a page");
        const blocks = aotRegionBlocks(region.el, region.words, aotRegionEntries(region), aot_region_first_block[i]);
        @memcpy(out[aot_region_first_block[i]..][0..blocks.len], &blocks);
    }
    break :blk out;
};
const aot_blocks: []const AotBlock = &aot_blocks_array;

/// Shard k compiles the regions whose first block falls in the k-th equal
/// share of all blocks: whole regions, in order, so shard tables are
/// contiguous ranges of global block indices.
fn aotShardOfRegion(region: usize) usize {
    return aot_region_first_block[region] * aot_options.shards / @max(aot_block_count, 1);
}

/// First global block index of each shard, and the total at the end.
const aot_shard_first_block: [aot_options.shards + 1]usize = blk: {
    @setEvalBranchQuota(aot_eval_quota);
    var first: [aot_options.shards + 1]usize = @splat(aot_block_count);
    var region = aot_source.regions.len;
    while (region > 0) {
        region -= 1;
        first[aotShardOfRegion(region)] = aot_region_first_block[region];
    }
    // Empty shards start where the next one does.
    var k = aot_options.shards;
    while (k > 0) {
        k -= 1;
        first[k] = @min(first[k], first[k + 1]);
    }
    break :blk first;
};

fn aotShardSymbol(comptime k: usize) [:0]const u8 {
    return std.fmt.comptimePrint("tinyarm_aot_shard_{d}", .{k});
}

/// Layout of everything region code touches. Shards export it; the main
/// module refuses shards built from a different layout.
pub const aot_abi_hash: u64 = blk: {
    @setEvalBranchQuota(1_000_000);
    var hasher = std.hash.Wyhash.init(aot_block_count);
    for (.{ Cpu, DecodedBlock, DecodedCacheStorage, BlockLinks, memory.MachineMemory, ThreadedExit }) |T| {
        hasher.update(@typeName(T));
        hasher.update(std.mem.asBytes(&@as(u64, @sizeOf(T))));
        if (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".layout != .@"packed") {
            for (@typeInfo(T).@"struct".field_names) |name| {
                hasher.update(name);
                hasher.update(std.mem.asBytes(&@as(u64, @offsetOf(T, name))));
            }
        }
    }
    break :blk hasher.final();
};

/// Entries in shard k's table: its blocks, plus one unused entry so that no
/// table is zero-sized (an empty shard, or a build without regions).
fn aotShardTableLen(comptime k: usize) usize {
    return aot_shard_first_block[k + 1] - aot_shard_first_block[k] + 1;
}

/// Shard k's exported table: entry points of its blocks in global order.
pub fn aotShardTable(comptime k: usize) [aotShardTableLen(k)]AotHandlers {
    @setEvalBranchQuota(aot_eval_quota);
    var out: [aotShardTableLen(k)]AotHandlers = undefined;
    out[out.len - 1] = .{ .region = @ptrCast(&threadedUnreachable), .standalone = @ptrCast(&threadedUnreachable) };
    for (aot_source.regions, 0..) |region, i| {
        if (aotShardOfRegion(i) != k) continue;
        const first = aot_region_first_block[i];
        const handlers = aotRegionHandlers(region.el, region.words, aotRegionEntries(region), first);
        @memcpy(out[first - aot_shard_first_block[k] ..][0..handlers.len], &handlers);
    }
    return out;
}

pub fn aotShardSymbolName(comptime k: usize) [:0]const u8 {
    return aotShardSymbol(k);
}

/// Unsharded builds compile every region here.
const aot_inline_handlers: [if (aot_sharded) 0 else aot_block_count]AotHandlers = if (aot_sharded or !threaded_dispatch) .{} else blk: {
    @setEvalBranchQuota(aot_eval_quota);
    var out: [aot_block_count]AotHandlers = undefined;
    for (aot_source.regions, 0..) |region, i| {
        const first = aot_region_first_block[i];
        const handlers = aotRegionHandlers(region.el, region.words, aotRegionEntries(region), first);
        @memcpy(out[first..][0..handlers.len], &handlers);
    }
    break :blk out;
};

fn aotShardTablePtr(comptime k: usize) *const [aotShardTableLen(k)]AotHandlers {
    return @extern(*const [aotShardTableLen(k)]AotHandlers, .{ .name = aotShardSymbol(k) });
}

fn aotShardAbiPtr(comptime k: usize) *const u64 {
    return @extern(*const u64, .{ .name = aotShardSymbol(k) ++ "_abi" });
}

/// Whether the linked shards were built with this module's layout.
fn aotShardsMatch() bool {
    if (!aot_sharded or !threaded_dispatch) return true;
    inline for (0..aot_options.shards) |k| {
        if (aotShardAbiPtr(k).* != aot_abi_hash) return false;
    }
    return true;
}

inline fn aotHandlers(index: usize) AotHandlers {
    if (!aot_sharded) return aot_inline_handlers[index];
    inline for (0..aot_options.shards) |k| {
        if (index < aot_shard_first_block[k + 1]) return aotShardTablePtr(k)[index - aot_shard_first_block[k]];
    }
    unreachable;
}

/// Open-addressing index into aot_blocks by hash (0 = empty, else index+1).
const aot_lookup_size = std.math.ceilPowerOfTwoAssert(usize, @max(aot_blocks.len * 2, 2));
const aot_lookup: [aot_lookup_size]u32 = blk: {
    @setEvalBranchQuota(aot_eval_quota);
    var table: [aot_lookup_size]u32 = @splat(0);
    // Through a pointer: reading `table[slot]` itself copies the whole
    // comptime array on every probe (Zig 0.17), about 100 GB for 48,000 blocks.
    const slots = &table;
    for (aot_blocks, 0..) |entry, i| {
        var slot: usize = @intCast(entry.hash & (aot_lookup_size - 1));
        while (slots[slot] != 0) slot = (slot + 1) & (aot_lookup_size - 1);
        slots[slot] = i + 1;
    }
    break :blk table;
};

/// The handler for a compiled block with exactly `block`'s words and
/// execution class: its region when the whole region matches the guest code
/// around it (`page` is the block's code page), otherwise the block alone.
fn findAotHandler(block: *const DecodedBlock, page: [*]const u8) ?ThreadedHandler {
    if (aot_blocks.len == 0) return null;
    var words: [decoded_block_max_insns]u32 = undefined;
    for (block.insns[0..block.len], 0..) |decoded, i| words[i] = decoded.insn;
    const key = words[0..block.len];
    const hash = aotHash(key);
    const page_offset: usize = @intCast(block.tag & min_page_mask);
    var standalone: ?ThreadedHandler = null;
    var slot: usize = @intCast(hash & (aot_lookup_size - 1));
    while (aot_lookup[slot] != 0) : (slot = (slot + 1) & (aot_lookup_size - 1)) {
        const entry = &aot_blocks[aot_lookup[slot] - 1];
        if (entry.hash != hash or entry.user != (block.dispatch == .user_scalar) or entry.el != block.current_el or !std.mem.eql(u32, entry.words, key)) continue;
        if (standalone == null) standalone = @ptrCast(@alignCast(aotHandlers(entry.index).standalone));
        // The region must sit inside this page around the block, word for word.
        const before = @as(usize, entry.offset) * 4;
        if (before > page_offset or page_offset - before + entry.region_words.len * 4 > min_page_size) continue;
        const region_start = page_offset - before;
        const matches = for (entry.region_words, 0..) |word, i| {
            if (std.mem.readInt(u32, page[region_start + i * 4 ..][0..4], .little) != word) break false;
        } else true;
        if (matches) return @ptrCast(@alignCast(aotHandlers(entry.index).region));
    }
    return standalone;
}

/// Block execution counts by content, for choosing AOT blocks. Compiled in
/// with -Daot-profile=true; written at exit to TINYARM_AOT_PROFILE.
pub const aot_profile_enabled = cpu_profile_options.aot_profile_enabled and threaded_dispatch;

pub const AotProfile = struct {
    pub const capacity = 1 << 20;
    /// entries[0] collects executions of blocks that found no free slot.
    entries: [capacity]Entry,

    pub const Entry = struct {
        hash: u64 = 0,
        count: u64 = 0,
        /// Guest pc where the block was first seen (for grouping into regions).
        pc: u64 = 0,
        len: u8 = 0,
        el: u2 = 0,
        user: bool = false,
        words: [decoded_block_max_insns]u32 = undefined,
    };

    pub fn reset(self: *AotProfile) void {
        @memset(&self.entries, .{});
    }

    /// `shared`: cores of a multi-core machine profile into one table, so
    /// a slot is claimed by compare-and-swap of its hash (never 0) and
    /// published by its length.
    fn slotFor(self: *AotProfile, block: *const DecodedBlock, shared: bool) u32 {
        var words: [decoded_block_max_insns]u32 = undefined;
        for (block.insns[0..block.len], 0..) |decoded, i| words[i] = decoded.insn;
        const user = block.dispatch == .user_scalar;
        const hash = (aotHash(words[0..block.len]) ^ (@as(u64, block.current_el) << 1 | @intFromBool(user))) | (1 << 63);
        var slot: usize = @intCast(hash & (capacity - 1));
        for (0..64) |_| {
            if (slot == 0) slot = 1;
            const entry = &self.entries[slot];
            if (smp.enabled and shared) {
                const claimed = @cmpxchgStrong(u64, &entry.hash, 0, hash, .acq_rel, .acquire);
                if (claimed == null) {
                    entry.pc = block.tag;
                    entry.el = block.current_el;
                    entry.user = user;
                    entry.words = words;
                    @atomicStore(u8, &entry.len, block.len, .release);
                    return @intCast(slot);
                }
                if (claimed.? == hash) {
                    // Claimed by another core: wait for it to publish.
                    while (@atomicLoad(u8, &entry.len, .acquire) == 0) std.atomic.spinLoopHint();
                    if (entry.len == block.len and entry.el == block.current_el and entry.user == user and
                        std.mem.eql(u32, entry.words[0..entry.len], words[0..block.len])) return @intCast(slot);
                }
            } else {
                if (entry.len == 0) {
                    entry.* = .{ .hash = hash, .pc = block.tag, .len = block.len, .el = block.current_el, .user = user, .words = words };
                    return @intCast(slot);
                }
                if (entry.hash == hash and entry.len == block.len and entry.el == block.current_el and entry.user == user and
                    std.mem.eql(u32, entry.words[0..entry.len], words[0..block.len])) return @intCast(slot);
            }
            slot = (slot + 1) & (capacity - 1);
        }
        return 0;
    }

    /// One line per block: `count el class len pc word...` (class u = user, g = general).
    pub fn write(self: *const AotProfile, writer: *std.Io.Writer) !void {
        for (self.entries[1..]) |entry| {
            if (entry.len == 0 or entry.count == 0) continue;
            try writer.print("{d} {d} {c} {d} {x}", .{ entry.count, entry.el, @as(u8, if (entry.user) 'u' else 'g'), entry.len, entry.pc });
            for (entry.words[0..entry.len]) |word| try writer.print(" {x:0>8}", .{word});
            try writer.writeByte('\n');
        }
        try writer.print("# unprofiled_block_executions {d}\n", .{self.entries[0].count});
    }
};

inline fn countAotProfile(cpu: *Cpu, block: *const DecodedBlock) void {
    if (!aot_profile_enabled) return;
    if (block.profile_slot == 0) return;
    if (cpu.aot_profile) |counts| {
        const count = &counts.entries[block.profile_slot].count;
        if (cpu.smpShared() != null) _ = @atomicRmw(u64, count, .Add, 1, .monotonic) else count.* += 1;
    }
}

/// Block-end handler: the block ran off its end without a branch.
fn threadedBlockEnd(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
    cpu.pc = block.tag +% @as(u64, index) * 4;
    return threadedNextBlock(cpu, mem, &block.links, index, left, false);
}

/// After `block` completed `completed` instructions and set cpu.pc, continue
/// straight into the successor block's threaded code when its link is valid
/// and it fits in the remaining budget; otherwise return to the run loop.
/// `from_user`: the finished block was user-scalar code, which cannot power
/// down or wait for interrupts, so those checks are skipped.
inline fn threadedNextBlock(cpu: *Cpu, mem: *memory.MachineMemory, links: *const BlockLinks, completed: u8, left: u32, comptime from_user: bool) ThreadedExit {
    const pc = cpu.pc;
    const slot: usize = if (links.pc[0] == pc) 0 else if (links.pc[1] == pc) 1 else return threadedDone(cpu, links, completed, left);
    const next = links.block[slot];
    if ((next.dispatch != .user_scalar and next.dispatch != .general) or
        (comptime fast_engine.enabled and aot_blocks.len > 0) and cpu.fast_enabled and cpu.aot_enabled and !next.is_aot or
        (comptime fast_engine.enabled and aot_profile_enabled) and cpu.fast_enabled and next.profile_slot == 0 or
        @as(u32, next.len) + completed > left or
        (!from_user and (cpu.power_down or cpu.wfi_wait or cpu.irq_window)) or
        !cpu.decodedBlockValid(next, pc))
    {
        return threadedDone(cpu, links, completed, left);
    }
    countAotProfile(cpu, next);
    return @call(.always_tail, next.handlers[0], .{ cpu, mem, next, 0, left - completed });
}

/// Placeholder for kinds that never appear in user-scalar blocks.
fn threadedUnreachable(cpu: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, index: u8, left: u32) callconv(handler_cc) ThreadedExit {
    _ = .{ cpu, mem, block, index, left };
    unreachable;
}

/// Successor hints: the blocks that followed a block last time, keyed by guest
/// pc. Always re-validated before use, so a stale link only costs a regular
/// lookup. Owned by a DecodedBlock, or by a block inside an AOT region.
const BlockLinks = struct {
    pc: [2]u64 = @splat(tlb_invalid_tag),
    /// An unset link points at `no_decoded_block`, which is never valid:
    /// guest code can branch to any address, the empty-link pc included.
    block: [2]*DecodedBlock = @splat(&no_decoded_block),
};

var no_decoded_block: DecodedBlock = .{};

pub const DecodedCacheStorage = struct {
    blocks: [decoded_block_cache_size]DecodedBlock = @splat(.{}),
    /// Bit per physical page that has decoded blocks; a store to such a page
    /// invalidates them. Exact, so tracking never forces a spurious flush.
    code_page_bits: [decoded_code_page_limit / 64]u64 = @splat(0),
    replacement: [decoded_block_cache_sets]u8 = @splat(0),
    /// decoded_epoch of the latest store into a code page, per hash slot of
    /// the physical page. A block from an older epoch whose slot is newer may
    /// hold overwritten code; any other block survives a code write (it is
    /// revalidated, not re-decoded). Collisions only cost a refill.
    code_write_epoch: [decoded_code_write_slots]u64 = @splat(0),
    /// Links of the blocks inside AOT regions, which have no DecodedBlock.
    aot_links: [aot_block_count]BlockLinks = @splat(.{}),
    /// Virtual pages blocks were decoded from, by hash (decodedVpageBit): a
    /// TLBI for a page whose bit is clear leaves the decoded blocks valid.
    /// Never cleared but by reset, so a set bit only costs revalidation.
    code_vpage_bits: [decoded_vpage_bits / 64]u64 = @splat(0),

    /// Resets in place; assigning `.{}` would build a multi-megabyte temporary
    /// on the stack in unoptimized builds.
    fn reset(self: *DecodedCacheStorage) void {
        @memset(&self.blocks, .{});
        @memset(&self.code_page_bits, 0);
        @memset(&self.aot_links, .{});
        @memset(&self.replacement, 0);
        @memset(&self.code_write_epoch, 0);
        @memset(&self.code_vpage_bits, 0);
    }
};

pub const Cpu = struct {
    pc: u64 = boot.kernel_load_addr,
    regs: [31]u64 = @splat(0),
    sp: u64 = 0,
    sp_el0: u64 = 0,
    nzcv: u32 = 0,
    daif: u64 = 0x3c0,
    dit: bool = false,
    current_el: u2 = 1,
    insn_counter: u64 = 0,
    /// Error raised inside threaded code, handed back with ThreadedExit.fault.
    threaded_error: anyerror = error.Unexpected,
    /// The same error as a code valid in every compilation unit (see
    /// portable_errors), with its name for errors outside the list.
    threaded_error_code: u8 = 0,
    threaded_error_name: [*:0]const u8 = "",
    /// Faulting pc and instruction for ThreadedExit.fault_at.
    threaded_fault_pc: u64 = 0,
    threaded_fault_insn: u32 = 0,
    /// Written when threaded code returns to the run loop (the rest of the
    /// run state travels in handler arguments): the links of the block it
    /// stopped in, where the run loop links from, and for .fault the block.
    threaded_block: *DecodedBlock = undefined,
    threaded_links: *BlockLinks = undefined,
    /// Run-time engine switches, so tests (and embedders) can compare engines
    /// in one build. Compile-time support still decides what is available.
    threaded_enabled: bool = true,
    /// Use AOT-compiled blocks (see aot_blocks) when a decoded block matches.
    aot_enabled: bool = true,
    /// Use the native AArch64-on-AArch64 assembly fast engine when available
    /// and AOT blocks are not active.
    fast_enabled: bool = fast_engine.enabled,
    fast_engine: ?*fast_engine.FastEngine = null,
    /// Decoded blocks that got an AOT handler (diagnostics and tests).
    aot_blocks_installed: u64 = 0,
    /// Decoded blocks reused after a translation change (diagnostics, tests).
    decoded_revalidations: u64 = 0,
    /// Blocks decoded (cache misses), and how many of them evicted a valid
    /// block for a different pc (conflicts in the direct-mapped cache).
    decoded_fills: u64 = 0,
    decoded_conflicts: u64 = 0,
    /// Guest stores that hit a page holding decoded code (self-modifying or
    /// JIT-generated code), each invalidating decoded blocks.
    decoded_code_writes: u64 = 0,
    /// Instructions AOT region code handed to its out-of-line .full path
    /// (counted with -Druntime-profile).
    aot_slow_steps: u64 = 0,
    /// The links an AOT region leaves through (aotRegionExit).
    aot_exit_links: *const BlockLinks = &no_decoded_block.links,
    /// Superinstructions installed by fillDecodedBlock.
    fused_installed: u64 = 0,
    /// A user (TTBR0) address was translated through a block mapping since
    /// the last full flush: its page-cache entries for other pages of the
    /// block may outlive the TLB entry, so a TLBI by VA flushes everything.
    user_block_cached: bool = false,
    /// TLBIs by VA handled for one page (tlbiUserPage), for SMP stats.
    tlbi_pages: u64 = 0,
    /// Block execution counts for AOT selection (-Daot-profile builds only).
    aot_profile: ?*AotProfile = null,
    power_down: bool = false,
    wfi_wait: bool = false,
    /// An instruction unmasked IRQs while one is pending, so execution
    /// returns to the run loop, which takes it. Without it a short unmasked
    /// window between two chunk boundaries, like the idle loop's, misses the
    /// interrupt: an IPI forever, a timer until a boundary happens to land
    /// in such a window (hundreds of microseconds late).
    irq_window: bool = false,
    /// The device bus of the running machine (set by runForWithHooks), for
    /// that pending check on single-core machines.
    irq_bus: ?*devices.DeviceBus = null,
    debug_insn: u32 = 0,
    debug_fault_addr: u64 = 0,
    debug_fault_access: memory.Access = .execute,
    debug_pt_addr: u64 = 0,
    debug_pt_desc: u64 = 0,
    debug_pt_level: u3 = 0,
    debug_watch_writes: u64 = 0,
    debug_last_watch_vaddr: u64 = 0,
    debug_last_watch_pc: u64 = 0,
    debug_last_watch_addr: u64 = 0,
    debug_last_watch_value: u64 = 0,
    debug_last_watch_size: u8 = 0,
    debug_sysreg: u16 = 0,
    debug_lower_sync_count: u64 = 0,
    debug_last_lower_sync_pc: u64 = 0,
    debug_last_lower_sync_insn: u32 = 0,
    debug_last_lower_sync_esr: u64 = 0,
    debug_last_lower_sync_far: u64 = 0,
    debug_last_lower_sync_fault_access: memory.Access = .execute,
    debug_last_lower_sync_pt_addr: u64 = 0,
    debug_last_lower_sync_pt_desc: u64 = 0,
    debug_last_lower_sync_pt_level: u3 = 0,
    debug_last_lower_sync_branch_pc: u64 = 0,
    debug_last_lower_sync_branch_insn: u32 = 0,
    debug_last_lower_sync_branch_target: u64 = 0,
    debug_last_lower_sync_user_branch_pc: u64 = 0,
    debug_last_lower_sync_user_branch_insn: u32 = 0,
    debug_last_lower_sync_user_branch_target: u64 = 0,
    debug_last_lower_sync_regs: [31]u64 = @splat(0),
    debug_last_lower_sync_sp: u64 = 0,
    debug_last_unknown_pc: u64 = 0,
    debug_last_unknown_insn: u32 = 0,
    debug_last_unknown_regs: [31]u64 = @splat(0),
    debug_last_unknown_sp: u64 = 0,
    debug_lower_trace_index: u8 = 0,
    debug_lower_trace_count: u8 = 0,
    debug_lower_trace_pc: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_insn: [debug_lower_trace_len]u32 = @splat(0),
    debug_lower_trace_esr: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_far: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_branch_pc: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_branch_insn: [debug_lower_trace_len]u32 = @splat(0),
    debug_lower_trace_branch_target: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_x0: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_x1: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_x2: [debug_lower_trace_len]u64 = @splat(0),
    debug_lower_trace_x19: [debug_lower_trace_len]u64 = @splat(0),
    debug_last_branch_pc: u64 = 0,
    debug_last_branch_insn: u32 = 0,
    debug_last_branch_target: u64 = 0,
    debug_last_user_branch_pc: u64 = 0,
    debug_last_user_branch_insn: u32 = 0,
    debug_last_user_branch_target: u64 = 0,
    debug_user_trace_index: u8 = 0,
    debug_user_trace_count: u8 = 0,
    debug_user_trace_pc: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_insn: [debug_user_trace_len]u32 = @splat(0),
    debug_user_trace_sp: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_lr: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_x0: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_x1: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_x2: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_x16: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_x17: [debug_user_trace_len]u64 = @splat(0),
    debug_user_trace_x8: [debug_user_trace_len]u64 = @splat(0),
    sctlr_el1: u64 = 0,
    tcr_el1: u64 = 0,
    ttbr0_el1: u64 = 0,
    ttbr1_el1: u64 = 0,
    mair_el1: u64 = 0,
    vbar_el1: u64 = 0,
    spsr_el1: u64 = 0,
    elr_el1: u64 = 0,
    esr_el1: u64 = 0,
    far_el1: u64 = 0,
    par_el1: u64 = 0,
    cpacr_el1: u64 = 0,
    csselr_el1: u64 = 0,
    contextidr_el1: u64 = 0,
    tpidr_el0: u64 = 0,
    tpidrro_el0: u64 = 0,
    tpidr_el1: u64 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    icc_pmr_el1: u64 = 0xff,
    cntp_tval_el0: u32 = 0,
    cntp_ctl_el0: u32 = 0,
    cntp_cval_el0: u64 = 0,
    cntv_tval_el0: u32 = 0,
    cntv_ctl_el0: u32 = 0,
    cntv_cval_el0: u64 = 0,
    vregs: [32]u128 = @splat(0),
    tlb_read: [tlb_size]TlbEntry = @splat(.{}),
    tlb_write: [tlb_size]TlbEntry = @splat(.{}),
    tlb_execute: [tlb_size]TlbEntry = @splat(.{}),
    code_cache_vtag: u64 = tlb_invalid_tag,
    code_cache_paddr_base: u64 = 0,
    code_cache_page_ptr: [*]u8 = undefined,
    cache_epoch: u64 = 1,
    code_cache: [page_cache_size]PageCacheEntry = @splat(.{}),
    /// The read and write entries of a slot side by side: one cache line,
    /// and one base offset small enough for a load's immediate.
    page_caches: [page_cache_size]PageCacheSlot = @splat(.{}),
    read_fast_cache: [page_fast_slots]PageCacheEntry = @splat(.{}),
    write_fast_cache: [page_fast_slots]PageCacheEntry = @splat(.{}),
    decoded_epoch: u64 = 1,
    /// Bumped with either epoch; combined with the EL into block_validity so a
    /// block's validity is checked with one compare.
    block_generation: u64 = 1,
    block_validity: u64 = 1 << 2,
    decoded_last_non_code_store_page: u64 = tlb_invalid_tag,
    /// Set by initWithAllocator or useDecodedCache. (A static fallback cache
    /// here was 16.5 MB of initialized data in every binary.)
    decoded_cache: *DecodedCacheStorage = undefined,
    decoded_cache_allocator: ?std.mem.Allocator = null,
    exclusive_valid: bool = false,
    exclusive_addr: u64 = 0,
    exclusive_size: u8 = 0,
    timer_started: bool = false,
    timer_start_ns: i96 = 0,
    timer_last_ns: i96 = 0,
    timer_start_insn: u64 = 0,
    /// Host clock for counter reads between run-loop hooks (set by
    /// updateTimer). Without it the counter only advances at hooks, every
    /// 10K instructions, and guest code timing a short interval reads zero.
    timer_io: ?std.Io = null,
    insn_profile: ?*profile.InsnProfile = null,
    profile_last_decoded_kind: u8 = 0,
    profile_has_last_decoded_kind: bool = false,
    debug_trace_execve: bool = false,
    debug_trace_syscalls: bool = false,
    debug_user_trace_enabled: bool = false,
    debug_trace_pending_syscall: bool = false,
    debug_trace_pending_syscall_nr: u64 = 0,
    debug_trace_pending_execve: u8 = 0,
    debug_trace_execve_ttbr0: u64 = 0,
    /// The decoded-code tables: this CPU's own (in decoded_cache), or on an
    /// SMP machine the boot CPU's, shared by all.
    code_page_bits: *[decoded_code_page_limit / 64]u64 = undefined,
    code_write_epoch: *[decoded_code_write_slots]u64 = undefined,
    /// The SMP machine (smp.zig) this CPU belongs to; null on a single-CPU
    /// machine, which keeps the original single-threaded paths.
    smp: ?*smp.Shared = null,
    cpu_index: u32 = 0,
    /// Powered off (PSCI CPU_OFF, or a secondary before CPU_ON).
    smp_parked: bool = false,
    /// The TLB request generation this CPU last acted on.
    smp_tlb_done: u64 = 0,
    /// The last of this core's TLBI-by-VA ring sequences acted on
    /// (smpServiceTlb).
    smp_tlb_seq_done: u64 = 0,
    /// Broadcast TLBIs since the last DSB: generation and target CPUs.
    smp_tlbi_generation: u64 = 0,
    smp_tlbi_targets: u64 = 0,
    /// Broadcast IC IVAU / IC IALLUIS since the last DSB: generation, last
    /// invalidated 4 KiB physical page in this batch, and target CPUs.
    smp_ic_generation: u64 = 0,
    smp_ic_last_page: u64 = tlb_invalid_tag,
    smp_ic_targets: u64 = 0,
    /// Timer interrupt levels last sent to the GIC (bit 0 physical, 1 virtual).
    smp_timer_levels: u2 = 0,
    smp_wfe_count: u32 = 0,
    /// WFI passes that found a timer due but no interrupt (see the run loop).
    wfi_due_checks: u8 = 0,
    smp_chunks: u32 = 0,
    /// The value(s) the load-exclusive read, for the store-exclusive's
    /// compare-and-swap on SMP machines.
    exclusive_value: u64 = 0,
    exclusive_value_hi: u64 = 0,

    pub const StepHooks = struct {
        context: *anyopaque,
        after_step: *const fn (*anyopaque, *Cpu, *memory.MachineMemory) anyerror!void,
        interval: u64 = 1,
        /// Sleeps an idle core up to the given nanoseconds (its next timer),
        /// returning early when the devices behind the hooks have input
        /// (see hostwake.zig). Without it the core wakes every few
        /// milliseconds to run `after_step`.
        idle_wait: ?*const fn (*anyopaque, *Cpu, *memory.MachineMemory, u64) void = null,
    };

    pub fn init(kernel_addr: u64, fdt_addr: u64) Cpu {
        return initWithAllocator(std.heap.page_allocator, kernel_addr, fdt_addr) catch @panic("failed to allocate AArch64 decoded cache");
    }

    /// Errors threaded code hands back that the run loop acts on. Error values
    /// are numbered per compilation unit, so AOT shard objects pass them by
    /// position in this list instead (0: anything else, by name).
    const portable_errors = [_]anyerror{
        error.SupervisorCall,
        error.AddressSizeFault,
        error.TranslationFault,
        error.AccessFlagFault,
        error.PermissionFault,
        error.UnmappedAddress,
        error.AccessCrossesRange,
        error.UnsupportedInstruction,
        error.FpAccessTrap,
        error.Breakpoint,
        error.SystemAccessTrap,
        error.AlignmentFault,
        error.SpAlignmentFault,
        error.PcAlignmentFault,
    };

    inline fn setThreadedError(self: *Cpu, err: anyerror) void {
        self.threaded_error = err;
        if (!aot_sharded) return;
        self.threaded_error_code = inline for (portable_errors, 1..) |candidate, code| {
            if (err == candidate) break code;
        } else 0;
        if (self.threaded_error_code == 0) self.threaded_error_name = @errorName(err);
    }

    fn threadedError(self: *const Cpu) anyerror {
        if (!aot_sharded) return self.threaded_error;
        if (self.threaded_error_code == 0) {
            std.log.err("tinyarm: threaded code failed with {s}", .{std.mem.span(self.threaded_error_name)});
            return error.ThreadedCodeFailed;
        }
        return portable_errors[self.threaded_error_code - 1];
    }

    pub fn initWithAllocator(allocator: std.mem.Allocator, kernel_addr: u64, fdt_addr: u64) !Cpu {
        const decoded_cache = try allocator.create(DecodedCacheStorage);
        decoded_cache.reset();
        var cpu: Cpu = .{
            .pc = kernel_addr,
            .decoded_cache = decoded_cache,
            .decoded_cache_allocator = allocator,
            .code_page_bits = &decoded_cache.code_page_bits,
            .code_write_epoch = &decoded_cache.code_write_epoch,
        };
        cpu.regs[0] = fdt_addr;
        if (!aotShardsMatch()) {
            std.log.warn("tinyarm: AOT shards were built for a different CPU layout; AOT disabled", .{});
            cpu.aot_enabled = false;
        }
        return cpu;
    }

    /// Points the decoded-block cache and its code-page tracking at
    /// `storage`, for a Cpu built without initWithAllocator (which it needs
    /// before it runs: there is no default cache).
    pub fn useDecodedCache(self: *Cpu, storage: *DecodedCacheStorage) void {
        self.decoded_cache = storage;
        self.code_page_bits = &storage.code_page_bits;
        self.code_write_epoch = &storage.code_write_epoch;
    }

    /// Snapshot support: the Cpu is saved as raw bytes (snapshot.zig checks
    /// the layout matches). Restoring keeps this Cpu's host-side pointers,
    /// starts its translation and decoded-block caches empty, and leaves the
    /// guest clock to rebaseTimer.
    pub fn restoreSnapshotBytes(self: *Cpu, bytes: []const u8) !void {
        if (bytes.len != @sizeOf(Cpu)) return error.SnapshotLayoutMismatch;
        const decoded_cache = self.decoded_cache;
        const decoded_cache_allocator = self.decoded_cache_allocator;
        const insn_profile = self.insn_profile;
        const aot_profile = self.aot_profile;
        const timer_io = self.timer_io;
        const threaded_enabled = self.threaded_enabled;
        const aot_enabled = self.aot_enabled;
        const fast_enabled = self.fast_enabled;
        const fast_eng = self.fast_engine;
        const code_page_bits = self.code_page_bits;
        const code_write_epoch = self.code_write_epoch;
        @memcpy(std.mem.asBytes(self), bytes);
        self.code_page_bits = code_page_bits;
        self.code_write_epoch = code_write_epoch;
        self.smp = null;
        self.irq_bus = null;
        self.decoded_cache = decoded_cache;
        self.decoded_cache_allocator = decoded_cache_allocator;
        self.insn_profile = insn_profile;
        self.aot_profile = aot_profile;
        self.timer_io = timer_io;
        self.threaded_enabled = threaded_enabled;
        self.aot_enabled = aot_enabled;
        self.fast_enabled = fast_enabled;
        self.fast_engine = fast_eng;
        if (self.fast_engine) |fe| fe.resetCaches();
        self.threaded_error = error.Unexpected;
        self.threaded_block = undefined;
        self.threaded_links = undefined;
        // Page caches hold host pointers into the old guest RAM.
        @memset(&self.code_cache, .{});
        @memset(&self.page_caches, .{});
        @memset(&self.read_fast_cache, .{});
        self.code_cache_page_ptr = undefined;
        self.code_cache_vtag = tlb_invalid_tag;
        self.decoded_last_non_code_store_page = tlb_invalid_tag;
        self.decoded_cache.reset();
        self.flushTlb();
        self.bumpDecodedEpoch();
        self.power_down = false;
        self.wfi_wait = false;
    }

    /// Continues the guest clock from where the snapshot left it: guest time
    /// does not jump by however long the snapshot sat on disk.
    pub fn rebaseTimer(self: *Cpu, now_ns: i96) void {
        if (!self.timer_started) return;
        const delta = now_ns - self.timer_last_ns;
        self.timer_start_ns += delta;
        self.timer_last_ns = now_ns;
    }

    pub fn deinit(self: *Cpu) void {
        if (self.fast_engine) |fe| {
            fe.destroy();
            self.fast_engine = null;
        }
        if (self.decoded_cache_allocator) |allocator| {
            allocator.destroy(self.decoded_cache);
            self.decoded_cache = undefined;
            self.code_page_bits = undefined;
            self.code_write_epoch = undefined;
            self.decoded_cache_allocator = null;
        }
    }

    pub fn runUntil(self: *Cpu, mem: *memory.MachineMemory, target_pc: u64, max_steps: u64) !void {
        var steps: u64 = 0;
        while (steps < max_steps) : (steps += 1) {
            if (self.pc == target_pc) return;
            try self.step(mem);
            if (self.pc == target_pc) return;
        }
        return error.TargetNotReached;
    }

    pub fn runFor(self: *Cpu, mem: *memory.MachineMemory, max_steps: u64) !void {
        try self.runForWithHooks(mem, max_steps, null);
    }

    pub fn debugReadCString(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, out: []u8) usize {
        var len: usize = 0;
        while (len < out.len) : (len += 1) {
            const paddr = self.translateAddress(mem, vaddr + len, .read) catch return len;
            const byte = mem.readInt(u8, paddr, .read) catch return len;
            if (byte == 0) return len;
            out[len] = byte;
        }
        return len;
    }

    pub fn debugReadU64(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) ?u64 {
        const paddr = self.translateAddress(mem, vaddr, .read) catch return null;
        return mem.readInt(u64, paddr, .read) catch null;
    }

    pub fn debugTranslateRead(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) ?u64 {
        return self.translateAddress(mem, vaddr, .read) catch null;
    }

    pub fn updateTimer(self: *Cpu, io: std.Io) void {
        self.timer_io = io;
        const now_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds();
        if (!self.timer_started) {
            self.timer_started = true;
            self.timer_start_ns = now_ns;
            self.timer_start_insn = self.insn_counter;
        }
        self.timer_last_ns = now_ns;
    }

    pub fn runForWithHooks(self: *Cpu, mem: *memory.MachineMemory, max_steps: u64, hooks: ?StepHooks) !void {
        self.refreshBlockValidity();
        self.irq_bus = mem.devices;
        var steps: u64 = 0;
        var next_hook_step: u64 = if (hooks) |step_hooks|
            if (step_hooks.interval <= 1) 1 else step_hooks.interval
        else
            std.math.maxInt(u64);

        while (steps < max_steps) {
            if (self.smpShared() != null) try self.smpService(hooks);
            if (self.power_down) return;
            if (self.wfi_wait) {
                if (hooks) |step_hooks| try step_hooks.after_step(step_hooks.context, self, mem);
                if (self.power_down) return;
                if (self.hasPendingIrq(mem)) {
                    self.wfi_wait = false;
                    self.wfi_due_checks = 0;
                    continue;
                }

                const idle_wait = if (hooks) |step_hooks| step_hooks.idle_wait else null;
                const max_ns = if (self.smpShared() != null or idle_wait != null) hostwake.max_idle_ns else wfi_poll_sleep_max_ns;
                var sleep_ns = self.wfiSleepNanos(max_ns);
                if (sleep_ns == 0) {
                    // A timer became due: check its interrupt again at once.
                    // One that stays undelivered (its line disabled in the
                    // GIC) must not keep the core spinning.
                    self.wfi_due_checks +|= 1;
                    if (self.wfi_due_checks <= 2) continue;
                    sleep_ns = @min(max_ns, std.time.ns_per_ms);
                } else {
                    self.wfi_due_checks = 0;
                }
                if (self.smpShared()) |shared| {
                    // Until the next timer, a kick (interrupt, notify) or,
                    // for the boot core, host input.
                    shared.idle(self, sleep_ns, hooks);
                } else if (idle_wait) |wait| {
                    wait(hooks.?.context, self, mem, sleep_ns);
                } else {
                    hostSleepNanos(sleep_ns);
                }
                steps +%= 1;
                continue;
            }

            self.irq_window = false;
            if (self.stepIrq(mem)) {
                steps +%= 1;
                if (hooks) |step_hooks| {
                    if (step_hooks.interval <= 1 or steps >= next_hook_step) {
                        try step_hooks.after_step(step_hooks.context, self, mem);
                        if (step_hooks.interval > 1) next_hook_step +|= step_hooks.interval;
                    }
                }
                continue;
            }

            const use_fast = comptime fast_engine.enabled;
            const fast_eligible = use_fast and self.fast_enabled and
                !(self.current_el == 0 and ((self.cpacr_el1 >> 20) & 3) != 3) and
                (self.fpcr & 0x0000_9f00) == 0 and
                !cpu_profile_options.enabled and
                !cpu_profile_options.runtime_debug_trace_enabled and
                !cpu_profile_options.runtime_profile_enabled and
                mem.profile == null and
                (hooks == null or hooks.?.interval > 1);
            if (fast_eligible and !aot_profile_enabled and (!self.aot_enabled or aot_blocks.len == 0)) {
                const fe = self.fast_engine orelse blk: {
                    const shared_pool = if (self.smpShared()) |sh| sh.fast_pages else null;
                    const created = try fast_engine.FastEngine.createWithPool(self.decoded_cache_allocator orelse std.heap.page_allocator, shared_pool);
                    self.fast_engine = created;
                    break :blk created;
                };
                const remaining = max_steps - steps;
                const exact = remaining < 1_000_000;
                const ran = try fe.run(self, mem, remaining, exact, hooks);
                steps +%= ran;
                if (hooks) |step_hooks| {
                    if (step_hooks.interval <= 1 or steps >= next_hook_step) {
                        try step_hooks.after_step(step_hooks.context, self, mem);
                        if (step_hooks.interval > 1) {
                            while (next_hook_step <= steps) next_hook_step +|= step_hooks.interval;
                        }
                    }
                }
                continue;
            }

            var chunk_limit = max_steps - steps;
            if (hooks) |step_hooks| {
                if (step_hooks.interval > 1 and next_hook_step > steps) {
                    chunk_limit = @min(chunk_limit, next_hook_step - steps);
                }
            }
            chunk_limit = @min(chunk_limit, hot_chunk_limit);

            const hybrid_fast = fast_eligible and ((aot_blocks.len > 0 and self.aot_enabled) or aot_profile_enabled) and (max_steps - steps) >= 1_000_000;
            var prefer_fast = false;
            var chunk_steps: u64 = 0;
            while (chunk_steps < chunk_limit and !self.power_down) {
                const decoded_steps = try self.runDecodedBlockHot(mem, @intCast(chunk_limit - chunk_steps), if (hybrid_fast) &prefer_fast else null);
                if (decoded_steps != 0) {
                    chunk_steps += decoded_steps;
                } else if (!prefer_fast) {
                    try self.stepInstructionHot(mem);
                    chunk_steps += 1;
                }
                if (prefer_fast or self.wfi_wait or self.irq_window) break;
            }
            steps +%= chunk_steps;

            if (prefer_fast and !self.power_down and !self.wfi_wait and !self.irq_window and steps < max_steps) {
                const fe = self.fast_engine orelse blk: {
                    const shared_pool = if (self.smpShared()) |sh| sh.fast_pages else null;
                    const created = try fast_engine.FastEngine.createWithPool(self.decoded_cache_allocator orelse std.heap.page_allocator, shared_pool);
                    self.fast_engine = created;
                    break :blk created;
                };
                const ran = try fe.run(self, mem, max_steps - steps, false, hooks);
                self.clearExclusive();
                steps +%= ran;
            }

            if (hooks) |step_hooks| {
                if (step_hooks.interval <= 1 or steps >= next_hook_step) {
                    try step_hooks.after_step(step_hooks.context, self, mem);
                    if (step_hooks.interval > 1) {
                        while (next_hook_step <= steps) next_hook_step +|= step_hooks.interval;
                    }
                }
            }
        }
    }

    pub fn step(self: *Cpu, mem: *memory.MachineMemory) !void {
        if (self.stepIrq(mem)) return;
        try self.stepInstruction(mem);
    }

    fn stepIrq(self: *Cpu, mem: *memory.MachineMemory) bool {
        if (!self.tryTakeIrq(mem)) return false;
        self.clearExclusive();
        self.insn_counter +%= 1;
        return true;
    }

    inline fn stepInstruction(self: *Cpu, mem: *memory.MachineMemory) !void {
        try self.stepInstructionInner(mem, true);
    }

    pub inline fn stepInstructionHot(self: *Cpu, mem: *memory.MachineMemory) !void {
        try self.stepInstructionInner(mem, false);
    }

    inline fn stepInstructionInner(self: *Cpu, mem: *memory.MachineMemory, comptime record_debug_insn: bool) !void {
        @setEvalBranchQuota(10000);
        const pc_before = self.pc;
        const insn = self.fetchCodeWord(mem, pc_before) catch |err| {
            if (self.tryTakeSyncException(mem, pc_before, err)) {
                self.insn_counter +%= 1;
                return;
            }
            return err;
        };
        if (record_debug_insn) self.debug_insn = insn;
        if (cpu_profile_options.runtime_debug_trace_enabled and self.debug_user_trace_enabled) {
            @branchHint(.unlikely);
            self.recordUserInstruction(pc_before, insn);
        }
        if (cpu_profile_options.enabled) if (self.insn_profile) |insn_profile| insn_profile.record32(pc_before, insn);
        if (cpu_profile_options.enabled) self.profile_has_last_decoded_kind = false;
        self.pc = pc_before +% 4;
        self.execute(mem, insn, pc_before) catch |err| {
            if (!record_debug_insn) self.debug_insn = insn;
            if (self.tryTakeSyncException(mem, pc_before, err)) {
                self.insn_counter +%= 1;
                return;
            }
            return err;
        };
        self.insn_counter +%= 1;
    }

    fn runDecodedBlockHot(self: *Cpu, mem: *memory.MachineMemory, max_steps: u32, prefer_fast: ?*bool) !u64 {
        @setEvalBranchQuota(10000);
        if (!cpu_profile_options.decode_cache_enabled) return 0;
        if (max_steps == 0) return 0;
        if (cpu_profile_options.runtime_debug_trace_enabled and self.debug_user_trace_enabled) return 0;

        var total_steps: u32 = 0;
        var prev: ?*BlockLinks = null;
        var non_aot_streak: u8 = 0;
        var hw_simd_hits: u8 = 0;
        while (total_steps < max_steps and !self.power_down and !self.wfi_wait and !self.irq_window) {
            var block_is_aot = false;
            var block_is_hw_simd = false;
            const block_steps = try self.runDecodedBlockOnceHot(mem, max_steps - total_steps, &prev, &block_is_aot, &block_is_hw_simd);
            if (block_steps == 0) break;
            total_steps += @intCast(block_steps);
            if (prefer_fast) |pf| {
                if (block_is_hw_simd) {
                    hw_simd_hits += 1;
                    if (hw_simd_hits >= 2) {
                        pf.* = true;
                        break;
                    }
                }
                if (block_is_aot) {
                    non_aot_streak = 0;
                } else {
                    non_aot_streak += 1;
                    if (non_aot_streak >= 4) {
                        pf.* = true;
                        break;
                    }
                }
            }
        }
        return total_steps;
    }

    inline fn runDecodedBlockOnceHot(self: *Cpu, mem: *memory.MachineMemory, max_steps: u32, prev: *?*BlockLinks, out_is_aot: *bool, out_is_hw_simd: *bool) !u64 {
        @setEvalBranchQuota(10000);
        const start_pc = self.pc;
        const block = self.chainedDecodedBlock(prev.*, start_pc) orelse blk: {
            const found = self.decodedBlockFor(mem, start_pc) catch |err| {
                prev.* = null;
                return self.handleDecodedBlockFetchError(mem, start_pc, err);
            };
            linkDecodedBlock(prev.*, start_pc, found);
            break :blk found;
        };
        prev.* = &block.links;
        out_is_aot.* = if (aot_profile_enabled) block.profile_slot != 0 else block.is_aot;
        out_is_hw_simd.* = block.is_hw_simd;
        countAotProfile(self, block);
        const kernel_fast_ok = !cpu_profile_options.runtime_profile_enabled or mem.profile == null;
        switch (block.dispatch) {
            .empty => return 0,
            .kernel_preempt_helper => if (kernel_fast_ok) {
                if (self.runKernelPreemptHelperFast(mem, block, max_steps)) |fast_steps| return fast_steps;
            },
            .kernel_preempt_wrapper_one_arg => if (kernel_fast_ok) {
                if (self.runKernelPreemptWrapperFast(
                    mem,
                    block,
                    max_steps,
                    hot_kernel_preempt_wrapper_one_arg_insns,
                    hot_kernel_preempt_wrapper_one_arg_ret_pc,
                    hot_kernel_preempt_wrapper_one_arg_steps,
                )) |fast_steps| return fast_steps;
            },
            .kernel_preempt_wrapper_two_arg => if (kernel_fast_ok) {
                if (self.runKernelPreemptWrapperFast(
                    mem,
                    block,
                    max_steps,
                    hot_kernel_preempt_wrapper_two_arg_insns,
                    hot_kernel_preempt_wrapper_two_arg_ret_pc,
                    hot_kernel_preempt_wrapper_two_arg_steps,
                )) |fast_steps| return fast_steps;
            },
            .user_scalar => {
                self.recordDecodedBlockTrace(start_pc, block);
                if (threaded_dispatch and self.threaded_enabled and max_steps >= block.len) return self.runThreadedBlocks(mem, block, max_steps, prev);
                return self.runDecodedUserScalarBlockHot(mem, start_pc, block, max_steps);
            },
            .trace => {
                self.recordDecodedBlockTrace(start_pc, block);
                const trace_steps = try self.runDecodedTraceHot(mem, start_pc, block, max_steps);
                if (trace_steps != 0) return trace_steps;
                if (block.exec_kind == .user_scalar) {
                    return self.runDecodedUserScalarBlockHot(mem, start_pc, block, max_steps);
                }
            },
            .general => {
                self.recordDecodedBlockTrace(start_pc, block);
                if (threaded_dispatch and self.threaded_enabled and max_steps >= block.len) return self.runThreadedBlocks(mem, block, max_steps, prev);
            },
        }

        const block_cache_epoch = block.cache_epoch;
        const block_decoded_epoch = block.decoded_epoch;
        const step_limit: u8 = if (max_steps < @as(u32, block.len)) @intCast(max_steps) else block.len;
        var steps: u8 = 0;
        // Retired instructions are counted in a register and published once
        // per block; a per-instruction increment through memory serializes.
        defer self.insn_counter +%= steps;
        var pc = start_pc;
        while (steps < step_limit and !self.power_down and !self.irq_window) {
            const decoded = block.insns[steps];
            const pc_before = pc;

            pc +%= 4;
            self.pc = pc;
            self.recordDecodedProfile(pc_before, decoded);
            self.executeDecoded(.full, mem, decoded.kind(), decoded, pc_before) catch |err| {
                return self.handleDecodedBlockExecutionError(mem, decoded, pc_before, err, @as(u64, steps));
            };
            steps += 1;
            if (steps == step_limit) return @as(u64, steps);
            if (self.cache_epoch != block_cache_epoch or self.decoded_epoch != block_decoded_epoch) return @as(u64, steps);
        }
        return @as(u64, steps);
    }

    /// Runs `block` and any linked successors as threaded code, within
    /// `max_steps`. Leaves `prev` at the last block executed for chaining.
    inline fn runThreadedBlocks(self: *Cpu, mem: *memory.MachineMemory, block: *DecodedBlock, max_steps: u32, prev: *?*BlockLinks) !u64 {
        const exit = block.handlers[0](self, mem, block, 0, max_steps);
        std.debug.assert(exit.left <= max_steps and max_steps - exit.left + exit.index <= max_steps);
        const retired = @as(u64, max_steps - exit.left) + exit.index;
        self.insn_counter +%= retired;
        // A fault leaves no block to link from: the exception vector is not
        // a successor worth a hint, and AOT region faults do not write
        // threaded_links, which still holds an earlier run's (possibly
        // dangling) pointer.
        prev.* = null;
        switch (exit.status) {
            .done => {
                prev.* = self.threaded_links;
                return retired;
            },
            .fault => {
                @branchHint(.unlikely);
                const last = self.threaded_block;
                const pc_before = last.tag +% @as(u64, exit.index) * 4;
                self.pc = pc_before +% 4;
                return self.handleDecodedBlockExecutionError(mem, last.insns[exit.index], pc_before, self.threadedError(), retired);
            },
            .fault_at => {
                @branchHint(.unlikely);
                const pc_before = self.threaded_fault_pc;
                self.pc = pc_before +% 4;
                return self.handleDecodedBlockExecutionError(mem, .{ .insn = self.threaded_fault_insn }, pc_before, self.threadedError(), retired);
            },
        }
    }

    inline fn runDecodedUserScalarBlockHot(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock, max_steps: u32) !u64 {
        const block_cache_epoch = block.cache_epoch;
        const block_decoded_epoch = block.decoded_epoch;
        const step_limit: u8 = if (max_steps < @as(u32, block.len)) @intCast(max_steps) else block.len;
        var steps: u8 = 0;
        defer self.insn_counter +%= steps;
        var pc = start_pc;
        while (steps < step_limit) {
            const decoded = block.insns[steps];
            const pc_before = pc;

            pc +%= 4;
            self.pc = pc;
            self.recordDecodedProfile(pc_before, decoded);
            const may_invalidate_decoded = self.executeDecodedUserScalar(.full, mem, decoded.kind(), decoded, pc_before) catch |err| {
                return self.handleDecodedBlockExecutionError(mem, decoded, pc_before, err, @as(u64, steps));
            };
            steps += 1;
            if (steps == step_limit) return @as(u64, steps);
            if (may_invalidate_decoded and
                (self.cache_epoch != block_cache_epoch or self.decoded_epoch != block_decoded_epoch)) return @as(u64, steps);
        }
        return @as(u64, steps);
    }

    fn handleDecodedBlockFetchError(self: *Cpu, mem: *memory.MachineMemory, pc_before: u64, err: anyerror) !u64 {
        @branchHint(.unlikely);
        if (self.tryTakeSyncException(mem, pc_before, err)) {
            self.insn_counter +%= 1;
            return 1;
        }
        return err;
    }

    fn handleDecodedBlockExecutionError(
        self: *Cpu,
        mem: *memory.MachineMemory,
        decoded: DecodedInsn,
        pc_before: u64,
        err: anyerror,
        completed_steps: u64,
    ) !u64 {
        @branchHint(.unlikely);
        self.debug_insn = decoded.insn;
        if (self.tryTakeSyncException(mem, pc_before, err)) {
            self.insn_counter +%= 1;
            return completed_steps + 1;
        }
        return err;
    }

    inline fn recordDecodedProfile(self: *Cpu, pc_before: u64, decoded: DecodedInsn) void {
        if (!cpu_profile_options.enabled) return;
        const insn_profile = self.insn_profile orelse return;
        const kind: u8 = @intCast(@backingInt(decoded.kind()));
        insn_profile.recordDecoded(pc_before, decoded.insn, kind, self.current_el);
        if (self.current_el == 0 and (decoded.kind() == .generic or decoded.kind() == .generic_inline))
            insn_profile.recordGenericEl0(decoded.insn);
        if (self.profile_has_last_decoded_kind) {
            insn_profile.recordDecodedTransition(self.profile_last_decoded_kind, kind);
        }
        self.profile_last_decoded_kind = kind;
        self.profile_has_last_decoded_kind = true;
    }

    inline fn recordDecodedBlockTrace(self: *Cpu, pc: u64, block: *const DecodedBlock) void {
        if (!cpu_profile_options.enabled) return;
        const insn_profile = self.insn_profile orelse return;
        var kinds: [profile.decoded_trace_profile_insns]u8 = @splat(0);
        var insns: [profile.decoded_trace_profile_insns]u32 = @splat(0);
        const len = @min(@as(usize, block.len), profile.decoded_trace_profile_insns);
        for (0..len) |index| {
            const decoded = block.insns[index];
            kinds[index] = @intCast(@backingInt(decoded.kind()));
            insns[index] = decoded.insn;
        }
        insn_profile.recordDecodedTrace(pc, block.len, kinds, insns, self.current_el, block.trace_kind != .none);
        if (self.current_el == 0 and block.exec_kind == .user_scalar) {
            for (block.insns[0 .. block.len -| 1], block.insns[1..block.len]) |a, b|
                insn_profile.recordPairEl0(@intCast(@backingInt(a.kind())), @intCast(@backingInt(b.kind())));
        }
        if (self.current_el != 0) {
            for (block.insns[0 .. block.len -| 1], block.insns[1..block.len]) |a, b|
                insn_profile.recordPairEl1(@intCast(@backingInt(a.kind())), @intCast(@backingInt(b.kind())));
        }
        if (self.current_el == 0) {
            for (block.insns[0..block.len]) |decoded| {
                if (!decodedKindIsUserScalarHot(decoded.kind())) {
                    insn_profile.recordGeneralBlockEl0(block.len, @intCast(@backingInt(decoded.kind())));
                    break;
                }
            }
        }
    }

    inline fn recordDebugSysreg(self: *Cpu, sysreg: u16) void {
        if (!cpu_profile_options.runtime_debug_trace_enabled) return;
        self.debug_sysreg = sysreg;
    }

    fn runKernelPreemptHelperFast(self: *Cpu, mem: *memory.MachineMemory, block: *const DecodedBlock, max_steps: u32) ?u64 {
        if (@as(u64, max_steps) < hot_kernel_preempt_helper_steps) return null;
        if (self.current_el != 1) return null;
        if (!decodedBlockMatchesInsns(block, hot_kernel_preempt_helper_insns)) return null;

        return self.finishKernelPreemptFast(mem, hot_kernel_preempt_helper_ret_pc, hot_kernel_preempt_helper_steps);
    }

    fn runKernelPreemptWrapperFast(
        self: *Cpu,
        mem: *memory.MachineMemory,
        block: *const DecodedBlock,
        max_steps: u32,
        comptime insns: anytype,
        comptime ret_pc: u64,
        comptime steps: u64,
    ) ?u64 {
        if (@as(u64, max_steps) < steps) return null;
        if (self.current_el != 1) return null;
        if (!decodedBlockMatchesInsns(block, insns)) return null;

        return self.finishKernelPreemptFast(mem, ret_pc, steps);
    }

    fn finishKernelPreemptFast(self: *Cpu, mem: *memory.MachineMemory, comptime ret_pc: u64, comptime steps: u64) ?u64 {
        const per_cpu_value = self.load(mem, u32, hot_kernel_preempt_helper_percpu_base +% self.tpidr_el1, .read) catch return null;
        const preempt_count = self.load(mem, u32, self.sp_el0 +% 8, .read) catch return null;
        if (preempt_count == 0) return null;

        self.writeReg(3, 64, hot_kernel_preempt_helper_percpu_base);
        self.writeReg(1, 32, preempt_count);
        self.writeReg(0, 32, per_cpu_value);
        self.branchTo(ret_pc, 0xd65f_03c0, self.regs[30]);
        self.insn_counter +%= steps;
        return steps;
    }

    inline fn decodedBlockMatchesInsns(block: *const DecodedBlock, comptime insns: anytype) bool {
        if (block.len != insns.len) return false;
        if (comptime decoded_block_max_insns < insns.len) {
            return false;
        } else {
            inline for (insns, 0..) |insn, index| {
                if (block.insns[index].insn != insn) return false;
            }
            return true;
        }
    }

    fn runDecodedTraceHot(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock, max_steps: u32) !u64 {
        return switch (block.trace_kind) {
            .none => 0,
            .user_byte_compare_loop_6 => if (max_steps >= 4)
                try self.runDecodedUserByteCompareLoop6(mem, start_pc, block, max_steps)
            else
                0,
            .user_pair_store_loop_6 => if (max_steps >= 6)
                try self.runDecodedUserPairStoreLoop6(mem, start_pc, block, max_steps)
            else
                0,
            .user_u32_decimal_loop_12 => if (max_steps >= 12)
                try self.runDecodedUserU32DecimalLoop12(mem, start_pc, block, max_steps)
            else
                0,
            else => if (comptime cpu_profile_options.helper_trace_fusion_enabled or cpu_profile_options.kernel_trace_fusion_enabled)
                try self.runDecodedOptionalTraceHot(mem, start_pc, block, max_steps)
            else
                0,
        };
    }

    fn runDecodedOptionalTraceHot(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock, max_steps: u32) !u64 {
        return switch (block.trace_kind) {
            .none,
            .user_byte_compare_loop_6,
            .user_pair_store_loop_6,
            .user_u32_decimal_loop_12,
            => 0,
            .load_return_3 => if (max_steps >= 3)
                try self.runDecodedLoadReturn3(mem, start_pc, block)
            else
                0,
            .logical_load_return_7 => if (max_steps >= 7)
                try self.runDecodedLogicalLoadReturn7(mem, start_pc, block)
            else
                0,
            .user_adr_loads_cmp_7 => if (max_steps >= 7)
                try self.runDecodedUserAdrLoadsCmp7(mem, start_pc, block)
            else
                0,
            .user_stack_check_12 => if (max_steps >= 12)
                try self.runDecodedUserStackCheck12(mem, start_pc, block)
            else
                0,
            .user_epilogue_4 => if (max_steps >= 4)
                try self.runDecodedUserEpilogue4(mem, start_pc, block)
            else
                0,
            .user_exclusive_cmp_4 => if (max_steps >= 4)
                try self.runDecodedUserExclusiveCmp4(mem, start_pc, block)
            else
                0,
            .user_adr_ldrb_cmp_3 => if (max_steps >= 3)
                try self.runDecodedUserAdrLdrbCmp3(mem, start_pc, block)
            else
                0,
            .user_ldp_byte_loop_7 => if (max_steps >= 7)
                try self.runDecodedUserLdpByteLoop7(mem, start_pc, block)
            else
                0,
            .user_exclusive_branch_2 => if (max_steps >= 2)
                try self.runDecodedUserExclusiveBranch2(mem, start_pc, block)
            else
                0,
            .user_add_cmp_2 => if (max_steps >= 2)
                try self.runDecodedUserAddCmp2(start_pc, block)
            else
                0,
            .user_byte_compare_5 => if (max_steps >= 5)
                try self.runDecodedUserByteCompare5(mem, start_pc, block)
            else
                0,
            .user_two_ldrb_cmp_4 => if (max_steps >= 4)
                try self.runDecodedUserTwoLdrbCmp4(mem, start_pc, block)
            else
                0,
            .kernel_prologue_15 => if (max_steps >= 15)
                try self.runDecodedKernelPrologue15(mem, start_pc, block)
            else
                0,
            .store_branch_7 => if (max_steps >= 7)
                try self.runDecodedStoreBranch7(mem, start_pc, block)
            else
                0,
            .store_branch_8 => if (max_steps >= 8)
                try self.runDecodedStoreBranch8(mem, start_pc, block)
            else
                0,
        };
    }

    fn runDecodedUserAdrLoadsCmp7(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceAdr(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceLoadUnsigned(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceLoadUnsigned(mem, block.insns[2], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[2], pc, err, 2);
        pc +%= 4;
        self.execDecodedTraceLoadUnsigned(mem, block.insns[3], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[3], pc, err, 3);
        pc +%= 4;
        self.execDecodedTraceAddSubShifted(block.insns[4], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[4], pc, err, 4);
        pc +%= 4;
        self.execDecodedTraceMoveWide(block.insns[5], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[5], pc, err, 5);
        pc +%= 4;
        self.execDecodedTraceBranchConditional(block.insns[6], pc);
        return 7;
    }

    fn runDecodedUserStackCheck12(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceAddSubImmediate(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[1], pc);
        pc +%= 4;
        self.execDecodedTraceAdr(block.insns[2], pc);
        pc +%= 4;
        self.execDecodedTraceLoadUnsigned(mem, block.insns[3], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[3], pc, err, 3);
        pc +%= 4;
        self.execDecodedTraceStorePair(mem, block.insns[4], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[4], pc, err, 4);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[5], pc);
        pc +%= 4;
        self.execDecodedTraceLoadUnsigned(mem, block.insns[6], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[6], pc, err, 6);
        pc +%= 4;
        self.execDecodedTraceStoreUnsignedU64(mem, block.insns[7], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[7], pc, err, 7);
        pc +%= 4;
        self.execDecodedTraceMoveWide(block.insns[8], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[8], pc, err, 8);
        pc +%= 4;
        self.execDecodedTraceLoadUnsignedU8(mem, block.insns[9], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[9], pc, err, 9);
        pc +%= 4;
        self.execDecodedTraceBitfieldImmediate(block.insns[10], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[10], pc, err, 10);
        pc +%= 4;
        self.execDecodedTraceBranchCompare(block.insns[11], pc);
        return 12;
    }

    fn runDecodedUserEpilogue4(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLoadPair(mem, block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceLogicalShifted(block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[2], pc);
        pc +%= 4;
        self.execDecodedTraceReturn(block.insns[3], pc);
        return 4;
    }

    fn runDecodedUserExclusiveCmp4(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLogicalShifted(block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceLoadStoreExclusive(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceAddSubShifted(block.insns[2], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[2], pc, err, 2);
        pc +%= 4;
        self.execDecodedTraceBranchConditional(block.insns[3], pc);
        return 4;
    }

    fn runDecodedUserAdrLdrbCmp3(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceAdr(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceLoadUnsignedU8(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceBranchCompare(block.insns[2], pc);
        return 3;
    }

    fn runDecodedUserLdpByteLoop7(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLoadPair(mem, block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceLogicalShifted(block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[2], pc);
        pc +%= 4;
        self.execDecodedTraceLoadUnsignedU8(mem, block.insns[3], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[3], pc, err, 3);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[4], pc);
        pc +%= 4;
        self.execDecodedTraceLoadPair(mem, block.insns[5], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[5], pc, err, 5);
        pc +%= 4;
        self.execDecodedTraceBranchConditional(block.insns[6], pc);
        return 7;
    }

    fn runDecodedUserExclusiveBranch2(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLoadStoreExclusive(mem, block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceBranchCompare(block.insns[1], pc);
        return 2;
    }

    fn runDecodedUserAddCmp2(self: *Cpu, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceAddSubImmediate(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceBranchCompare(block.insns[1], pc);
        return 2;
    }

    fn runDecodedUserByteCompare5(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceAddSubShifted(block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[1], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubShifted(block.insns[2], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[2], pc, err, 2);
        pc +%= 4;
        self.execDecodedTraceLoadUnsignedU8(mem, block.insns[3], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[3], pc, err, 3);
        pc +%= 4;
        self.execDecodedTraceBranchCompare(block.insns[4], pc);
        return 5;
    }

    fn runDecodedUserTwoLdrbCmp4(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLoadRegisterOffsetU8(mem, block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceLoadRegisterOffsetU8(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceAddSubShifted(block.insns[2], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[2], pc, err, 2);
        pc +%= 4;
        self.execDecodedTraceBranchConditional(block.insns[3], pc);
        return 4;
    }

    fn runDecodedUserByteCompareLoop6(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock, max_steps: u32) !u64 {
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) return 0;
        const add_insn = self.fetchCodeWord(mem, start_pc +% 16) catch return 0;
        const cbnz_insn = self.fetchCodeWord(mem, start_pc +% 20) catch return 0;
        if (add_insn != 0x9100_0421 or cbnz_insn != 0x35ff_ff64) return 0;

        const mismatch_pc = (start_pc +% 12) +% block.insns[3].op0;
        var steps: u32 = 0;
        while (steps + 4 <= max_steps) {
            const index = self.regs[1];
            self.pc = start_pc +% 4;
            const lhs = self.load(mem, u8, self.regs[3] +% index, .read) catch |err| {
                return self.handleDecodedTraceError(mem, block.insns[0], start_pc, err, @as(u64, steps));
            };
            self.regs[4] = lhs;

            self.pc = start_pc +% 8;
            const rhs = self.load(mem, u8, self.regs[9] +% index, .read) catch |err| {
                self.insn_counter +%= 1;
                return self.handleDecodedTraceError(mem, block.insns[1], start_pc +% 4, err, @as(u64, steps) + 1);
            };
            self.regs[7] = rhs;

            self.setSubFlags(lhs, rhs, (lhs -% rhs) & 0xffff_ffff, 32);
            steps += 4;
            self.insn_counter +%= 4;
            if (lhs != rhs) {
                self.pc = mismatch_pc;
                return @as(u64, steps);
            }

            self.pc = start_pc +% 16;
            if (steps + 2 > max_steps) return @as(u64, steps);
            self.regs[1] = index +% 1;
            steps += 2;
            self.insn_counter +%= 2;
            if (lhs != 0) {
                self.pc = start_pc;
            } else {
                self.pc = start_pc +% 24;
                return @as(u64, steps);
            }
        }
        return @as(u64, steps);
    }

    fn runDecodedUserPairStoreLoop6(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock, max_steps: u32) !u64 {
        var steps: u32 = 0;
        while (steps + 6 <= max_steps) {
            const old_x3 = self.regs[3];
            const base = self.regs[8];
            const value = self.regs[6];

            const x7 = old_x3 -% 8;
            self.regs[7] = x7;
            self.pc = start_pc +% 8;
            self.store(mem, u64, base +% x7, value) catch |err| {
                self.insn_counter +%= 1;
                return self.handleDecodedTraceError(mem, block.insns[1], start_pc +% 4, err, @as(u64, steps) + 1);
            };

            const new_x3 = old_x3 -% 16;
            self.regs[3] = new_x3;
            self.pc = start_pc +% 16;
            self.store(mem, u64, base +% new_x3, value) catch |err| {
                self.insn_counter +%= 3;
                return self.handleDecodedTraceError(mem, block.insns[3], start_pc +% 12, err, @as(u64, steps) + 3);
            };

            const lhs = self.regs[4];
            const result = lhs -% new_x3;
            self.setSubFlags(lhs, new_x3, result, 64);
            steps += 6;
            self.insn_counter +%= 6;

            if (lhs < new_x3) {
                self.pc = start_pc;
            } else {
                self.pc = start_pc +% 24;
                return @as(u64, steps);
            }
        }
        return @as(u64, steps);
    }

    fn runDecodedUserU32DecimalLoop12(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock, max_steps: u32) !u64 {
        var steps: u32 = 0;
        while (steps + 12 <= max_steps) {
            const new_x5 = self.regs[5] -% 1;
            const value = @as(u32, @truncate(self.regs[13]));
            const x14 = new_x5 +% 15;
            const quotient: u64 = @intCast((@as(u128, value) * 0xcccc_cccd) >> 35);
            const digit = value -% @as(u32, @truncate(quotient * @as(u64, @as(u32, @truncate(self.regs[4])))));
            const ascii_digit = digit | 0x30;

            self.regs[5] = new_x5;
            self.regs[9] = ascii_digit;
            self.regs[13] = quotient;
            self.regs[14] = x14;
            self.regs[15] = 0xcccc_cccd;

            self.pc = start_pc +% 40;
            self.store(mem, u8, self.regs[8] +% x14, @truncate(ascii_digit)) catch |err| {
                self.insn_counter +%= 10;
                return self.handleDecodedTraceError(mem, block.insns[10], start_pc +% 40, err, @as(u64, steps) + 10);
            };

            steps += 12;
            self.insn_counter +%= 12;
            if (quotient != 0) {
                self.pc = start_pc;
            } else {
                self.pc = start_pc +% 48;
                return @as(u64, steps);
            }
        }
        return @as(u64, steps);
    }

    fn runDecodedLoadReturn3(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLoadPair(mem, block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceNop(block.insns[1], pc);
        pc +%= 4;
        self.execDecodedTraceReturn(block.insns[2], pc);
        return 3;
    }

    fn runDecodedLogicalLoadReturn7(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceLogicalShifted(block.insns[0], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[0], pc, err, 0);
        pc +%= 4;
        self.execDecodedTraceLoadPair(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceLoadPair(mem, block.insns[2], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[2], pc, err, 2);
        pc +%= 4;
        self.execDecodedTraceLoadUnsigned(mem, block.insns[3], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[3], pc, err, 3);
        pc +%= 4;
        self.execDecodedTraceLoadPair(mem, block.insns[4], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[4], pc, err, 4);
        pc +%= 4;
        self.execDecodedTraceNop(block.insns[5], pc);
        pc +%= 4;
        self.execDecodedTraceReturn(block.insns[6], pc);
        return 7;
    }

    fn runDecodedKernelPrologue15(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        // Reads SP_EL0 and TPIDR_EL1 without the EL0 check.
        if (self.current_el == 0) return 0;
        var pc = start_pc;
        self.execDecodedTraceNop(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceStorePair(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceAdr(block.insns[2], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[3], pc);
        pc +%= 4;
        self.execDecodedTraceStorePair(mem, block.insns[4], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[4], pc, err, 4);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[5], pc);
        pc +%= 4;
        self.execDecodedTraceStorePair(mem, block.insns[6], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[6], pc, err, 6);
        pc +%= 4;
        self.execDecodedTraceLogicalShifted(block.insns[7], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[7], pc, err, 7);
        pc +%= 4;
        self.execDecodedTraceLogicalShifted(block.insns[8], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[8], pc, err, 8);
        pc +%= 4;
        self.execDecodedTraceStoreUnsignedU64(mem, block.insns[9], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[9], pc, err, 9);
        pc +%= 4;
        self.execDecodedTraceSysregReadTpidrEl1(block.insns[10], pc);
        pc +%= 4;
        self.execDecodedTraceLoadRegisterOffsetU32(mem, block.insns[11], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[11], pc, err, 11);
        pc +%= 4;
        self.execDecodedTraceSysregReadSpEl0(block.insns[12], pc);
        pc +%= 4;
        self.execDecodedTraceLoadUnsignedU32(mem, block.insns[13], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[13], pc, err, 13);
        pc +%= 4;
        self.execDecodedTraceBranchCompare(block.insns[14], pc);
        return 15;
    }

    fn runDecodedStoreBranch7(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceNop(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceStorePair(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceLogicalShifted(block.insns[2], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[2], pc, err, 2);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[3], pc);
        pc +%= 4;
        self.execDecodedTraceAdr(block.insns[4], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[5], pc);
        pc +%= 4;
        self.execDecodedTraceBranchUnconditional(block.insns[6], pc);
        return 7;
    }

    fn runDecodedStoreBranch8(self: *Cpu, mem: *memory.MachineMemory, start_pc: u64, block: *const DecodedBlock) !u64 {
        var pc = start_pc;
        self.execDecodedTraceNop(block.insns[0], pc);
        pc +%= 4;
        self.execDecodedTraceStorePair(mem, block.insns[1], pc) catch |err| return self.handleDecodedTraceError(mem, block.insns[1], pc, err, 1);
        pc +%= 4;
        self.execDecodedTraceAdr(block.insns[2], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[3], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[4], pc);
        pc +%= 4;
        self.execDecodedTraceAdr(block.insns[5], pc);
        pc +%= 4;
        self.execDecodedTraceAddSubImmediate(block.insns[6], pc);
        pc +%= 4;
        self.execDecodedTraceBranchUnconditional(block.insns[7], pc);
        return 8;
    }

    fn execDecodedTraceLogicalShifted(self: *Cpu, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLogicalShiftedRegisterDecoded(decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceAdr(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.execAdrDecoded(decoded, pc_before);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceAddSubImmediate(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.execAddSubImmediateDecoded(decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceAddSubShifted(self: *Cpu, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        switch (decoded.kind()) {
            .cmp_shifted32 => self.execCmpShiftedRegDecoded(decoded, 32),
            .cmp_shifted64 => self.execCmpShiftedRegDecoded(decoded, 64),
            else => try self.execAddSubShiftedRegisterDecoded(decoded),
        }
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceMoveWide(self: *Cpu, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execMoveWideDecoded(decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceBitfieldImmediate(self: *Cpu, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execBitfieldImmediate(decoded.insn);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceStorePair(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execStorePairDecoded(.full, mem, u64, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadPair(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadPairDecoded(.full, mem, u64, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceStoreUnsignedU64(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execStoreUnsignedDecoded(.full, mem, u64, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadUnsignedU32(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadUnsignedDecoded(.full, mem, u32, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadUnsignedU8(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadUnsignedDecoded(.full, mem, u8, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadUnsigned(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadUnsignedDecoded(.full, mem, u64, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadRegisterOffsetU32(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadRegisterOffsetDecoded(.full, mem, u32, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadRegisterOffsetU8(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadRegisterOffsetDecoded(.full, mem, u8, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceLoadStoreExclusive(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64) !void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        try self.execLoadStoreExclusive(mem, decoded.insn);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceNop(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceSysregReadTpidrEl1(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.recordDebugSysreg(sys_tpidr_el1);
        self.writeReg(@intCast(decoded.op1 & 0x1f), 64, self.tpidr_el1);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceSysregReadSpEl0(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.recordDebugSysreg(sys_sp_el0);
        self.writeReg(@intCast(decoded.op1 & 0x1f), 64, self.sp_el0);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceBranchCompare(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        switch (decoded.kind()) {
            .branch_compare_zero32 => self.execBranchCompareDecoded(decoded, pc_before, 32, false),
            .branch_compare_nonzero32 => self.execBranchCompareDecoded(decoded, pc_before, 32, true),
            .branch_compare_zero64 => self.execBranchCompareDecoded(decoded, pc_before, 64, false),
            .branch_compare_nonzero64 => self.execBranchCompareDecoded(decoded, pc_before, 64, true),
            else => {
                const width: u8 = if ((decoded.op1 & (1 << 5)) != 0) 64 else 32;
                const is_nonzero = (decoded.op1 & (1 << 6)) != 0;
                const value = self.readReg(@intCast(decoded.op1 & 0x1f), width);
                if ((value != 0) == is_nonzero) self.branchTo(pc_before, decoded.insn, pc_before +% decoded.op0);
            },
        }
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceBranchConditional(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.execBranchConditionalDecoded(decoded, pc_before);
        self.insn_counter +%= 1;
    }

    inline fn execBranchConditionalDecoded(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        if (self.branchConditionalDecodedHolds(decoded)) self.branchTo(pc_before, decoded.insn, pc_before +% decoded.op0);
    }

    inline fn execBranchCompareDecoded(self: *Cpu, decoded: DecodedInsn, pc_before: u64, comptime width: u8, comptime is_nonzero: bool) void {
        const value = self.readReg(@intCast(decoded.op1 & 0x1f), width);
        if (is_nonzero) {
            if (value != 0) self.branchTo(pc_before, decoded.insn, pc_before +% decoded.op0);
        } else {
            if (value == 0) self.branchTo(pc_before, decoded.insn, pc_before +% decoded.op0);
        }
    }

    inline fn branchConditionalDecodedHolds(self: *const Cpu, decoded: DecodedInsn) bool {
        const nzcv = self.nzcv;
        return switch (decoded.kind()) {
            .branch_conditional_eq => (nzcv & flag_z) != 0,
            .branch_conditional_ne => (nzcv & flag_z) == 0,
            .branch_conditional_hs => (nzcv & flag_c) != 0,
            .branch_conditional_lo => (nzcv & flag_c) == 0,
            .branch_conditional_hi => (nzcv & flag_c) != 0 and (nzcv & flag_z) == 0,
            .branch_conditional_ls => (nzcv & flag_c) == 0 or (nzcv & flag_z) != 0,
            .branch_conditional => self.conditionHolds(@intCast(decoded.op1 & 0xf)),
            else => unreachable,
        };
    }

    fn execDecodedTraceBranchUnconditional(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        if ((decoded.op1 & 1) != 0) self.writeReg(30, 64, self.pc);
        self.branchTo(pc_before, decoded.insn, pc_before +% decoded.op0);
        self.insn_counter +%= 1;
    }

    fn execDecodedTraceReturn(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        self.pc = pc_before +% 4;
        self.recordDecodedProfile(pc_before, decoded);
        self.branchTo(pc_before, decoded.insn, self.branchTarget(self.readReg(@intCast(decoded.op1 & 0x1f), 64)));
        self.insn_counter +%= 1;
    }

    fn handleDecodedTraceError(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn, pc_before: u64, err: anyerror, executed: u64) !u64 {
        self.debug_insn = decoded.insn;
        if (self.tryTakeSyncException(mem, pc_before, err)) {
            self.insn_counter +%= 1;
            return executed + 1;
        }
        return err;
    }

    pub inline fn execute(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !void {
        if (insn == 0xd503_201f or insn == 0xd503_203f or insn == 0xd503_209f) return;
        // Encodings the decoders below would accept too loosely.
        if (unallocated.isUnallocated(insn)) return error.UnsupportedInstruction;
        const major: u4 = @intCast((insn >> 25) & 0xf);
        switch (major) {
            0x4, 0xc => if (try self.tryExecuteScalarLoadStore(mem, insn, pc_before)) return,
            0x5, 0x8, 0x9, 0xd => if (try self.tryExecuteScalarDataProcessing(insn, pc_before)) return,
            0xa, 0xb => if (try self.tryExecuteBranchSystem(mem, insn, pc_before)) return,
            else => {},
        }
        if (try self.executeFpSimdHead(insn)) return;
        if (insn == 0xd503_205f or insn == 0xd503_207f) {
            self.waitHint(insn);
            return;
        }
        if ((insn & 0xffff_f0ff) == 0xd503_305f) {
            self.clearExclusive();
            return;
        }
        if (isBarrier(insn)) return self.execBarrier(insn);
        if ((insn & 0xffe0_001f) == 0xd400_0002 or (insn & 0xffe0_001f) == 0xd400_0003) {
            try self.handlePsciCall();
            return;
        }
        if ((insn & 0xffe0_001f) == 0xd400_0001) return error.SupervisorCall;
        if ((insn & 0xffe0_001f) == 0xd420_0000) return error.Breakpoint;

        if ((insn & 0x0a00_0000) == 0x0800_0000) {
            if (try self.tryExecuteLoadStore(mem, insn, pc_before)) return;
        }
        if ((insn & 0xffff_fc1f) == 0xd61f_0000) {
            self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64)));
            return;
        }
        if ((insn & 0xffff_fc1f) == 0xd63f_0000) {
            const target = self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64));
            self.writeReg(30, 64, self.pc);
            self.branchTo(pc_before, insn, target);
            return;
        }
        if ((insn & 0xffff_fc1f) == 0xd65f_0000) {
            self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64)));
            return;
        }
        if (insn == 0xd69f_03e0) {
            try self.execEret(mem);
            return;
        }
        if ((insn & 0x7c00_0000) == 0x1400_0000) {
            const imm = signExtend(@as(u64, insn & 0x03ff_ffff) << 2, 28);
            if ((insn & 0x8000_0000) != 0) self.writeReg(30, 64, self.pc);
            self.branchTo(pc_before, insn, pc_before +% imm);
            return;
        }
        if ((insn & 0xff00_0010) == 0x5400_0000) {
            const imm = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
            const cond: u4 = @intCast(insn & 0xf);
            if (self.conditionHolds(cond)) self.branchTo(pc_before, insn, pc_before +% imm);
            return;
        }
        if ((insn & 0x7e00_0000) == 0x3400_0000) {
            const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
            const rt: u5 = @intCast(insn & 0x1f);
            const imm = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
            const is_nonzero = (insn & 0x0100_0000) != 0;
            const value = self.readReg(rt, width);
            if ((value != 0) == is_nonzero) self.branchTo(pc_before, insn, pc_before +% imm);
            return;
        }
        if ((insn & 0x7e00_0000) == 0x3600_0000) {
            const rt: u5 = @intCast(insn & 0x1f);
            const bit_index: u6 = @intCast(((insn >> 19) & 0x1f) | ((insn >> 26) & 0x20));
            const imm = signExtend(@as(u64, (insn >> 5) & 0x3fff) << 2, 16);
            const is_nonzero = (insn & 0x0100_0000) != 0;
            const bit_set = ((self.readReg(rt, 64) >> bit_index) & 1) != 0;
            if (bit_set == is_nonzero) self.branchTo(pc_before, insn, pc_before +% imm);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x1000_0000) {
            const rd: u5 = @intCast(insn & 0x1f);
            const immlo = (insn >> 29) & 0x3;
            const immhi = (insn >> 5) & 0x7_ffff;
            const imm = (immhi << 2) | immlo;
            if ((insn & 0x8000_0000) != 0) {
                self.writeReg(rd, 64, (pc_before & ~@as(u64, 0xfff)) +% (signExtend(imm, 21) << 12));
            } else {
                self.writeReg(rd, 64, pc_before +% signExtend(imm, 21));
            }
            return;
        }
        if ((insn & 0x1f80_0000) == 0x1280_0000) {
            try self.execMoveWide(insn);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x1100_0000) {
            try self.execAddSubImmediate(insn);
            return;
        }
        if ((insn & 0x1f80_0000) == 0x1200_0000) {
            try self.execLogicalImmediate(insn);
            return;
        }
        if ((insn & 0x1f80_0000) == 0x1300_0000) {
            try self.execBitfieldImmediate(insn);
            return;
        }
        if ((insn & 0x1fa0_0000) == 0x1380_0000) {
            try self.execExtractRegister(insn);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x0a00_0000) {
            try self.execLogicalShiftedRegister(insn);
            return;
        }
        if ((insn & 0x1f20_0000) == 0x0b20_0000) {
            try self.execAddSubExtendedRegister(insn);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x0b00_0000) {
            try self.execAddSubShiftedRegister(insn);
            return;
        }
        return self.executeTail(mem, insn, pc_before);
    }

    /// The checks of execute that can match an FP/SIMD data-processing
    /// encoding ahead of executeTail: none of the others can (their fixed bits
    /// 28:25 differ). True when the instruction was executed.
    inline fn executeFpSimdHead(self: *Cpu, insn: u32) !bool {
        if (self.fpSimdAccessTrapped(insn)) return error.FpAccessTrap;
        if (isHalfPrecisionScalarFp(insn)) return error.UnsupportedInstruction;
        if ((insn & 0xef00_0000) == 0x4e00_0000 and try self.tryExecuteCrypto(insn)) return true;
        if ((insn & 0xff00_0000) == 0xce00_0000 and try self.tryExecuteCryptoSha512Sha3(insn)) return true;
        if ((insn & 0xffff_fc00) == 0x1e7e_0000) {
            const converted = javascriptToInt32(@truncate(self.vregs[(insn >> 5) & 0x1f]), (self.fpcr >> 24) & 1 != 0);
            self.writeReg(@intCast(insn & 0x1f), 32, converted.value);
            self.nzcv = @as(u32, @intFromBool(converted.exact)) << 30;
            return true;
        }
        return false;
    }

    /// An fp_simd instruction: execute's path for an FP/SIMD data-processing
    /// encoding the decoder already validated (isUnallocated).
    inline fn executeFpSimd(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !void {
        if (try self.executeFpSimdHead(insn)) return;
        return self.executeTail(mem, insn, pc_before);
    }

    /// The rest of execute: FP/SIMD data processing, then the remaining
    /// loads/stores and system instructions.
    inline fn executeTail(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !void {
        if ((insn & 0x9ff8_0c00) == 0x0f00_0400) {
            try self.execVectorMoveImmediate(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e00_0400) {
            try self.execVectorDupElement(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e00_0c00) {
            try self.execVectorDup(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e00_1c00) {
            try self.execVectorMoveFromGeneral(insn);
            return;
        }
        if ((insn & 0xffe0_8400) == 0x6e00_0400) {
            try self.execVectorMoveElement(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x5e00_0400) {
            try self.execScalarMoveElement(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e00_2c00) {
            try self.execVectorSignedMoveToGeneral(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x1e27_0000 or (insn & 0xffff_fc00) == 0x9e67_0000 or (insn & 0xffff_fc00) == 0x9eaf_0000) {
            self.execFloatMoveGeneralToScalar(insn);
            return;
        }
        if ((insn & 0xff20_1fe0) == 0x1e20_1000) {
            try self.execFloatMoveImmediate(insn);
            return;
        }
        if ((insn & 0xffa0_0c00) == 0x1e20_0400) {
            self.execFloatConditionalCompare(insn);
            return;
        }
        if ((insn & 0xffa0_0c00) == 0x1e20_0c00) {
            self.execFloatSelect(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x1e20_4000 or (insn & 0xffff_fc00) == 0x1e60_4000) {
            self.execFloatMoveRegister(insn);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e21_4000) {
            self.execFloatNeg(insn);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e21_c000) {
            self.execFloatSqrt(insn);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e24_4000) {
            self.execFloatRound(insn, .nearest_even);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e25_4000) {
            self.execFloatRoundMinus(insn);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e24_c000) {
            self.execFloatRound(insn, .plus);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e25_c000) {
            self.execFloatRound(insn, .zero);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e26_4000) {
            self.execFloatRound(insn, .nearest_away);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x1e27_4000 or (insn & 0xffbf_fc00) == 0x1e27_c000) {
            self.execFloatRound(insn, self.currentFloatRoundMode());
            return;
        }
        // FEAT_FRINTTS (ARMv8.5): FRINT32Z/X, FRINT64Z/X (scalar & vector).
        if ((insn & 0xffbe_7c00) == 0x1e28_4000) {
            self.execFloatRoundIntN(insn);
            return;
        }
        if ((insn & 0x9fbf_ec00) == 0x0e21_e800) {
            try self.execVectorFloatRoundIntN(insn);
            return;
        }
        // FEAT_RDM (ARMv8.1): SQRDMLAH/SQRDMLSH (vector, scalar, by element).
        if ((insn & 0xbf20_f400) == 0x2e00_8400) {
            try self.execSaturatingRoundingDoublingMulAdd(insn, false, false);
            return;
        }
        if ((insn & 0xff20_f400) == 0x7e00_8400) {
            try self.execSaturatingRoundingDoublingMulAdd(insn, false, true);
            return;
        }
        if ((insn & 0xbf00_d400) == 0x2f00_d000) {
            try self.execSaturatingRoundingDoublingMulAdd(insn, true, false);
            return;
        }
        if ((insn & 0xff00_d400) == 0x7f00_d000) {
            try self.execSaturatingRoundingDoublingMulAdd(insn, true, true);
            return;
        }
        // FEAT_DotProd (ARMv8.2/v8.4): SDOT/UDOT (vector & by element).
        if ((insn & 0x9f20_fc00) == 0x0e00_9400) {
            try self.execDotProduct(insn, false);
            return;
        }
        if ((insn & 0x9f00_f400) == 0x0f00_e000) {
            try self.execDotProduct(insn, true);
            return;
        }
        // FEAT_FCMA (ARMv8.3): FCADD, FCMLA (vector & by element; f32/f64).
        if ((insn & 0xbf20_ec00) == 0x2e00_e400) {
            try self.execComplexFloatAdd(insn);
            return;
        }
        if ((insn & 0xbf20_e400) == 0x2e00_c400) {
            try self.execComplexFloatMulAdd(insn, false);
            return;
        }
        if ((insn & 0xbfc0_9400) == 0x2f80_1000) {
            try self.execComplexFloatMulAdd(insn, true);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e00_3c00 or (insn & 0xffff_fc00) == 0x1e26_0000 or (insn & 0xffff_fc00) == 0x9e66_0000 or (insn & 0xffff_fc00) == 0x9eae_0000) {
            try self.execVectorMoveToGeneral(insn);
            return;
        }
        if ((insn & 0x7fbf_0000) == 0x1e02_0000) {
            try self.execFixedConvertToFloat(insn, false);
            return;
        }
        if ((insn & 0x7fbf_0000) == 0x1e03_0000) {
            try self.execFixedConvertToFloat(insn, true);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e22_0000) {
            self.execSignedConvertToFloat(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e23_0000) {
            self.execUnsignedConvertToFloat(insn);
            return;
        }
        if ((insn & 0xff22_7c00) == 0x1e22_4000) {
            try self.execFloatConvertPrecision(insn);
            return;
        }
        if ((insn & 0xdfbf_fc00) == 0x5e21_d800) {
            self.execScalarIntConvertToFloat(insn);
            return;
        }
        if ((insn & 0xdfbf_fc00) == 0x5ea1_b800) {
            self.execScalarFloatConvertToInt(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e38_0000) {
            self.execFloatConvertToSigned(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e39_0000) {
            self.execFloatConvertToUnsigned(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e31_0000) {
            self.execFloatConvertToUnsignedRoundMinus(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e24_0000) {
            self.execFloatConvertToSignedRounded(insn, .nearest_away);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e25_0000) {
            self.execFloatConvertToUnsignedRounded(insn, .nearest_away);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e28_0000) {
            self.execFloatConvertToSignedRounded(insn, .plus);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e29_0000) {
            self.execFloatConvertToUnsignedRounded(insn, .plus);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e30_0000) {
            self.execFloatConvertToSignedRounded(insn, .minus);
            return;
        }
        if ((insn & 0xffe0_fc07) == 0x1e20_2000 or (insn & 0xffe0_fc07) == 0x1e60_2000) {
            self.execFloatCompare(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_0800) {
            self.execFloatMul(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_8800) {
            self.execFloatNegMul(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_1800) {
            self.execFloatDiv(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_2800) {
            self.execFloatAdd(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_3800) {
            self.execFloatSub(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_4800) {
            self.execFloatMinMax(insn, .max, false);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_5800) {
            self.execFloatMinMax(insn, .min, false);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_6800) {
            self.execFloatMinMax(insn, .max, true);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_7800) {
            self.execFloatMinMax(insn, .min, true);
            return;
        }
        if ((insn & 0xff00_0000) == 0x1f00_0000) {
            try self.execFloatMulAdd(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x1e20_c000 or (insn & 0xffff_fc00) == 0x1e60_c000) {
            self.execFloatAbs(insn);
            return;
        }
        if ((insn & 0xbf00_0000) == 0x0c00_0000) {
            try self.execVectorMultipleStructure(mem, insn);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4c40_7000) {
            try self.execVectorLd1(mem, insn, 1, false);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4c40_a000) {
            try self.execVectorLd1(mem, insn, 2, false);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x4d60_e800) {
            try self.execVectorLd4r(mem, insn, false);
            return;
        }
        if (isVectorLd1r(insn)) {
            try self.execVectorLd1r(mem, insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x4dff_e800) {
            try self.execVectorLd4r(mem, insn, true);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4cdf_7000) {
            try self.execVectorLd1(mem, insn, 1, true);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4cdf_a000) {
            try self.execVectorLd1(mem, insn, 2, true);
            return;
        }
        if ((insn & 0xbf00_0000) == 0x0d00_0000) {
            try self.execVectorSingleStructure(mem, insn);
            return;
        }
        if ((insn & 0xbfe0_8400) == 0x2e00_0000) {
            try self.execVectorExtract(insn);
            return;
        }
        if ((insn & 0xbf20_8c00) == 0x0e00_0000) {
            try self.execVectorTableLookup(insn);
            return;
        }
        if ((insn & 0xbf20_8c00) == 0x0e00_0800) {
            try self.execVectorPermute(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e21_2800) {
            try self.execVectorNarrow(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e20_1c00) {
            self.execVectorAnd(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0e60_1c00) {
            self.execVectorBic(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0ea0_1c00) {
            self.execVectorOrr(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x0ee0_1c00) {
            self.execVectorOrn(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x2e20_1c00) {
            self.execVectorEor(insn);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x0e20_1800) {
            self.execVectorRev16(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_0800) {
            try self.execVectorRev64(insn);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e20_0800) {
            self.execVectorRev32(insn);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x0e20_5800) {
            self.execVectorCountBits(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_4800) {
            try self.execVectorCountLeading(insn, true);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_4800) {
            try self.execVectorCountLeading(insn, false);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_2800) {
            try self.execVectorPairwiseAddLong(insn, true, false);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_2800) {
            try self.execVectorPairwiseAddLong(insn, false, false);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_6800) {
            try self.execVectorPairwiseAddLong(insn, true, true);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_6800) {
            try self.execVectorPairwiseAddLong(insn, false, true);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x2e20_5800) {
            self.execVectorNot(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e31_b800) {
            try self.execVectorAddAcross(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e30_a800) {
            try self.execVectorMinMaxAcross(insn, .signed_max);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e30_a800) {
            try self.execVectorMinMaxAcross(insn, .unsigned_max);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e31_a800) {
            try self.execVectorMinMaxAcross(insn, .signed_min);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e31_a800) {
            try self.execVectorMinMaxAcross(insn, .unsigned_min);
            return;
        }
        if ((insn & 0x9f3f_fc00) == 0x0e30_3800) {
            try self.execVectorAddLongAcross(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x5ef1_b800) {
            self.execScalarAddPairwise(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x5ee0_8400) {
            self.execScalarVectorAdd(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x7ee0_8400) {
            self.execScalarVectorSub(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x5ee0_b800) {
            self.execScalarAbs(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x7ee0_b800) {
            self.execScalarNeg(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x5ee0_9800) {
            self.execScalarCompareZero(insn, .eq);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x5ee0_8800) {
            self.execScalarCompareZero(insn, .gt);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x7ee0_8800) {
            self.execScalarCompareZero(insn, .ge);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x5ee0_a800) {
            self.execScalarCompareZero(insn, .lt);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x7ee0_9800) {
            self.execScalarCompareZero(insn, .le);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x7ee0_8c00) {
            self.execScalarCompareRegister(insn, .eq);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x5ee0_8c00) {
            self.execScalarCompareRegister(insn, .test_bits);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x5ee0_3400) {
            self.execScalarCompareRegister(insn, .signed_gt);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x5ee0_3c00) {
            self.execScalarCompareRegister(insn, .signed_ge);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x7ee0_3400) {
            self.execScalarCompareRegister(insn, .unsigned_hi);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x7ee0_3c00) {
            self.execScalarCompareRegister(insn, .unsigned_hs);
            return;
        }
        if ((insn & 0xff80_fc00) == 0x5f00_0400) {
            try self.execScalarShiftRightImmediate(insn, true);
            return;
        }
        if ((insn & 0xff80_fc00) == 0x7f00_0400) {
            try self.execScalarShiftRightImmediate(insn, false);
            return;
        }
        if ((insn & 0xff80_fc00) == 0x5f00_5400) {
            try self.execScalarShiftLeftImmediate(insn);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_0400) {
            try self.execVectorShiftRightImmediate(insn, true, false, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_0400) {
            try self.execVectorShiftRightImmediate(insn, false, false, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_1400) {
            try self.execVectorShiftRightImmediate(insn, true, false, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_1400) {
            try self.execVectorShiftRightImmediate(insn, false, false, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_2400) {
            try self.execVectorShiftRightImmediate(insn, true, true, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_2400) {
            try self.execVectorShiftRightImmediate(insn, false, true, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_3400) {
            try self.execVectorShiftRightImmediate(insn, true, true, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_3400) {
            try self.execVectorShiftRightImmediate(insn, false, true, true);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x0f00_8000) {
            try self.execVectorMultiplyByElement(insn);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_5400) {
            try self.execVectorShiftLeftImmediate(insn);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_5400) {
            try self.execVectorShiftLeftInsertImmediate(insn);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_a400) {
            try self.execVectorShiftLeftLongImmediate(insn, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_a400) {
            try self.execVectorShiftLeftLongImmediate(insn, false);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e21_3800) {
            try self.execVectorShiftLeftLongByWidth(insn);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_4400) {
            try self.execVectorShiftRightInsertImmediate(insn);
            return;
        }
        if ((insn & 0xbf80_f400) == 0x0f00_8400) {
            try self.execVectorShiftRightNarrowImmediate(insn);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x0f00_c000) {
            try self.execVectorSaturatingDoublingMultiplyHighByElement(insn, false);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x0f00_d000) {
            try self.execVectorSaturatingDoublingMultiplyHighByElement(insn, true);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x2f00_0000) {
            try self.execVectorMultiplyAccumulateByElement(insn, false);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x2f00_4000) {
            try self.execVectorMultiplyAccumulateByElement(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_4400) {
            self.execVectorShiftByVector(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_4400) {
            self.execVectorShiftByVector(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_4000) {
            try self.execVectorAddSubNarrowHigh(insn, false, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_4000) {
            try self.execVectorAddSubNarrowHigh(insn, false, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_6000) {
            try self.execVectorAddSubNarrowHigh(insn, true, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_6000) {
            try self.execVectorAddSubNarrowHigh(insn, true, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_0000) {
            try self.execVectorAddSubLong(insn, true, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_0000) {
            try self.execVectorAddSubLong(insn, false, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_2000) {
            try self.execVectorAddSubLong(insn, true, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_2000) {
            try self.execVectorAddSubLong(insn, false, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_1000) {
            try self.execVectorAddSubWide(insn, true, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_1000) {
            try self.execVectorAddSubWide(insn, false, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_3000) {
            try self.execVectorAddSubWide(insn, true, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_3000) {
            try self.execVectorAddSubWide(insn, false, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_8000) {
            try self.execVectorMultiplyLongAccumulate(insn, true, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_8000) {
            try self.execVectorMultiplyLongAccumulate(insn, false, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_a000) {
            try self.execVectorMultiplyLongAccumulate(insn, true, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_a000) {
            try self.execVectorMultiplyLongAccumulate(insn, false, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_c000) {
            try self.execVectorMultiplyLong(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_c000) {
            try self.execVectorMultiplyLong(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_e000) {
            try self.execVectorPolynomialMultiplyLong(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_9c00) {
            try self.execVectorPolynomialMultiply(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_9400) {
            try self.execVectorMultiplyAccumulate(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_9400) {
            try self.execVectorMultiplyAccumulate(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_9c00) {
            try self.execVectorMultiplyElements(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_8400) {
            self.execVectorAddElements(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_8400) {
            self.execVectorSubElements(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_0c00) {
            try self.execVectorSaturatingAddSub(insn, true, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_0c00) {
            try self.execVectorSaturatingAddSub(insn, false, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_2c00) {
            try self.execVectorSaturatingAddSub(insn, true, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_2c00) {
            try self.execVectorSaturatingAddSub(insn, false, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_bc00) {
            self.execVectorAddPairwise(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_9800) {
            self.execVectorCompareEqualZero(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_8800) {
            self.execVectorCompareGreaterThanZero(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_8800) {
            self.execVectorCompareGreaterEqualZero(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_a800) {
            self.execVectorCompareLessThanZero(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_b800) {
            try self.execVectorAbs(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_b800) {
            try self.execVectorNeg(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_8c00) {
            self.execVectorCompareEqual(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_8c00) {
            self.execVectorCompareTestBits(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_3400) {
            self.execVectorCompareSigned(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_3c00) {
            self.execVectorCompareSigned(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_3c00) {
            self.execVectorCompareHigherSame(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_3400) {
            self.execVectorCompareHigher(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_6400) {
            try self.execVectorMinMaxElements(insn, true, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_6400) {
            try self.execVectorMinMaxElements(insn, false, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_6c00) {
            try self.execVectorMinMaxElements(insn, true, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_6c00) {
            try self.execVectorMinMaxElements(insn, false, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_e400) {
            try self.execVectorFloatCompare(insn, .eq);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_e400) {
            try self.execVectorFloatCompare(insn, .ge);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2ea0_e400) {
            try self.execVectorFloatCompare(insn, .gt);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea0_f800) {
            try self.execVectorFloatUnary(insn, .abs);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea0_f800) {
            try self.execVectorFloatUnary(insn, .neg);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea1_f800) {
            try self.execVectorFloatUnary(insn, .sqrt);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_d800) {
            try self.execVectorIntConvertToFloat(insn, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e21_d800) {
            try self.execVectorIntConvertToFloat(insn, true);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_d400) {
            try self.execVectorFloatBinary(insn, .add);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0ea0_d400) {
            try self.execVectorFloatBinary(insn, .sub);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_dc00) {
            try self.execVectorFloatBinary(insn, .mul);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_fc00) {
            try self.execVectorFloatBinary(insn, .div);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2ea0_d400) {
            try self.execVectorFloatBinary(insn, .abd);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x7ea0_d400) {
            self.execScalarFloatBinary(insn, .abd);
            return;
        }
        if ((insn & 0xff80_f400) == 0x5f80_9000) {
            try self.execScalarFloatMultiplyByElement(insn);
            return;
        }
        if ((insn & 0xbf80_f400) == 0x0f80_9000) {
            try self.execVectorFloatMultiplyByElement(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_a400) {
            self.execVectorUnsignedMaxPairwise(insn);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_ac00) {
            self.execVectorUnsignedMinPairwise(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x2ea0_1c00) {
            self.execVectorBit(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x2e60_1c00) {
            self.execVectorBsl(insn);
            return;
        }
        if ((insn & 0xbfe0_fc00) == 0x2ee0_1c00) {
            self.execVectorBif(insn);
            return;
        }
        if ((insn & 0xbfff_ffe0) == 0x2f00_b5e0) {
            self.execVectorBicImmediate(insn);
            return;
        }
        // Baseline Advanced SIMD / FP forms (see the "Advanced SIMD: baseline" helpers).
        if ((insn & 0xbf20_fc00) == 0x0e20_0400) {
            try self.execVectorHalving(insn, .add);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_0400) {
            try self.execVectorHalving(insn, .add);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_1400) {
            try self.execVectorHalving(insn, .rounding_add);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_1400) {
            try self.execVectorHalving(insn, .rounding_add);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_2400) {
            try self.execVectorHalving(insn, .sub);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_2400) {
            try self.execVectorHalving(insn, .sub);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_7400) {
            try self.execVectorAbsoluteDifference(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_7400) {
            try self.execVectorAbsoluteDifference(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_7c00) {
            try self.execVectorAbsoluteDifference(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_7c00) {
            try self.execVectorAbsoluteDifference(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_b400) {
            try self.execSaturatingDoublingMultiplyHigh(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_b400) {
            try self.execSaturatingDoublingMultiplyHigh(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_a400) {
            try self.execVectorSignedMinMaxPairwise(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_ac00) {
            try self.execVectorSignedMinMaxPairwise(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_7000) {
            try self.execVectorAbsoluteDifferenceLong(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_7000) {
            try self.execVectorAbsoluteDifferenceLong(insn, false);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x0e20_5000) {
            try self.execVectorAbsoluteDifferenceLong(insn, true);
            return;
        }
        if ((insn & 0xbf20_fc00) == 0x2e20_5000) {
            try self.execVectorAbsoluteDifferenceLong(insn, true);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x5e20_0c00) {
            self.execScalarSaturatingAddSub(insn, false);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x7e20_0c00) {
            self.execScalarSaturatingAddSub(insn, false);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x5e20_2c00) {
            self.execScalarSaturatingAddSub(insn, true);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x7e20_2c00) {
            self.execScalarSaturatingAddSub(insn, true);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x5e20_b400) {
            try self.execSaturatingDoublingMultiplyHigh(insn, true);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x7e20_b400) {
            try self.execSaturatingDoublingMultiplyHigh(insn, true);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_7800) {
            try self.execSaturatingAbsNeg(insn, false);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_7800) {
            try self.execSaturatingAbsNeg(insn, false);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e20_3800) {
            try self.execVectorSaturatingAccumulateMixed(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_3800) {
            try self.execVectorSaturatingAccumulateMixed(insn);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x0e21_4800) {
            try self.execVectorSaturatingNarrow(insn, .signed);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e21_4800) {
            try self.execVectorSaturatingNarrow(insn, .unsigned);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e21_2800) {
            try self.execVectorSaturatingNarrow(insn, .signed_to_unsigned);
            return;
        }
        if ((insn & 0xbf3f_fc00) == 0x2e20_9800) {
            try self.execVectorCompareLessEqualZero(insn);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x2e60_5800) {
            self.execVectorReverseBits(insn);
            return;
        }
        if ((insn & 0xff3f_fc00) == 0x5e20_7800) {
            try self.execSaturatingAbsNeg(insn, true);
            return;
        }
        if ((insn & 0xff3f_fc00) == 0x7e20_7800) {
            try self.execSaturatingAbsNeg(insn, true);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_7800) {
            self.execVectorFloatConvertLong(insn);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_6800) {
            self.execVectorFloatConvertNarrow(insn);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_8800) {
            try self.execVectorFloatRound(insn, .nearest_even);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_9800) {
            try self.execVectorFloatRound(insn, .minus);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea1_8800) {
            try self.execVectorFloatRound(insn, .plus);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea1_9800) {
            try self.execVectorFloatRound(insn, .zero);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e21_8800) {
            try self.execVectorFloatRound(insn, .nearest_away);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e21_9800) {
            try self.execVectorFloatRound(insn, self.currentFloatRoundMode());
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea1_9800) {
            try self.execVectorFloatRound(insn, self.currentFloatRoundMode());
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_a800) {
            try self.execFloatToIntRounded(insn, .nearest_even, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e21_a800) {
            try self.execFloatToIntRounded(insn, .nearest_even, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_b800) {
            try self.execFloatToIntRounded(insn, .minus, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e21_b800) {
            try self.execFloatToIntRounded(insn, .minus, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0e21_c800) {
            try self.execFloatToIntRounded(insn, .nearest_away, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2e21_c800) {
            try self.execFloatToIntRounded(insn, .nearest_away, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea1_a800) {
            try self.execFloatToIntRounded(insn, .plus, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea1_a800) {
            try self.execFloatToIntRounded(insn, .plus, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea1_b800) {
            try self.execFloatToIntRounded(insn, .zero, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea1_b800) {
            try self.execFloatToIntRounded(insn, .zero, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea0_c800) {
            try self.execFloatCompareZero(insn, .gt, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea0_d800) {
            try self.execFloatCompareZero(insn, .eq, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x0ea0_e800) {
            try self.execFloatCompareZero(insn, .lt, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea0_c800) {
            try self.execFloatCompareZero(insn, .ge, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea0_d800) {
            try self.execFloatCompareZero(insn, .le, false);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5e21_a800) {
            try self.execFloatToIntRounded(insn, .nearest_even, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7e21_a800) {
            try self.execFloatToIntRounded(insn, .nearest_even, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5e21_b800) {
            try self.execFloatToIntRounded(insn, .minus, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7e21_b800) {
            try self.execFloatToIntRounded(insn, .minus, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5e21_c800) {
            try self.execFloatToIntRounded(insn, .nearest_away, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7e21_c800) {
            try self.execFloatToIntRounded(insn, .nearest_away, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5ea1_a800) {
            try self.execFloatToIntRounded(insn, .plus, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7ea1_a800) {
            try self.execFloatToIntRounded(insn, .plus, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5ea0_c800) {
            try self.execFloatCompareZero(insn, .gt, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5ea0_d800) {
            try self.execFloatCompareZero(insn, .eq, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5ea0_e800) {
            try self.execFloatCompareZero(insn, .lt, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7ea0_c800) {
            try self.execFloatCompareZero(insn, .ge, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7ea0_d800) {
            try self.execFloatCompareZero(insn, .le, true);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_cc00) {
            try self.execVectorFloatThreeSame(insn, .fmla, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0ea0_cc00) {
            try self.execVectorFloatThreeSame(insn, .fmls, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_f400) {
            try self.execVectorFloatThreeSame(insn, .max, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0ea0_f400) {
            try self.execVectorFloatThreeSame(insn, .min, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_c400) {
            try self.execVectorFloatThreeSame(insn, .maxnm, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0ea0_c400) {
            try self.execVectorFloatThreeSame(insn, .minnm, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_dc00) {
            try self.execVectorFloatThreeSame(insn, .mulx, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0e20_fc00) {
            try self.execVectorFloatThreeSame(insn, .recps, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x0ea0_fc00) {
            try self.execVectorFloatThreeSame(insn, .rsqrts, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_ec00) {
            try self.execVectorFloatThreeSame(insn, .acge, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2ea0_ec00) {
            try self.execVectorFloatThreeSame(insn, .acgt, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_d400) {
            try self.execFloatPairwise(insn, .add, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_f400) {
            try self.execFloatPairwise(insn, .max, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2ea0_f400) {
            try self.execFloatPairwise(insn, .min, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2e20_c400) {
            try self.execFloatPairwise(insn, .maxnm, false);
            return;
        }
        if ((insn & 0xbfa0_fc00) == 0x2ea0_c400) {
            try self.execFloatPairwise(insn, .minnm, false);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x5e20_e400) {
            try self.execVectorFloatThreeSame(insn, .eq, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x7e20_e400) {
            try self.execVectorFloatThreeSame(insn, .ge, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x7ea0_e400) {
            try self.execVectorFloatThreeSame(insn, .gt, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x7e20_ec00) {
            try self.execVectorFloatThreeSame(insn, .acge, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x7ea0_ec00) {
            try self.execVectorFloatThreeSame(insn, .acgt, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x5e20_dc00) {
            try self.execVectorFloatThreeSame(insn, .mulx, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x5e20_fc00) {
            try self.execVectorFloatThreeSame(insn, .recps, true);
            return;
        }
        if ((insn & 0xffa0_fc00) == 0x5ea0_fc00) {
            try self.execVectorFloatThreeSame(insn, .rsqrts, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7e30_d800) {
            try self.execFloatPairwise(insn, .add, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7e30_c800) {
            try self.execFloatPairwise(insn, .maxnm, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7eb0_c800) {
            try self.execFloatPairwise(insn, .minnm, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7e30_f800) {
            try self.execFloatPairwise(insn, .max, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7eb0_f800) {
            try self.execFloatPairwise(insn, .min, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_9400) {
            try self.execVectorSaturatingShiftRightNarrow(insn, .signed, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_9c00) {
            try self.execVectorSaturatingShiftRightNarrow(insn, .signed, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_9400) {
            try self.execVectorSaturatingShiftRightNarrow(insn, .unsigned, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_9c00) {
            try self.execVectorSaturatingShiftRightNarrow(insn, .unsigned, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_8400) {
            try self.execVectorSaturatingShiftRightNarrow(insn, .signed_to_unsigned, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_8c00) {
            try self.execVectorSaturatingShiftRightNarrow(insn, .signed_to_unsigned, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_6400) {
            try self.execVectorSaturatingShiftLeftImmediate(insn, .signed_to_unsigned);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_7400) {
            try self.execVectorSaturatingShiftLeftImmediate(insn, .signed);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_7400) {
            try self.execVectorSaturatingShiftLeftImmediate(insn, .unsigned);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_e400) {
            try self.execVectorFixedToFloat(insn, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_e400) {
            try self.execVectorFixedToFloat(insn, true);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x0f00_fc00) {
            try self.execVectorFloatToFixed(insn, false);
            return;
        }
        if ((insn & 0xbf80_fc00) == 0x2f00_fc00) {
            try self.execVectorFloatToFixed(insn, true);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x0f00_2000) {
            try self.execVectorLongByElement(insn, .mlal);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x2f00_2000) {
            try self.execVectorLongByElement(insn, .mlal);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x0f00_6000) {
            try self.execVectorLongByElement(insn, .mlsl);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x2f00_6000) {
            try self.execVectorLongByElement(insn, .mlsl);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x0f00_a000) {
            try self.execVectorLongByElement(insn, .mull);
            return;
        }
        if ((insn & 0xbf00_f400) == 0x2f00_a000) {
            try self.execVectorLongByElement(insn, .mull);
            return;
        }
        if ((insn & 0xbf80_f400) == 0x0f80_1000) {
            try self.execVectorFloatMultiplyAccumulateByElement(insn, false);
            return;
        }
        if ((insn & 0xbf80_f400) == 0x0f80_5000) {
            try self.execVectorFloatMultiplyAccumulateByElement(insn, true);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e20_0000) {
            self.execFloatConvertToSignedRounded(insn, .nearest_even);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e21_0000) {
            self.execFloatConvertToUnsignedRounded(insn, .nearest_even);
            return;
        }
        if ((insn & 0x7fbf_0000) == 0x1e18_0000) {
            try self.execFloatToFixedGeneral(insn);
            return;
        }
        if ((insn & 0x7fbf_0000) == 0x1e19_0000) {
            try self.execFloatToFixedGeneral(insn);
            return;
        }
        // Saturating and rounding shifts by register: SRSHL/URSHL,
        // SQSHL/UQSHL, SQRSHL/UQRSHL (vector; SSHL/USHL are matched above),
        // and all eight scalar forms.
        if ((insn & 0x9f20_e400) == 0x0e20_4400) {
            try self.execShiftByRegister(insn, false);
            return;
        }
        if ((insn & 0xdf20_e400) == 0x5e20_4400) {
            try self.execShiftByRegister(insn, true);
            return;
        }
        // SQDMULL/SQDMLAL/SQDMLSL: vector, scalar, and by element.
        if ((insn & 0xbf20_9c00) == 0x0e20_9000) {
            try self.execSaturatingDoublingLong(insn, false, false);
            return;
        }
        if ((insn & 0xff20_9c00) == 0x5e20_9000) {
            try self.execSaturatingDoublingLong(insn, false, true);
            return;
        }
        if ((insn & 0xbf00_3400) == 0x0f00_3000) {
            try self.execSaturatingDoublingLong(insn, true, false);
            return;
        }
        if ((insn & 0xff00_3400) == 0x5f00_3000) {
            try self.execSaturatingDoublingLong(insn, true, true);
            return;
        }
        // FMULX (by element), vector and scalar.
        if ((insn & 0xbf80_f400) == 0x2f80_9000) {
            try self.execFloatMulxByElement(insn, false);
            return;
        }
        if ((insn & 0xff80_f400) == 0x7f80_9000) {
            try self.execFloatMulxByElement(insn, true);
            return;
        }
        // Reciprocal and reciprocal square root estimates, FRECPX.
        if ((insn & 0xbfbf_fc00) == 0x0ea1_d800) {
            try self.execFloatEstimate(insn, .recip, false);
            return;
        }
        if ((insn & 0xbfbf_fc00) == 0x2ea1_d800) {
            try self.execFloatEstimate(insn, .rsqrt, false);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5ea1_d800) {
            try self.execFloatEstimate(insn, .recip, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x7ea1_d800) {
            try self.execFloatEstimate(insn, .rsqrt, true);
            return;
        }
        if ((insn & 0xffbf_fc00) == 0x5ea1_f800) {
            try self.execFloatEstimate(insn, .exponent, true);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x0ea1_c800) {
            self.execUnsignedEstimate(insn, false);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x2ea1_c800) {
            self.execUnsignedEstimate(insn, true);
            return;
        }
        // FCVTXN/FCVTXN2 (vector) and FCVTXN (scalar): round to odd.
        if ((insn & 0xbfff_fc00) == 0x2e61_6800) {
            self.execFloatConvertNarrowOdd(insn, false);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x7e61_6800) {
            self.execFloatConvertNarrowOdd(insn, true);
            return;
        }
        // FMAXV/FMINV/FMAXNMV/FMINNMV (single precision, 4S).
        if ((insn & 0xff7f_cc00) == 0x6e30_c800) {
            try self.execFloatMinMaxAcross(insn);
            return;
        }
        // Scalar forms defined as element 0 of the vector operation.
        if (try self.execScalarViaVector(insn)) return;
        if ((insn & 0x3f00_0000) == 0x3d00_0000) {
            try self.execVectorLoadStoreUnsigned(mem, insn);
            return;
        }
        if ((insn & 0x3f20_0000) == 0x3c00_0000) {
            try self.execVectorLoadStoreUnscaled(mem, insn);
            return;
        }
        if ((insn & 0x3f00_0000) == 0x0800_0000) {
            try self.execLoadStoreExclusive(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0000) {
            try self.execAtomicMemory(mem, insn);
            return;
        }
        if ((insn & 0x3f20_0c00) == 0x1900_0000) {
            try self.execLoadStoreRcpc2(mem, insn);
            return;
        }
        if ((insn & 0x3b00_0000) == 0x1800_0000) {
            try self.execLoadLiteral(mem, insn, pc_before);
            return;
        }
        if ((insn & 0x3b00_0000) == 0x3900_0000) {
            try self.execLoadStoreUnsigned(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0000) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0400) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0c00) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0800) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0800 and (insn & 0x0400_0000) != 0) {
            try self.execVectorLoadStoreRegisterOffset(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0800) {
            try self.execLoadStoreRegisterOffset(mem, insn);
            return;
        }
        if ((insn & 0x3a00_0000) == 0x2800_0000) {
            try self.execLoadStorePair(mem, insn);
            return;
        }
        if ((insn & 0x1e00_0000) == 0x1a00_0000) {
            try self.execDataProcessingRegister(insn);
            return;
        }
        if ((insn & 0xfff0_0000) == 0xd530_0000) {
            try self.execMrs(@intCast(insn & 0x1f), @intCast((insn >> 5) & 0xffff));
            return;
        }
        if ((insn & 0xfff0_0000) == 0xd510_0000) {
            try self.execMsr(@intCast(insn & 0x1f), @intCast((insn >> 5) & 0xffff));
            return;
        }
        if ((insn & 0xff00_0000) == 0xd500_0000) {
            try self.execSystemInstruction(mem, insn);
            return;
        }
        return error.UnsupportedInstruction;
    }

    fn decodedBlockFor(self: *Cpu, mem: *memory.MachineMemory, pc: u64) !*DecodedBlock {
        const cache = self.decoded_cache;
        const set_index = decodedBlockSetIndex(pc);
        const set_base = set_index * decoded_block_cache_ways;
        var empty: ?*DecodedBlock = null;
        var collision = false;
        inline for (0..decoded_block_cache_ways) |way| {
            const entry = &cache.blocks[set_base + way];
            const write_epoch = if (self.smpShared() != null)
                @atomicLoad(u64, &self.code_write_epoch[codeWriteSlot(entry.paddr)], .acquire)
            else
                self.code_write_epoch[codeWriteSlot(entry.paddr)];
            if (entry.tag == pc and
                (entry.validity == self.block_validity or
                    (entry.current_el == self.current_el and
                        write_epoch <= entry.decoded_epoch and
                        self.revalidateDecodedBlock(mem, entry, pc))))
            {
                if (cpu_profile_options.enabled) if (self.insn_profile) |insn_profile| insn_profile.recordDecodedBlock(entry.len, true, false, false);
                return entry;
            }
            if (entry.tag == tlb_invalid_tag) {
                if (empty == null) empty = entry;
            } else {
                collision = true;
            }
        }
        const victim = empty orelse blk: {
            const way: usize = cache.replacement[set_index] % decoded_block_cache_ways;
            cache.replacement[set_index] = @intCast((way + 1) % decoded_block_cache_ways);
            break :blk &cache.blocks[set_base + way];
        };
        const eviction = victim.tag != tlb_invalid_tag;
        self.decoded_fills +%= 1;
        if (eviction and victim.tag != pc) self.decoded_conflicts +%= 1;
        try self.fillDecodedBlock(mem, victim, pc);
        if (cpu_profile_options.enabled) if (self.insn_profile) |insn_profile| insn_profile.recordDecodedBlock(victim.len, false, collision, eviction);
        return victim;
    }

    fn fillDecodedBlock(self: *Cpu, mem: *memory.MachineMemory, block: *DecodedBlock, pc: u64) !void {
        block.tag = tlb_invalid_tag;
        block.len = 0;
        // Before the code is read, so a TLBI for this page from here on
        // finds the mark.
        self.markDecodedVpage(pc);

        const vtag = self.pageCacheTag(pc);
        const page_offset: usize = @intCast(pc & min_page_mask);
        const page_remaining = min_page_size - page_offset;
        const page_insns = page_remaining / @sizeOf(u32);
        const limit = @min(decoded_block_max_insns, page_insns);
        var cursor = pc;
        var len: usize = 0;
        while (len < limit) : (len += 1) {
            const insn = self.fetchCodeWord(mem, cursor) catch |err| {
                if (len == 0) return err;
                break;
            };
            const decoded = decodeInsnPayload(insn);
            block.insns[len] = decoded;
            cursor +%= 4;
            if (decodedKindTerminates(decoded.kind())) {
                len += 1;
                break;
            }
        }

        block.tag = pc;
        block.cache_epoch = self.cache_epoch;
        block.decoded_epoch = self.decoded_epoch;
        block.validity = self.block_validity;
        block.current_el = self.current_el;
        block.len = @intCast(len);
        block.trace_kind = if (cpu_profile_options.trace_fusion_enabled) classifyDecodedTrace(self.current_el, block) else .none;
        block.exec_kind = classifyDecodedExec(self.current_el, block);
        block.dispatch = classifyDecodedDispatch(pc, block);
        block.is_aot = false;
        block.is_hw_simd = false;
        block.links = .{};
        if (threaded_dispatch and (block.dispatch == .user_scalar or block.dispatch == .general)) {
            const table = if (block.dispatch == .user_scalar) &threaded_handler_table else &threaded_general_handler_table;
            for (block.insns[0..block.len], block.handlers[0..block.len]) |decoded, *handler| {
                handler.* = table[@backingInt(decoded.kind())];
            }
            block.handlers[block.len] = &threadedBlockEnd;
            if (superinstructions) {
                const user = block.dispatch == .user_scalar;
                var i: usize = 0;
                while (i + 1 < block.len) {
                    const a = @backingInt(block.insns[i].kind());
                    const b = @backingInt(block.insns[i + 1].kind());
                    const pair = if (user) fused_pair_index[a][b] else general_fused_pair_index[a][b];
                    if (pair != 0) {
                        block.handlers[i] = if (user) fused_handlers[pair - 1] else general_fused_handlers[pair - 1];
                        self.fused_installed +%= 1;
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
            }
            // The region check reads the block's code page, so the code cache
            // must still point at it. On ARM64-on-ARM64 fast mode, let EL0
            // FP/SIMD/Crypto blocks (whether user_scalar or general) execute on
            // hardware via FastEngine instead of software-emulated Zig AOT handlers.
            const prefer_hw_simd = (comptime fast_engine.enabled) and self.fast_enabled and
                block.current_el == 0 and blk: {
                for (block.insns[0..block.len]) |decoded| {
                    if (decoded.kind() == .fp_simd) break :blk true;
                }
                break :blk false;
            };
            block.is_hw_simd = prefer_hw_simd;
            if (aot_profile_enabled) {
                block.profile_slot = 0;
                if (!prefer_hw_simd) if (self.aot_profile) |counts| {
                    block.profile_slot = counts.slotFor(block, self.smpShared() != null);
                };
            }
            if (aot_blocks.len > 0 and self.aot_enabled and !prefer_hw_simd and self.code_cache_vtag == vtag) {
                if (findAotHandler(block, self.code_cache_page_ptr)) |handler| {
                    block.handlers[0] = handler;
                    block.is_aot = true;
                    self.aot_blocks_installed +%= 1;
                }
            }
        }
        // Only keep blocks whose code page is tracked, so stores invalidate them.
        if (self.code_cache_vtag != vtag or !self.trackDecodedCodePage(self.code_cache_paddr_base)) {
            block.tag = tlb_invalid_tag;
        } else if (self.smpShared() != null) {
            // Another CPU may have stored to the code between the fetch and
            // the tracking bit: fence and re-verify every word; if any changed,
            // re-fill so we never execute a torn block.
            smp.fenceFull();
            const page = self.code_cache_page_ptr;
            var changed = false;
            for (block.insns[0..block.len], 0..) |decoded, i| {
                const offset = page_offset + i * 4;
                if (std.mem.readInt(u32, page[offset..][0..4], .little) != decoded.insn) {
                    changed = true;
                    break;
                }
            }
            if (changed) {
                block.tag = tlb_invalid_tag;
                return self.fillDecodedBlock(mem, block, pc);
            }
        }
        block.paddr = self.code_cache_paddr_base | (pc & min_page_mask);
    }

    fn classifyDecodedDispatch(pc: u64, block: *const DecodedBlock) DecodedBlockDispatch {
        if (block.len == 0) return .empty;
        if (cpu_profile_options.kernel_helper_fastpath_enabled and
            !cpu_profile_options.enabled and
            !cpu_profile_options.runtime_debug_trace_enabled)
        {
            switch (pc) {
                hot_kernel_preempt_helper_pc => return .kernel_preempt_helper,
                hot_kernel_preempt_wrapper_one_arg_pc => return .kernel_preempt_wrapper_one_arg,
                hot_kernel_preempt_wrapper_two_arg_pc => return .kernel_preempt_wrapper_two_arg,
                else => {},
            }
        }
        if (cpu_profile_options.trace_fusion_enabled and block.trace_kind != .none) return .trace;
        return if (block.exec_kind == .user_scalar) .user_scalar else .general;
    }

    inline fn decodedBlockValid(self: *const Cpu, block: *const DecodedBlock, pc: u64) bool {
        return block.tag == pc and block.validity == self.block_validity;
    }

    /// Follows `prev`'s successor hints to the block for `pc`, if still valid.
    inline fn chainedDecodedBlock(self: *const Cpu, prev: ?*BlockLinks, pc: u64) ?*DecodedBlock {
        const from = prev orelse return null;
        inline for (0..2) |slot| {
            if (from.pc[slot] == pc) {
                const candidate = from.block[slot];
                if (self.decodedBlockValid(candidate, pc)) return candidate;
                return null;
            }
        }
        return null;
    }

    inline fn linkDecodedBlock(prev: ?*BlockLinks, pc: u64, next: *DecodedBlock) void {
        const from = prev orelse return;
        from.pc[1] = from.pc[0];
        from.block[1] = from.block[0];
        from.pc[0] = pc;
        from.block[0] = next;
    }

    inline fn decodedBlockSetIndex(pc: u64) usize {
        const word = pc >> 2;
        const page = pc >> page_shift;
        return @intCast((word ^ page ^ (page >> 10)) & (decoded_block_cache_sets - 1));
    }

    inline fn classifyDecodedTrace(current_el: u2, block: *const DecodedBlock) DecodedTraceKind {
        if (cpu_profile_options.helper_trace_fusion_enabled and
            block.len == 3 and
            block.insns[0].kind() == .ldp_u64 and
            block.insns[1].kind() == .nop and
            decodedKindIsBranchReturn(block.insns[2].kind()))
        {
            return .load_return_3;
        }
        if (cpu_profile_options.helper_trace_fusion_enabled and
            block.len == 7 and
            block.insns[0].kind() == .logical_shifted_register and
            block.insns[1].kind() == .ldp_u64 and
            block.insns[2].kind() == .ldp_u64 and
            block.insns[3].kind() == .ldr_u64_unsigned and
            block.insns[4].kind() == .ldp_u64 and
            block.insns[5].kind() == .nop and
            decodedKindIsBranchReturn(block.insns[6].kind()))
        {
            return .logical_load_return_7;
        }
        if (current_el == 0) {
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 7 and
                block.insns[0].kind() == .adr and
                block.insns[1].kind() == .ldr_u64_unsigned and
                block.insns[2].kind() == .ldr_u64_unsigned and
                block.insns[3].kind() == .ldr_u64_unsigned and
                decodedKindIsAddSubShiftedRegister(block.insns[4].kind()) and
                block.insns[5].kind() == .move_wide and
                decodedKindIsBranchConditional(block.insns[6].kind()))
            {
                return .user_adr_loads_cmp_7;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 12 and
                decodedKindIsAddSubImmediate(block.insns[0].kind()) and
                decodedKindIsAddSubImmediate(block.insns[1].kind()) and
                block.insns[2].kind() == .adr and
                block.insns[3].kind() == .ldr_u64_unsigned and
                block.insns[4].kind() == .stp_u64 and
                decodedKindIsAddSubImmediate(block.insns[5].kind()) and
                block.insns[6].kind() == .ldr_u64_unsigned and
                block.insns[7].kind() == .str_u64_unsigned and
                block.insns[8].kind() == .move_wide and
                block.insns[9].kind() == .ldr_u8_unsigned and
                block.insns[10].kind() == .bitfield_immediate and
                decodedKindIsBranchCompare(block.insns[11].kind()))
            {
                return .user_stack_check_12;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 4 and
                block.insns[0].kind() == .ldp_u64 and
                block.insns[1].kind() == .logical_shifted_register and
                decodedKindIsAddSubImmediate(block.insns[2].kind()) and
                decodedKindIsBranchReturn(block.insns[3].kind()))
            {
                return .user_epilogue_4;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 4 and
                block.insns[0].kind() == .logical_shifted_register and
                block.insns[1].kind() == .load_store_exclusive and
                decodedKindIsAddSubShiftedRegister(block.insns[2].kind()) and
                decodedKindIsBranchConditional(block.insns[3].kind()))
            {
                return .user_exclusive_cmp_4;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 3 and
                block.insns[0].kind() == .adr and
                block.insns[1].kind() == .ldr_u8_unsigned and
                decodedKindIsBranchCompare(block.insns[2].kind()))
            {
                return .user_adr_ldrb_cmp_3;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 7 and
                block.insns[0].kind() == .ldp_u64 and
                block.insns[1].kind() == .logical_shifted_register and
                decodedKindIsAddSubImmediate(block.insns[2].kind()) and
                block.insns[3].kind() == .ldr_u8_unsigned and
                decodedKindIsAddSubImmediate(block.insns[4].kind()) and
                block.insns[5].kind() == .ldp_u64 and
                decodedKindIsBranchConditional(block.insns[6].kind()))
            {
                return .user_ldp_byte_loop_7;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 2 and
                block.insns[0].kind() == .load_store_exclusive and
                decodedKindIsBranchCompare(block.insns[1].kind()))
            {
                return .user_exclusive_branch_2;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 2 and
                decodedKindIsAddSubImmediate(block.insns[0].kind()) and
                decodedKindIsBranchCompare(block.insns[1].kind()))
            {
                return .user_add_cmp_2;
            }
            if (cpu_profile_options.helper_trace_fusion_enabled and
                block.len == 5 and
                decodedKindIsAddSubShiftedRegister(block.insns[0].kind()) and
                decodedKindIsAddSubImmediate(block.insns[1].kind()) and
                decodedKindIsAddSubShiftedRegister(block.insns[2].kind()) and
                block.insns[3].kind() == .ldr_u8_unsigned and
                decodedKindIsBranchCompare(block.insns[4].kind()))
            {
                return .user_byte_compare_5;
            }
            if (block.len == 4 and
                block.insns[0].kind() == .ldr_u8_register_offset and
                block.insns[1].kind() == .ldr_u8_register_offset and
                decodedKindIsAddSubShiftedRegister(block.insns[2].kind()) and
                decodedKindIsBranchConditional(block.insns[3].kind()))
            {
                if (!cpu_profile_options.enabled and !cpu_profile_options.runtime_debug_trace_enabled and decodedBlockMatchesInsns(block, .{
                    0x3861_6864,
                    0x3861_6927,
                    0x6b07_009f,
                    0x54ff_fd41,
                })) {
                    return .user_byte_compare_loop_6;
                }
                if (!cpu_profile_options.helper_trace_fusion_enabled) return .none;
                return .user_two_ldrb_cmp_4;
            }
            if (!cpu_profile_options.enabled and !cpu_profile_options.runtime_debug_trace_enabled and decodedBlockMatchesInsns(block, .{
                0xd100_2067,
                0xf827_6906,
                0xd100_4063,
                0xf823_6906,
                0xeb03_009f,
                0x54ff_ff63,
            })) {
                return .user_pair_store_loop_6;
            }
            if (!cpu_profile_options.enabled and !cpu_profile_options.runtime_debug_trace_enabled and decodedBlockMatchesInsns(block, .{
                0xd100_04a5,
                0xaa0d_03e9,
                0x2a09_03ed,
                0x9100_3cae,
                0xd299_99af,
                0xf2b9_998f,
                0x9b0f_7dad,
                0xd363_fdad,
                0x1b04_a5a9,
                0x321c_0529,
                0x382e_6909,
                0x35ff_fead,
            })) {
                return .user_u32_decimal_loop_12;
            }
        }
        if (!cpu_profile_options.kernel_trace_fusion_enabled) return .none;
        if (block.len == 15 and
            block.insns[0].kind() == .nop and
            block.insns[1].kind() == .stp_u64 and
            block.insns[2].kind() == .adr and
            decodedKindIsAddSubImmediate(block.insns[3].kind()) and
            block.insns[4].kind() == .stp_u64 and
            decodedKindIsAddSubImmediate(block.insns[5].kind()) and
            block.insns[6].kind() == .stp_u64 and
            block.insns[7].kind() == .logical_shifted_register and
            block.insns[8].kind() == .logical_shifted_register and
            block.insns[9].kind() == .str_u64_unsigned and
            block.insns[10].kind() == .sysreg_read_tpidr_el1 and
            block.insns[11].kind() == .ldr_u32_register_offset and
            block.insns[12].kind() == .sysreg_read_sp_el0 and
            block.insns[13].kind() == .ldr_u32_unsigned and
            decodedKindIsBranchCompare(block.insns[14].kind()))
        {
            return .kernel_prologue_15;
        }
        if (block.len == 7 and
            block.insns[0].kind() == .nop and
            block.insns[1].kind() == .stp_u64 and
            block.insns[2].kind() == .logical_shifted_register and
            decodedKindIsAddSubImmediate(block.insns[3].kind()) and
            block.insns[4].kind() == .adr and
            decodedKindIsAddSubImmediate(block.insns[5].kind()) and
            block.insns[6].kind() == .branch_unconditional)
        {
            return .store_branch_7;
        }
        if (block.len == 8 and
            block.insns[0].kind() == .nop and
            block.insns[1].kind() == .stp_u64 and
            block.insns[2].kind() == .adr and
            decodedKindIsAddSubImmediate(block.insns[3].kind()) and
            decodedKindIsAddSubImmediate(block.insns[4].kind()) and
            block.insns[5].kind() == .adr and
            decodedKindIsAddSubImmediate(block.insns[6].kind()) and
            block.insns[7].kind() == .branch_unconditional)
        {
            return .store_branch_8;
        }
        return .none;
    }

    inline fn classifyDecodedExec(current_el: u2, block: *const DecodedBlock) DecodedExecKind {
        if (current_el != 0) return .general;
        var index: usize = 0;
        while (index < block.len) : (index += 1) {
            if (!decodedKindIsUserScalarHot(block.insns[index].kind())) return .general;
        }
        return .user_scalar;
    }

    inline fn packDecodedOp1(kind: DecodedKind, operand: u32) u32 {
        return (@as(u32, @backingInt(kind)) << 24) | (operand & decoded_operand_mask);
    }

    inline fn decodedBranchConditionalKind(cond: u4) DecodedKind {
        return switch (cond) {
            0x0 => .branch_conditional_eq,
            0x1 => .branch_conditional_ne,
            0x2 => .branch_conditional_hs,
            0x3 => .branch_conditional_lo,
            0x8 => .branch_conditional_hi,
            0x9 => .branch_conditional_ls,
            else => .branch_conditional,
        };
    }

    inline fn decodedBranchCompareKind(insn: u32) DecodedKind {
        const width64 = (insn & 0x8000_0000) != 0;
        const is_nonzero = (insn & 0x0100_0000) != 0;
        if (width64) return if (is_nonzero) .branch_compare_nonzero64 else .branch_compare_zero64;
        return if (is_nonzero) .branch_compare_nonzero32 else .branch_compare_zero32;
    }

    inline fn decodeInsnPayload(insn: u32) DecodedInsn {
        const kind = classifyDecodedInsn(insn);
        var decoded = DecodedInsn{ .insn = insn, .op1 = packDecodedOp1(kind, 0) };
        switch (kind) {
            .adr => {
                const immlo = (insn >> 29) & 0x3;
                const immhi = (insn >> 5) & 0x7_ffff;
                const imm = (immhi << 2) | immlo;
                decoded.op0 = signExtend(imm, 21);
                decoded.op1 = packDecodedOp1(kind, (insn & 0x1f) | (((insn >> 31) & 1) << 5));
            },
            .add_sub_immediate => {
                const shift: u6 = if (((insn >> 22) & 1) != 0) 12 else 0;
                const width64 = (insn >> 31) & 1;
                const is_sub = (insn >> 30) & 1;
                const set_flags = (insn >> 29) & 1;
                const rd = insn & 0x1f;
                const rn = (insn >> 5) & 0x1f;
                const decoded_kind: DecodedKind = if (set_flags == 0)
                    if (width64 != 0)
                        (if (is_sub != 0) .sub_imm64 else .add_imm64)
                    else
                        (if (is_sub != 0) .sub_imm32 else .add_imm32)
                else if (rd == 31)
                    if (width64 != 0)
                        (if (is_sub != 0) .cmp_imm64 else .cmn_imm64)
                    else
                        (if (is_sub != 0) .cmp_imm32 else .cmn_imm32)
                else if (width64 != 0)
                    (if (is_sub != 0) .subs_imm64 else .adds_imm64)
                else
                    (if (is_sub != 0) .subs_imm32 else .adds_imm32);
                decoded.op0 = @as(u64, (insn >> 10) & 0xfff) << shift;
                decoded.op1 = packDecodedOp1(decoded_kind, rd |
                    (rn << 5) |
                    (width64 << 10) |
                    (is_sub << 11) |
                    (set_flags << 12));
            },
            .move_wide => {
                const hw = (insn >> 21) & 0x3;
                const shift = hw * 16;
                const width64 = (insn >> 31) & 1;
                const opc = (insn >> 29) & 0x3;
                const valid = @as(u32, @intFromBool(!(width64 == 0 and hw >= 2) and opc != 1));
                decoded.op0 = @as(u64, (insn >> 5) & 0xffff) << @intCast(shift);
                decoded.op1 = packDecodedOp1(kind, (insn & 0x1f) |
                    (width64 << 5) |
                    (opc << 6) |
                    (shift << 8) |
                    (valid << 14));
                if (valid != 0) {
                    const width_mask: u64 = if (width64 != 0) ~@as(u64, 0) else 0xffff_ffff;
                    switch (opc) {
                        // MOVN, MOVZ: the value does not depend on the register.
                        0, 2 => {
                            decoded.op0 = (if (opc == 0) ~decoded.op0 else decoded.op0) & width_mask;
                            decoded.op1 = packDecodedOp1(.mov_const, insn & 0x1f);
                        },
                        3 => decoded.op1 = packDecodedOp1(.movk, (insn & 0x1f) | (shift << 5) | (width64 << 11)),
                        else => {},
                    }
                }
            },
            .logical_immediate => {
                const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
                const opc = (insn >> 29) & 0x3;
                const n = (insn >> 22) & 1;
                const immr: u6 = @intCast((insn >> 16) & 0x3f);
                const imms: u6 = @intCast((insn >> 10) & 0x3f);
                if (decodeLogicalImmediate(width, @intCast(n), immr, imms)) |imm| {
                    const decoded_kind: DecodedKind = if (width == 64) switch (opc) {
                        0 => .and_imm64,
                        1 => .orr_imm64,
                        2 => .eor_imm64,
                        3 => .ands_imm64,
                        else => unreachable,
                    } else switch (opc) {
                        0 => .and_imm32,
                        1 => .orr_imm32,
                        2 => .eor_imm32,
                        3 => .ands_imm32,
                        else => unreachable,
                    };
                    decoded.op0 = imm;
                    decoded.op1 = packDecodedOp1(decoded_kind, (insn & 0x1f) |
                        (((insn >> 5) & 0x1f) << 5) |
                        (((insn >> 31) & 1) << 10) |
                        (opc << 11) |
                        (1 << 13));
                }
            },
            .logical_shifted_register => {
                const amount = (insn >> 10) & 0x3f;
                const width64 = (insn >> 31) & 1;
                const rd = insn & 0x1f;
                const rn = (insn >> 5) & 0x1f;
                const rm = (insn >> 16) & 0x1f;
                const opc = (insn >> 29) & 0x3;
                const invert = (insn >> 21) & 1;
                const shift_type = (insn >> 22) & 0x3;
                if (opc == 1 and rn == 31 and invert == 0 and shift_type == 0 and amount == 0) {
                    const decoded_kind: DecodedKind = if (width64 != 0) .mov_reg64 else .mov_reg32;
                    decoded.op1 = packDecodedOp1(decoded_kind, rd | (rm << 5));
                } else if (invert == 0 and shift_type == 0 and !(width64 == 0 and amount >= 32)) {
                    const fast: [2][4]DecodedKind = .{
                        .{ .and_lsl32, .orr_lsl32, .eor_lsl32, .ands_lsl32 },
                        .{ .and_lsl64, .orr_lsl64, .eor_lsl64, .ands_lsl64 },
                    };
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(fast[width64][opc], rd | (rn << 5) | (rm << 10));
                } else {
                    const valid = @as(u32, @intFromBool(!(width64 == 0 and amount >= 32)));
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(kind, rd |
                        (rn << 5) |
                        (rm << 10) |
                        (width64 << 15) |
                        (opc << 16) |
                        (invert << 18) |
                        (shift_type << 19) |
                        (valid << 21));
                }
            },
            .bitfield_immediate => {
                const width64 = (insn >> 31) & 1;
                const opc = (insn >> 29) & 0x3;
                const n = (insn >> 22) & 1;
                const immr = (insn >> 16) & 0x3f;
                const imms = (insn >> 10) & 0x3f;
                const rn = (insn >> 5) & 0x1f;
                const rd = insn & 0x1f;
                // The shift forms read regs[rn] directly: XZR (rn = 31) keeps
                // the general bitfield path.
                if (rn == 31) {
                    // general form
                } else if (width64 != 0 and n != 0 and opc == 2 and imms + 1 == immr) {
                    decoded.op0 = 64 - immr;
                    decoded.op1 = packDecodedOp1(.lsl_imm64, rd | (rn << 5));
                } else if (width64 != 0 and n != 0 and opc == 2 and imms == 63) {
                    decoded.op0 = immr;
                    decoded.op1 = packDecodedOp1(.lsr_imm64, rd | (rn << 5));
                } else if (width64 != 0 and n != 0 and opc == 0 and imms == 63) {
                    decoded.op0 = immr;
                    decoded.op1 = packDecodedOp1(.asr_imm64, rd | (rn << 5));
                } else if (width64 == 0 and n == 0 and opc == 0 and immr == 0 and imms == 7) {
                    decoded.op1 = packDecodedOp1(.sxtb32, rd | (rn << 5));
                }
                // UBFM/SBFM as two shifts and a final left shift (see
                // ubfm_shift), for every valid encoding the shifts above left.
                if (decoded.kind() == .bitfield_immediate and opc != 1 and opc != 3 and
                    (if (width64 != 0) n == 1 else (n == 0 and immr < 32 and imms < 32)))
                {
                    const bits: u32 = if (width64 != 0) 64 else 32;
                    var a: u32 = 0;
                    var b: u32 = 0;
                    var c: u32 = 0;
                    if (imms >= immr) {
                        // Extract bits [imms:immr] to the bottom.
                        const len = imms - immr + 1;
                        a = 64 - immr - len;
                        b = 64 - len;
                    } else {
                        // Bits [imms:0] to position bits - immr.
                        const len = imms + 1;
                        a = 64 - len;
                        b = 64 - len;
                        c = bits - immr;
                    }
                    decoded.op0 = a | (b << 8) | (c << 16) | (width64 << 24);
                    decoded.op1 = packDecodedOp1(if (opc == 0) .sbfm_shift else .ubfm_shift, rd | (rn << 5));
                }
            },
            .add_sub_shifted_register => {
                const amount = (insn >> 10) & 0x3f;
                const width64 = (insn >> 31) & 1;
                const rd = insn & 0x1f;
                const rn = (insn >> 5) & 0x1f;
                const rm = (insn >> 16) & 0x1f;
                const is_sub = (insn >> 30) & 1;
                const set_flags = (insn >> 29) & 1;
                const shift_type = (insn >> 22) & 0x3;
                if (is_sub != 0 and set_flags != 0 and rd == 31 and shift_type == 0 and amount == 0) {
                    const decoded_kind: DecodedKind = if (width64 != 0) .cmp_shifted64 else .cmp_shifted32;
                    decoded.op1 = packDecodedOp1(decoded_kind, rn | (rm << 5));
                } else if (width64 != 0 and set_flags == 0 and shift_type == 0 and amount == 0) {
                    const decoded_kind: DecodedKind = if (is_sub != 0) .sub_reg64 else .add_reg64;
                    decoded.op1 = packDecodedOp1(decoded_kind, rd | (rn << 5) | (rm << 10));
                } else if (width64 != 0 and is_sub == 0 and set_flags != 0 and shift_type == 0 and amount == 0) {
                    decoded.op1 = packDecodedOp1(.adds_reg64, rd | (rn << 5) | (rm << 10));
                } else if (width64 == 0 and is_sub == 0 and set_flags == 0 and shift_type == 0 and amount < 32) {
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(.add_lsl_reg32, rd | (rn << 5) | (rm << 10));
                } else if (width64 != 0 and set_flags == 0 and shift_type == 0) {
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(if (is_sub != 0) .sub_lsl64 else .add_lsl64, rd | (rn << 5) | (rm << 10));
                } else if (width64 == 0 and is_sub != 0 and set_flags == 0 and shift_type == 0 and amount < 32) {
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(.sub_lsl32, rd | (rn << 5) | (rm << 10));
                } else if (width64 != 0 and is_sub != 0 and set_flags != 0 and shift_type == 0 and amount == 0) {
                    decoded.op1 = packDecodedOp1(.subs_reg64, rd | (rn << 5) | (rm << 10));
                } else {
                    const valid = @as(u32, @intFromBool(shift_type != 3 and !(width64 == 0 and amount >= 32)));
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(kind, rd |
                        (rn << 5) |
                        (rm << 10) |
                        (width64 << 15) |
                        (is_sub << 16) |
                        (set_flags << 17) |
                        (shift_type << 18) |
                        (valid << 20));
                }
            },
            .add_sub_extended_register => {
                const amount = (insn >> 10) & 0x7;
                const valid = @as(u32, @intFromBool(amount <= 4));
                if (valid != 0 and (insn >> 31) & 1 != 0 and (insn >> 29) & 1 == 0) {
                    decoded.op0 = amount;
                    decoded.op1 = packDecodedOp1(if ((insn >> 30) & 1 != 0) .sub_ext64 else .add_ext64, (insn & 0x1f) |
                        (((insn >> 5) & 0x1f) << 5) |
                        (((insn >> 16) & 0x1f) << 10) |
                        (((insn >> 13) & 0x7) << 15));
                    return decoded;
                }
                decoded.op0 = amount;
                decoded.op1 = packDecodedOp1(kind, (insn & 0x1f) |
                    (((insn >> 5) & 0x1f) << 5) |
                    (((insn >> 16) & 0x1f) << 10) |
                    (((insn >> 31) & 1) << 15) |
                    (((insn >> 30) & 1) << 16) |
                    (((insn >> 29) & 1) << 17) |
                    (((insn >> 13) & 0x7) << 18) |
                    (valid << 21));
            },
            .data_processing_register => {
                if ((insn & 0x1fe0_f000) == 0x1ac0_2000) {
                    const opcode = (insn >> 10) & 0x3f;
                    if (opcode >= 8 and opcode <= 11) {
                        const shift_type = opcode - 8;
                        decoded.op1 = packDecodedOp1(.shift_var, (insn & 0x1f) |
                            (((insn >> 5) & 0x1f) << 5) |
                            (((insn >> 16) & 0x1f) << 10) |
                            (((insn >> 31) & 1) << 15) |
                            (shift_type << 16) |
                            (1 << 22));
                    }
                } else if ((insn & 0x1fe0_0800) == 0x1a80_0000) {
                    // Conditional select family (CSEL, CSINC, CSINV, CSNEG).
                    decoded.op1 = packDecodedOp1(.cond_select, (insn & 0x1f) |
                        (((insn >> 5) & 0x1f) << 5) |
                        (((insn >> 16) & 0x1f) << 10) |
                        (((insn >> 31) & 1) << 15) |
                        (((insn >> 12) & 0xf) << 16) |
                        (((insn >> 30) & 1) << 20) |
                        (((insn >> 10) & 1) << 21) |
                        (2 << 22));
                } else if ((insn & 0x7fe0_0000) == 0x1b00_0000) {
                    // MADD, MSUB (MUL, MNEG).
                    decoded.op0 = (insn >> 10) & 0x1f;
                    decoded.op1 = packDecodedOp1(.mul_add, (insn & 0x1f) |
                        (((insn >> 5) & 0x1f) << 5) |
                        (((insn >> 16) & 0x1f) << 10) |
                        (((insn >> 31) & 1) << 15) |
                        (((insn >> 15) & 1) << 16) |
                        (3 << 22));
                }
            },
            .str_u8_unsigned,
            .str_u16_unsigned,
            .str_u32_unsigned,
            .str_u64_unsigned,
            .ldr_u8_unsigned,
            .ldr_u16_unsigned,
            .ldr_u32_unsigned,
            .ldr_u64_unsigned,
            => {
                const size = (insn >> 30) & 0x3;
                decoded.op0 = @as(u64, (insn >> 10) & 0xfff) << @intCast(size);
                decoded.op1 = packDecodedOp1(kind, (insn & 0x1f) | (((insn >> 5) & 0x1f) << 5));
            },
            .str_u8_register_offset,
            .str_u16_register_offset,
            .str_u32_register_offset,
            .str_u64_register_offset,
            .ldr_u8_register_offset,
            .ldr_u16_register_offset,
            .ldr_u32_register_offset,
            .ldr_u64_register_offset,
            => {
                // Only UXTW, LSL (UXTX), SXTW and SXTX exist; the others stay
                // with the generic executor, which rejects them.
                const option = (insn >> 13) & 0x7;
                const valid = option == 2 or option == 3 or option == 6 or option == 7;
                decoded.op1 = packDecodedOp1(if (valid) kind else .load_store_register_offset, (insn & 0x1f) |
                    (((insn >> 5) & 0x1f) << 5) |
                    (((insn >> 16) & 0x1f) << 10) |
                    (option << 15) |
                    (((insn >> 12) & 1) << 18));
            },
            .load_store_indexed => {
                const size = (insn >> 30) & 0x3;
                const opc = (insn >> 22) & 0x3;
                const mode = (insn >> 10) & 0x3;
                const indexed_kind: DecodedKind = if (mode != 2 and size == 3 and opc == 1)
                    .ldr_u64_indexed
                else if (mode != 2 and size == 3 and opc == 0)
                    .str_u64_indexed
                else if (mode != 2 and size == 0 and opc == 1)
                    .ldr_u8_indexed
                else if (mode != 2 and size == 2 and opc == 2)
                    .ldrsw_indexed
                else
                    kind;
                decoded.op0 = signExtend((insn >> 12) & 0x1ff, 9);
                decoded.op1 = packDecodedOp1(indexed_kind, (insn & 0x1f) |
                    (((insn >> 5) & 0x1f) << 5) |
                    (if (indexed_kind == kind)
                        (size << 10) | (opc << 12) | (mode << 14)
                    else
                        (mode << 10)));
            },
            .stp_u32, .stp_u64, .ldp_u32, .ldp_u64 => {
                const scale: u6 = if (((insn >> 31) & 1) != 0) 3 else 2;
                decoded.op0 = signExtend((insn >> 15) & 0x7f, 7) << scale;
                decoded.op1 = packDecodedOp1(kind, (insn & 0x1f) |
                    (((insn >> 5) & 0x1f) << 5) |
                    (((insn >> 10) & 0x1f) << 10) |
                    (((insn >> 23) & 0x3) << 15));
            },
            .branch_unconditional => {
                decoded.op0 = signExtend(@as(u64, insn & 0x03ff_ffff) << 2, 28);
                decoded.op1 = packDecodedOp1(kind, (insn >> 31) & 1);
            },
            .branch_conditional => {
                const cond: u4 = @intCast(insn & 0xf);
                const decoded_kind = decodedBranchConditionalKind(cond);
                decoded.op0 = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
                decoded.op1 = packDecodedOp1(decoded_kind, cond);
            },
            .branch_compare => {
                const decoded_kind = decodedBranchCompareKind(insn);
                decoded.op0 = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
                decoded.op1 = packDecodedOp1(decoded_kind, (insn & 0x1f) | (((insn >> 31) & 1) << 5) | (((insn >> 24) & 1) << 6));
            },
            .branch_test => {
                const bit_index = ((insn >> 19) & 0x1f) | ((insn >> 26) & 0x20);
                decoded.op0 = signExtend(@as(u64, (insn >> 5) & 0x3fff) << 2, 16);
                decoded.op1 = packDecodedOp1(kind, (insn & 0x1f) | (bit_index << 5) | (((insn >> 24) & 1) << 11));
            },
            .branch_register, .branch_link_register, .branch_return => {
                decoded.op1 = packDecodedOp1(kind, (insn >> 5) & 0x1f);
            },
            .sysreg_read, .sysreg_read_sp_el0, .sysreg_read_tpidr_el1, .sysreg_write => {
                decoded.op0 = @intCast((insn >> 5) & 0xffff);
                decoded.op1 = packDecodedOp1(kind, insn & 0x1f);
            },
            else => {},
        }
        return decoded;
    }

    inline fn classifyDecodedInsn(insn: u32) DecodedKind {
        if (insn == 0xd503_205f or insn == 0xd503_207f) return .wfi;
        if ((insn & 0xffff_f01f) == 0xd503_201f) return .nop;
        // Unallocated encodings take the generic path, which rejects them.
        if (unallocated.isUnallocated(insn)) return .generic;

        const major: u4 = @intCast((insn >> 25) & 0xf);
        switch (major) {
            0x4, 0xc => {
                const kind = classifyScalarLoadStore(insn);
                if (kind != .generic) return kind;
            },
            0x5, 0x8, 0x9, 0xd => {
                const kind = classifyScalarDataProcessing(insn);
                if (kind != .generic) return kind;
            },
            0xa, 0xb => {
                const kind = classifyBranchSystem(insn);
                if (kind != .generic) return kind;
            },
            else => {},
        }

        const load_store_kind = classifyLoadStore(insn);
        if (load_store_kind != .generic) return load_store_kind;
        const branch_system_kind = classifyBranchSystem(insn);
        if (branch_system_kind != .generic) return branch_system_kind;
        const scalar_data_kind = classifyScalarDataProcessing(insn);
        if (scalar_data_kind != .generic) return scalar_data_kind;
        const vector_kind = classifyVectorDataProcessing(insn);
        if (vector_kind == .generic and genericStaysInBlock(insn))
            return if ((insn & 0x0e00_0000) == 0x0e00_0000) .fp_simd else .generic_inline;
        return vector_kind;
    }

    /// Encoding classes whose instructions never branch, trap to a higher EL
    /// on purpose, or change PSTATE beyond NZCV (faults still raise errors,
    /// which leave the block): data processing (immediate and register),
    /// FP/SIMD data processing, and loads/stores.
    inline fn genericStaysInBlock(insn: u32) bool {
        const op0: u4 = @intCast((insn >> 25) & 0xf);
        return switch (op0) {
            0b1000, 0b1001 => true, // data processing, immediate
            0b0101, 0b1101 => true, // data processing, register
            0b0111, 0b1111 => true, // FP and SIMD data processing
            0b0100, 0b0110, 0b1100, 0b1110 => true, // loads and stores
            else => false, // branches, exceptions, system; unallocated, SVE
        };
    }

    inline fn classifyScalarDataProcessing(insn: u32) DecodedKind {
        const group: u5 = @intCast((insn >> 24) & 0x1f);
        switch (group) {
            0x10 => return .adr,
            0x11 => return .add_sub_immediate,
            0x12 => return if ((insn & 0x0080_0000) != 0) .move_wide else .logical_immediate,
            0x13 => return if ((insn & 0x0080_0000) != 0) .extract_register else .bitfield_immediate,
            0x0a => return .logical_shifted_register,
            0x0b => return if ((insn & 0x0020_0000) != 0) .add_sub_extended_register else .add_sub_shifted_register,
            0x1a, 0x1b => return .data_processing_register,
            else => {},
        }
        if ((insn & 0x1f00_0000) == 0x1000_0000) return .adr;
        if ((insn & 0x1f80_0000) == 0x1280_0000) return .move_wide;
        if ((insn & 0x1f00_0000) == 0x1100_0000) return .add_sub_immediate;
        if ((insn & 0x1f80_0000) == 0x1200_0000) return .logical_immediate;
        if ((insn & 0x1f80_0000) == 0x1300_0000) return .bitfield_immediate;
        if ((insn & 0x1fa0_0000) == 0x1380_0000) return .extract_register;
        if ((insn & 0x1f00_0000) == 0x0a00_0000) return .logical_shifted_register;
        if ((insn & 0x1f20_0000) == 0x0b20_0000) return .add_sub_extended_register;
        if ((insn & 0x1f00_0000) == 0x0b00_0000) return .add_sub_shifted_register;
        if ((insn & 0x1e00_0000) == 0x1a00_0000) return .data_processing_register;
        return .generic;
    }

    inline fn classifyScalarLoadStore(insn: u32) DecodedKind {
        if ((insn & 0x0400_0000) != 0) return .generic;
        const group: u6 = @intCast((insn >> 24) & 0x3f);
        switch (group) {
            0x39 => return classifyLoadStoreUnsigned(insn),
            0x38 => {
                if ((insn & 0x0020_0000) == 0) return .load_store_indexed;
                return switch ((insn >> 10) & 0x3) {
                    0 => .atomic_memory,
                    2 => classifyLoadStoreRegisterOffset(insn),
                    else => .generic,
                };
            },
            0x28, 0x29 => return classifyLoadStorePair(insn),
            0x18, 0x19 => return if ((insn & 0x3f00_0000) == 0x1800_0000) .load_literal else .generic,
            0x08 => return .load_store_exclusive,
            else => return .generic,
        }
    }

    inline fn classifyLoadStoreUnsigned(insn: u32) DecodedKind {
        const size = (insn >> 30) & 0x3;
        const opc = (insn >> 22) & 0x3;
        if (opc == 0) {
            return switch (size) {
                0 => .str_u8_unsigned,
                1 => .str_u16_unsigned,
                2 => .str_u32_unsigned,
                3 => .str_u64_unsigned,
                else => unreachable,
            };
        }
        if (opc == 1) {
            return switch (size) {
                0 => .ldr_u8_unsigned,
                1 => .ldr_u16_unsigned,
                2 => .ldr_u32_unsigned,
                3 => .ldr_u64_unsigned,
                else => unreachable,
            };
        }
        return .load_store_unsigned;
    }

    inline fn classifyLoadStoreRegisterOffset(insn: u32) DecodedKind {
        const size = (insn >> 30) & 0x3;
        const opc = (insn >> 22) & 0x3;
        if (opc == 0) {
            return switch (size) {
                0 => .str_u8_register_offset,
                1 => .str_u16_register_offset,
                2 => .str_u32_register_offset,
                3 => .str_u64_register_offset,
                else => unreachable,
            };
        }
        if (opc == 1) {
            return switch (size) {
                0 => .ldr_u8_register_offset,
                1 => .ldr_u16_register_offset,
                2 => .ldr_u32_register_offset,
                3 => .ldr_u64_register_offset,
                else => unreachable,
            };
        }
        return .load_store_register_offset;
    }

    inline fn classifyLoadStorePair(insn: u32) DecodedKind {
        if ((insn & 0x0400_0000) != 0) return .load_store_pair;
        const opc = (insn >> 30) & 0x3;
        const is_load = ((insn >> 22) & 1) != 0;
        return switch (opc) {
            0 => if (is_load) .ldp_u32 else .stp_u32,
            2 => if (is_load) .ldp_u64 else .stp_u64,
            else => .load_store_pair,
        };
    }

    inline fn classifyLoadStore(insn: u32) DecodedKind {
        if ((insn & 0xbf00_0000) == 0x0c00_0000) return .vector_multiple_structure;
        if ((insn & 0xffff_f000) == 0x4c40_7000) return .vector_ld1_1;
        if ((insn & 0xffff_f000) == 0x4c40_a000) return .vector_ld1_2;
        if ((insn & 0xffff_fc00) == 0x4d60_e800) return .vector_ld4r;
        if (isVectorLd1r(insn)) return .vector_ld1r;
        if ((insn & 0xffff_fc00) == 0x4dff_e800) return .vector_ld4r_post;
        if ((insn & 0xffff_f000) == 0x4cdf_7000) return .vector_ld1_1_post;
        if ((insn & 0xffff_f000) == 0x4cdf_a000) return .vector_ld1_2_post;
        if ((insn & 0xbf00_0000) == 0x0d00_0000) return .vector_single_structure;
        if ((insn & 0x3f00_0000) == 0x3d00_0000) return .vector_load_store_unsigned;
        if ((insn & 0x3f20_0000) == 0x3c00_0000) return .vector_load_store_unscaled;
        if ((insn & 0x3f00_0000) == 0x0800_0000) return .load_store_exclusive;
        if ((insn & 0x3b20_0c00) == 0x3820_0000) return .atomic_memory;
        if ((insn & 0x3f00_0000) == 0x1800_0000) return .load_literal; // SIMD&FP literals take the generic path
        if ((insn & 0x3b00_0000) == 0x3900_0000) return classifyLoadStoreUnsigned(insn);
        if ((insn & 0x3b20_0c00) == 0x3800_0000) return .load_store_indexed;
        if ((insn & 0x3b20_0c00) == 0x3800_0400) return .load_store_indexed;
        if ((insn & 0x3b20_0c00) == 0x3800_0c00) return .load_store_indexed;
        if ((insn & 0x3b20_0c00) == 0x3800_0800) return .load_store_indexed;
        if ((insn & 0x3b20_0c00) == 0x3820_0800 and (insn & 0x0400_0000) != 0) return .vector_load_store_register_offset;
        if ((insn & 0x3b20_0c00) == 0x3820_0800) return classifyLoadStoreRegisterOffset(insn);
        if ((insn & 0x3a00_0000) == 0x2800_0000) return classifyLoadStorePair(insn);
        return .generic;
    }

    inline fn classifyBranchSystem(insn: u32) DecodedKind {
        const top: u8 = @intCast(insn >> 24);
        switch (top) {
            0xd6 => {
                if ((insn & 0xffff_fc1f) == 0xd65f_0000) return .branch_return;
                if ((insn & 0xffff_fc1f) == 0xd61f_0000) return .branch_register;
                if ((insn & 0xffff_fc1f) == 0xd63f_0000) return .branch_link_register;
                return .generic;
            },
            0xd5 => {
                if (insn == 0xd503_205f or insn == 0xd503_207f) return .wfi;
                if ((insn & 0xffff_f0ff) == 0xd503_305f) return .clear_exclusive_monitor;
                if (isBarrier(insn)) return .barrier;
                if ((insn & 0xfff0_0000) == 0xd530_0000) return classifySysregRead(insn);
                if ((insn & 0xfff0_0000) == 0xd510_0000) return .sysreg_write;
                if ((insn & 0xff00_0000) == 0xd500_0000) return .system_instruction;
                return .generic;
            },
            0xd4 => {
                if ((insn & 0xffe0_001f) == 0xd400_0002 or (insn & 0xffe0_001f) == 0xd400_0003) return .psci_call;
                if ((insn & 0xffe0_001f) == 0xd400_0001) return .supervisor_call;
                if ((insn & 0xffe0_001f) == 0xd420_0000) return .breakpoint;
                return .generic;
            },
            else => {},
        }
        if ((insn & 0x7c00_0000) == 0x1400_0000) return .branch_unconditional;
        if ((insn & 0xff00_0010) == 0x5400_0000) return .branch_conditional;
        if ((insn & 0x7e00_0000) == 0x3400_0000) return .branch_compare;
        if ((insn & 0x7e00_0000) == 0x3600_0000) return .branch_test;
        if ((insn & 0xffff_fc1f) == 0xd65f_0000) return .branch_return;
        if ((insn & 0xffff_fc1f) == 0xd61f_0000) return .branch_register;
        if ((insn & 0xffff_fc1f) == 0xd63f_0000) return .branch_link_register;
        if (insn == 0xd503_205f or insn == 0xd503_207f) return .wfi;
        if ((insn & 0xffff_f0ff) == 0xd503_305f) return .clear_exclusive_monitor;
        if (isBarrier(insn)) return .barrier;
        if ((insn & 0xffe0_001f) == 0xd400_0002 or (insn & 0xffe0_001f) == 0xd400_0003) return .psci_call;
        if ((insn & 0xffe0_001f) == 0xd400_0001) return .supervisor_call;
        if ((insn & 0xffe0_001f) == 0xd420_0000) return .breakpoint;
        if ((insn & 0xfff0_0000) == 0xd530_0000) return classifySysregRead(insn);
        if ((insn & 0xfff0_0000) == 0xd510_0000) return .sysreg_write;
        if ((insn & 0xff00_0000) == 0xd500_0000) return .system_instruction;
        return .generic;
    }

    inline fn classifySysregRead(insn: u32) DecodedKind {
        return switch (@as(u16, @intCast((insn >> 5) & 0xffff))) {
            sys_sp_el0 => .sysreg_read_sp_el0,
            sys_tpidr_el1 => .sysreg_read_tpidr_el1,
            else => .sysreg_read,
        };
    }

    inline fn classifyVectorDataProcessing(insn: u32) DecodedKind {
        if ((insn & 0xbfe0_fc00) == 0x0e20_1c00) return .vector_and;
        if ((insn & 0xbfe0_fc00) == 0x0e60_1c00) return .vector_bic;
        if ((insn & 0xbfe0_fc00) == 0x0ea0_1c00) return .vector_orr;
        if ((insn & 0xbfe0_fc00) == 0x0ee0_1c00) return .vector_orn;
        if ((insn & 0xbfe0_fc00) == 0x2e20_1c00) return .vector_eor;
        if ((insn & 0xbfe0_fc00) == 0x2ea0_1c00) return .vector_bit;
        if ((insn & 0xbfe0_fc00) == 0x2e60_1c00) return .vector_bsl;
        if ((insn & 0xbfe0_fc00) == 0x2ee0_1c00) return .vector_bif;
        // The full decoder tests these encodings ahead of any other that
        // matches them (the difftest checks both paths agree).
        return switch (insn & 0xbf20_fc00) {
            0x0e20_8400 => .vector_add,
            0x2e20_8400 => .vector_sub,
            0x0e20_4400 => .vector_sshl,
            0x2e20_4400 => .vector_ushl,
            0x0e20_3400 => .vector_cmgt,
            0x0e20_3c00 => .vector_cmge,
            0x2e20_3400 => .vector_cmhi,
            0x2e20_3c00 => .vector_cmhs,
            0x2e20_8c00 => .vector_cmeq,
            else => if ((insn & 0xbfe0_fc00) == 0x0e00_0c00) .vector_dup_general else .generic,
        };
    }

    /// Kinds whose executors never read the pc (checked through their call
    /// trees; only debug tracing does): general handlers need not write it
    /// before running them.
    inline fn decodedKindIgnoresPc(kind: DecodedKind) bool {
        return decodedKindIsPlainData(kind) or decodedKindIsPlainStore(kind) or kind == .fp_simd;
    }

    /// Kinds that may change power_down, irq_window or the cache epochs, which
    /// general handlers check after an instruction. Plain data processing,
    /// loads and register moves to and from the vector file cannot.
    inline fn decodedKindMayChangeExecState(kind: DecodedKind) bool {
        return !decodedKindIsPlainData(kind);
    }

    /// Data processing and loads: register results only.
    inline fn decodedKindIsPlainData(kind: DecodedKind) bool {
        return switch (kind) {
            .nop,
            .adr,
            .add_sub_immediate,
            .add_imm64,
            .sub_imm64,
            .move_wide,
            .logical_immediate,
            .and_imm64,
            .orr_imm64,
            .eor_imm64,
            .ands_imm64,
            .mov_reg32,
            .mov_reg64,
            .bitfield_immediate,
            .lsl_imm64,
            .lsr_imm64,
            .asr_imm64,
            .sxtb32,
            .extract_register,
            .logical_shifted_register,
            .add_sub_extended_register,
            .add_sub_shifted_register,
            .cmp_shifted32,
            .cmp_shifted64,
            .add_reg64,
            .sub_reg64,
            .adds_reg64,
            .add_lsl_reg32,
            .data_processing_register,
            .ldr_u8_unsigned,
            .ldr_u16_unsigned,
            .ldr_u32_unsigned,
            .ldr_u64_unsigned,
            .ldr_u64_indexed,
            .ldr_u8_indexed,
            .ldrsw_indexed,
            .ldr_u8_register_offset,
            .ldr_u16_register_offset,
            .ldr_u32_register_offset,
            .ldr_u64_register_offset,
            .ldp_u32,
            .ldp_u64,
            .load_literal,
            .vector_and,
            .vector_bic,
            .vector_orr,
            .vector_orn,
            .vector_eor,
            .vector_bit,
            .vector_bsl,
            .vector_bif,
            .vector_add,
            .vector_sub,
            .vector_sshl,
            .vector_ushl,
            .vector_cmgt,
            .vector_cmge,
            .vector_cmhi,
            .vector_cmhs,
            .vector_cmeq,
            .vector_dup_general,
            .cmp_imm64,
            .cmp_imm32,
            .cmn_imm64,
            .cmn_imm32,
            .subs_imm64,
            .subs_imm32,
            .adds_imm64,
            .adds_imm32,
            .add_imm32,
            .sub_imm32,
            .ubfm_shift,
            .sbfm_shift,
            .and_lsl64,
            .orr_lsl64,
            .eor_lsl64,
            .ands_lsl64,
            .and_lsl32,
            .orr_lsl32,
            .eor_lsl32,
            .ands_lsl32,
            .mov_const,
            .movk,
            .add_lsl64,
            .sub_lsl64,
            .sub_lsl32,
            .subs_reg64,
            .add_ext64,
            .sub_ext64,
            .cond_select,
            .mul_add,
            .shift_var,
            .and_imm32,
            .orr_imm32,
            .eor_imm32,
            .ands_imm32,
            => true,
            else => false,
        };
    }

    /// Stores (and loads/stores decided by their encoding): they report code
    /// writes through decoded_epoch but read no pc.
    inline fn decodedKindIsPlainStore(kind: DecodedKind) bool {
        return switch (kind) {
            .load_store_unsigned,
            .str_u8_unsigned,
            .str_u16_unsigned,
            .str_u32_unsigned,
            .str_u64_unsigned,
            .load_store_indexed,
            .str_u64_indexed,
            .load_store_register_offset,
            .str_u8_register_offset,
            .str_u16_register_offset,
            .str_u32_register_offset,
            .str_u64_register_offset,
            .load_store_pair,
            .stp_u32,
            .stp_u64,
            .vector_load_store_unsigned,
            .vector_load_store_unscaled,
            .vector_load_store_register_offset,
            .vector_load_store_pair,
            .vector_multiple_structure,
            .vector_single_structure,
            .vector_ld1_1,
            .vector_ld1_2,
            .vector_ld4r,
            .vector_ld1r,
            .vector_ld4r_post,
            .vector_ld1_1_post,
            .vector_ld1_2_post,
            => true,
            else => false,
        };
    }

    inline fn decodedKindTerminates(kind: DecodedKind) bool {
        return switch (kind) {
            .generic,
            .branch_unconditional,
            .branch_conditional,
            .branch_conditional_eq,
            .branch_conditional_ne,
            .branch_conditional_hs,
            .branch_conditional_lo,
            .branch_conditional_hi,
            .branch_conditional_ls,
            .branch_compare,
            .branch_compare_zero32,
            .branch_compare_nonzero32,
            .branch_compare_zero64,
            .branch_compare_nonzero64,
            .branch_test,
            .branch_register,
            .branch_link_register,
            .branch_return,
            .wfi,
            .psci_call,
            .supervisor_call,
            .breakpoint,
            .sysreg_write,
            .system_instruction,
            => true,
            else => false,
        };
    }

    inline fn decodedKindIsFpSimd(kind: DecodedKind) bool {
        return (@backingInt(kind) >= @backingInt(DecodedKind.vector_multiple_structure) and
            @backingInt(kind) <= @backingInt(DecodedKind.vector_bif)) or
            (@backingInt(kind) >= @backingInt(DecodedKind.vector_add) and
                @backingInt(kind) <= @backingInt(DecodedKind.vector_dup_general));
    }

    inline fn decodedKindIsAddSubImmediate(kind: DecodedKind) bool {
        return kind == .add_sub_immediate or
            kind == .add_imm64 or
            kind == .sub_imm64;
    }

    inline fn decodedKindIsAddSubShiftedRegister(kind: DecodedKind) bool {
        return kind == .add_sub_shifted_register or kind == .cmp_shifted32 or kind == .cmp_shifted64;
    }

    inline fn decodedKindIsBranchReturn(kind: DecodedKind) bool {
        return kind == .branch_return;
    }

    inline fn decodedKindIsBranchConditional(kind: DecodedKind) bool {
        return switch (kind) {
            .branch_conditional,
            .branch_conditional_eq,
            .branch_conditional_ne,
            .branch_conditional_hs,
            .branch_conditional_lo,
            .branch_conditional_hi,
            .branch_conditional_ls,
            => true,
            else => false,
        };
    }

    inline fn decodedKindIsBranchCompare(kind: DecodedKind) bool {
        return switch (kind) {
            .branch_compare,
            .branch_compare_zero32,
            .branch_compare_nonzero32,
            .branch_compare_zero64,
            .branch_compare_nonzero64,
            => true,
            else => false,
        };
    }

    inline fn decodedKindIsUserScalarHot(kind: DecodedKind) bool {
        return switch (kind) {
            .nop,
            .adr,
            .add_sub_immediate,
            .add_imm64,
            .sub_imm64,
            .move_wide,
            .logical_immediate,
            .and_imm64,
            .orr_imm64,
            .eor_imm64,
            .ands_imm64,
            .mov_reg32,
            .mov_reg64,
            .bitfield_immediate,
            .lsl_imm64,
            .lsr_imm64,
            .asr_imm64,
            .sxtb32,
            .extract_register,
            .logical_shifted_register,
            .add_sub_extended_register,
            .add_sub_shifted_register,
            .cmp_shifted32,
            .cmp_shifted64,
            .add_reg64,
            .sub_reg64,
            .adds_reg64,
            .add_lsl_reg32,
            .data_processing_register,
            .load_store_unsigned,
            .str_u8_unsigned,
            .str_u16_unsigned,
            .str_u32_unsigned,
            .str_u64_unsigned,
            .ldr_u8_unsigned,
            .ldr_u16_unsigned,
            .ldr_u32_unsigned,
            .ldr_u64_unsigned,
            .load_store_indexed,
            .ldr_u64_indexed,
            .str_u64_indexed,
            .ldr_u8_indexed,
            .ldrsw_indexed,
            .load_store_register_offset,
            .str_u8_register_offset,
            .str_u16_register_offset,
            .str_u32_register_offset,
            .str_u64_register_offset,
            .ldr_u8_register_offset,
            .ldr_u16_register_offset,
            .ldr_u32_register_offset,
            .ldr_u64_register_offset,
            .load_store_pair,
            .stp_u32,
            .stp_u64,
            .ldp_u32,
            .ldp_u64,
            .load_literal,
            .load_store_exclusive,
            .atomic_memory,
            .branch_unconditional,
            .branch_conditional,
            .branch_conditional_eq,
            .branch_conditional_ne,
            .branch_conditional_hs,
            .branch_conditional_lo,
            .branch_conditional_hi,
            .branch_conditional_ls,
            .branch_compare,
            .branch_compare_zero32,
            .branch_compare_nonzero32,
            .branch_compare_zero64,
            .branch_compare_nonzero64,
            .branch_test,
            .branch_register,
            .branch_link_register,
            .branch_return,
            .clear_exclusive_monitor,
            .barrier,
            // FP/SIMD: none of these changes the exception level, the
            // interrupt masks or the cache epochs; stores report code writes
            // like the scalar ones, and faults leave the block.
            .fp_simd,
            .cmp_imm64,
            .cmp_imm32,
            .cmn_imm64,
            .cmn_imm32,
            .subs_imm64,
            .subs_imm32,
            .adds_imm64,
            .adds_imm32,
            .add_imm32,
            .sub_imm32,
            .ubfm_shift,
            .sbfm_shift,
            .and_lsl64,
            .orr_lsl64,
            .eor_lsl64,
            .ands_lsl64,
            .and_lsl32,
            .orr_lsl32,
            .eor_lsl32,
            .ands_lsl32,
            .mov_const,
            .movk,
            .add_lsl64,
            .sub_lsl64,
            .sub_lsl32,
            .subs_reg64,
            .add_ext64,
            .sub_ext64,
            .cond_select,
            .mul_add,
            .shift_var,
            .and_imm32,
            .orr_imm32,
            .eor_imm32,
            .ands_imm32,
            .vector_and,
            .vector_bic,
            .vector_orr,
            .vector_orn,
            .vector_eor,
            .vector_bit,
            .vector_bsl,
            .vector_bif,
            .vector_add,
            .vector_sub,
            .vector_sshl,
            .vector_ushl,
            .vector_cmgt,
            .vector_cmge,
            .vector_cmhi,
            .vector_cmhs,
            .vector_cmeq,
            .vector_dup_general,
            .vector_multiple_structure,
            .vector_single_structure,
            .vector_ld1_1,
            .vector_ld1_2,
            .vector_ld4r,
            .vector_ld1r,
            .vector_ld4r_post,
            .vector_ld1_1_post,
            .vector_ld1_2_post,
            .vector_load_store_unsigned,
            .vector_load_store_unscaled,
            .vector_load_store_register_offset,
            .vector_load_store_pair,
            // MRS at EL0 (TPIDR_EL0, NZCV, FPCR, FPSR, the counter): no side
            // effects; a register EL0 may not read traps.
            .sysreg_read,
            => true,
            else => false,
        };
    }

    /// Executes one decoded instruction of any kind. `kind` is
    /// `decoded.kind()`; threaded handlers pass it as a compile-time constant.
    inline fn executeDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, kind: DecodedKind, decoded: DecodedInsn, pc_before: u64) !void {
        @setEvalBranchQuota(30000);
        const insn = decoded.insn;
        if (decodedKindIsFpSimd(kind) and self.fpSimdAccessTrapped(insn)) return error.FpAccessTrap;
        switch (kind) {
            .generic, .generic_inline => try self.execute(mem, insn, pc_before),
            .fp_simd => try self.executeFpSimd(mem, insn, pc_before),
            .cmp_imm64 => self.execAddSubImmSpec(decoded, 64, true, true, false),
            .cmp_imm32 => self.execAddSubImmSpec(decoded, 32, true, true, false),
            .cmn_imm64 => self.execAddSubImmSpec(decoded, 64, false, true, false),
            .cmn_imm32 => self.execAddSubImmSpec(decoded, 32, false, true, false),
            .subs_imm64 => self.execAddSubImmSpec(decoded, 64, true, true, true),
            .subs_imm32 => self.execAddSubImmSpec(decoded, 32, true, true, true),
            .adds_imm64 => self.execAddSubImmSpec(decoded, 64, false, true, true),
            .adds_imm32 => self.execAddSubImmSpec(decoded, 32, false, true, true),
            .add_imm32 => self.execAddSubImmSpec(decoded, 32, false, false, true),
            .sub_imm32 => self.execAddSubImmSpec(decoded, 32, true, false, true),
            .ubfm_shift => self.execBitfieldShiftDecoded(decoded, false),
            .sbfm_shift => self.execBitfieldShiftDecoded(decoded, true),
            .and_lsl64 => self.execLogicalLslDecoded(decoded, 64, .@"and"),
            .orr_lsl64 => self.execLogicalLslDecoded(decoded, 64, .orr),
            .eor_lsl64 => self.execLogicalLslDecoded(decoded, 64, .eor),
            .ands_lsl64 => self.execLogicalLslDecoded(decoded, 64, .ands),
            .and_lsl32 => self.execLogicalLslDecoded(decoded, 32, .@"and"),
            .orr_lsl32 => self.execLogicalLslDecoded(decoded, 32, .orr),
            .eor_lsl32 => self.execLogicalLslDecoded(decoded, 32, .eor),
            .ands_lsl32 => self.execLogicalLslDecoded(decoded, 32, .ands),
            .mov_const => {
                const rd: u5 = @intCast(decoded.op1 & 0x1f);
                if (rd != 31) self.regs[rd] = decoded.op0;
            },
            .movk => self.execMovkDecoded(decoded),
            .add_lsl64 => self.execAddSubLslDecoded(decoded, 64, false),
            .sub_lsl64 => self.execAddSubLslDecoded(decoded, 64, true),
            .sub_lsl32 => self.execAddSubLslDecoded(decoded, 32, true),
            .subs_reg64 => {
                const rd: u5 = @intCast(decoded.op1 & 0x1f);
                const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
                const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
                const lhs = self.readReg(rn, 64);
                const rhs = self.readReg(rm, 64);
                const result = lhs -% rhs;
                self.setSubFlags(lhs, rhs, result, 64);
                self.writeReg(rd, 64, result);
            },
            .add_ext64 => self.execAddSubExt64Decoded(decoded, false),
            .sub_ext64 => self.execAddSubExt64Decoded(decoded, true),
            .cond_select => self.execCondSelectDecoded(decoded),
            .mul_add => self.execMulAddDecoded(decoded),
            .shift_var => self.execShiftVarDecoded(decoded),
            .and_imm32 => self.execLogicalImm32Decoded(decoded, .@"and"),
            .orr_imm32 => self.execLogicalImm32Decoded(decoded, .orr),
            .eor_imm32 => self.execLogicalImm32Decoded(decoded, .eor),
            .ands_imm32 => self.execLogicalImm32Decoded(decoded, .ands),
            .nop => {},
            .adr => self.execAdrDecoded(decoded, pc_before),
            .add_sub_immediate => self.execAddSubImmediateDecoded(decoded),
            .add_imm64 => self.execAddImm64Decoded(decoded),
            .sub_imm64 => self.execSubImm64Decoded(decoded),
            .move_wide => try self.execMoveWideDecoded(decoded),
            .logical_immediate => try self.execLogicalImmediateDecoded(decoded),
            .and_imm64 => self.execLogicalImm64Decoded(decoded, .@"and"),
            .orr_imm64 => self.execLogicalImm64Decoded(decoded, .orr),
            .eor_imm64 => self.execLogicalImm64Decoded(decoded, .eor),
            .ands_imm64 => self.execLogicalImm64Decoded(decoded, .ands),
            .mov_reg32 => self.execMoveRegDecoded(decoded, 32),
            .mov_reg64 => self.execMoveRegDecoded(decoded, 64),
            .bitfield_immediate => try self.execBitfieldImmediate(insn),
            .lsl_imm64 => self.execLslImm64Decoded(decoded),
            .lsr_imm64 => self.execLsrImm64Decoded(decoded),
            .asr_imm64 => self.execAsrImm64Decoded(decoded),
            .sxtb32 => {
                const rd: u5 = @intCast(decoded.op1 & 0x1f);
                const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
                self.writeReg(rd, 32, signExtend(self.readReg(rn, 32), 8));
            },
            .extract_register => try self.execExtractRegister(insn),
            .logical_shifted_register => try self.execLogicalShiftedRegisterDecoded(decoded),
            .add_sub_extended_register => try self.execAddSubExtendedRegisterDecoded(decoded),
            .add_sub_shifted_register => try self.execAddSubShiftedRegisterDecoded(decoded),
            .cmp_shifted32 => self.execCmpShiftedRegDecoded(decoded, 32),
            .cmp_shifted64 => self.execCmpShiftedRegDecoded(decoded, 64),
            .add_reg64 => self.execAddReg64Decoded(decoded),
            .sub_reg64 => self.execSubReg64Decoded(decoded),
            .adds_reg64 => self.execAddsReg64Decoded(decoded),
            .add_lsl_reg32 => self.execAddLslReg32Decoded(decoded),
            .data_processing_register => try self.execDataProcessingRegisterDecoded(decoded),
            .load_store_unsigned => try self.execLoadStoreUnsigned(mem, insn),
            .str_u8_unsigned => try self.execStoreUnsignedDecoded(path, mem, u8, decoded),
            .str_u16_unsigned => try self.execStoreUnsignedDecoded(path, mem, u16, decoded),
            .str_u32_unsigned => try self.execStoreUnsignedDecoded(path, mem, u32, decoded),
            .str_u64_unsigned => try self.execStoreUnsignedDecoded(path, mem, u64, decoded),
            .ldr_u8_unsigned => try self.execLoadUnsignedDecoded(path, mem, u8, decoded),
            .ldr_u16_unsigned => try self.execLoadUnsignedDecoded(path, mem, u16, decoded),
            .ldr_u32_unsigned => try self.execLoadUnsignedDecoded(path, mem, u32, decoded),
            .ldr_u64_unsigned => try self.execLoadUnsignedDecoded(path, mem, u64, decoded),
            .load_store_indexed => try self.execLoadStoreIndexedDecoded(mem, decoded),
            .ldr_u64_indexed => try self.execLoadIndexedU64Decoded(path, mem, decoded),
            .str_u64_indexed => try self.execStoreIndexedU64Decoded(path, mem, decoded),
            .ldr_u8_indexed => try self.execLoadIndexedU8Decoded(path, mem, decoded),
            .ldrsw_indexed => try self.execLoadIndexedS32Decoded(path, mem, decoded),
            .load_store_register_offset => try self.execLoadStoreRegisterOffset(mem, insn),
            .str_u8_register_offset => try self.execStoreRegisterOffsetDecoded(path, mem, u8, decoded),
            .str_u16_register_offset => try self.execStoreRegisterOffsetDecoded(path, mem, u16, decoded),
            .str_u32_register_offset => try self.execStoreRegisterOffsetDecoded(path, mem, u32, decoded),
            .str_u64_register_offset => try self.execStoreRegisterOffsetDecoded(path, mem, u64, decoded),
            .ldr_u8_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u8, decoded),
            .ldr_u16_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u16, decoded),
            .ldr_u32_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u32, decoded),
            .ldr_u64_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u64, decoded),
            .load_store_pair => try self.execLoadStorePair(mem, insn),
            .stp_u32 => try self.execStorePairDecoded(path, mem, u32, decoded),
            .stp_u64 => try self.execStorePairDecoded(path, mem, u64, decoded),
            .ldp_u32 => try self.execLoadPairDecoded(path, mem, u32, decoded),
            .ldp_u64 => try self.execLoadPairDecoded(path, mem, u64, decoded),
            .load_literal => try self.execLoadLiteral(mem, insn, pc_before),
            .load_store_exclusive => try self.execLoadStoreExclusive(mem, insn),
            .atomic_memory => try self.execAtomicMemory(mem, insn),
            .branch_unconditional => {
                if ((decoded.op1 & 1) != 0) self.writeReg(30, 64, self.pc);
                self.branchTo(pc_before, insn, pc_before +% decoded.op0);
            },
            .branch_conditional,
            .branch_conditional_eq,
            .branch_conditional_ne,
            .branch_conditional_hs,
            .branch_conditional_lo,
            .branch_conditional_hi,
            .branch_conditional_ls,
            => self.execBranchConditionalDecoded(decoded, pc_before),
            .branch_compare => {
                const rt: u5 = @intCast(decoded.op1 & 0x1f);
                const width: u8 = if ((decoded.op1 & (1 << 5)) != 0) 64 else 32;
                const is_nonzero = (decoded.op1 & (1 << 6)) != 0;
                const value = self.readReg(rt, width);
                if ((value != 0) == is_nonzero) self.branchTo(pc_before, insn, pc_before +% decoded.op0);
            },
            .branch_compare_zero32 => self.execBranchCompareDecoded(decoded, pc_before, 32, false),
            .branch_compare_nonzero32 => self.execBranchCompareDecoded(decoded, pc_before, 32, true),
            .branch_compare_zero64 => self.execBranchCompareDecoded(decoded, pc_before, 64, false),
            .branch_compare_nonzero64 => self.execBranchCompareDecoded(decoded, pc_before, 64, true),
            .branch_test => {
                const rt: u5 = @intCast(decoded.op1 & 0x1f);
                const bit_index: u6 = @intCast((decoded.op1 >> 5) & 0x3f);
                const is_nonzero = (decoded.op1 & (1 << 11)) != 0;
                const bit_set = ((self.readReg(rt, 64) >> bit_index) & 1) != 0;
                if (bit_set == is_nonzero) self.branchTo(pc_before, insn, pc_before +% decoded.op0);
            },
            .branch_register, .branch_return => self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast(decoded.op1 & 0x1f), 64))),
            .branch_link_register => {
                const target = self.branchTarget(self.readReg(@intCast(decoded.op1 & 0x1f), 64));
                self.writeReg(30, 64, self.pc);
                self.branchTo(pc_before, insn, target);
            },
            .wfi => self.waitHint(insn),
            .clear_exclusive_monitor => self.clearExclusive(),
            .barrier => self.execBarrier(insn),
            .psci_call => try self.handlePsciCall(),
            .supervisor_call => return error.SupervisorCall,
            .breakpoint => return error.Breakpoint,
            .sysreg_read => try self.execMrs(@intCast(decoded.op1 & 0x1f), @intCast(decoded.op0)),
            .sysreg_read_sp_el0 => {
                if (self.current_el == 0) return error.UnsupportedInstruction;
                const rt: u5 = @intCast(decoded.op1 & 0x1f);
                self.recordDebugSysreg(sys_sp_el0);
                self.writeReg(rt, 64, self.sp_el0);
            },
            .sysreg_read_tpidr_el1 => {
                if (self.current_el == 0) return error.UnsupportedInstruction;
                const rt: u5 = @intCast(decoded.op1 & 0x1f);
                self.recordDebugSysreg(sys_tpidr_el1);
                self.writeReg(rt, 64, self.tpidr_el1);
            },
            .sysreg_write => try self.execMsr(@intCast(decoded.op1 & 0x1f), @intCast(decoded.op0)),
            .system_instruction => try self.execSystemInstruction(mem, insn),
            .vector_multiple_structure => try self.execVectorMultipleStructure(mem, insn),
            .vector_single_structure => try self.execVectorSingleStructure(mem, insn),
            .vector_ld1_1 => try self.execVectorLd1(mem, insn, 1, false),
            .vector_ld1_2 => try self.execVectorLd1(mem, insn, 2, false),
            .vector_ld4r => try self.execVectorLd4r(mem, insn, false),
            .vector_ld1r => try self.execVectorLd1r(mem, insn),
            .vector_ld4r_post => try self.execVectorLd4r(mem, insn, true),
            .vector_ld1_1_post => try self.execVectorLd1(mem, insn, 1, true),
            .vector_ld1_2_post => try self.execVectorLd1(mem, insn, 2, true),
            .vector_load_store_unsigned => try self.execVectorLoadStoreUnsigned(mem, insn),
            .vector_load_store_unscaled => try self.execVectorLoadStoreUnscaled(mem, insn),
            .vector_load_store_register_offset => try self.execVectorLoadStoreRegisterOffset(mem, insn),
            .vector_load_store_pair => try self.execVectorLoadStorePair(mem, insn),
            .vector_and => self.execVectorAnd(insn),
            .vector_bic => self.execVectorBic(insn),
            .vector_orr => self.execVectorOrr(insn),
            .vector_orn => self.execVectorOrn(insn),
            .vector_eor => self.execVectorEor(insn),
            .vector_bit => self.execVectorBit(insn),
            .vector_bsl => self.execVectorBsl(insn),
            .vector_bif => self.execVectorBif(insn),
            .vector_add => self.execVectorAddElements(insn),
            .vector_sub => self.execVectorSubElements(insn),
            .vector_sshl => self.execVectorShiftByVector(insn, true),
            .vector_ushl => self.execVectorShiftByVector(insn, false),
            .vector_cmgt => self.execVectorCompareSigned(insn, false),
            .vector_cmge => self.execVectorCompareSigned(insn, true),
            .vector_cmhi => self.execVectorCompareHigher(insn),
            .vector_cmhs => self.execVectorCompareHigherSame(insn),
            .vector_cmeq => self.execVectorCompareEqual(insn),
            .vector_dup_general => try self.execVectorDup(insn),
        }
    }

    /// Executes one user-scalar instruction. `kind` is `decoded.kind()`; when
    /// the caller passes it as a compile-time constant (threaded handlers),
    /// the switch reduces to that single arm.
    inline fn executeDecodedUserScalar(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, kind: DecodedKind, decoded: DecodedInsn, pc_before: u64) !bool {
        @setEvalBranchQuota(20000);
        // User-scalar blocks only run at EL0 (classifyDecodedExec) and none of
        // their instructions changes EL, so SP is SP_EL0: optimized builds
        // drop the current_el check from every SP access.
        std.debug.assert(self.current_el == 0);
        const insn = decoded.insn;
        if (decodedKindIsFpSimd(kind) and self.fpSimdAccessTrapped(insn)) return error.FpAccessTrap;
        switch (kind) {
            .cmp_imm64 => self.execAddSubImmSpec(decoded, 64, true, true, false),
            .cmp_imm32 => self.execAddSubImmSpec(decoded, 32, true, true, false),
            .cmn_imm64 => self.execAddSubImmSpec(decoded, 64, false, true, false),
            .cmn_imm32 => self.execAddSubImmSpec(decoded, 32, false, true, false),
            .subs_imm64 => self.execAddSubImmSpec(decoded, 64, true, true, true),
            .subs_imm32 => self.execAddSubImmSpec(decoded, 32, true, true, true),
            .adds_imm64 => self.execAddSubImmSpec(decoded, 64, false, true, true),
            .adds_imm32 => self.execAddSubImmSpec(decoded, 32, false, true, true),
            .add_imm32 => self.execAddSubImmSpec(decoded, 32, false, false, true),
            .sub_imm32 => self.execAddSubImmSpec(decoded, 32, true, false, true),
            .ubfm_shift => self.execBitfieldShiftDecoded(decoded, false),
            .sbfm_shift => self.execBitfieldShiftDecoded(decoded, true),
            .and_lsl64 => self.execLogicalLslDecoded(decoded, 64, .@"and"),
            .orr_lsl64 => self.execLogicalLslDecoded(decoded, 64, .orr),
            .eor_lsl64 => self.execLogicalLslDecoded(decoded, 64, .eor),
            .ands_lsl64 => self.execLogicalLslDecoded(decoded, 64, .ands),
            .and_lsl32 => self.execLogicalLslDecoded(decoded, 32, .@"and"),
            .orr_lsl32 => self.execLogicalLslDecoded(decoded, 32, .orr),
            .eor_lsl32 => self.execLogicalLslDecoded(decoded, 32, .eor),
            .ands_lsl32 => self.execLogicalLslDecoded(decoded, 32, .ands),
            .mov_const => {
                const rd: u5 = @intCast(decoded.op1 & 0x1f);
                if (rd != 31) self.regs[rd] = decoded.op0;
            },
            .movk => self.execMovkDecoded(decoded),
            .add_lsl64 => self.execAddSubLslDecoded(decoded, 64, false),
            .sub_lsl64 => self.execAddSubLslDecoded(decoded, 64, true),
            .sub_lsl32 => self.execAddSubLslDecoded(decoded, 32, true),
            .subs_reg64 => {
                const rd: u5 = @intCast(decoded.op1 & 0x1f);
                const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
                const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
                const lhs = self.readReg(rn, 64);
                const rhs = self.readReg(rm, 64);
                const result = lhs -% rhs;
                self.setSubFlags(lhs, rhs, result, 64);
                self.writeReg(rd, 64, result);
            },
            .add_ext64 => self.execAddSubExt64Decoded(decoded, false),
            .sub_ext64 => self.execAddSubExt64Decoded(decoded, true),
            .cond_select => self.execCondSelectDecoded(decoded),
            .mul_add => self.execMulAddDecoded(decoded),
            .shift_var => self.execShiftVarDecoded(decoded),
            .and_imm32 => self.execLogicalImm32Decoded(decoded, .@"and"),
            .orr_imm32 => self.execLogicalImm32Decoded(decoded, .orr),
            .eor_imm32 => self.execLogicalImm32Decoded(decoded, .eor),
            .ands_imm32 => self.execLogicalImm32Decoded(decoded, .ands),
            .nop => {},
            .adr => self.execAdrDecoded(decoded, pc_before),
            .add_sub_immediate => self.execAddSubImmediateDecoded(decoded),
            .add_imm64 => self.execAddImm64Decoded(decoded),
            .sub_imm64 => self.execSubImm64Decoded(decoded),
            .move_wide => try self.execMoveWideDecoded(decoded),
            .logical_immediate => try self.execLogicalImmediateDecoded(decoded),
            .and_imm64 => self.execLogicalImm64Decoded(decoded, .@"and"),
            .orr_imm64 => self.execLogicalImm64Decoded(decoded, .orr),
            .eor_imm64 => self.execLogicalImm64Decoded(decoded, .eor),
            .ands_imm64 => self.execLogicalImm64Decoded(decoded, .ands),
            .mov_reg32 => self.execMoveRegDecoded(decoded, 32),
            .mov_reg64 => self.execMoveRegDecoded(decoded, 64),
            .bitfield_immediate => try self.execBitfieldImmediate(insn),
            .lsl_imm64 => self.execLslImm64Decoded(decoded),
            .lsr_imm64 => self.execLsrImm64Decoded(decoded),
            .asr_imm64 => self.execAsrImm64Decoded(decoded),
            .sxtb32 => {
                const rd: u5 = @intCast(decoded.op1 & 0x1f);
                const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
                self.writeReg(rd, 32, signExtend(self.readReg(rn, 32), 8));
            },
            .extract_register => try self.execExtractRegister(insn),
            .logical_shifted_register => try self.execLogicalShiftedRegisterDecoded(decoded),
            .add_sub_extended_register => try self.execAddSubExtendedRegisterDecoded(decoded),
            .add_sub_shifted_register => try self.execAddSubShiftedRegisterDecoded(decoded),
            .cmp_shifted32 => self.execCmpShiftedRegDecoded(decoded, 32),
            .cmp_shifted64 => self.execCmpShiftedRegDecoded(decoded, 64),
            .add_reg64 => self.execAddReg64Decoded(decoded),
            .sub_reg64 => self.execSubReg64Decoded(decoded),
            .adds_reg64 => self.execAddsReg64Decoded(decoded),
            .add_lsl_reg32 => self.execAddLslReg32Decoded(decoded),
            .data_processing_register => try self.execDataProcessingRegisterDecoded(decoded),
            .load_store_unsigned => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execLoadStoreUnsigned(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u8_unsigned => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreUnsignedDecoded(path, mem, u8, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u16_unsigned => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreUnsignedDecoded(path, mem, u16, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u32_unsigned => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreUnsignedDecoded(path, mem, u32, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u64_unsigned => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreUnsignedDecoded(path, mem, u64, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .ldr_u8_unsigned => try self.execLoadUnsignedDecoded(path, mem, u8, decoded),
            .ldr_u16_unsigned => try self.execLoadUnsignedDecoded(path, mem, u16, decoded),
            .ldr_u32_unsigned => try self.execLoadUnsignedDecoded(path, mem, u32, decoded),
            .ldr_u64_unsigned => try self.execLoadUnsignedDecoded(path, mem, u64, decoded),
            .load_store_indexed => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execLoadStoreIndexedDecoded(mem, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .ldr_u64_indexed => try self.execLoadIndexedU64Decoded(path, mem, decoded),
            .str_u64_indexed => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreIndexedU64Decoded(path, mem, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .ldr_u8_indexed => try self.execLoadIndexedU8Decoded(path, mem, decoded),
            .ldrsw_indexed => try self.execLoadIndexedS32Decoded(path, mem, decoded),
            .load_store_register_offset => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execLoadStoreRegisterOffset(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u8_register_offset => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreRegisterOffsetDecoded(path, mem, u8, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u16_register_offset => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreRegisterOffsetDecoded(path, mem, u16, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u32_register_offset => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreRegisterOffsetDecoded(path, mem, u32, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .str_u64_register_offset => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStoreRegisterOffsetDecoded(path, mem, u64, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .ldr_u8_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u8, decoded),
            .ldr_u16_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u16, decoded),
            .ldr_u32_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u32, decoded),
            .ldr_u64_register_offset => try self.execLoadRegisterOffsetDecoded(path, mem, u64, decoded),
            .load_store_pair => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execLoadStorePair(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .stp_u32 => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStorePairDecoded(path, mem, u32, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .stp_u64 => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execStorePairDecoded(path, mem, u64, decoded);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .ldp_u32 => try self.execLoadPairDecoded(path, mem, u32, decoded),
            .ldp_u64 => try self.execLoadPairDecoded(path, mem, u64, decoded),
            .load_literal => try self.execLoadLiteral(mem, insn, pc_before),
            .load_store_exclusive => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execLoadStoreExclusive(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .atomic_memory => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execAtomicMemory(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .branch_unconditional => {
                if ((decoded.op1 & 1) != 0) self.writeReg(30, 64, self.pc);
                self.branchTo(pc_before, insn, pc_before +% decoded.op0);
            },
            .branch_conditional,
            .branch_conditional_eq,
            .branch_conditional_ne,
            .branch_conditional_hs,
            .branch_conditional_lo,
            .branch_conditional_hi,
            .branch_conditional_ls,
            => self.execBranchConditionalDecoded(decoded, pc_before),
            .branch_compare => {
                const rt: u5 = @intCast(decoded.op1 & 0x1f);
                const width: u8 = if ((decoded.op1 & (1 << 5)) != 0) 64 else 32;
                const is_nonzero = (decoded.op1 & (1 << 6)) != 0;
                const value = self.readReg(rt, width);
                if ((value != 0) == is_nonzero) self.branchTo(pc_before, insn, pc_before +% decoded.op0);
            },
            .branch_compare_zero32 => self.execBranchCompareDecoded(decoded, pc_before, 32, false),
            .branch_compare_nonzero32 => self.execBranchCompareDecoded(decoded, pc_before, 32, true),
            .branch_compare_zero64 => self.execBranchCompareDecoded(decoded, pc_before, 64, false),
            .branch_compare_nonzero64 => self.execBranchCompareDecoded(decoded, pc_before, 64, true),
            .branch_test => {
                const rt: u5 = @intCast(decoded.op1 & 0x1f);
                const bit_index: u6 = @intCast((decoded.op1 >> 5) & 0x3f);
                const is_nonzero = (decoded.op1 & (1 << 11)) != 0;
                const bit_set = ((self.readReg(rt, 64) >> bit_index) & 1) != 0;
                if (bit_set == is_nonzero) self.branchTo(pc_before, insn, pc_before +% decoded.op0);
            },
            .branch_register, .branch_return => self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast(decoded.op1 & 0x1f), 64))),
            .branch_link_register => {
                const target = self.branchTarget(self.readReg(@intCast(decoded.op1 & 0x1f), 64));
                self.writeReg(30, 64, self.pc);
                self.branchTo(pc_before, insn, target);
            },
            .clear_exclusive_monitor => self.clearExclusive(),
            .barrier => {
                // ISB picks up code other cores changed.
                const decoded_epoch_before = self.decoded_epoch;
                self.execBarrier(insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .fp_simd => {
                // FP/SIMD data processing cannot write memory or system state;
                // the epoch check only guards that reasoning.
                try self.executeFpSimd(mem, insn, pc_before);
                return true;
            },
            .vector_and => self.execVectorAnd(insn),
            .vector_bic => self.execVectorBic(insn),
            .vector_orr => self.execVectorOrr(insn),
            .vector_orn => self.execVectorOrn(insn),
            .vector_eor => self.execVectorEor(insn),
            .vector_bit => self.execVectorBit(insn),
            .vector_bsl => self.execVectorBsl(insn),
            .vector_bif => self.execVectorBif(insn),
            .vector_add => self.execVectorAddElements(insn),
            .vector_sub => self.execVectorSubElements(insn),
            .vector_sshl => self.execVectorShiftByVector(insn, true),
            .vector_ushl => self.execVectorShiftByVector(insn, false),
            .vector_cmgt => self.execVectorCompareSigned(insn, false),
            .vector_cmge => self.execVectorCompareSigned(insn, true),
            .vector_cmhi => self.execVectorCompareHigher(insn),
            .vector_cmhs => self.execVectorCompareHigherSame(insn),
            .vector_cmeq => self.execVectorCompareEqual(insn),
            .vector_dup_general => try self.execVectorDup(insn),
            .sysreg_read => try self.execMrs(@intCast(decoded.op1 & 0x1f), @intCast(decoded.op0)),
            .vector_multiple_structure => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorMultipleStructure(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_single_structure => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorSingleStructure(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld1_1 => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd1(mem, insn, 1, false);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld1_2 => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd1(mem, insn, 2, false);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld4r => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd4r(mem, insn, false);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld1r => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd1r(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld4r_post => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd4r(mem, insn, true);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld1_1_post => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd1(mem, insn, 1, true);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_ld1_2_post => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLd1(mem, insn, 2, true);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_load_store_unsigned => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLoadStoreUnsigned(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_load_store_unscaled => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLoadStoreUnscaled(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_load_store_register_offset => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLoadStoreRegisterOffset(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            .vector_load_store_pair => {
                const decoded_epoch_before = self.decoded_epoch;
                try self.execVectorLoadStorePair(mem, insn);
                return self.decoded_epoch != decoded_epoch_before;
            },
            else => unreachable,
        }
        return false;
    }

    inline fn execAdrDecoded(self: *Cpu, decoded: DecodedInsn, pc_before: u64) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        if ((decoded.op1 & (1 << 5)) != 0) {
            self.writeReg(rd, 64, (pc_before & ~@as(u64, 0xfff)) +% (decoded.op0 << 12));
        } else {
            self.writeReg(rd, 64, pc_before +% decoded.op0);
        }
    }

    inline fn execMoveWideDecoded(self: *Cpu, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        if ((operand & (1 << 14)) == 0) return self.execMoveWide(decoded.insn);
        const rd: u5 = @intCast(operand & 0x1f);
        const width: u8 = if ((operand & (1 << 5)) != 0) 64 else 32;
        const opc = (operand >> 6) & 0x3;
        const shift: u6 = @intCast((operand >> 8) & 0x3f);
        const imm = decoded.op0;
        const result = switch (opc) {
            0 => (~imm) & maskForWidth(width),
            2 => imm,
            3 => (self.readReg(rd, width) & ~(maskForBits(16) << shift)) | imm,
            else => unreachable,
        };
        self.writeReg(rd, width, result);
    }

    inline fn execLogicalImmediateDecoded(self: *Cpu, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        if ((operand & (1 << 13)) == 0) return self.execLogicalImmediate(decoded.insn);
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const width: u8 = if ((operand & (1 << 10)) != 0) 64 else 32;
        const opc = (operand >> 11) & 0x3;
        const lhs = self.readReg(rn, width);
        const result = switch (opc) {
            0, 3 => lhs & decoded.op0,
            1 => lhs | decoded.op0,
            2 => lhs ^ decoded.op0,
            else => unreachable,
        };
        if (opc == 3) {
            self.setNzFlags(result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    inline fn execLogicalImm64Decoded(self: *Cpu, decoded: DecodedInsn, comptime op: LogicalImm64Op) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const lhs = if (rn == 31) 0 else self.regs[rn];
        const result = switch (op) {
            .@"and", .ands => lhs & decoded.op0,
            .orr => lhs | decoded.op0,
            .eor => lhs ^ decoded.op0,
        };
        if (op == .ands) {
            self.nzcv = 0;
            if ((result & (@as(u64, 1) << 63)) != 0) self.nzcv |= flag_n;
            if (result == 0) self.nzcv |= flag_z;
            if (rd != 31) self.regs[rd] = result;
        } else if (rd == 31) {
            self.setCurrentSp(result);
        } else {
            self.regs[rd] = result;
        }
    }

    inline fn execMoveRegDecoded(self: *Cpu, decoded: DecodedInsn, comptime width: u8) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        self.writeReg(rd, width, self.readReg(rm, width));
    }

    inline fn execLogicalShiftedRegisterDecoded(self: *Cpu, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        if ((operand & (1 << 21)) == 0) return self.execLogicalShiftedRegister(decoded.insn);
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        const opc = (operand >> 16) & 0x3;
        const invert = (operand & (1 << 18)) != 0;
        const shift_type: u2 = @intCast((operand >> 19) & 0x3);
        const amount: u6 = @intCast(decoded.op0);
        var rhs = shiftValue(self.readReg(rm, width), width, shift_type, amount);
        if (invert) rhs = (~rhs) & maskForWidth(width);
        const lhs = self.readReg(rn, width);
        const result = switch (opc) {
            0, 3 => lhs & rhs,
            1 => lhs | rhs,
            2 => lhs ^ rhs,
            else => unreachable,
        };
        if (opc == 3) self.setNzFlags(result, width);
        self.writeReg(rd, width, result);
    }

    inline fn execAddSubShiftedRegisterDecoded(self: *Cpu, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        if ((operand & (1 << 20)) == 0) return self.execAddSubShiftedRegister(decoded.insn);
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        const is_sub = (operand & (1 << 16)) != 0;
        const set_flags = (operand & (1 << 17)) != 0;
        const shift_type: u2 = @intCast((operand >> 18) & 0x3);
        const amount: u6 = @intCast(decoded.op0);
        const lhs = self.readReg(rn, width);
        const rhs = shiftValue(self.readReg(rm, width), width, shift_type, amount);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
        }
        self.writeReg(rd, width, result);
    }

    inline fn execCmpShiftedRegDecoded(self: *Cpu, decoded: DecodedInsn, comptime width: u8) void {
        const rn: u5 = @intCast(decoded.op1 & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const lhs = self.readReg(rn, width);
        const rhs = self.readReg(rm, width);
        self.setSubFlags(lhs, rhs, (lhs -% rhs) & maskForWidth(width), width);
    }

    inline fn execAddReg64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        self.writeReg(rd, 64, self.readReg(rn, 64) +% self.readReg(rm, 64));
    }

    inline fn execSubReg64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        self.writeReg(rd, 64, self.readReg(rn, 64) -% self.readReg(rm, 64));
    }

    inline fn execAddsReg64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const lhs = self.readReg(rn, 64);
        const rhs = self.readReg(rm, 64);
        const result = lhs +% rhs;
        self.setAddFlags(lhs, rhs, result, 64);
        self.writeReg(rd, 64, result);
    }

    inline fn execAddLslReg32Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const shift: u5 = @intCast(decoded.op0);
        const lhs = self.readReg(rn, 32);
        const rhs = (self.readReg(rm, 32) << shift) & 0xffff_ffff;
        self.writeReg(rd, 32, lhs +% rhs);
    }

    inline fn execAddSubExtendedRegisterDecoded(self: *Cpu, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        if ((operand & (1 << 21)) == 0) return self.execAddSubExtendedRegister(decoded.insn);
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        const is_sub = (operand & (1 << 16)) != 0;
        const set_flags = (operand & (1 << 17)) != 0;
        const option: u3 = @intCast((operand >> 18) & 0x7);
        const amount: u3 = @intCast(decoded.op0);
        const lhs = self.readRegOrSp(rn, width);
        const rhs = (extendRegister(self.readReg(rm, 64), option, width) orelse return error.UnsupportedInstruction) << @intCast(amount);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    inline fn execDataProcessingRegisterDecoded(self: *Cpu, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        const subkind = (operand >> 22) & 0x3;
        if (subkind == 0) return self.execDataProcessingRegister(decoded.insn);
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        switch (subkind) {
            1 => {
                const shift_type: u2 = @intCast((operand >> 16) & 0x3);
                const amount: u6 = @intCast(self.readReg(rm, width) & (@as(u64, width) - 1));
                self.writeReg(rd, width, shiftValue(self.readReg(rn, width), width, shift_type, amount));
            },
            2 => {
                const cond: u4 = @intCast((operand >> 16) & 0xf);
                const invert = (operand & (1 << 20)) != 0;
                const increment = (operand & (1 << 21)) != 0;
                const rhs = self.readReg(rm, width);
                const other = if (invert) (if (increment) 0 -% rhs else ~rhs) else if (increment) rhs +% 1 else rhs;
                const result = if (self.conditionHolds(cond)) self.readReg(rn, width) else other & maskForWidth(width);
                self.writeReg(rd, width, result);
            },
            3 => {
                const ra: u5 = @intCast(decoded.op0);
                const product = self.readReg(rn, width) *% self.readReg(rm, width);
                const acc = self.readReg(ra, width);
                const result = if ((operand & (1 << 16)) != 0) acc -% product else acc +% product;
                self.writeReg(rd, width, result & maskForWidth(width));
            },
            else => unreachable,
        }
    }

    inline fn execAddSubImmediateDecoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const width: u8 = if ((decoded.op1 & (1 << 10)) != 0) 64 else 32;
        const is_sub = (decoded.op1 & (1 << 11)) != 0;
        const set_flags = (decoded.op1 & (1 << 12)) != 0;
        const lhs = self.readRegOrSp(rn, width);
        const result = if (is_sub) (lhs -% decoded.op0) & maskForWidth(width) else (lhs +% decoded.op0) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, decoded.op0, result, width) else self.setAddFlags(lhs, decoded.op0, result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    /// ADD/SUB (immediate) with width, operation and flags fixed: CMP/CMN
    /// (`write` false: Rd is ZR), ADDS/SUBS, 32-bit ADD/SUB (Rd, Rn may be
    /// WSP). Rn = 31 is SP in every form.
    inline fn execAddSubImmSpec(self: *Cpu, decoded: DecodedInsn, comptime width: u8, comptime sub: bool, comptime flags: bool, comptime write: bool) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const mask = comptime maskForWidth(width);
        const lhs = (if (rn == 31) self.currentSp() else self.regs[rn]) & mask;
        const imm = decoded.op0;
        const result = (if (sub) lhs -% imm else lhs +% imm) & mask;
        if (flags) {
            if (sub) self.setSubFlags(lhs, imm, result, width) else self.setAddFlags(lhs, imm, result, width);
            if (write and rd != 31) self.regs[rd] = result;
        } else if (rd == 31) {
            self.setCurrentSp(result);
        } else {
            self.regs[rd] = result;
        }
    }

    /// UBFM/SBFM: ((x << a) >> b) << c, masked to the width (see ubfm_shift).
    inline fn execBitfieldShiftDecoded(self: *Cpu, decoded: DecodedInsn, comptime signed: bool) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const a: u6 = @intCast(decoded.op0 & 0x3f);
        const b: u6 = @intCast((decoded.op0 >> 8) & 0x3f);
        const c: u6 = @intCast((decoded.op0 >> 16) & 0x3f);
        const wide = (decoded.op0 >> 24) & 1 != 0;
        const source: u64 = if (rn == 31) 0 else if (wide) self.regs[rn] else self.regs[rn] & 0xffff_ffff;
        const shifted = source << a;
        const field: u64 = if (signed) @bitCast(@as(i64, @bitCast(shifted)) >> b) else shifted >> b;
        const result = (field << c) & (if (wide) ~@as(u64, 0) else 0xffff_ffff);
        if (rd != 31) self.regs[rd] = result;
    }

    /// AND/ORR/EOR/ANDS (shifted register, LSL), width and operation fixed.
    inline fn execLogicalLslDecoded(self: *Cpu, decoded: DecodedInsn, comptime width: u8, comptime op: LogicalImm64Op) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const amount: u6 = @intCast(decoded.op0);
        const mask = comptime maskForWidth(width);
        const lhs = if (rn == 31) 0 else self.regs[rn];
        const rhs = (if (rm == 31) 0 else self.regs[rm]) << amount;
        const result = (switch (op) {
            .@"and", .ands => lhs & rhs,
            .orr => lhs | rhs,
            .eor => lhs ^ rhs,
        }) & mask;
        if (op == .ands) self.setNzFlags(result, width);
        if (rd != 31) self.regs[rd] = result;
    }

    /// ADD/SUB (shifted register, LSL, no flags); ZR, not SP, for 31.
    inline fn execAddSubLslDecoded(self: *Cpu, decoded: DecodedInsn, comptime width: u8, comptime sub: bool) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const amount: u6 = @intCast(decoded.op0);
        const lhs = if (rn == 31) 0 else self.regs[rn];
        const rhs = (if (rm == 31) 0 else self.regs[rm]) << amount;
        const result = (if (sub) lhs -% rhs else lhs +% rhs) & comptime maskForWidth(width);
        if (rd != 31) self.regs[rd] = result;
    }

    /// ADD/SUB (extended register, 64-bit, no flags): Rd and Rn 31 are SP.
    inline fn execAddSubExt64Decoded(self: *Cpu, decoded: DecodedInsn, comptime sub: bool) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const option: u3 = @intCast((decoded.op1 >> 15) & 0x7);
        const amount: u3 = @intCast(decoded.op0);
        const index = if (rm == 31) 0 else self.regs[rm];
        const extended: u64 = switch (option) {
            0 => index & 0xff,
            1 => index & 0xffff,
            2 => index & 0xffff_ffff,
            3, 7 => index,
            4 => signExtend(index & 0xff, 8),
            5 => signExtend(index & 0xffff, 16),
            6 => signExtend(index & 0xffff_ffff, 32),
        };
        const lhs = if (rn == 31) self.currentSp() else self.regs[rn];
        const rhs = extended << amount;
        const result = if (sub) lhs -% rhs else lhs +% rhs;
        if (rd == 31) self.setCurrentSp(result) else self.regs[rd] = result;
    }

    inline fn execCondSelectDecoded(self: *Cpu, decoded: DecodedInsn) void {
        const operand = decoded.operand();
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        const cond: u4 = @intCast((operand >> 16) & 0xf);
        const invert = (operand & (1 << 20)) != 0;
        const increment = (operand & (1 << 21)) != 0;
        const rhs = self.readReg(rm, width);
        const other = if (invert) (if (increment) 0 -% rhs else ~rhs) else if (increment) rhs +% 1 else rhs;
        const result = if (self.conditionHolds(cond)) self.readReg(rn, width) else other & maskForWidth(width);
        self.writeReg(rd, width, result);
    }

    inline fn execMulAddDecoded(self: *Cpu, decoded: DecodedInsn) void {
        const operand = decoded.operand();
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        const ra: u5 = @intCast(decoded.op0);
        const product = self.readReg(rn, width) *% self.readReg(rm, width);
        const acc = self.readReg(ra, width);
        const result = if ((operand & (1 << 16)) != 0) acc -% product else acc +% product;
        self.writeReg(rd, width, result & maskForWidth(width));
    }

    inline fn execShiftVarDecoded(self: *Cpu, decoded: DecodedInsn) void {
        const operand = decoded.operand();
        const rd: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const rm: u5 = @intCast((operand >> 10) & 0x1f);
        const width: u8 = if ((operand & (1 << 15)) != 0) 64 else 32;
        const shift_type: u2 = @intCast((operand >> 16) & 0x3);
        const amount: u6 = @intCast(self.readReg(rm, width) & (@as(u64, width) - 1));
        self.writeReg(rd, width, shiftValue(self.readReg(rn, width), width, shift_type, amount));
    }

    /// AND/ORR/EOR/ANDS (immediate), 32-bit. Rd 31 is WSP except for ANDS.
    inline fn execLogicalImm32Decoded(self: *Cpu, decoded: DecodedInsn, comptime op: LogicalImm64Op) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const lhs = if (rn == 31) 0 else self.regs[rn] & 0xffff_ffff;
        const result = switch (op) {
            .@"and", .ands => lhs & decoded.op0,
            .orr => lhs | decoded.op0,
            .eor => lhs ^ decoded.op0,
        } & 0xffff_ffff;
        if (op == .ands) {
            self.setNzFlags(result, 32);
            if (rd != 31) self.regs[rd] = result;
        } else if (rd == 31) {
            self.setCurrentSp(result);
        } else {
            self.regs[rd] = result;
        }
    }

    inline fn execMovkDecoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const shift: u6 = @intCast((decoded.op1 >> 5) & 0x3f);
        const width_mask: u64 = if ((decoded.op1 >> 11) & 1 != 0) ~@as(u64, 0) else 0xffff_ffff;
        if (rd == 31) return;
        self.regs[rd] = ((self.regs[rd] & ~(@as(u64, 0xffff) << shift)) | decoded.op0) & width_mask;
    }

    inline fn execAddImm64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const lhs = if (rn == 31) self.currentSp() else self.regs[rn];
        const result = lhs +% decoded.op0;
        if (rd == 31) {
            self.setCurrentSp(result);
        } else {
            self.regs[rd] = result;
        }
    }

    inline fn execSubImm64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const lhs = if (rn == 31) self.currentSp() else self.regs[rn];
        const result = lhs -% decoded.op0;
        if (rd == 31) {
            self.setCurrentSp(result);
        } else {
            self.regs[rd] = result;
        }
    }

    inline fn execStoreUnsignedDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, decoded: DecodedInsn) !void {
        const size: u6 = comptime switch (T) {
            u8 => 0,
            u16 => 1,
            u32 => 2,
            u64 => 3,
            else => unreachable,
        };
        _ = size;
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const addr = (try self.addressBaseVia(path, rn)) +% decoded.op0;
        const value = self.readReg(rt, if (T == u64) 64 else 32);
        try self.storeVia(path, mem, T, addr, value);
    }

    inline fn execLoadUnsignedDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, decoded: DecodedInsn) !void {
        const size: u6 = comptime switch (T) {
            u8 => 0,
            u16 => 1,
            u32 => 2,
            u64 => 3,
            else => unreachable,
        };
        _ = size;
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const addr = (try self.addressBaseVia(path, rn)) +% decoded.op0;
        const value = try self.loadVia(path, mem, T, addr);
        self.writeReg(rt, if (T == u64) 64 else 32, value);
    }

    inline fn execStoreRegisterOffsetDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, decoded: DecodedInsn) !void {
        const size: u3 = comptime switch (T) {
            u8 => 0,
            u16 => 1,
            u32 => 2,
            u64 => 3,
            else => unreachable,
        };
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const option: u3 = @intCast((decoded.op1 >> 15) & 0x7);
        const scaled = (decoded.op1 & (1 << 18)) != 0;
        // The decoder only gives these kinds options 2, 3, 6 and 7.
        const index = self.readReg(rm, 64);
        const extended = switch (option) {
            2 => index & 0xffff_ffff,
            6 => signExtend(index & 0xffff_ffff, 32),
            else => index,
        };
        const offset = extended << (if (scaled) size else 0);
        const addr = (try self.addressBaseVia(path, rn)) +% offset;
        const value = self.readReg(rt, if (T == u64) 64 else 32);
        try self.storeVia(path, mem, T, addr, value);
    }

    inline fn execLoadRegisterOffsetDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, decoded: DecodedInsn) !void {
        const size: u3 = comptime switch (T) {
            u8 => 0,
            u16 => 1,
            u32 => 2,
            u64 => 3,
            else => unreachable,
        };
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rm: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const option: u3 = @intCast((decoded.op1 >> 15) & 0x7);
        const scaled = (decoded.op1 & (1 << 18)) != 0;
        // The decoder only gives these kinds options 2, 3, 6 and 7.
        const index = self.readReg(rm, 64);
        const extended = switch (option) {
            2 => index & 0xffff_ffff,
            6 => signExtend(index & 0xffff_ffff, 32),
            else => index,
        };
        const offset = extended << (if (scaled) size else 0);
        const addr = (try self.addressBaseVia(path, rn)) +% offset;
        const value = try self.loadVia(path, mem, T, addr);
        self.writeReg(rt, if (T == u64) 64 else 32, value);
    }

    inline fn execStorePairDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, decoded: DecodedInsn) !void {
        const width: u8 = if (T == u64) 64 else 32;
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rt2: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const mode = (decoded.op1 >> 15) & 0x3;
        const base = (try self.addressBaseVia(path, rn));
        const addr = if (mode == 1) base else base +% decoded.op0;
        if (comptime path == .fast) {
            // One page-cache hit, or the .full handler: no fallback inlined
            // here. The registers are read after the cache check, so fewer
            // values stay live across it and the handler needs no frame.
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) return error.ThreadedSlowPath;
            const stride = @sizeOf(T);
            const entry = self.writeCacheEntry(addr);
            if (entry.tag != self.pageCacheTag(lastByte(addr, stride * 2))) return error.ThreadedSlowPath;
            const offset: usize = @intCast(addr & min_page_mask);
            const page = entry.page_ptr;
            const paddr = entry.paddr_base + offset;
            const a = self.readReg(rt, width);
            const b = self.readReg(rt2, width);
            std.mem.writeInt(T, page[offset..][0..stride], @truncate(a), .little);
            std.mem.writeInt(T, page[offset + stride ..][0..stride], @truncate(b), .little);
            if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedStore(T, addr, paddr, a);
            self.recordWatchedStore(T, addr +% stride, paddr + stride, b);
            return;
        }
        const a = self.readReg(rt, width);
        const b = self.readReg(rt2, width);
        if (!try self.storePairFast(path, mem, T, addr, a, b)) {
            try self.storeVia(path, mem, T, addr, a);
            try self.storeVia(path, mem, T, addr +% @sizeOf(T), b);
        }
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn execLoadPairDecoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, decoded: DecodedInsn) !void {
        const width: u8 = if (T == u64) 64 else 32;
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const rt2: u5 = @intCast((decoded.op1 >> 10) & 0x1f);
        const mode = (decoded.op1 >> 15) & 0x3;
        const base = (try self.addressBaseVia(path, rn));
        const addr = if (mode == 1) base else base +% decoded.op0;
        if (comptime path == .fast) {
            // As in execStorePairDecoded: a page-cache hit or the .full handler.
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) return error.ThreadedSlowPath;
            const stride = @sizeOf(T);
            const entry = self.readCacheEntry(addr);
            if (entry.tag != self.pageCacheTag(lastByte(addr, stride * 2))) return error.ThreadedSlowPath;
            const offset: usize = @intCast(addr & min_page_mask);
            const first = std.mem.readInt(T, entry.page_ptr[offset..][0..stride], .little);
            const second = std.mem.readInt(T, entry.page_ptr[offset + stride ..][0..stride], .little);
            self.writeReg(rt, width, first);
            self.writeReg(rt2, width, second);
            if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
            return;
        }
        const pair = (try self.loadPairFast(path, mem, T, addr)) orelse .{
            try self.loadVia(path, mem, T, addr),
            try self.loadVia(path, mem, T, addr +% @sizeOf(T)),
        };
        self.writeReg(rt, width, pair[0]);
        self.writeReg(rt2, width, pair[1]);
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn tryExecuteBranchSystem(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !bool {
        const top: u8 = @intCast(insn >> 24);
        switch (top) {
            0xd6 => {
                if ((insn & 0xffff_fc1f) == 0xd65f_0000) {
                    self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64)));
                    return true;
                }
                if ((insn & 0xffff_fc1f) == 0xd61f_0000) {
                    self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64)));
                    return true;
                }
                if ((insn & 0xffff_fc1f) == 0xd63f_0000) {
                    const target = self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64));
                    self.writeReg(30, 64, self.pc);
                    self.branchTo(pc_before, insn, target);
                    return true;
                }
                if (insn == 0xd69f_03e0) {
                    try self.execEret(mem);
                    return true;
                }
                return false;
            },
            0xd5 => {
                if (insn == 0xd503_205f or insn == 0xd503_207f) {
                    self.waitHint(insn);
                    return true;
                }
                if ((insn & 0xffff_f0ff) == 0xd503_305f) {
                    self.clearExclusive();
                    return true;
                }
                if (isBarrier(insn)) {
                    self.execBarrier(insn);
                    return true;
                }
                if ((insn & 0xfff0_0000) == 0xd530_0000) {
                    try self.execMrs(@intCast(insn & 0x1f), @intCast((insn >> 5) & 0xffff));
                    return true;
                }
                if ((insn & 0xfff0_0000) == 0xd510_0000) {
                    try self.execMsr(@intCast(insn & 0x1f), @intCast((insn >> 5) & 0xffff));
                    return true;
                }
                if ((insn & 0xff00_0000) == 0xd500_0000) {
                    try self.execSystemInstruction(mem, insn);
                    return true;
                }
                return false;
            },
            0xd4 => {
                if ((insn & 0xffe0_001f) == 0xd400_0002 or (insn & 0xffe0_001f) == 0xd400_0003) {
                    try self.handlePsciCall();
                    return true;
                }
                if ((insn & 0xffe0_001f) == 0xd400_0001) return error.SupervisorCall;
                if ((insn & 0xffe0_001f) == 0xd420_0000) return error.Breakpoint;
                return false;
            },
            else => {},
        }
        if ((insn & 0x7c00_0000) == 0x1400_0000) {
            const imm = signExtend(@as(u64, insn & 0x03ff_ffff) << 2, 28);
            if ((insn & 0x8000_0000) != 0) self.writeReg(30, 64, self.pc);
            self.branchTo(pc_before, insn, pc_before +% imm);
            return true;
        }
        if ((insn & 0xff00_0010) == 0x5400_0000) {
            const imm = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
            const cond: u4 = @intCast(insn & 0xf);
            if (self.conditionHolds(cond)) self.branchTo(pc_before, insn, pc_before +% imm);
            return true;
        }
        if ((insn & 0x7e00_0000) == 0x3400_0000) {
            const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
            const rt: u5 = @intCast(insn & 0x1f);
            const imm = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
            const is_nonzero = (insn & 0x0100_0000) != 0;
            const value = self.readReg(rt, width);
            if ((value != 0) == is_nonzero) self.branchTo(pc_before, insn, pc_before +% imm);
            return true;
        }
        if ((insn & 0x7e00_0000) == 0x3600_0000) {
            const rt: u5 = @intCast(insn & 0x1f);
            const bit_index: u6 = @intCast(((insn >> 19) & 0x1f) | ((insn >> 26) & 0x20));
            const imm = signExtend(@as(u64, (insn >> 5) & 0x3fff) << 2, 16);
            const is_nonzero = (insn & 0x0100_0000) != 0;
            const bit_set = ((self.readReg(rt, 64) >> bit_index) & 1) != 0;
            if (bit_set == is_nonzero) self.branchTo(pc_before, insn, pc_before +% imm);
            return true;
        }
        if ((insn & 0xffff_fc1f) == 0xd65f_0000) {
            self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64)));
            return true;
        }
        if ((insn & 0xffff_fc1f) == 0xd61f_0000) {
            self.branchTo(pc_before, insn, self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64)));
            return true;
        }
        if ((insn & 0xffff_fc1f) == 0xd63f_0000) {
            const target = self.branchTarget(self.readReg(@intCast((insn >> 5) & 0x1f), 64));
            self.writeReg(30, 64, self.pc);
            self.branchTo(pc_before, insn, target);
            return true;
        }
        if (insn == 0xd69f_03e0) {
            try self.execEret(mem);
            return true;
        }
        if (insn == 0xd503_205f or insn == 0xd503_207f) {
            self.waitHint(insn);
            return true;
        }
        if ((insn & 0xffff_f0ff) == 0xd503_305f) {
            self.clearExclusive();
            return true;
        }
        if (isBarrier(insn)) {
            self.execBarrier(insn);
            return true;
        }
        if ((insn & 0xffe0_001f) == 0xd400_0002 or (insn & 0xffe0_001f) == 0xd400_0003) {
            try self.handlePsciCall();
            return true;
        }
        if ((insn & 0xffe0_001f) == 0xd400_0001) return error.SupervisorCall;
        if ((insn & 0xffe0_001f) == 0xd420_0000) return error.Breakpoint;
        if ((insn & 0xfff0_0000) == 0xd530_0000) {
            try self.execMrs(@intCast(insn & 0x1f), @intCast((insn >> 5) & 0xffff));
            return true;
        }
        if ((insn & 0xfff0_0000) == 0xd510_0000) {
            try self.execMsr(@intCast(insn & 0x1f), @intCast((insn >> 5) & 0xffff));
            return true;
        }
        if ((insn & 0xff00_0000) == 0xd500_0000) {
            try self.execSystemInstruction(mem, insn);
            return true;
        }
        return false;
    }

    inline fn tryExecuteScalarDataProcessing(self: *Cpu, insn: u32, pc_before: u64) !bool {
        const group: u5 = @intCast((insn >> 24) & 0x1f);
        switch (group) {
            0x10 => {
                const rd: u5 = @intCast(insn & 0x1f);
                const immlo = (insn >> 29) & 0x3;
                const immhi = (insn >> 5) & 0x7_ffff;
                const imm = (immhi << 2) | immlo;
                if ((insn & 0x8000_0000) != 0) {
                    self.writeReg(rd, 64, (pc_before & ~@as(u64, 0xfff)) +% (signExtend(imm, 21) << 12));
                } else {
                    self.writeReg(rd, 64, pc_before +% signExtend(imm, 21));
                }
                return true;
            },
            0x11 => {
                try self.execAddSubImmediate(insn);
                return true;
            },
            0x12 => {
                if ((insn & 0x0080_0000) != 0) {
                    try self.execMoveWide(insn);
                } else {
                    try self.execLogicalImmediate(insn);
                }
                return true;
            },
            0x13 => {
                if ((insn & 0x0080_0000) != 0) {
                    try self.execExtractRegister(insn);
                } else {
                    try self.execBitfieldImmediate(insn);
                }
                return true;
            },
            0x0a => {
                try self.execLogicalShiftedRegister(insn);
                return true;
            },
            0x0b => {
                if ((insn & 0x0020_0000) != 0) {
                    try self.execAddSubExtendedRegister(insn);
                } else {
                    try self.execAddSubShiftedRegister(insn);
                }
                return true;
            },
            0x1a, 0x1b => {
                try self.execDataProcessingRegister(insn);
                return true;
            },
            else => return false,
        }
    }

    inline fn tryExecuteScalarLoadStore(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !bool {
        if ((insn & 0x0400_0000) != 0) return false;
        const group: u6 = @intCast((insn >> 24) & 0x3f);
        switch (group) {
            0x39 => {
                try self.execLoadStoreUnsigned(mem, insn);
                return true;
            },
            0x38 => {
                if ((insn & 0x0020_0000) == 0) {
                    try self.execLoadStoreIndexed(mem, insn);
                    return true;
                }
                switch ((insn >> 10) & 0x3) {
                    0 => {
                        try self.execAtomicMemory(mem, insn);
                        return true;
                    },
                    2 => {
                        try self.execLoadStoreRegisterOffset(mem, insn);
                        return true;
                    },
                    else => return false,
                }
            },
            0x28, 0x29 => {
                try self.execLoadStorePair(mem, insn);
                return true;
            },
            0x18, 0x19 => {
                if ((insn & 0x3b00_0000) != 0x1800_0000) return false;
                try self.execLoadLiteral(mem, insn, pc_before);
                return true;
            },
            0x08 => {
                try self.execLoadStoreExclusive(mem, insn);
                return true;
            },
            else => return false,
        }
    }

    inline fn tryExecuteLoadStore(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !bool {
        if ((insn & 0xbf00_0000) == 0x0c00_0000) {
            try self.execVectorMultipleStructure(mem, insn);
            return true;
        }
        if ((insn & 0xffff_f000) == 0x4c40_7000) {
            try self.execVectorLd1(mem, insn, 1, false);
            return true;
        }
        if ((insn & 0xffff_f000) == 0x4c40_a000) {
            try self.execVectorLd1(mem, insn, 2, false);
            return true;
        }
        if ((insn & 0xffff_fc00) == 0x4d60_e800) {
            try self.execVectorLd4r(mem, insn, false);
            return true;
        }
        if (isVectorLd1r(insn)) {
            try self.execVectorLd1r(mem, insn);
            return true;
        }
        if ((insn & 0xffff_fc00) == 0x4dff_e800) {
            try self.execVectorLd4r(mem, insn, true);
            return true;
        }
        if ((insn & 0xffff_f000) == 0x4cdf_7000) {
            try self.execVectorLd1(mem, insn, 1, true);
            return true;
        }
        if ((insn & 0xffff_f000) == 0x4cdf_a000) {
            try self.execVectorLd1(mem, insn, 2, true);
            return true;
        }
        if ((insn & 0xbf00_0000) == 0x0d00_0000) {
            try self.execVectorSingleStructure(mem, insn);
            return true;
        }
        if ((insn & 0x3f00_0000) == 0x3d00_0000) {
            try self.execVectorLoadStoreUnsigned(mem, insn);
            return true;
        }
        if ((insn & 0x3f20_0000) == 0x3c00_0000) {
            try self.execVectorLoadStoreUnscaled(mem, insn);
            return true;
        }
        if ((insn & 0x3f00_0000) == 0x0800_0000) {
            try self.execLoadStoreExclusive(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0000) {
            try self.execAtomicMemory(mem, insn);
            return true;
        }
        if ((insn & 0x3f20_0c00) == 0x1900_0000) {
            try self.execLoadStoreRcpc2(mem, insn);
            return true;
        }
        if ((insn & 0x3b00_0000) == 0x1800_0000) {
            try self.execLoadLiteral(mem, insn, pc_before);
            return true;
        }
        if ((insn & 0x3b00_0000) == 0x3900_0000) {
            try self.execLoadStoreUnsigned(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0000) {
            try self.execLoadStoreIndexed(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0400) {
            try self.execLoadStoreIndexed(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0c00) {
            try self.execLoadStoreIndexed(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0800) {
            try self.execLoadStoreIndexed(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0800 and (insn & 0x0400_0000) != 0) {
            try self.execVectorLoadStoreRegisterOffset(mem, insn);
            return true;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0800) {
            try self.execLoadStoreRegisterOffset(mem, insn);
            return true;
        }
        if ((insn & 0x3a00_0000) == 0x2800_0000) {
            try self.execLoadStorePair(mem, insn);
            return true;
        }
        return false;
    }

    /// AArch64.BranchAddr: with top-byte-ignore (TCR_EL1.TBI0/TBI1 for the
    /// half of the address space bit 55 selects) the target's top byte is
    /// the sign extension of bit 55.
    inline fn branchTarget(self: *const Cpu, target: u64) u64 {
        const canonical: u64 = @bitCast(@as(i64, @bitCast(target << 8)) >> 8);
        if (canonical == target) return target;
        const tbi_bit: u6 = if ((target >> 55) & 1 == 0) 37 else 38;
        return if ((self.tcr_el1 >> tbi_bit) & 1 != 0) canonical else target;
    }

    inline fn branchTo(self: *Cpu, pc_before: u64, insn: u32, target: u64) void {
        if (!cpu_profile_options.runtime_debug_trace_enabled or !self.debug_user_trace_enabled) {
            @branchHint(.likely);
            self.pc = target;
            return;
        }
        self.debug_last_branch_pc = pc_before;
        self.debug_last_branch_insn = insn;
        self.debug_last_branch_target = target;
        if (self.current_el == 0) {
            self.debug_last_user_branch_pc = pc_before;
            self.debug_last_user_branch_insn = insn;
            self.debug_last_user_branch_target = target;
        }
        self.pc = target;
    }

    inline fn recordUserInstruction(self: *Cpu, pc_before: u64, insn: u32) void {
        if (!cpu_profile_options.runtime_debug_trace_enabled) return;
        if (!self.debug_user_trace_enabled) return;
        if (self.current_el != 0) return;
        const slot: usize = self.debug_user_trace_index;
        self.debug_user_trace_pc[slot] = pc_before;
        self.debug_user_trace_insn[slot] = insn;
        self.debug_user_trace_sp[slot] = self.currentSp();
        self.debug_user_trace_lr[slot] = self.regs[30];
        self.debug_user_trace_x0[slot] = self.regs[0];
        self.debug_user_trace_x1[slot] = self.regs[1];
        self.debug_user_trace_x2[slot] = self.regs[2];
        self.debug_user_trace_x16[slot] = self.regs[16];
        self.debug_user_trace_x17[slot] = self.regs[17];
        self.debug_user_trace_x8[slot] = self.regs[8];
        self.debug_user_trace_index = @intCast((slot + 1) % debug_user_trace_len);
        if (self.debug_user_trace_count < debug_user_trace_len) {
            self.debug_user_trace_count += 1;
        }
    }

    fn tryTakeIrq(self: *Cpu, mem: *memory.MachineMemory) bool {
        if (self.smpShared()) |shared| return self.smpTryTakeIrq(shared);
        const bus = mem.devices orelse return false;
        self.refreshTimerInterrupts(bus);
        if (self.vbar_el1 == 0 or !bus.hasPendingGicIrq() or !self.irqUnmasked()) return false;
        const vector_offset: u64 = if (self.current_el == 0) 0x480 else 0x280;
        self.elr_el1 = self.pc;
        self.spsr_el1 = self.currentPstate();
        self.daif |= 0x3c0;
        self.pc = self.vbar_el1 + vector_offset;
        self.setCurrentEl(1);
        return true;
    }

    fn hasPendingIrq(self: *Cpu, mem: *memory.MachineMemory) bool {
        if (self.smpShared()) |shared| {
            self.smpRefreshTimers(shared);
            return shared.gic.signal[self.cpu_index].load(.seq_cst) < self.icc_pmr_el1;
        }
        const bus = mem.devices orelse return false;
        self.refreshTimerInterrupts(bus);
        return bus.hasPendingGicIrq();
    }

    /// How long WFI may sleep: until the earlier enabled timer is due, at
    /// most `max_ns`. A timer that became due since the interrupt check
    /// gives 0 (the run loop takes its interrupt), not `max_ns`.
    fn wfiSleepNanos(self: *Cpu, max_ns: u64) u64 {
        var sleep_ns = max_ns;
        if (self.timerSleepNanos(self.cntp_ctl_el0, self.cntp_cval_el0)) |timer_ns| sleep_ns = @min(sleep_ns, timer_ns);
        if (self.timerSleepNanos(self.cntv_ctl_el0, self.cntv_cval_el0)) |timer_ns| sleep_ns = @min(sleep_ns, timer_ns);
        return sleep_ns;
    }

    fn timerSleepNanos(self: *Cpu, ctl: u32, cval: u64) ?u64 {
        if ((ctl & 0x3) != 0x1) return null;
        const counter = self.genericTimerCounter();
        if (counter >= cval) return 0;
        const ticks = cval - counter;
        const ns = @divCeil(@as(u128, ticks) * std.time.ns_per_s, boot.arch_timer_freq);
        return @intCast(@min(ns, std.math.maxInt(u64)));
    }

    pub fn refreshTimerInterrupts(self: *Cpu, bus: anytype) void {
        bus.setGicIrq(gic_intid_phys_timer, self.timerDue(self.cntp_ctl_el0, self.cntp_cval_el0));
        bus.setGicIrq(gic_intid_virt_timer, self.timerDue(self.cntv_ctl_el0, self.cntv_cval_el0));
    }

    fn irqUnmasked(self: *const Cpu) bool {
        if ((self.daif & 0x80) != 0) return false;
        if (self.icc_pmr_el1 <= @as(u64, gic_default_irq_priority)) return false;
        return true;
    }

    inline fn execSystemInstruction(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const op0 = (insn >> 19) & 0x3;
        const op1 = (insn >> 16) & 0x7;
        const crn = (insn >> 12) & 0xf;
        const crm = (insn >> 8) & 0xf;
        const op2 = (insn >> 5) & 0x7;
        const rt: u5 = @intCast(insn & 0x1f);
        if (self.current_el == 0) try self.checkEl0SystemInstruction(insn);

        // FEAT_FlagM / FEAT_FlagM2: CFINV, XAFLAG, AXFLAG (CRm must be 0).
        if (op0 == 0 and op1 == 0 and crn == 4 and crm == 0 and rt == 31) {
            if (op2 == 0) {
                self.nzcv ^= flag_c;
                return;
            }
            if (op2 == 1) {
                const z = (self.nzcv & flag_z) != 0;
                const c = (self.nzcv & flag_c) != 0;
                var next: u32 = 0;
                if (!c and !z) next |= flag_n;
                if (z and c) next |= flag_z;
                if (c or z) next |= flag_c;
                if (!c and z) next |= flag_v;
                self.nzcv = next;
                return;
            }
            if (op2 == 2) {
                const z = (self.nzcv & flag_z) != 0;
                const c = (self.nzcv & flag_c) != 0;
                const v = (self.nzcv & flag_v) != 0;
                var next: u32 = 0;
                if (z or v) next |= flag_z;
                if (c and !v) next |= flag_c;
                self.nzcv = next;
                return;
            }
        }

        // FEAT_DIT: MSR DIT, #imm (op0=0, op1=3, CRn=4, op2=2, Rt=31).
        if (op0 == 0 and op1 == 3 and crn == 4 and rt == 31 and op2 == 2) {
            self.dit = (crm & 1) != 0;
            return;
        }

        if (op0 == 0 and op1 == 3 and crn == 4 and rt == 31 and (op2 == 6 or op2 == 7)) {
            const mask = (crm << 6) & 0x3c0;
            if (op2 == 6) {
                self.daif |= mask;
            } else {
                self.noteIrqUnmask(self.daif & ~mask);
                self.daif &= ~mask;
            }
            return;
        }

        if (op0 == 1 and op1 == 0 and crn == 7 and crm == 8 and op2 <= 3) {
            const access: memory.Access = if ((op2 & 1) != 0) .write else .read;
            try self.addressTranslate(mem, self.readReg(rt, 64), access);
            return;
        }

        if (op0 == 1 and crn == 8) {
            const xt = self.readReg(rt, 64);
            if (self.tlbiUserPage(op1, crm, op2, xt)) |va| self.flushTlbUserPage(va) else self.flushTlb();
            if (self.smpShared()) |shared| self.smpBroadcastTlbi(shared, op1, crm, op2, xt);
            return;
        }

        // IC IALLUIS / IC IALLU: on multi-core machines every decoded block
        // goes (single-core machines track code stores exactly).
        if (op0 == 1 and op1 == 0 and crn == 7 and (crm == 1 or crm == 5) and op2 == 0) {
            if (self.smpShared() != null) self.smpInvalidateAllDecoded();
            return;
        }

        if (op0 == 1 and op1 == 3 and crn == 7 and crm == 4 and op2 == 1) {
            try self.dataCacheZeroByVa(mem, self.readReg(rt, 64));
            return;
        }

        // DC CVAC/CVAU/CVAP/CVADP/CIVAC, IC IVAU: no cache to maintain, but
        // the address must translate (a data abort, reported as a read).
        if (op0 == 1 and op1 == 3 and crn == 7 and op2 == 1 and (crm == 5 or crm == 10 or crm == 11 or crm == 12 or crm == 13 or crm == 14)) {
            const vaddr = self.readReg(rt, 64);
            const paddr = self.translateAddress(mem, vaddr, .read) catch |err| {
                self.debug_fault_addr = vaddr;
                self.debug_fault_access = .read;
                return err;
            };
            // IC IVAU on a multi-core machine: code another core decoded may
            // have changed under a store that missed the tracking bit.
            if (self.smpShared() != null and crm == 5) self.smpInvalidateDecodedAt(paddr);
            return;
        }
    }

    fn addressTranslate(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, access: memory.Access) !void {
        const paddr = self.translateAddress(mem, vaddr, access) catch |err| {
            const status = switch (err) {
                error.AddressSizeFault => self.faultStatus(0x00),
                error.TranslationFault => self.faultStatus(0x04),
                error.PermissionFault => self.faultStatus(0x0c),
                error.UnmappedAddress => self.faultStatus(0x10),
                error.AccessCrossesRange => self.faultStatus(0x21),
            };
            self.par_el1 = (1 << 11) | 1 | (status << 1);
            return;
        };
        self.par_el1 = (1 << 11) | (paddr & ~@as(u64, 0xfff));
    }

    fn dataCacheZeroByVa(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) !void {
        self.dataCacheZeroBlock(mem, vaddr) catch |err| {
            // The fault address is Xt, not the block's.
            self.debug_fault_addr = vaddr;
            return err;
        };
    }

    fn dataCacheZeroBlock(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) !void {
        const block_size: u64 = 64;
        const base = vaddr & ~(block_size - 1);
        if (try self.zeroCacheBlockFast(mem, base)) return;

        var offset: u64 = 0;
        while (offset < block_size) : (offset += @sizeOf(u64)) {
            try self.store(mem, u64, base + offset, 0);
        }
    }

    inline fn zeroCacheBlockFast(self: *Cpu, mem: *memory.MachineMemory, base: u64) !bool {
        const block_size: usize = 64;
        if (accessCrossesMinPage(base, block_size)) return false;

        const paddr = self.translateAddress(mem, base, .write) catch |err| {
            self.debug_fault_addr = base;
            self.debug_fault_access = .write;
            return err;
        };
        const page_ptr = mem.physicalPagePtr(paddr) orelse return false;
        const entry: PageCacheEntry = .{
            .tag = self.pageCacheTag(base),
            .paddr_base = paddr & ~min_page_mask,
            .page_ptr = page_ptr,
            .epoch = self.cache_epoch,
        };
        self.writeCacheEntry(base).* = entry;
        self.rememberWriteFastEntry(entry);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            var count_offset: u64 = 0;
            while (count_offset < block_size) : (count_offset += @sizeOf(u64)) {
                mem.countPhysicalAccess(paddr + count_offset, .write);
            }
        }
        const offset: usize = @intCast(paddr & min_page_mask);
        @memset(page_ptr[offset..][0..block_size], 0);
        self.invalidateDecodedForStore(paddr);
        self.recordWatchedStore(u64, base, paddr, 0);
        self.recordWatchedStore(u64, base +% (block_size - @sizeOf(u64)), paddr +% (block_size - @sizeOf(u64)), 0);
        return true;
    }

    pub fn tryTakeSyncException(self: *Cpu, mem: *memory.MachineMemory, pc_before: u64, err: anyerror) bool {
        if (self.vbar_el1 == 0) return false;
        const from_el0 = self.current_el == 0;
        const vector_offset: u64 = if (from_el0) 0x400 else 0x200;
        const Syndrome = struct { ec: u64, iss: u64, elr: u64, far: u64 };
        const syndrome: Syndrome = switch (err) {
            error.SupervisorCall => .{
                .ec = esr_ec_svc64,
                .iss = @as(u64, (self.debug_insn >> 5) & 0xffff),
                .elr = self.pc,
                .far = self.far_el1,
            },
            error.AddressSizeFault, error.TranslationFault, error.AccessFlagFault, error.PermissionFault, error.UnmappedAddress, error.AccessCrossesRange, error.AlignmentFault => blk: {
                var iss = switch (err) {
                    error.AlignmentFault => 0x21,
                    error.AddressSizeFault => self.faultStatus(0x00),
                    error.TranslationFault => self.faultStatus(0x04),
                    error.AccessFlagFault => self.faultStatus(0x08),
                    error.PermissionFault => self.faultStatus(0x0c),
                    error.UnmappedAddress => self.faultStatus(0x10),
                    error.AccessCrossesRange => self.faultStatus(0x21),
                    else => unreachable,
                };
                const ec: u64 = switch (self.debug_fault_access) {
                    .execute => if (from_el0) esr_ec_iabort_lower_el else esr_ec_iabort_current_el,
                    .read, .write => if (from_el0) esr_ec_dabort_lower_el else esr_ec_dabort_current_el,
                };
                if (self.debug_fault_access == .write) iss |= 1 << 6;
                break :blk .{
                    .ec = ec,
                    .iss = iss,
                    .elr = pc_before,
                    .far = self.debug_fault_addr,
                };
            },
            error.UnsupportedInstruction => if (from_el0) .{
                .ec = esr_ec_unknown,
                .iss = 0,
                .elr = pc_before,
                .far = self.far_el1,
            } else return false,
            error.PcAlignmentFault => .{
                .ec = esr_ec_pc_alignment,
                .iss = 0,
                .elr = pc_before,
                .far = self.debug_fault_addr,
            },
            error.SpAlignmentFault => .{
                .ec = esr_ec_sp_alignment,
                .iss = 0,
                .elr = pc_before,
                .far = self.far_el1,
            },
            error.FpAccessTrap => .{
                .ec = esr_ec_fp_asimd,
                .iss = 0,
                .elr = pc_before,
                .far = self.far_el1,
            },
            // An EL0 access to a system register or instruction that EL1
            // controls (SCTLR_EL1.UMA/UCT/DZE/UCI, the counter): the syndrome
            // describes the access, so the kernel can emulate it.
            error.SystemAccessTrap => if (from_el0) .{
                .ec = esr_ec_sys64,
                .iss = sysTrapIss(self.debug_insn),
                .elr = pc_before,
                .far = self.far_el1,
            } else return false,
            error.Breakpoint => if (from_el0) .{
                .ec = esr_ec_brk64,
                .iss = @as(u64, (self.debug_insn >> 5) & 0xffff),
                .elr = pc_before,
                .far = self.far_el1,
            } else return false,
            else => return false,
        };
        self.clearExclusive();
        // IL (bit 25): every A64 instruction is 32 bits.
        self.esr_el1 = (syndrome.ec << 26) | esr_il | syndrome.iss;
        self.far_el1 = syndrome.far;
        self.elr_el1 = syndrome.elr;
        if (cpu_profile_options.runtime_debug_trace_enabled and from_el0 and syndrome.ec == esr_ec_svc64 and self.debug_trace_syscalls) {
            self.debugTraceSyscall(syndrome.elr);
        }
        if (cpu_profile_options.runtime_debug_trace_enabled and from_el0 and syndrome.ec == esr_ec_svc64 and self.debug_trace_execve) {
            self.debugTraceExecve(mem);
        }
        if (from_el0 and syndrome.ec != esr_ec_svc64) {
            self.debug_lower_sync_count +|= 1;
            self.debug_last_lower_sync_pc = syndrome.elr;
            self.debug_last_lower_sync_insn = self.debug_insn;
            self.debug_last_lower_sync_esr = self.esr_el1;
            self.debug_last_lower_sync_far = self.far_el1;
            self.debug_last_lower_sync_fault_access = self.debug_fault_access;
            self.debug_last_lower_sync_pt_addr = self.debug_pt_addr;
            self.debug_last_lower_sync_pt_desc = self.debug_pt_desc;
            self.debug_last_lower_sync_pt_level = self.debug_pt_level;
            self.debug_last_lower_sync_branch_pc = self.debug_last_branch_pc;
            self.debug_last_lower_sync_branch_insn = self.debug_last_branch_insn;
            self.debug_last_lower_sync_branch_target = self.debug_last_branch_target;
            self.debug_last_lower_sync_user_branch_pc = self.debug_last_user_branch_pc;
            self.debug_last_lower_sync_user_branch_insn = self.debug_last_user_branch_insn;
            self.debug_last_lower_sync_user_branch_target = self.debug_last_user_branch_target;
            self.debug_last_lower_sync_regs = self.regs;
            self.debug_last_lower_sync_sp = self.currentSp();
            self.recordLowerSyncTrace(syndrome.elr, self.esr_el1, self.far_el1);
            if (syndrome.ec == esr_ec_unknown) {
                self.debug_last_unknown_pc = syndrome.elr;
                self.debug_last_unknown_insn = self.debug_insn;
                self.debug_last_unknown_regs = self.regs;
                self.debug_last_unknown_sp = self.currentSp();
            }
        }
        self.spsr_el1 = self.currentPstate();
        self.daif |= 0x3c0;
        self.pc = self.vbar_el1 + vector_offset;
        self.setCurrentEl(1);
        return true;
    }

    fn recordLowerSyncTrace(self: *Cpu, pc: u64, esr: u64, far: u64) void {
        const slot: usize = self.debug_lower_trace_index;
        self.debug_lower_trace_pc[slot] = pc;
        self.debug_lower_trace_insn[slot] = self.debug_insn;
        self.debug_lower_trace_esr[slot] = esr;
        self.debug_lower_trace_far[slot] = far;
        self.debug_lower_trace_branch_pc[slot] = self.debug_last_user_branch_pc;
        self.debug_lower_trace_branch_insn[slot] = self.debug_last_user_branch_insn;
        self.debug_lower_trace_branch_target[slot] = self.debug_last_user_branch_target;
        self.debug_lower_trace_x0[slot] = self.regs[0];
        self.debug_lower_trace_x1[slot] = self.regs[1];
        self.debug_lower_trace_x2[slot] = self.regs[2];
        self.debug_lower_trace_x19[slot] = self.regs[19];
        self.debug_lower_trace_index = @intCast((slot + 1) % debug_lower_trace_len);
        if (self.debug_lower_trace_count < debug_lower_trace_len) {
            self.debug_lower_trace_count += 1;
        }
    }

    fn debugTraceExecve(self: *Cpu, mem: *memory.MachineMemory) void {
        const syscall_nr = self.regs[8];
        const path_addr: u64 = switch (syscall_nr) {
            221 => self.regs[0],
            281 => self.regs[1],
            else => return,
        };
        const argv_addr: u64 = switch (syscall_nr) {
            221 => self.regs[1],
            281 => self.regs[2],
            else => unreachable,
        };
        const envp_addr: u64 = switch (syscall_nr) {
            221 => self.regs[2],
            281 => self.regs[3],
            else => unreachable,
        };
        var path_buf: [256]u8 = undefined;
        const path_len = self.debugReadCString(mem, path_addr, &path_buf);
        std.debug.print(
            "tinyarm trace: syscall {d} path@0x{x}=\"{s}\" argv=0x{x} envp=0x{x}\n",
            .{ syscall_nr, path_addr, path_buf[0..path_len], argv_addr, envp_addr },
        );
        var index: u64 = 0;
        while (index < 8) : (index += 1) {
            const arg_ptr = self.debugReadU64(mem, argv_addr +% index * 8) orelse break;
            if (arg_ptr == 0) break;
            var arg_buf: [256]u8 = undefined;
            const arg_len = self.debugReadCString(mem, arg_ptr, &arg_buf);
            std.debug.print("tinyarm trace: argv[{d}]@0x{x}=\"{s}\"\n", .{ index, arg_ptr, arg_buf[0..arg_len] });
        }
        self.debug_trace_pending_execve = 64;
        self.debug_trace_execve_ttbr0 = self.ttbr0_el1;
    }

    fn debugTraceSyscall(self: *Cpu, elr: u64) void {
        const syscall_nr = self.regs[8];
        switch (syscall_nr) {
            214, 215, 222, 226 => {},
            else => return,
        }
        self.debug_trace_pending_syscall = true;
        self.debug_trace_pending_syscall_nr = syscall_nr;
        std.debug.print(
            "tinyarm trace: syscall {d} elr=0x{x} x0=0x{x} x1=0x{x} x2=0x{x} x3=0x{x} x4=0x{x} x5=0x{x} sp=0x{x}\n",
            .{ syscall_nr, elr, self.regs[0], self.regs[1], self.regs[2], self.regs[3], self.regs[4], self.regs[5], self.currentSp() },
        );
    }

    fn debugTraceSyscallReturn(self: *Cpu) void {
        std.debug.print("tinyarm trace: syscall {d} return x0=0x{x}\n", .{ self.debug_trace_pending_syscall_nr, self.regs[0] });
        self.debug_trace_pending_syscall = false;
        self.debug_trace_pending_syscall_nr = 0;
    }

    fn debugUserEntryLooksPlausible(self: *Cpu, mem: *memory.MachineMemory) bool {
        if (self.pc >= 0x10000 and self.pc < 0x120000) return false;
        const argc = self.debugReadU64(mem, self.currentSp()) orelse return false;
        return argc > 0 and argc < 64;
    }

    fn debugTraceUserEntry(self: *Cpu, mem: *memory.MachineMemory) void {
        const sp_addr = self.currentSp();
        std.debug.print("tinyarm trace: user entry pc=0x{x} sp=0x{x}\n", .{ self.pc, sp_addr });
        var word_index: u64 = 0;
        while (word_index < 8) : (word_index += 1) {
            const value = self.debugReadU64(mem, sp_addr +% word_index * 8) orelse break;
            std.debug.print("tinyarm trace: stack[{d}] = 0x{x}\n", .{ word_index, value });
        }
        const argc = self.debugReadU64(mem, sp_addr) orelse return;
        var arg_index: u64 = 0;
        while (arg_index < argc and arg_index < 8) : (arg_index += 1) {
            const arg_ptr = self.debugReadU64(mem, sp_addr +% 8 +% arg_index * 8) orelse break;
            if (arg_ptr == 0) break;
            var arg_buf: [256]u8 = undefined;
            const arg_len = self.debugReadCString(mem, arg_ptr, &arg_buf);
            std.debug.print("tinyarm trace: entry argv[{d}]@0x{x}=\"{s}\"\n", .{ arg_index, arg_ptr, arg_buf[0..arg_len] });
        }
    }

    fn currentPstate(self: *const Cpu) u64 {
        const mode: u64 = if (self.current_el == 0) 0 else 0x5;
        const dit: u64 = if (self.dit) pstate_dit_bit else 0;
        return @as(u64, self.nzcv) | dit | (self.daif & 0x3c0) | mode;
    }

    /// Page caches, the code cache and decoded blocks are all keyed by
    /// exception level, so switching EL keeps every cached translation.
    inline fn setCurrentEl(self: *Cpu, new_el: u2) void {
        self.current_el = new_el;
        self.refreshBlockValidity();
    }

    /// block_validity = generation and EL. Call after either changes (and on
    /// run entry, since tests and loaders may set current_el directly).
    inline fn refreshBlockValidity(self: *Cpu) void {
        self.block_validity = (self.block_generation << 2) | self.current_el;
    }

    /// Page-cache tag: the virtual page with the exception level in its low
    /// bits. Permissions are checked when an entry is filled, so an entry
    /// filled at EL1 must never satisfy an EL0 access (and vice versa).
    /// A page cache hit needs no epoch check: bumpPageCacheEpoch clears the
    /// page caches (rare: about 1500 times in a Node CLI run).
    inline fn pageCacheTag(self: *const Cpu, addr: u64) u64 {
        return (addr & ~min_page_mask) | self.current_el;
    }

    fn fpSimdAccessTrapped(self: *const Cpu, insn: u32) bool {
        if (self.current_el != 0 or !isFpSimdInstruction(insn)) return false;
        return ((self.cpacr_el1 >> 20) & 0x3) != 0x3;
    }

    fn faultStatus(self: *const Cpu, base: u64) u64 {
        return base + @as(u64, self.debug_pt_level);
    }

    fn execMoveWide(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const hw = (insn >> 21) & 0x3;
        const shift: u6 = @intCast(hw * 16);
        if (width == 32 and hw >= 2) return error.UnsupportedInstruction;
        const rd: u5 = @intCast(insn & 0x1f);
        const imm = @as(u64, (insn >> 5) & 0xffff) << shift;
        const result = switch (opc) {
            0 => (~imm) & maskForWidth(width),
            2 => imm,
            3 => (self.readReg(rd, width) & ~(maskForBits(16) << shift)) | imm,
            else => return error.UnsupportedInstruction,
        };
        self.writeReg(rd, width, result);
    }

    inline fn execAddSubImmediate(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const shift: u6 = if (((insn >> 22) & 1) != 0) 12 else 0;
        const imm = @as(u64, (insn >> 10) & 0xfff) << shift;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const lhs = self.readRegOrSp(rn, width);
        const result = if (is_sub) (lhs -% imm) & maskForWidth(width) else (lhs +% imm) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, imm, result, width) else self.setAddFlags(lhs, imm, result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    inline fn execAddSubExtendedRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const option: u3 = @intCast((insn >> 13) & 0x7);
        const amount: u3 = @intCast((insn >> 10) & 0x7);
        if (amount > 4) return error.UnsupportedInstruction;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const lhs = self.readRegOrSp(rn, width);
        const rhs = (extendRegister(self.readReg(rm, 64), option, width) orelse return error.UnsupportedInstruction) << @intCast(amount);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    inline fn execAddSubShiftedRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const shift_type = (insn >> 22) & 0x3;
        if (shift_type == 3) return error.UnsupportedInstruction;
        const amount: u6 = @intCast((insn >> 10) & 0x3f);
        if (width == 32 and amount >= 32) return error.UnsupportedInstruction;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const lhs = self.readReg(rn, width);
        const rhs = shiftValue(self.readReg(rm, width), width, @intCast(shift_type), amount);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
        }
        self.writeReg(rd, width, result);
    }

    inline fn execLogicalImmediate(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const n = (insn >> 22) & 1;
        const immr: u6 = @intCast((insn >> 16) & 0x3f);
        const imms: u6 = @intCast((insn >> 10) & 0x3f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const imm = decodeLogicalImmediate(width, @intCast(n), immr, imms) orelse return error.UnsupportedInstruction;
        const lhs = self.readReg(rn, width);
        const result = switch (opc) {
            0, 3 => lhs & imm,
            1 => lhs | imm,
            2 => lhs ^ imm,
            else => unreachable,
        };
        if (opc == 3) {
            self.setNzFlags(result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    fn execBitfieldImmediate(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const n: u1 = @intCast((insn >> 22) & 1);
        const immr: u6 = @intCast((insn >> 16) & 0x3f);
        const imms: u6 = @intCast((insn >> 10) & 0x3f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        if ((width == 32 and (n != 0 or immr >= 32 or imms >= 32)) or
            (width == 64 and n != 1) or
            opc > 2)
        {
            return error.UnsupportedInstruction;
        }

        const source = self.readReg(rn, width);
        const result = if (imms >= immr) blk: {
            // u7: imms = 63, immr = 0 takes all 64 bits.
            const len: u7 = @as(u7, imms) - immr + 1;
            const field = (source >> immr) & maskForBits(len);
            break :blk switch (opc) {
                0 => signExtend(field, len),
                1 => depositBits(self.readReg(rd, width), field, 0, len),
                2 => field,
                else => unreachable,
            };
        } else blk: {
            var len: u7 = @intCast(imms + 1);
            const bits: u7 = if (width == 64) 64 else 32;
            const pos: u6 = @intCast((bits - immr) & (bits - 1));
            var field = source & maskForBits(len);
            if (opc == 0 and len < immr) {
                field = signExtend(field, len);
                len = immr;
            }
            break :blk switch (opc) {
                0, 2 => (field & maskForBits(len)) << pos,
                1 => depositBits(self.readReg(rd, width), field, pos, len),
                else => unreachable,
            };
        };
        self.writeReg(rd, width, result);
    }

    inline fn execLslImm64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const shift: u6 = @intCast(decoded.op0);
        self.writeReg(rd, 64, self.regs[rn] << shift);
    }

    inline fn execLsrImm64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const shift: u6 = @intCast(decoded.op0);
        self.writeReg(rd, 64, self.regs[rn] >> shift);
    }

    inline fn execAsrImm64Decoded(self: *Cpu, decoded: DecodedInsn) void {
        const rd: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const shift: u6 = @intCast(decoded.op0);
        const bits: u7 = 64 - @as(u7, shift);
        self.writeReg(rd, 64, signExtend(self.regs[rn] >> shift, bits));
    }

    fn execExtractRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const n = ((insn >> 22) & 1) != 0;
        const lsb: u6 = @intCast((insn >> 10) & 0x3f);
        if ((width == 64) != n) return error.UnsupportedInstruction;
        if (width == 32 and lsb >= 32) return error.UnsupportedInstruction;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const low = self.readReg(rm, width) >> lsb;
        const high = if (lsb == 0) 0 else self.readReg(rn, width) << @intCast(width - lsb);
        self.writeReg(rd, width, low | high);
    }

    inline fn execLogicalShiftedRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const shift_type: u2 = @intCast((insn >> 22) & 0x3);
        const invert = ((insn >> 21) & 1) != 0;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const amount: u6 = @intCast((insn >> 10) & 0x3f);
        if (width == 32 and amount >= 32) return error.UnsupportedInstruction;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        var rhs = shiftValue(self.readReg(rm, width), width, shift_type, amount);
        if (invert) rhs = (~rhs) & maskForWidth(width);
        const lhs = self.readReg(rn, width);
        const result = switch (opc) {
            0, 3 => lhs & rhs,
            1 => lhs | rhs,
            2 => lhs ^ rhs,
            else => unreachable,
        };
        if (opc == 3) self.setNzFlags(result, width);
        self.writeReg(rd, width, result);
    }

    fn execDataProcessingRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const opcode = (insn >> 10) & 0x3f;
        if ((insn & 0x1fe0_0410) == 0x1a40_0000) {
            try self.execConditionalCompare(insn);
            return;
        }
        // FEAT_FlagM (ARMv8.4): RMIF, SETF8, SETF16.
        if ((insn & 0xffe0_7c10) == 0xba00_0400) {
            const lsb: u6 = @intCast((insn >> 15) & 0x3f);
            const mask: u4 = @intCast(insn & 0xf);
            const rot: u4 = @truncate(std.math.rotr(u64, self.readReg(rn, 64), lsb));
            const mask_shift = @as(u32, mask) << 28;
            self.nzcv = (self.nzcv & ~mask_shift) | ((@as(u32, rot) << 28) & mask_shift);
            return;
        }
        if ((insn & 0xffff_bc1f) == 0x3a00_080d) {
            const is16 = ((insn >> 14) & 1) != 0;
            const val: u32 = @truncate(self.readReg(rn, 32));
            const msb_bit: u5 = if (is16) 15 else 7;
            const low_mask: u32 = if (is16) 0xffff else 0xff;
            const msb = (val >> msb_bit) & 1;
            const msb_p1 = (val >> (msb_bit + 1)) & 1;
            var next = self.nzcv & flag_c;
            if (msb != 0) next |= flag_n;
            if ((val & low_mask) == 0) next |= flag_z;
            if ((msb ^ msb_p1) != 0) next |= flag_v;
            self.nzcv = next;
            return;
        }
        if ((insn & 0x1fe0_fc00) == 0x1a00_0000) {
            self.execAddSubCarry(insn);
            return;
        }
        if ((insn & 0x1fe0_f000) == 0x1ac0_2000) {
            const amount: u6 = @intCast(self.readReg(rm, width) & (@as(u64, width) - 1));
            const shift_type: u2 = @intCast(opcode - 8);
            self.writeReg(rd, width, shiftValue(self.readReg(rn, width), width, shift_type, amount));
            return;
        }
        if ((insn & 0x7fe0_0000) == 0x1ac0_0000 and opcode >= 16 and opcode <= 23) {
            try self.execCrc32(insn);
            return;
        }
        if ((insn & 0x1fe0_0800) == 0x1a80_0000) {
            const cond: u4 = @intCast((insn >> 12) & 0xf);
            const op = ((insn >> 30) & 1) != 0;
            const o2 = ((insn >> 10) & 1) != 0;
            const lhs = self.readReg(rn, width);
            const rhs = self.readReg(rm, width);
            const result = if (self.conditionHolds(cond))
                lhs
            else if (!op and !o2)
                rhs
            else if (!op and o2)
                (rhs +% 1) & maskForWidth(width)
            else if (op and !o2)
                ~rhs & maskForWidth(width)
            else
                (0 -% rhs) & maskForWidth(width);
            self.writeReg(rd, width, result);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x1b00_0000) {
            try self.execDataProcessing3Source(insn);
            return;
        }
        if ((insn & 0x5fe0_0000) == 0x5ac0_0000) {
            try self.execDataProcessing1Source(insn);
            return;
        }
        if ((insn & 0x5fe0_0000) == 0x1ac0_0000 and (opcode == 2 or opcode == 3)) {
            const dividend = self.readReg(rn, width);
            const divisor = self.readReg(rm, width);
            const signed = opcode == 0x03;
            const result = if (divisor == 0)
                0
            else if (signed)
                signedDiv(dividend, divisor, width)
            else
                (dividend / divisor) & maskForWidth(width);
            self.writeReg(rd, width, result);
            return;
        }
        return error.UnsupportedInstruction;
    }

    fn execCrc32(self: *Cpu, insn: u32) !void {
        const sf = ((insn >> 31) & 1) != 0;
        const opcode = (insn >> 10) & 0x3f;
        const bytes: u4 = @as(u4, 1) << @intCast(opcode & 0x3);
        if (sf != (bytes == 8)) return error.UnsupportedInstruction;

        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const accumulator: u32 = @truncate(self.readReg(rn, 32));
        const value = self.readReg(rm, if (bytes == 8) 64 else 32);
        const reflected_poly: u32 = if (opcode >= 20) 0x82f6_3b78 else 0xedb8_8320;
        self.writeReg(rd, 32, crc32Update(accumulator, value, bytes, reflected_poly));
    }

    fn execDataProcessing3Source(self: *Cpu, insn: u32) !void {
        const sf = ((insn >> 31) & 1) != 0;
        const width: u8 = if (sf) 64 else 32;
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const ra: u5 = @intCast((insn >> 10) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const op_id = (((insn >> 29) & 0x7) << 4) |
            (((insn >> 21) & 0x7) << 1) |
            ((insn >> 15) & 1);
        const is_sub = (op_id & 1) != 0;
        const is_high = ((op_id >> 2) & 1) != 0;
        const is_signed = op_id == 0x42 or op_id == 0x43 or op_id == 0x44;
        switch (op_id) {
            0x00, 0x01, 0x40, 0x41, 0x42, 0x43, 0x44, 0x4a, 0x4b, 0x4c => {},
            else => return error.UnsupportedInstruction,
        }

        if (is_high) {
            const result = if (is_signed) blk: {
                const product = signedInt(self.readReg(rn, 64), 64) * signedInt(self.readReg(rm, 64), 64);
                break :blk @as(u64, @bitCast(@as(i64, @intCast(product >> 64))));
            } else blk: {
                const product = @as(u128, self.readReg(rn, 64)) * @as(u128, self.readReg(rm, 64));
                break :blk @as(u64, @truncate(product >> 64));
            };
            self.writeReg(rd, 64, result);
            return;
        }

        const lhs = if (op_id < 0x42)
            self.readReg(rn, width)
        else if (is_signed)
            signExtend(self.readReg(rn, 32), 32)
        else
            self.readReg(rn, 32);
        const rhs = if (op_id < 0x42)
            self.readReg(rm, width)
        else if (is_signed)
            signExtend(self.readReg(rm, 32), 32)
        else
            self.readReg(rm, 32);
        const product = lhs *% rhs;
        const acc = self.readReg(ra, 64);
        const result = if (is_sub) acc -% product else acc +% product;
        self.writeReg(rd, width, result);
    }

    fn execDataProcessing1Source(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opcode2 = (insn >> 16) & 0x1f;
        const opcode = (insn >> 10) & 0x3f;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        if (opcode2 != 0) return error.UnsupportedInstruction;
        const value = self.readReg(rn, width);
        const result = switch (opcode) {
            0x00 => reverseBits(value, width),
            0x01 => reverseBytes16(value, width),
            0x02 => if (width == 64) reverseBytes32(value) else reverseBytes(value, width),
            0x03 => if (width == 64) reverseBytes(value, width) else return error.UnsupportedInstruction,
            0x04 => @as(u64, @clz(value & maskForWidth(width))) - (64 - width),
            0x05 => countLeadingSignBits(value, width),
            else => return error.UnsupportedInstruction,
        };
        self.writeReg(rd, width, result);
    }

    fn execAddSubCarry(self: *Cpu, insn: u32) void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const carry: u1 = if ((self.nzcv & flag_c) != 0) 1 else 0;
        const lhs = self.readReg(rn, width);
        const rhs = if (is_sub) ~self.readReg(rm, width) & maskForWidth(width) else self.readReg(rm, width);
        const result = self.addWithCarry(lhs, rhs, carry, width, set_flags);
        self.writeReg(rd, width, result);
    }

    fn execConditionalCompare(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = ((insn >> 30) & 1) != 0;
        const immediate = ((insn >> 11) & 1) != 0;
        const cond: u4 = @intCast((insn >> 12) & 0xf);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const nzcv: u4 = @intCast(insn & 0xf);
        if (!self.conditionHolds(cond)) {
            self.nzcv = @as(u32, nzcv) << 28;
            return;
        }
        const lhs = self.readReg(rn, width);
        const rhs = if (immediate) @as(u64, (insn >> 16) & 0x1f) else self.readReg(@intCast((insn >> 16) & 0x1f), width);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
    }

    /// Load/store exclusive (o2 = 0) and load-acquire/store-release (o2 = 1),
    /// and the LSE CAS/CASP that share the group. LDLAR/STLLR (o2 = 1,
    /// o0 = 0; FEAT_LOR) are not implemented. Every access must be aligned
    /// to its size. A store-exclusive checks the alignment and translates its
    /// address before the monitor, so it faults even when the monitor fails
    /// (which the architecture leaves IMPLEMENTATION DEFINED; hardware does).
    fn execLoadStoreExclusive(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const o2 = (insn >> 23) & 1;
        const is_load = ((insn >> 22) & 1) != 0;
        const o1 = (insn >> 21) & 1;
        const o0 = (insn >> 15) & 1;
        const rs: u5 = @intCast((insn >> 16) & 0x1f);
        const rt2: u5 = @intCast((insn >> 10) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        // CAS (o2 = o1 = 1) and CASP (o2 = 0, o1 = 1, size 0x): FEAT_LSE.
        if (o1 == 1 and (o2 == 1 or size < 2)) {
            return if (o2 == 1) self.execCompareAndSwap(mem, insn) else self.execCompareAndSwapPair(mem, insn);
        }
        const access: memory.Access = if (is_load) .read else .write;
        if (o2 == 1) {
            if (o0 == 0) return error.UnsupportedInstruction; // LDLAR/STLLR (FEAT_LOR)
            const addr = try self.addressBase(rn);
            try self.checkAlignment(mem, addr, @as(u8, 1) << size, access, false);
            if (self.smpShared() != null and !is_load) smp.fenceRelease();
            try self.loadStore(mem, addr, rt, size, if (is_load) 1 else 0);
            if (self.smpShared() != null) {
                // Acquire; and a store-release is not reordered with a later
                // load-acquire (RCsc).
                if (is_load) smp.fenceAcquire() else smp.fenceFull();
            }
            return;
        }
        if (o1 == 1) {
            if (size != 2 and size != 3) return error.UnsupportedInstruction;
            const width: u8 = if (size == 3) 64 else 32;
            const stride: u64 = if (width == 64) 8 else 4;
            const bytes: u8 = @intCast(stride * 2);
            const addr = try self.addressBase(rn);
            try self.checkAlignment(mem, addr, bytes, access, !is_load);
            if (is_load) {
                const a = if (width == 64) try self.load(mem, u64, addr, .read) else try self.load(mem, u32, addr, .read);
                const b = if (width == 64) try self.load(mem, u64, addr +% stride, .read) else try self.load(mem, u32, addr +% stride, .read);
                self.writeReg(rt, width, a);
                self.writeReg(rt2, width, b);
                self.setExclusive(addr, bytes);
                self.exclusive_value = a;
                self.exclusive_value_hi = b;
                if (self.smpShared() != null and o0 == 1) smp.fenceAcquire();
            } else if (self.smpShared() != null) {
                const matches = self.exclusiveMatches(addr, bytes);
                self.clearExclusive();
                const success = matches and try self.smpStoreExclusivePair(mem, addr, width, self.readReg(rt, width), self.readReg(rt2, width));
                self.writeReg(rs, 32, if (success) 0 else 1);
            } else {
                const success = self.exclusiveMatches(addr, bytes);
                self.clearExclusive();
                if (success) {
                    if (width == 64) {
                        try self.store(mem, u64, addr, self.readReg(rt, width));
                        try self.store(mem, u64, addr +% stride, self.readReg(rt2, width));
                    } else {
                        try self.store(mem, u32, addr, self.readReg(rt, width));
                        try self.store(mem, u32, addr +% stride, self.readReg(rt2, width));
                    }
                }
                self.writeReg(rs, 32, if (success) 0 else 1);
            }
            return;
        }
        const bytes: u8 = @as(u8, 1) << size;
        const addr = try self.addressBase(rn);
        try self.checkAlignment(mem, addr, bytes, access, !is_load);
        if (self.smpShared() != null) {
            // Store-exclusive is a compare-and-swap against the value the
            // load-exclusive read: it fails if another core changed it.
            if (is_load) {
                const value = try self.loadSized(mem, @intCast(size), addr);
                self.writeReg(rt, if (size == 3) 64 else 32, value);
                self.setExclusive(addr, bytes);
                self.exclusive_value = value;
                if (o0 == 1) smp.fenceAcquire();
            } else {
                const matches = self.exclusiveMatches(addr, bytes);
                const expected = self.exclusive_value;
                self.clearExclusive();
                const success = matches and try self.smpCompareAndSwap(mem, @intCast(size), addr, expected, self.readReg(rt, 64)) == expected;
                self.writeReg(rs, 32, if (success) 0 else 1);
            }
            return;
        }
        if (is_load) {
            try self.loadStore(mem, addr, rt, size, 1);
            self.setExclusive(addr, bytes);
        } else {
            const success = self.exclusiveMatches(addr, bytes);
            self.clearExclusive();
            if (success) try self.loadStore(mem, addr, rt, size, 0);
            self.writeReg(rs, 32, if (success) 0 else 1);
        }
    }

    /// Loads/stores of 1 << size bytes, for the LSE atomics.
    fn loadSized(self: *Cpu, mem: *memory.MachineMemory, size: u2, addr: u64) !u64 {
        return switch (size) {
            0 => try self.load(mem, u8, addr, .read),
            1 => try self.load(mem, u16, addr, .read),
            2 => try self.load(mem, u32, addr, .read),
            3 => try self.load(mem, u64, addr, .read),
        };
    }

    fn storeSized(self: *Cpu, mem: *memory.MachineMemory, size: u2, addr: u64, value: u64) !void {
        switch (size) {
            0 => try self.store(mem, u8, addr, value),
            1 => try self.store(mem, u16, addr, value),
            2 => try self.store(mem, u32, addr, value),
            3 => try self.store(mem, u64, addr, value),
        }
    }

    /// ARMv8.1 atomic memory operations (LSE): LD<op> and SWP, plus ARMv8.3
    /// FEAT_LRCPC LDAPR{B,H}. The ST<op> aliases are these with Rt = ZR.
    fn execAtomicMemory(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u2 = @intCast((insn >> 30) & 0x3);
        const bits: u7 = @as(u7, 8) << size;
        const mask = maskForBits(bits);
        const rs: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        // FEAT_LRCPC (ARMv8.3): LDAPR{B,H} (size 111 0 00 10 1 11111 1100 00 Rn Rt; Rs must be 31).
        if ((insn & 0x3fff_fc00) == 0x38bf_c000) {
            const addr = try self.addressBase(rn);
            try self.checkAlignment(mem, addr, @as(u8, 1) << size, .read, false);
            try self.loadStore(mem, addr, rt, size, 1);
            if (self.smpShared() != null) smp.fenceAcquire();
            return;
        }
        const o3 = (insn >> 15) & 1;
        const opc: u3 = @intCast((insn >> 12) & 0x7);
        if (o3 == 1 and opc != 0) return error.UnsupportedInstruction; // unallocated
        if ((insn & 0x3f20_0c00) != 0x3820_0000) return error.UnsupportedInstruction;
        const addr = try self.addressBase(rn);
        try self.checkAlignment(mem, addr, @as(u8, 1) << size, .read, false);
        const source = self.readReg(rs, 64) & mask;
        if (self.smpShared() != null) {
            if (try self.smpAtomicPtr(mem, addr)) |target| {
                const old = smpAtomicRmw(target, size, if (o3 == 1) null else opc, source);
                self.invalidateDecodedForStore(target.paddr);
                self.writeReg(rt, if (size == 3) 64 else 32, old);
                return;
            }
        }
        const old = try self.loadSized(mem, size, addr);
        const new_value: u64 = if (o3 == 1) source else switch (opc) {
            0 => (old +% source) & mask,
            1 => old & ~source,
            2 => old ^ source,
            3 => old | source,
            4 => if (signedInt(old, bits) >= signedInt(source, bits)) old else source,
            5 => if (signedInt(old, bits) <= signedInt(source, bits)) old else source,
            6 => @max(old, source),
            7 => @min(old, source),
        };
        try self.storeSized(mem, size, addr, new_value);
        self.writeReg(rt, if (size == 3) 64 else 32, old);
    }

    /// ARMv8.4 FEAT_LRCPC2 unscaled load-acquire RCpc / store-release:
    /// LDAPUR{B,H,SB,SH,SW}, STLUR{B,H}.
    fn execLoadStoreRcpc2(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        if ((size == 3 and opc >= 2) or (size == 2 and opc == 3)) return error.UnsupportedInstruction;
        const imm = signExtend((insn >> 12) & 0x1ff, 9);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = (try self.addressBase(rn)) +% imm;
        try self.checkAlignment(mem, addr, @as(u8, 1) << @intCast(size), if (opc == 0) .write else .read, false);
        if (self.smpShared() != null and opc == 0) smp.fenceRelease();
        try self.loadStore(mem, addr, rt, size, opc);
        if (self.smpShared() != null) {
            if (opc == 0) smp.fenceFull() else smp.fenceAcquire();
        }
    }

    /// CAS{A,L,AL}{,B,H}: compare Rs with memory, store Rt if equal; Rs gets
    /// the old value either way.
    fn execCompareAndSwap(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u2 = @intCast((insn >> 30) & 0x3);
        const mask = maskForBits(@as(u7, 8) << size);
        const rs: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = try self.addressBase(rn);
        try self.checkAlignment(mem, addr, @as(u8, 1) << size, .read, false);
        const expected = self.readReg(rs, 64) & mask;
        if (self.smpShared() != null) {
            const old = try self.smpCompareAndSwap(mem, size, addr, expected, self.readReg(rt, 64) & mask);
            self.writeReg(rs, if (size == 3) 64 else 32, old);
            return;
        }
        const old = try self.loadSized(mem, size, addr);
        if (old == expected) {
            try self.storeSized(mem, size, addr, self.readReg(rt, 64) & mask);
        } else {
            // ARMv8: CAS checks write permission even when comparison fails.
            _ = self.translateAddress(mem, addr, .write) catch |err| {
                self.debug_fault_addr = addr;
                self.debug_fault_access = .write;
                return err;
            };
        }
        self.writeReg(rs, if (size == 3) 64 else 32, old);
    }

    /// CASP{A,L,AL}: compare-and-swap of a register pair (Rs, Rs+1) / (Rt, Rt+1).
    fn execCompareAndSwapPair(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const wide = ((insn >> 30) & 1) != 0;
        const rs: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        if (rs & 1 != 0 or rt & 1 != 0) return error.UnsupportedInstruction;
        const size: u2 = if (wide) 3 else 2;
        const width: u8 = if (wide) 64 else 32;
        const stride: u64 = if (wide) 8 else 4;
        const addr = try self.addressBase(rn);
        try self.checkAlignment(mem, addr, @intCast(stride * 2), .read, false);
        if (self.smpShared() != null) {
            if (try self.smpAtomicPtr(mem, addr)) |target| {
                self.invalidateDecodedForStore(target.paddr);
                const old = smpCasPair(target, wide, self.readReg(rs, width), self.readReg(rs + 1, width), self.readReg(rt, width), self.readReg(rt + 1, width));
                self.writeReg(rs, width, old[0]);
                self.writeReg(rs + 1, width, old[1]);
                return;
            }
        }
        const old_lo = try self.loadSized(mem, size, addr);
        const old_hi = try self.loadSized(mem, size, addr +% stride);
        if (old_lo == self.readReg(rs, width) and old_hi == self.readReg(rs + 1, width)) {
            try self.storeSized(mem, size, addr, self.readReg(rt, width));
            try self.storeSized(mem, size, addr +% stride, self.readReg(rt + 1, width));
        } else {
            // ARMv8: CASP checks write permission even when comparison fails.
            _ = self.translateAddress(mem, addr, .write) catch |err| {
                self.debug_fault_addr = addr;
                self.debug_fault_access = .write;
                return err;
            };
        }
        self.writeReg(rs, width, old_lo);
        self.writeReg(rs + 1, width, old_hi);
    }

    fn execLoadLiteral(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !void {
        const opc = (insn >> 30) & 0x3;
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = pc_before +% signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
        if ((insn & (1 << 26)) != 0) {
            // LDR (literal, SIMD&FP): S, D or Q; opc 11 is unallocated.
            self.vregs[rt] = switch (opc) {
                0 => try self.load(mem, u32, addr, .read),
                1 => try self.load(mem, u64, addr, .read),
                2 => try self.loadVector128(mem, addr),
                else => return error.UnsupportedInstruction,
            };
            return;
        }
        if (opc == 3) return; // PRFM (literal)
        const value = switch (opc) {
            0 => try self.load(mem, u32, addr, .read),
            1 => try self.load(mem, u64, addr, .read),
            2 => signExtend(try self.load(mem, u32, addr, .read), 32),
            else => unreachable,
        };
        self.writeReg(rt, if (opc == 0) 32 else 64, value);
    }

    inline fn execLoadStoreUnsigned(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const imm12 = (insn >> 10) & 0xfff;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = (if (size == 3 and opc == 2) self.readRegOrSp(rn, 64) else try self.addressBase(rn)) +% (@as(u64, imm12) << size);
        try self.loadStore(mem, addr, rt, size, opc);
    }

    inline fn execLoadStoreIndexed(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const offset = signExtend((insn >> 12) & 0x1ff, 9);
        const mode = (insn >> 10) & 0x3;
        const base = (if (size == 3 and opc == 2) self.readRegOrSp(rn, 64) else try self.addressBase(rn));
        const writeback = mode == 1 or mode == 3;
        const addr = if (mode == 1) base else base +% offset;
        try self.loadStore(mem, addr, rt, size, opc);
        if (writeback) self.writeRegOrSp(rn, 64, base +% offset);
    }

    inline fn execLoadStoreIndexedDecoded(self: *Cpu, mem: *memory.MachineMemory, decoded: DecodedInsn) !void {
        const operand = decoded.operand();
        const rt: u5 = @intCast(operand & 0x1f);
        const rn: u5 = @intCast((operand >> 5) & 0x1f);
        const size: u3 = @intCast((operand >> 10) & 0x3);
        const opc = (operand >> 12) & 0x3;
        const mode = (operand >> 14) & 0x3;
        const base = if (size == 3 and opc == 2) self.readRegOrSp(rn, 64) else try self.addressBase(rn); // PRFUM: no SP check
        const addr = if (mode == 1) base else base +% decoded.op0;
        try self.loadStore(mem, addr, rt, size, opc);
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn execLoadIndexedU64Decoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, decoded: DecodedInsn) !void {
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const mode = (decoded.op1 >> 10) & 0x3;
        const base = (try self.addressBaseVia(path, rn));
        const addr = if (mode == 1) base else base +% decoded.op0;
        self.writeReg(rt, 64, try self.loadVia(path, mem, u64, addr));
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn execStoreIndexedU64Decoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, decoded: DecodedInsn) !void {
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const mode = (decoded.op1 >> 10) & 0x3;
        const base = (try self.addressBaseVia(path, rn));
        const addr = if (mode == 1) base else base +% decoded.op0;
        if (comptime path == .fast) {
            // As in execStorePairDecoded: a page-cache hit or the .full handler.
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) return error.ThreadedSlowPath;
            const entry = self.writeCacheEntry(addr);
            if (entry.tag != self.pageCacheTag(lastByte(addr, 8))) return error.ThreadedSlowPath;
            const offset: usize = @intCast(addr & min_page_mask);
            const page = entry.page_ptr;
            const paddr = entry.paddr_base + offset;
            const value = self.readReg(rt, 64);
            std.mem.writeInt(u64, page[offset..][0..8], value, .little);
            if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedStore(u64, addr, paddr, value);
            return;
        }
        try self.storeVia(path, mem, u64, addr, self.readReg(rt, 64));
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn execLoadIndexedU8Decoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, decoded: DecodedInsn) !void {
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const mode = (decoded.op1 >> 10) & 0x3;
        const base = (try self.addressBaseVia(path, rn));
        const addr = if (mode == 1) base else base +% decoded.op0;
        self.writeReg(rt, 32, try self.loadVia(path, mem, u8, addr));
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn execLoadIndexedS32Decoded(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, decoded: DecodedInsn) !void {
        const rt: u5 = @intCast(decoded.op1 & 0x1f);
        const rn: u5 = @intCast((decoded.op1 >> 5) & 0x1f);
        const mode = (decoded.op1 >> 10) & 0x3;
        const base = (try self.addressBaseVia(path, rn));
        const addr = if (mode == 1) base else base +% decoded.op0;
        const value = try self.loadVia(path, mem, u32, addr);
        self.writeReg(rt, 64, signExtend(value, 32));
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% decoded.op0);
    }

    inline fn execLoadStoreRegisterOffset(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const option: u3 = @intCast((insn >> 13) & 0x7);
        const scaled = ((insn >> 12) & 1) != 0;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const offset = extendRegOffset(self.readReg(rm, 64), option, if (scaled) size else 0) orelse return error.UnsupportedInstruction;
        const addr = (if (size == 3 and opc == 2) self.readRegOrSp(rn, 64) else try self.addressBase(rn)) +% offset;
        try self.loadStore(mem, addr, rt, size, opc);
    }

    inline fn execLoadStorePair(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        if ((insn & 0x0400_0000) != 0) return self.execVectorLoadStorePair(mem, insn);
        const opc = (insn >> 30) & 0x3;
        if (opc != 0 and opc != 1 and opc != 2) return error.UnsupportedInstruction;
        const width: u8 = if (opc == 2) 64 else 32;
        const scale: u6 = if (width == 64) 3 else 2;
        const is_load = ((insn >> 22) & 1) != 0;
        if (opc == 1 and !is_load) return error.UnsupportedInstruction;
        const mode = (insn >> 23) & 0x3;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt2: u5 = @intCast((insn >> 10) & 0x1f);
        const imm = signExtend((insn >> 15) & 0x7f, 7) << scale;
        const base = (try self.addressBase(rn));
        const addr = if (mode == 1) base else base +% imm;
        if (is_load) {
            if (opc == 1) {
                const pair = (try self.loadPairFast(.full, mem, u32, addr)) orelse .{
                    try self.load(mem, u32, addr, .read),
                    try self.load(mem, u32, addr +% 4, .read),
                };
                const a = signExtend(pair[0], 32);
                const b = signExtend(pair[1], 32);
                self.writeReg(rt, 64, a);
                self.writeReg(rt2, 64, b);
            } else {
                const pair = if (width == 64)
                    (try self.loadPairFast(.full, mem, u64, addr)) orelse .{
                        try self.load(mem, u64, addr, .read),
                        try self.load(mem, u64, addr +% 8, .read),
                    }
                else
                    (try self.loadPairFast(.full, mem, u32, addr)) orelse .{
                        try self.load(mem, u32, addr, .read),
                        try self.load(mem, u32, addr +% 4, .read),
                    };
                const a = pair[0];
                const b = pair[1];
                self.writeReg(rt, width, a);
                self.writeReg(rt2, width, b);
            }
        } else {
            if (width == 64) {
                const a = self.readReg(rt, width);
                const b = self.readReg(rt2, width);
                if (!try self.storePairFast(.full, mem, u64, addr, a, b)) {
                    try self.store(mem, u64, addr, a);
                    try self.store(mem, u64, addr +% 8, b);
                }
            } else {
                const a = self.readReg(rt, width);
                const b = self.readReg(rt2, width);
                if (!try self.storePairFast(.full, mem, u32, addr, a, b)) {
                    try self.store(mem, u32, addr, a);
                    try self.store(mem, u32, addr +% 4, b);
                }
            }
        }
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% imm);
    }

    inline fn loadStore(self: *Cpu, mem: *memory.MachineMemory, addr: u64, rt: u5, size: u3, opc: u32) !void {
        if (opc == 0) {
            const value = self.readReg(rt, if (size == 3) 64 else 32);
            switch (size) {
                0 => try self.store(mem, u8, addr, value),
                1 => try self.store(mem, u16, addr, value),
                2 => try self.store(mem, u32, addr, value),
                3 => try self.store(mem, u64, addr, value),
                else => unreachable,
            }
            return;
        }
        if (size == 3 and opc != 1) return;
        if (size == 2 and opc == 3) return error.UnsupportedInstruction;
        var value: u64 = switch (size) {
            0 => try self.load(mem, u8, addr, .read),
            1 => try self.load(mem, u16, addr, .read),
            2 => try self.load(mem, u32, addr, .read),
            3 => try self.load(mem, u64, addr, .read),
            else => unreachable,
        };
        var width: u8 = if (size == 3 or (opc == 2 and size <= 2)) 64 else 32;
        if (opc == 2 or opc == 3) {
            value = signExtend(value, @as(u7, 8) << size);
        }
        if (opc == 2 and size == 2) {
            width = 64;
        }
        self.writeReg(rt, width, value);
    }

    fn execVectorDup(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        if ((imm5 & 0xf) == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const elem_mask = maskForBits(elem_bits);
        const elem = self.readReg(rn, if (elem_bits == 64) 64 else 32) & elem_mask;
        var value: u128 = 0;
        const lanes = vectorLaneCount(q, elem_bits);
        for (0..lanes) |index| value |= @as(u128, elem) << @intCast(index * @as(usize, elem_bits));
        self.vregs[rd] = value;
    }

    fn execVectorDupElement(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        if ((imm5 & 0xf) == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const src_index: usize = @intCast(imm5 >> @intCast(elem_shift + 1));
        const elem = vectorElement(self.vregs[rn], src_index, elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var value: u128 = 0;
        for (0..lanes) |index| setVectorElement(&value, index, elem_bits, elem);
        self.vregs[rd] = value;
    }

    fn execVectorMoveImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const op = ((insn >> 29) & 1) != 0;
        const imm8: u8 = @intCast((((insn >> 16) & 0x7) << 5) | ((insn >> 5) & 0x1f));
        const cmode: u4 = @intCast((insn >> 12) & 0xf);
        if (cmode == 15 and op and !q) return error.UnsupportedInstruction;

        const imm64 = asimdImmConst(imm8, cmode, op);
        const imm128 = (@as(u128, imm64) << 64) | imm64;
        const active_mask = vectorActiveMask(q);
        const is_orr_bic = (cmode & 1) != 0 and cmode < 12;
        if (is_orr_bic) {
            self.vregs[rd] = (if (op) self.vregs[rd] & imm128 else self.vregs[rd] | imm128) & active_mask;
        } else {
            self.vregs[rd] = imm128 & active_mask;
        }
    }

    fn execVectorMoveToGeneral(self: *Cpu, insn: u32) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        if ((insn & 0xbfe0_fc00) == 0x0e00_3c00) {
            const imm5: u5 = @intCast((insn >> 16) & 0x1f);
            if ((imm5 & 0xf) == 0) return error.UnsupportedInstruction;
            const elem_shift: u3 = @intCast(@ctz(imm5));
            const elem_bits: u7 = @as(u7, 8) << elem_shift;
            // UMOV Wd takes B/H/S elements, UMOV Xd only D elements.
            if (((insn >> 30) & 1 != 0) != (elem_bits == 64)) return error.UnsupportedInstruction;
            const index: usize = @intCast(imm5 >> @intCast(elem_shift + 1));
            self.writeReg(rt, if (elem_bits == 64) 64 else 32, vectorElement(self.vregs[rn], index, elem_bits));
            return;
        }
        if ((insn & 0xffff_fc00) == 0x9eae_0000) {
            self.writeReg(rt, 64, @truncate(self.vregs[rn] >> 64));
            return;
        }
        const width: u8 = if ((insn & 0xffff_fc00) == 0x1e26_0000) 32 else 64;
        self.writeReg(rt, width, @truncate(self.vregs[rn]));
    }

    fn execVectorSignedMoveToGeneral(self: *Cpu, insn: u32) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        if ((imm5 & 0xf) == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits_raw: u8 = @as(u8, 8) << elem_shift;
        const dst_width: u8 = if ((insn & 0x4000_0000) != 0) 64 else 32;
        if (elem_bits_raw > 64) return error.UnsupportedInstruction;
        const elem_bits: u7 = @intCast(elem_bits_raw);
        if (elem_bits >= dst_width) return error.UnsupportedInstruction;
        const index: usize = @intCast(imm5 >> @intCast(elem_shift + 1));
        self.writeReg(rt, dst_width, signExtend(vectorElement(self.vregs[rn], index, elem_bits), elem_bits));
    }

    fn execVectorMoveFromGeneral(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        // INS (general) exists only with Q = 1.
        if ((imm5 & 0xf) == 0 or ((insn >> 30) & 1) == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        const index: usize = @intCast(imm5 >> @intCast(elem_shift + 1));
        setVectorElement(&self.vregs[rd], index, elem_bits, self.readReg(rn, if (elem_bits == 64) 64 else 32));
    }

    fn execVectorMoveElement(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        if ((imm5 & 0xf) == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        const dst_index: usize = @intCast(imm5 >> @intCast(elem_shift + 1));
        const src_index: usize = @intCast(((insn >> 11) & 0xf) >> elem_shift);
        setVectorElement(&self.vregs[rd], dst_index, elem_bits, vectorElement(self.vregs[rn], src_index, elem_bits));
    }

    fn execScalarMoveElement(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        if ((imm5 & 0xf) == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits_raw: u8 = @as(u8, 8) << elem_shift;
        if (elem_bits_raw > 64) return error.UnsupportedInstruction;
        const elem_bits: u7 = @intCast(elem_bits_raw);
        const index: usize = @intCast(imm5 >> @intCast(elem_shift + 1));
        self.vregs[rd] = vectorElement(self.vregs[rn], index, elem_bits);
    }

    fn execFloatMoveGeneralToScalar(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        if ((insn & 0xffff_fc00) == 0x9eaf_0000) {
            self.vregs[rd] = (self.vregs[rd] & std.math.maxInt(u64)) | (@as(u128, self.readReg(rn, 64)) << 64);
            return;
        }
        const width: u8 = if ((insn & 0xffff_fc00) == 0x1e27_0000) 32 else 64;
        self.vregs[rd] = self.readReg(rn, width);
    }

    fn execFloatMoveImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const ftype = (insn >> 22) & 0x3;
        if (ftype > 1) return error.UnsupportedInstruction;
        const imm8: u8 = @truncate((insn >> 13) & 0xff);
        if ((insn & 0x0040_0000) != 0) {
            self.vregs[rd] = vfpExpandImm64(imm8);
        } else {
            self.vregs[rd] = vfpExpandImm32(imm8);
        }
    }

    fn execFloatMoveRegister(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = ((insn >> 22) & 0x3) == 1;
        self.vregs[rd] = if (is_double) @as(u64, @truncate(self.vregs[rn])) else @as(u32, @truncate(self.vregs[rn]));
    }

    fn execFloatSelect(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const cond: u4 = @intCast((insn >> 12) & 0xf);
        const src = if (self.conditionHolds(cond)) rn else rm;
        if ((insn & 0x0040_0000) != 0) {
            self.vregs[rd] = @as(u64, @truncate(self.vregs[src]));
        } else {
            self.vregs[rd] = @as(u32, @truncate(self.vregs[src]));
        }
    }

    fn execFloatNeg(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const bits: u64 = @truncate(self.vregs[rn]);
            self.vregs[rd] = bits ^ 0x8000_0000_0000_0000;
        } else {
            const bits: u32 = @truncate(self.vregs[rn]);
            self.vregs[rd] = bits ^ 0x8000_0000;
        }
    }

    fn execFloatSqrt(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const value: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            self.vregs[rd] = @as(u64, @bitCast(armSqrt(f64, self.fpcr, value)));
        } else {
            const value: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            self.vregs[rd] = @as(u32, @bitCast(armSqrt(f32, self.fpcr, value)));
        }
    }

    fn execSignedConvertToFloat(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        const is_64 = (insn & 0x8000_0000) != 0;
        if (fp.special(self.fpcr)) {
            const value: i128 = if (is_64) @as(i64, @bitCast(self.readReg(rn, 64))) else @as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32)))));
            self.vregs[rd] = self.intToFloatBits(is_double, value, 0);
            return;
        }
        if (is_double) {
            const value: f64 = if (is_64)
                @floatFromInt(@as(i64, @bitCast(self.readReg(rn, 64))))
            else
                @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32))))));
            self.vregs[rd] = @as(u64, @bitCast(value));
        } else {
            const value: f32 = if (is_64)
                @floatFromInt(@as(i64, @bitCast(self.readReg(rn, 64))))
            else
                @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32))))));
            self.vregs[rd] = @as(u32, @bitCast(value));
        }
    }

    fn execUnsignedConvertToFloat(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        const is_64 = (insn & 0x8000_0000) != 0;
        if (fp.special(self.fpcr)) {
            self.vregs[rd] = self.intToFloatBits(is_double, self.readReg(rn, if (is_64) 64 else 32), 0);
            return;
        }
        if (is_double) {
            const value: f64 = if (is_64)
                @floatFromInt(self.readReg(rn, 64))
            else
                @floatFromInt(@as(u32, @truncate(self.readReg(rn, 32))));
            self.vregs[rd] = @as(u64, @bitCast(value));
        } else {
            const value: f32 = if (is_64)
                @floatFromInt(self.readReg(rn, 64))
            else
                @floatFromInt(@as(u32, @truncate(self.readReg(rn, 32))));
            self.vregs[rd] = @as(u32, @bitCast(value));
        }
    }

    fn execFixedConvertToFloat(self: *Cpu, insn: u32, unsigned: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        const is_64 = (insn & 0x8000_0000) != 0;
        const width: u7 = if (is_64) 64 else 32;
        const scale: u7 = @intCast((insn >> 10) & 0x3f);
        const fbits: u7 = 64 - scale;
        if (fbits == 0 or fbits > width) return error.UnsupportedInstruction;
        if (fp.special(self.fpcr)) {
            const value: i128 = if (unsigned)
                self.readReg(rn, @intCast(width))
            else if (is_64)
                @as(i64, @bitCast(self.readReg(rn, 64)))
            else
                @as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32)))));
            self.vregs[rd] = self.intToFloatBits(is_double, value, fbits);
            return;
        }
        if (is_double) {
            const factor: f64 = @floatFromInt(@as(u128, 1) << @intCast(fbits));
            const value: f64 = if (unsigned)
                @floatFromInt(self.readReg(rn, @intCast(width)))
            else if (is_64)
                @floatFromInt(@as(i64, @bitCast(self.readReg(rn, 64))))
            else
                @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32))))));
            self.vregs[rd] = @as(u64, @bitCast(value / factor));
        } else {
            const factor: f32 = @floatFromInt(@as(u128, 1) << @intCast(fbits));
            const value: f32 = if (unsigned)
                @floatFromInt(self.readReg(rn, @intCast(width)))
            else if (is_64)
                @floatFromInt(@as(i64, @bitCast(self.readReg(rn, 64))))
            else
                @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32))))));
            self.vregs[rd] = @as(u32, @bitCast(value / factor));
        }
    }

    fn execFloatConvertPrecision(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const src_type = (insn >> 22) & 0x3;
        const dst_type = (insn >> 15) & 0x3;
        switch ((src_type << 2) | dst_type) {
            0x1 => self.vregs[rd] = convertFloatBitsFpcr(f32, f64, self.fpcr, @truncate(self.vregs[rn])),
            0x4 => self.vregs[rd] = convertFloatBitsFpcr(f64, f32, self.fpcr, @truncate(self.vregs[rn])),
            // Half-precision conversions (base FP, not FEAT_FP16).
            0x3 => self.vregs[rd] = convertFloatBitsFpcr(f32, f16, self.fpcr, @truncate(self.vregs[rn])),
            0x7 => self.vregs[rd] = convertFloatBitsFpcr(f64, f16, self.fpcr, @truncate(self.vregs[rn])),
            0xc => self.vregs[rd] = convertFloatBitsFpcr(f16, f32, self.fpcr, @truncate(self.vregs[rn])),
            0xd => self.vregs[rd] = convertFloatBitsFpcr(f16, f64, self.fpcr, @truncate(self.vregs[rn])),
            else => return error.UnsupportedInstruction,
        }
    }

    fn execScalarIntConvertToFloat(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_unsigned = (insn & 0x2000_0000) != 0;
        const is_double = (insn & 0x0040_0000) != 0;
        if (fp.special(self.fpcr)) {
            const elem_bits: u7 = if (is_double) 64 else 32;
            const value = laneInt(self.vregs[rn], 0, elem_bits, !is_unsigned);
            self.vregs[rd] = self.intToFloatBits(is_double, value, 0);
            return;
        }
        if (is_double) {
            const src: u64 = @truncate(self.vregs[rn]);
            const value: f64 = if (is_unsigned)
                @floatFromInt(src)
            else
                @floatFromInt(@as(i64, @bitCast(src)));
            self.vregs[rd] = @as(u64, @bitCast(value));
        } else {
            const src: u32 = @truncate(self.vregs[rn]);
            const value: f32 = if (is_unsigned)
                @floatFromInt(src)
            else
                @floatFromInt(@as(i32, @bitCast(src)));
            self.vregs[rd] = @as(u32, @bitCast(value));
        }
    }

    fn execScalarFloatConvertToInt(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_unsigned = (insn & 0x2000_0000) != 0;
        const is_double = (insn & 0x0040_0000) != 0;
        if (is_double) {
            const value: f64 = self.fpFlush64(self.vregs[rn]);
            self.vregs[rd] = if (is_unsigned)
                unsignedIntFromFloat(f64, value, 64)
            else
                signedIntFromFloat(f64, value, 64);
        } else {
            const value: f32 = self.fpFlush32(self.vregs[rn]);
            self.vregs[rd] = if (is_unsigned)
                unsignedIntFromFloat(f32, value, 32)
            else
                signedIntFromFloat(f32, value, 32);
        }
    }

    fn execFloatConvertToSigned(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const bits = if ((insn & 0x0040_0000) != 0) blk: {
            const value: f64 = self.fpFlush64(self.vregs[rn]);
            break :blk signedIntFromFloat(f64, value, width);
        } else blk: {
            const value: f32 = self.fpFlush32(self.vregs[rn]);
            break :blk signedIntFromFloat(f32, value, width);
        };
        self.writeReg(rd, width, bits);
    }

    fn execFloatConvertToUnsigned(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const bits = if ((insn & 0x0040_0000) != 0) blk: {
            const value: f64 = self.fpFlush64(self.vregs[rn]);
            break :blk unsignedIntFromFloat(f64, value, width);
        } else blk: {
            const value: f32 = self.fpFlush32(self.vregs[rn]);
            break :blk unsignedIntFromFloat(f32, value, width);
        };
        self.writeReg(rd, width, bits);
    }

    fn execFloatConvertToUnsignedRoundMinus(self: *Cpu, insn: u32) void {
        self.execFloatConvertToUnsignedRounded(insn, .minus);
    }

    fn execFloatConvertToSignedRounded(self: *Cpu, insn: u32, mode: FloatToIntRound) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const bits = if ((insn & 0x0040_0000) != 0) blk: {
            const value: f64 = self.fpFlush64(self.vregs[rn]);
            break :blk signedIntFromFloat(f64, roundedFloat(f64, value, mode), width);
        } else blk: {
            const value: f32 = self.fpFlush32(self.vregs[rn]);
            break :blk signedIntFromFloat(f32, roundedFloat(f32, value, mode), width);
        };
        self.writeReg(rd, width, bits);
    }

    fn execFloatConvertToUnsignedRounded(self: *Cpu, insn: u32, mode: FloatToIntRound) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const bits = if ((insn & 0x0040_0000) != 0) blk: {
            const value: f64 = self.fpFlush64(self.vregs[rn]);
            break :blk unsignedIntFromFloat(f64, roundedFloat(f64, value, mode), width);
        } else blk: {
            const value: f32 = self.fpFlush32(self.vregs[rn]);
            break :blk unsignedIntFromFloat(f32, roundedFloat(f32, value, mode), width);
        };
        self.writeReg(rd, width, bits);
    }

    fn execFloatCompare(self: *Cpu, insn: u32) void {
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const compare_zero = (insn & 0xf) == 0x8;
        const is_double = (insn & 0x0040_0000) != 0;
        if (is_double) {
            const lhs_bits: u64 = self.fpFlush(f64, @truncate(self.vregs[rn]));
            const rhs_bits: u64 = if (compare_zero) 0 else self.fpFlush(f64, @truncate(self.vregs[rm]));
            if (float64IsNan(lhs_bits) or float64IsNan(rhs_bits)) {
                self.nzcv = flag_c | flag_v;
                return;
            }
            const lhs: f64 = @bitCast(lhs_bits);
            const rhs: f64 = @bitCast(rhs_bits);
            self.setFloatCompareFlags(lhs, rhs);
        } else {
            const lhs_bits: u32 = @truncate(self.fpFlush(f32, @as(u32, @truncate(self.vregs[rn]))));
            const rhs_bits: u32 = if (compare_zero) 0 else @truncate(self.fpFlush(f32, @as(u32, @truncate(self.vregs[rm]))));
            if (float32IsNan(lhs_bits) or float32IsNan(rhs_bits)) {
                self.nzcv = flag_c | flag_v;
                return;
            }
            const lhs: f32 = @bitCast(lhs_bits);
            const rhs: f32 = @bitCast(rhs_bits);
            self.setFloatCompareFlags(lhs, rhs);
        }
    }

    fn execFloatConditionalCompare(self: *Cpu, insn: u32) void {
        const cond: u4 = @intCast((insn >> 12) & 0xf);
        if (!self.conditionHolds(cond)) {
            self.nzcv = (insn & 0xf) << 28;
            return;
        }
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        if (is_double) {
            const lhs_bits: u64 = self.fpFlush(f64, @truncate(self.vregs[rn]));
            const rhs_bits: u64 = self.fpFlush(f64, @truncate(self.vregs[rm]));
            if (float64IsNan(lhs_bits) or float64IsNan(rhs_bits)) {
                self.nzcv = flag_c | flag_v;
                return;
            }
            self.setFloatCompareFlags(@as(f64, @bitCast(lhs_bits)), @as(f64, @bitCast(rhs_bits)));
        } else {
            const lhs_bits: u32 = @truncate(self.fpFlush(f32, @as(u32, @truncate(self.vregs[rn]))));
            const rhs_bits: u32 = @truncate(self.fpFlush(f32, @as(u32, @truncate(self.vregs[rm]))));
            if (float32IsNan(lhs_bits) or float32IsNan(rhs_bits)) {
                self.nzcv = flag_c | flag_v;
                return;
            }
            self.setFloatCompareFlags(@as(f32, @bitCast(lhs_bits)), @as(f32, @bitCast(rhs_bits)));
        }
    }

    fn execFloatDiv(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        if (is_double) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(VectorFloatBinaryOp.div.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(VectorFloatBinaryOp.div.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        }
    }

    fn execFloatAdd(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(VectorFloatBinaryOp.add.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(VectorFloatBinaryOp.add.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        }
    }

    fn execFloatMul(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        }
    }

    fn execFloatNegMul(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(-VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(-VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        }
    }

    fn execFloatSub(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(VectorFloatBinaryOp.sub.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(VectorFloatBinaryOp.sub.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        }
    }

    fn execFloatMinMax(self: *Cpu, insn: u32, op: FloatMinMaxOp, numeric_nan: bool) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs_bits: u64 = @truncate(self.vregs[rn]);
            const rhs_bits: u64 = @truncate(self.vregs[rm]);
            self.vregs[rd] = floatMinMaxLane(f64, self.fpcr, lhs_bits, rhs_bits, op, numeric_nan);
        } else {
            const lhs_bits: u32 = @truncate(self.vregs[rn]);
            const rhs_bits: u32 = @truncate(self.vregs[rm]);
            self.vregs[rd] = floatMinMaxLane(f32, self.fpcr, lhs_bits, rhs_bits, op, numeric_nan);
        }
    }

    fn execFloatRoundMinus(self: *Cpu, insn: u32) void {
        self.execFloatRound(insn, .minus);
    }

    fn execFloatRound(self: *Cpu, insn: u32, mode: FloatToIntRound) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        if (is_double) {
            const value: f64 = self.fpFlush64(self.vregs[rn]);
            self.vregs[rd] = self.fpNanResult(f64, @as(u64, @bitCast(roundedFloat(f64, value, mode))));
        } else {
            const value: f32 = self.fpFlush32(self.vregs[rn]);
            self.vregs[rd] = self.fpNanResult(f32, @as(u32, @bitCast(roundedFloat(f32, value, mode))));
        }
    }

    fn execFloatMulAdd(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const ra: u5 = @intCast((insn >> 10) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const ftype = (insn >> 22) & 0x3;
        if (ftype > 1) return error.UnsupportedInstruction;
        const negate = ((insn >> 21) & 1) != 0;
        const subtract = ((insn >> 15) & 1) != 0;
        // FMADD: a + n*m, FMSUB: a - n*m, FNMADD: -a - n*m, FNMSUB: -a + n*m.
        const negate_product = negate != subtract;
        if (ftype == 1) {
            const n: u64 = @truncate(self.vregs[rn]);
            const m: u64 = @truncate(self.vregs[rm]);
            const a: u64 = @truncate(self.vregs[ra]);
            self.vregs[rd] = fusedMulAdd(f64, self.fpcr, if (negate) a ^ signBit(64) else a, if (negate_product) n ^ signBit(64) else n, m);
        } else {
            const n: u64 = @as(u32, @truncate(self.vregs[rn]));
            const m: u64 = @as(u32, @truncate(self.vregs[rm]));
            const a: u64 = @as(u32, @truncate(self.vregs[ra]));
            self.vregs[rd] = fusedMulAdd(f32, self.fpcr, if (negate) a ^ signBit(32) else a, if (negate_product) n ^ signBit(32) else n, m);
        }
    }

    fn execFloatAbs(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const bits: u64 = @truncate(self.vregs[rn]);
            self.vregs[rd] = bits & 0x7fff_ffff_ffff_ffff;
        } else {
            const bits: u32 = @truncate(self.vregs[rn]);
            self.vregs[rd] = bits & 0x7fff_ffff;
        }
    }

    fn execVectorLd1(self: *Cpu, mem: *memory.MachineMemory, insn: u32, count: u8, post_index: bool) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const addr = (try self.addressBase(rn));
        if (count == 2) {
            if (try self.loadVectorPair128(mem, addr)) |pair| {
                self.vregs[rt] = pair[0];
                self.vregs[@intCast((@as(u6, rt) + 1) & 0x1f)] = pair[1];
                if (post_index) self.writeRegOrSp(rn, 64, addr +% 32);
                return;
            }
        }
        var index: u8 = 0;
        while (index < count) : (index += 1) {
            const reg: u5 = @intCast((@as(u6, rt) + index) & 0x1f);
            self.vregs[reg] = try self.loadVector128(mem, addr +% (@as(u64, index) * 16));
        }
        if (post_index) self.writeRegOrSp(rn, 64, addr +% (@as(u64, count) * 16));
    }

    fn execVectorLd4r(self: *Cpu, mem: *memory.MachineMemory, insn: u32, post_index: bool) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 10) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_bytes: u64 = @as(u64, 1) << size;
        const addr = (try self.addressBase(rn));
        var index: u8 = 0;
        while (index < 4) : (index += 1) {
            const elem = switch (size) {
                0 => try self.load(mem, u8, addr +% (@as(u64, index) * elem_bytes), .read),
                1 => try self.load(mem, u16, addr +% (@as(u64, index) * elem_bytes), .read),
                2 => try self.load(mem, u32, addr +% (@as(u64, index) * elem_bytes), .read),
                3 => try self.load(mem, u64, addr +% (@as(u64, index) * elem_bytes), .read),
                else => unreachable,
            };
            const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(index))) & 0x1f);
            self.vregs[reg] = replicateElement(elem, elem_bits);
        }
        if (post_index) self.writeRegOrSp(rn, 64, addr +% (4 * elem_bytes));
    }

    /// LD1R {Vt.<T>}, [Xn] plus both post-index forms ([Xn], #imm and [Xn], Xm).
    inline fn isVectorLd1r(insn: u32) bool {
        return (insn & 0xbfff_f000) == 0x0d40_c000 or (insn & 0xbfe0_f000) == 0x0dc0_c000;
    }

    fn execVectorLd1r(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const post_index = ((insn >> 23) & 1) != 0;
        const size: u3 = @intCast((insn >> 10) & 0x3);
        const q = ((insn >> 30) & 1) != 0;
        const elem_bits: u7 = @as(u7, 8) << size;
        const addr = (try self.addressBase(rn));
        const elem = switch (size) {
            0 => try self.load(mem, u8, addr, .read),
            1 => try self.load(mem, u16, addr, .read),
            2 => try self.load(mem, u32, addr, .read),
            3 => try self.load(mem, u64, addr, .read),
            else => unreachable,
        };
        self.vregs[rt] = replicateElement(elem, elem_bits);
        if (!q) self.vregs[rt] &= @as(u128, std.math.maxInt(u64));
        if (post_index) {
            const advance: u64 = if (rm == 31) @as(u64, 1) << size else self.readReg(rm, 64);
            self.writeRegOrSp(rn, 64, addr +% advance);
        }
    }

    /// LD1-LD4/ST1-ST4 (single structure) and LD1R-LD4R.
    fn execVectorSingleStructure(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q: usize = @intCast((insn >> 30) & 1);
        const post_index = ((insn >> 23) & 1) != 0;
        if (!post_index and rm != 0) return error.UnsupportedInstruction;
        const is_load = ((insn >> 22) & 1) != 0;
        const opcode = (insn >> 13) & 0x7;
        const s: usize = @intCast((insn >> 12) & 1);
        const size: usize = @intCast((insn >> 10) & 0x3);
        const selem: usize = @intCast((((opcode & 1) << 1) | ((insn >> 21) & 1)) + 1);

        var scale: u2 = @intCast(opcode >> 1);
        var replicate = false;
        var index: usize = 0;
        switch (scale) {
            0 => index = (q << 3) | (s << 2) | size,
            1 => {
                if ((size & 1) != 0) return error.UnsupportedInstruction;
                index = (q << 2) | (s << 1) | (size >> 1);
            },
            2 => {
                if ((size & 2) != 0) return error.UnsupportedInstruction;
                if ((size & 1) == 0) {
                    index = (q << 1) | s;
                } else {
                    if (s != 0) return error.UnsupportedInstruction;
                    index = q;
                    scale = 3;
                }
            },
            3 => {
                if (!is_load or s != 0) return error.UnsupportedInstruction;
                scale = @intCast(size);
                replicate = true;
            },
        }
        const elem_bits: u7 = @as(u7, 8) << scale;
        const elem_bytes: u64 = @as(u64, 1) << scale;
        const addr = (try self.addressBase(rn));
        var reg = rt;
        for (0..selem) |element| {
            const elem_addr = addr +% @as(u64, element) * elem_bytes;
            if (is_load) {
                const value: u64 = switch (scale) {
                    0 => try self.load(mem, u8, elem_addr, .read),
                    1 => try self.load(mem, u16, elem_addr, .read),
                    2 => try self.load(mem, u32, elem_addr, .read),
                    3 => try self.load(mem, u64, elem_addr, .read),
                };
                if (replicate) {
                    self.vregs[reg] = replicateElement(value, elem_bits) & vectorActiveMask(q != 0);
                } else {
                    setVectorElement(&self.vregs[reg], index, elem_bits, value);
                }
            } else {
                const value = vectorElement(self.vregs[reg], index, elem_bits);
                switch (scale) {
                    0 => try self.store(mem, u8, elem_addr, value),
                    1 => try self.store(mem, u16, elem_addr, value),
                    2 => try self.store(mem, u32, elem_addr, value),
                    3 => try self.store(mem, u64, elem_addr, value),
                }
            }
            reg +%= 1;
        }
        if (post_index) self.writeRegOrSp(rn, 64, addr +% if (rm == 31) @as(u64, selem) * elem_bytes else self.readReg(rm, 64));
    }

    fn execVectorMultipleStructure(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        if (((insn >> 31) & 1) != 0 or ((insn >> 21) & 1) != 0) return error.UnsupportedInstruction;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 10) & 0x3);
        const opcode = (insn >> 12) & 0xf;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const is_load = ((insn >> 22) & 1) != 0;
        const post_index = ((insn >> 23) & 1) != 0;
        const q = ((insn >> 30) & 1) != 0;
        if (!post_index and rm != 0) return error.UnsupportedInstruction;

        const Counts = struct { rpt: u8, selem: u8 };
        const counts = switch (opcode) {
            0x0 => Counts{ .rpt = 1, .selem = 4 },
            0x2 => Counts{ .rpt = 4, .selem = 1 },
            0x4 => Counts{ .rpt = 1, .selem = 3 },
            0x6 => Counts{ .rpt = 3, .selem = 1 },
            0x7 => Counts{ .rpt = 1, .selem = 1 },
            0x8 => Counts{ .rpt = 1, .selem = 2 },
            0xa => Counts{ .rpt = 2, .selem = 1 },
            else => return error.UnsupportedInstruction,
        };
        if (size == 3 and !q and counts.selem != 1) return error.UnsupportedInstruction;

        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_bytes: u64 = @as(u64, 1) << size;
        const vector_bytes: u8 = if (q) 16 else 8;
        const elements: u8 = vector_bytes / (@as(u8, 1) << size);
        const base = (try self.addressBase(rn));
        if (counts.selem == 1) {
            var index: u8 = 0;
            while (index < counts.rpt) : (index += 1) {
                const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(index))) & 0x1f);
                try self.vectorLoadStoreSized(
                    mem,
                    reg,
                    base +% (@as(u64, index) * vector_bytes),
                    vector_bytes,
                    is_load,
                );
                if (is_load and !q) self.vregs[reg] &= std.math.maxInt(u64);
            }
            if (post_index) {
                const writeback = if (rm == 31) @as(u64, counts.rpt) * vector_bytes else self.readReg(rm, 64);
                self.writeRegOrSp(rn, 64, base +% writeback);
            }
            return;
        }
        var addr = base;
        var r: u8 = 0;
        while (r < counts.rpt) : (r += 1) {
            var e: u8 = 0;
            while (e < elements) : (e += 1) {
                var xs: u8 = 0;
                while (xs < counts.selem) : (xs += 1) {
                    const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(r)) + @as(u6, @intCast(xs))) & 0x1f);
                    if (is_load) {
                        const value = switch (size) {
                            0 => try self.load(mem, u8, addr, .read),
                            1 => try self.load(mem, u16, addr, .read),
                            2 => try self.load(mem, u32, addr, .read),
                            3 => try self.load(mem, u64, addr, .read),
                            else => unreachable,
                        };
                        setVectorElement(&self.vregs[reg], e, elem_bits, value);
                    } else {
                        const value = vectorElement(self.vregs[reg], e, elem_bits);
                        switch (size) {
                            0 => try self.store(mem, u8, addr, value),
                            1 => try self.store(mem, u16, addr, value),
                            2 => try self.store(mem, u32, addr, value),
                            3 => try self.store(mem, u64, addr, value),
                            else => unreachable,
                        }
                    }
                    addr +%= elem_bytes;
                }
            }
        }
        if (is_load and !q) {
            var index: u8 = 0;
            while (index < counts.rpt + counts.selem - 1) : (index += 1) {
                const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(index))) & 0x1f);
                self.vregs[reg] &= std.math.maxInt(u64);
            }
        }
        if (post_index) {
            const writeback = if (rm == 31) addr -% base else self.readReg(rm, 64);
            self.writeRegOrSp(rn, 64, base +% writeback);
        }
    }

    // Fast SIMD executors: whole-register or @Vector forms of the hottest
    // AdvSIMD ops (sha256/md5-style code). The per-lane *Reference versions
    // define the semantics; a fuzz test checks the two agree.

    fn execVectorExtract(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const imm: u7 = @intCast((insn >> 11) & 0xf);
        if (q) {
            const lo = self.vregs[rn];
            const hi = self.vregs[rm];
            const shift: u7 = imm * 8;
            self.vregs[rd] = if (imm == 0) lo else (lo >> shift) | (hi << @intCast(128 - @as(u8, shift)));
        } else {
            if (imm >= 8) return error.UnsupportedInstruction;
            const lo: u64 = @truncate(self.vregs[rn]);
            const hi: u64 = @truncate(self.vregs[rm]);
            const shift: u6 = @intCast(imm * 8);
            self.vregs[rd] = if (imm == 0) lo else (lo >> shift) | (hi << @intCast(64 - @as(u7, shift)));
        }
    }

    fn execVectorShiftLeftInsertImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u6 = @intCast(imm - elem_bits);
        const dst = self.vregs[rd];
        const src = self.vregs[rn];
        const result: u128 = switch (elem_bits) {
            8 => sliLanes(u8, dst, src, shift),
            16 => sliLanes(u16, dst, src, shift),
            32 => sliLanes(u32, dst, src, shift),
            else => sliLanes(u64, dst, src, shift),
        };
        self.vregs[rd] = result & vectorActiveMask(q);
    }

    fn execVectorShiftRightImmediate(self: *Cpu, insn: u32, signed: bool, rounding: bool, accumulate: bool) !void {
        if (rounding) return self.execVectorShiftRightImmediateReference(insn, signed, rounding, accumulate);
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u8 = @as(u8, elem_bits) * 2 - imm;
        const src = self.vregs[rn];
        const acc = self.vregs[rd];
        const result: u128 = switch (elem_bits) {
            8 => shrLanes(u8, src, acc, shift, signed, accumulate),
            16 => shrLanes(u16, src, acc, shift, signed, accumulate),
            32 => shrLanes(u32, src, acc, shift, signed, accumulate),
            else => shrLanes(u64, src, acc, shift, signed, accumulate),
        };
        self.vregs[rd] = result & vectorActiveMask(q);
    }

    fn execVectorRev32(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size > 2) return;
        const words: @Vector(4, u32) = @bitCast(self.vregs[rn]);
        // 32-bit elements: reversing one element per word is a plain copy.
        const swapped: @Vector(4, u32) = switch (size) {
            0 => @byteSwap(words),
            1 => std.math.rotl(@Vector(4, u32), words, 16),
            else => words,
        };
        self.vregs[rd] = @as(u128, @bitCast(swapped)) & vectorActiveMask(q);
    }

    fn execVectorExtractReference(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const bytes: usize = if (q) 16 else 8;
        const imm: usize = @intCast((insn >> 11) & 0xf);
        if (imm >= bytes) return error.UnsupportedInstruction;
        var result: u128 = 0;
        for (0..bytes) |index| {
            const src_index = index + imm;
            const byte = if (src_index < bytes) vectorByte(self.vregs[rn], src_index) else vectorByte(self.vregs[rm], src_index - bytes);
            setVectorByte(&result, index, byte);
        }
        self.vregs[rd] = result;
    }

    fn execVectorTableLookup(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const op2 = (insn >> 22) & 0x3;
        if (op2 != 0) return error.UnsupportedInstruction;
        const len: u8 = @intCast((insn >> 13) & 0x3);
        const num_regs: u8 = len + 1;
        const table_bytes: u16 = @as(u16, num_regs) * 16;
        const is_tbx = ((insn >> 12) & 1) != 0;
        const lanes: usize = if (q) 16 else 8;
        var result: u128 = if (is_tbx) self.vregs[rd] & vectorActiveMask(q) else 0;

        for (0..lanes) |index| {
            const table_index = vectorByte(self.vregs[rm], index);
            if (table_index >= table_bytes) continue;
            const table_reg: u5 = @intCast((@as(u6, rn) + table_index / 16) & 0x1f);
            setVectorByte(&result, index, vectorByte(self.vregs[table_reg], table_index % 16));
        }
        self.vregs[rd] = result;
    }

    fn execVectorPermute(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const opcode = (insn >> 12) & 0xf;
        if (size == 3 and !q) return error.UnsupportedInstruction;

        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        const half = lanes / 2;
        var result: u128 = 0;
        var out_index: usize = 0;

        switch (opcode) {
            0x1, 0x5 => {
                const start: usize = if (opcode == 0x5) 1 else 0;
                var index = start;
                while (index < lanes) : (index += 2) {
                    setVectorElement(&result, out_index, elem_bits, vectorElement(self.vregs[rn], index, elem_bits));
                    out_index += 1;
                }
                index = start;
                while (index < lanes) : (index += 2) {
                    setVectorElement(&result, out_index, elem_bits, vectorElement(self.vregs[rm], index, elem_bits));
                    out_index += 1;
                }
            },
            0x2, 0x6 => {
                const start: usize = if (opcode == 0x6) 1 else 0;
                var index = start;
                while (index < lanes) : (index += 2) {
                    setVectorElement(&result, out_index, elem_bits, vectorElement(self.vregs[rn], index, elem_bits));
                    setVectorElement(&result, out_index + 1, elem_bits, vectorElement(self.vregs[rm], index, elem_bits));
                    out_index += 2;
                }
            },
            0x3, 0x7 => {
                const start: usize = if (opcode == 0x7) half else 0;
                for (0..half) |index| {
                    setVectorElement(&result, out_index, elem_bits, vectorElement(self.vregs[rn], start + index, elem_bits));
                    setVectorElement(&result, out_index + 1, elem_bits, vectorElement(self.vregs[rm], start + index, elem_bits));
                    out_index += 2;
                }
            },
            else => return error.UnsupportedInstruction,
        }
        self.vregs[rd] = result & vectorActiveMask(q);
    }

    fn execVectorNarrow(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const dst_bits: u7 = @as(u7, 8) << size;
        const src_bits: u7 = dst_bits * 2;
        const lanes: usize = 64 / @as(usize, dst_bits);
        var result: u128 = if (q) self.vregs[rd] & std.math.maxInt(u64) else 0;
        const base_index: usize = if (q) lanes else 0;
        for (0..lanes) |index| {
            setVectorElement(&result, base_index + index, dst_bits, vectorElement(self.vregs[rn], index, src_bits));
        }
        self.vregs[rd] = result;
    }

    fn execVectorAnd(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.binary(.bit_and, 8, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        self.vregs[rd] = (self.vregs[rn] & self.vregs[rm]) & vectorActiveMask(q);
    }

    fn execVectorBic(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.binary(.bic, 8, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const active = vectorActiveMask(q);
        self.vregs[rd] = (self.vregs[rn] & ~self.vregs[rm]) & active;
    }

    fn execVectorOrr(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.binary(.orr, 8, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        self.vregs[rd] = (self.vregs[rn] | self.vregs[rm]) & vectorActiveMask(q);
    }

    fn execVectorOrn(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.binary(.orn, 8, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const active = vectorActiveMask(q);
        self.vregs[rd] = (self.vregs[rn] | ~self.vregs[rm]) & active;
    }

    fn execVectorEor(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.binary(.eor, 8, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        self.vregs[rd] = (self.vregs[rn] ^ self.vregs[rm]) & vectorActiveMask(q);
    }

    fn execVectorRev16(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const lanes: usize = if (q) 16 else 8;
        var result: u128 = 0;
        var index: usize = 0;
        while (index < lanes) : (index += 2) {
            setVectorByte(&result, index, vectorByte(self.vregs[rn], index + 1));
            setVectorByte(&result, index + 1, vectorByte(self.vregs[rn], index));
        }
        self.vregs[rd] = result;
    }

    fn execVectorRev64(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const elems_per_doubleword: usize = 64 / @as(usize, elem_bits);
        const doublewords: usize = if (q) 2 else 1;
        var result: u128 = 0;
        for (0..doublewords) |doubleword| {
            const base = doubleword * elems_per_doubleword;
            for (0..elems_per_doubleword) |elem_index| {
                const dst_index = base + elem_index;
                const src_index = base + (elems_per_doubleword - 1 - elem_index);
                setVectorElement(&result, dst_index, elem_bits, vectorElement(self.vregs[rn], src_index, elem_bits));
            }
        }
        self.vregs[rd] = result;
    }

    fn execVectorRev32Reference(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (elem_bits > 32) return;
        const elems_per_word: usize = 32 / @as(usize, elem_bits);
        var result: u128 = 0;
        const words: usize = if (q) 4 else 2;
        for (0..words) |word| {
            for (0..elems_per_word) |elem_index| {
                const dst_index = word * elems_per_word + elem_index;
                const src_index = word * elems_per_word + (elems_per_word - 1 - elem_index);
                setVectorElement(&result, dst_index, elem_bits, vectorElement(self.vregs[rn], src_index, elem_bits));
            }
        }
        self.vregs[rd] = result;
    }

    fn execVectorCountBits(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const lanes: usize = if (q) 16 else 8;
        var result: u128 = 0;
        for (0..lanes) |index| {
            setVectorByte(&result, index, @popCount(vectorByte(self.vregs[rn], index)));
        }
        self.vregs[rd] = result;
    }

    fn execVectorCountLeading(self: *Cpu, insn: u32, sign_bits: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const elem = vectorElement(self.vregs[rn], index, elem_bits);
            const count = if (sign_bits)
                countLeadingSignBits(elem, @intCast(elem_bits))
            else
                countLeadingZeros(elem, elem_bits);
            setVectorElement(&result, index, elem_bits, count);
        }
        self.vregs[rd] = result;
    }

    fn execVectorPairwiseAddLong(self: *Cpu, insn: u32, signed: bool, accumulate: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const src_lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, src_bits);
        const dst_lanes = src_lanes / 2;
        const dst_mask = maskForBits(dst_bits);
        var result: u128 = if (accumulate) self.vregs[rd] & vectorActiveMask(q) else 0;
        for (0..dst_lanes) |index| {
            const lhs_raw = vectorElement(self.vregs[rn], index * 2, src_bits);
            const rhs_raw = vectorElement(self.vregs[rn], index * 2 + 1, src_bits);
            const lhs = (if (signed) signExtend(lhs_raw, src_bits) else lhs_raw) & dst_mask;
            const rhs = (if (signed) signExtend(rhs_raw, src_bits) else rhs_raw) & dst_mask;
            const acc = if (accumulate) vectorElement(result, index, dst_bits) else 0;
            setVectorElement(&result, index, dst_bits, (acc +% lhs +% rhs) & dst_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorNot(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.unary(.bit_not, 8, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        self.vregs[rd] = (~self.vregs[rn]) & vectorActiveMask(q);
    }

    fn execVectorAddLongAcross(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const q = ((insn >> 30) & 1) != 0;
        const unsigned = ((insn >> 29) & 1) != 0;
        if (size == 3 or (size == 2 and !q)) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const result_bits: u7 = elem_bits * 2;
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        var sum: u64 = 0;
        for (0..lanes) |index| {
            const elem = vectorElement(self.vregs[rn], index, elem_bits);
            const value = if (unsigned) elem else signExtend(elem, elem_bits);
            sum +%= value;
        }
        self.vregs[rd] = sum & maskForBits(result_bits);
    }

    fn execVectorAddAcross(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const q = ((insn >> 30) & 1) != 0;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        if (lanes < 4) return error.UnsupportedInstruction;
        var sum: u64 = 0;
        for (0..lanes) |index| {
            sum +%= vectorElement(self.vregs[rn], index, elem_bits);
        }
        self.vregs[rd] = sum & maskForBits(elem_bits);
    }

    const VectorMinMaxAcrossOp = enum {
        signed_max,
        unsigned_max,
        signed_min,
        unsigned_min,
    };

    fn execVectorMinMaxAcross(self: *Cpu, insn: u32, op: VectorMinMaxAcrossOp) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const q = ((insn >> 30) & 1) != 0;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        if (lanes < 4) return error.UnsupportedInstruction;
        var result = vectorElement(self.vregs[rn], 0, elem_bits);
        for (1..lanes) |index| {
            const elem = vectorElement(self.vregs[rn], index, elem_bits);
            result = switch (op) {
                .signed_max => if (signedInt(elem, @intCast(elem_bits)) > signedInt(result, @intCast(elem_bits))) elem else result,
                .unsigned_max => @max(result, elem),
                .signed_min => if (signedInt(elem, @intCast(elem_bits)) < signedInt(result, @intCast(elem_bits))) elem else result,
                .unsigned_min => @min(result, elem),
            };
        }
        self.vregs[rd] = result & maskForBits(elem_bits);
    }

    fn execScalarVectorAdd(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        self.vregs[rd] = (@as(u64, @truncate(self.vregs[rn])) +% @as(u64, @truncate(self.vregs[rm])));
    }

    fn execScalarVectorSub(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        self.vregs[rd] = (@as(u64, @truncate(self.vregs[rn])) -% @as(u64, @truncate(self.vregs[rm])));
    }

    fn execScalarAddPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        self.vregs[rd] = vectorElement(self.vregs[rn], 0, 64) +% vectorElement(self.vregs[rn], 1, 64);
    }

    fn execScalarAbs(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const value: u64 = @truncate(self.vregs[rn]);
        self.vregs[rd] = if ((value & signBit(64)) != 0) 0 -% value else value;
    }

    fn execScalarNeg(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const value: u64 = @truncate(self.vregs[rn]);
        self.vregs[rd] = 0 -% value;
    }

    const ScalarCompareZeroOp = enum {
        eq,
        gt,
        ge,
        lt,
        le,
    };

    fn execScalarCompareZero(self: *Cpu, insn: u32, op: ScalarCompareZeroOp) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const value = signedInt(@as(u64, @truncate(self.vregs[rn])), 64);
        const matched = switch (op) {
            .eq => value == 0,
            .gt => value > 0,
            .ge => value >= 0,
            .lt => value < 0,
            .le => value <= 0,
        };
        self.vregs[rd] = if (matched) std.math.maxInt(u64) else 0;
    }

    const ScalarCompareRegisterOp = enum {
        eq,
        test_bits,
        signed_gt,
        signed_ge,
        unsigned_hi,
        unsigned_hs,
    };

    fn execScalarCompareRegister(self: *Cpu, insn: u32, op: ScalarCompareRegisterOp) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const lhs = vectorElement(self.vregs[rn], 0, 64);
        const rhs = vectorElement(self.vregs[rm], 0, 64);
        const matched = switch (op) {
            .eq => lhs == rhs,
            .test_bits => (lhs & rhs) != 0,
            .signed_gt => @as(i64, @bitCast(lhs)) > @as(i64, @bitCast(rhs)),
            .signed_ge => @as(i64, @bitCast(lhs)) >= @as(i64, @bitCast(rhs)),
            .unsigned_hi => lhs > rhs,
            .unsigned_hs => lhs >= rhs,
        };
        self.vregs[rd] = if (matched) std.math.maxInt(u64) else 0;
    }

    fn execVectorAddElements(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.add, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        var result: u128 = 0;
        const lanes = vectorLaneCount(q, elem_bits);
        for (0..lanes) |index| {
            const sum = (vectorElement(self.vregs[rn], index, elem_bits) +% vectorElement(self.vregs[rm], index, elem_bits)) & elem_mask;
            setVectorElement(&result, index, elem_bits, sum);
        }
        self.vregs[rd] = result;
    }

    fn execVectorSubElements(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.sub, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        var result: u128 = 0;
        const lanes = vectorLaneCount(q, elem_bits);
        for (0..lanes) |index| {
            const diff = (vectorElement(self.vregs[rn], index, elem_bits) -% vectorElement(self.vregs[rm], index, elem_bits)) & elem_mask;
            setVectorElement(&result, index, elem_bits, diff);
        }
        self.vregs[rd] = result;
    }

    fn execVectorSaturatingAddSub(self: *Cpu, insn: u32, signed: bool, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;

        for (0..lanes) |index| {
            const lhs = vectorElement(self.vregs[rn], index, elem_bits);
            const rhs = vectorElement(self.vregs[rm], index, elem_bits);
            const value = if (signed)
                saturatingSignedAddSub(lhs, rhs, elem_bits, subtract)
            else if (subtract)
                if (lhs < rhs) @as(u64, 0) else lhs - rhs
            else if (lhs > elem_mask - rhs) elem_mask else lhs + rhs;
            setVectorElement(&result, index, elem_bits, value & elem_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftLeftImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u6 = @intCast(imm - elem_bits);
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        const elem_mask = maskForBits(elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const elem = (vectorElement(self.vregs[rn], index, elem_bits) << shift) & elem_mask;
            setVectorElement(&result, index, elem_bits, elem);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftLeftInsertImmediateReference(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u6 = @intCast(imm - elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        const elem_mask = maskForBits(elem_bits);
        const low_mask = maskForBits(shift);
        var result = self.vregs[rd] & vectorActiveMask(q);
        for (0..lanes) |index| {
            const dst = vectorElement(result, index, elem_bits);
            const src = vectorElement(self.vregs[rn], index, elem_bits);
            const inserted = (src << shift) & elem_mask;
            setVectorElement(&result, index, elem_bits, (dst & low_mask) | inserted);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftRightImmediateReference(self: *Cpu, insn: u32, signed: bool, rounding: bool, accumulate: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u8 = @as(u8, elem_bits) * 2 - imm;
        const lanes = vectorLaneCount(q, elem_bits);
        const elem_mask = maskForBits(elem_bits);
        var result: u128 = if (accumulate) self.vregs[rd] & vectorActiveMask(q) else 0;
        for (0..lanes) |index| {
            // Rounding adds 2^(shift-1) before shifting, without wrapping.
            var value = laneInt(self.vregs[rn], index, elem_bits, signed);
            if (rounding and shift > 0) value += @as(i128, 1) << @intCast(shift - 1);
            const shifted = truncateLane(value >> @intCast(shift), elem_bits);
            const out = if (accumulate)
                (vectorElement(result, index, elem_bits) +% shifted) & elem_mask
            else
                shifted;
            setVectorElement(&result, index, elem_bits, out);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftRightNarrowImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const opcode = (insn >> 11) & 0x1f;
        if (opcode != 0x10 and opcode != 0x11) return error.UnsupportedInstruction;

        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const dst_bits: u7 = @as(u7, 8) << elem_shift;
        if (dst_bits == 64) return error.UnsupportedInstruction;
        const src_bits: u7 = dst_bits * 2;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u8 = @as(u8, src_bits) - imm;
        const lanes: usize = 64 / @as(usize, dst_bits);
        const dst_base: usize = if (q) lanes else 0;
        const dst_mask = maskForBits(dst_bits);
        const rounding = opcode == 0x11 and shift > 0;

        var result: u128 = if (q) self.vregs[rd] & std.math.maxInt(u64) else 0;
        for (0..lanes) |index| {
            var value: u128 = vectorElement(self.vregs[rn], index, src_bits);
            if (rounding) value += @as(u128, 1) << @intCast(shift - 1);
            const narrowed: u64 = if (shift >= src_bits) 0 else @as(u64, @truncate(value >> @intCast(shift))) & dst_mask;
            setVectorElement(&result, dst_base + index, dst_bits, narrowed);
        }
        self.vregs[rd] = result;
    }

    fn execScalarShiftRightImmediate(self: *Cpu, insn: u32, signed: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u8 = @as(u8, elem_bits) * 2 - imm;
        const elem_mask = maskForBits(elem_bits);
        const value = vectorElement(self.vregs[rn], 0, elem_bits);
        const shifted = if (shift >= elem_bits) blk: {
            if (signed and (value & signBit(@intCast(elem_bits))) != 0) break :blk elem_mask;
            break :blk @as(u64, 0);
        } else if (signed) blk: {
            const shifted_signed = signedInt(value, @intCast(elem_bits)) >> @intCast(shift);
            break :blk @as(u64, @truncate(@as(u128, @bitCast(shifted_signed)))) & elem_mask;
        } else value >> @intCast(shift);
        self.vregs[rd] = shifted;
    }

    fn execScalarShiftLeftImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits != 64) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u6 = @intCast(imm - elem_bits);
        self.vregs[rd] = (vectorElement(self.vregs[rn], 0, 64) << shift) & maskForBits(64);
    }

    fn execVectorShiftLeftLongImmediate(self: *Cpu, insn: u32, signed: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const src_bits: u7 = @as(u7, 8) << elem_shift;
        if (src_bits == 64) return error.UnsupportedInstruction;
        const dst_bits: u7 = src_bits * 2;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u6 = @intCast(imm - src_bits);
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        const dst_mask = maskForBits(dst_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], src_base + index, src_bits);
            const extended = if (signed) signExtend(raw, src_bits) else raw;
            setVectorElement(&result, index, dst_bits, (extended << shift) & dst_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftLeftLongByWidth(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], src_base + index, src_bits);
            setVectorElement(&result, index, dst_bits, raw << @intCast(src_bits));
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftRightInsertImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u8 = @as(u8, elem_bits) * 2 - imm;
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        const low_mask = maskForBits(@intCast(@as(u8, elem_bits) - shift));
        var result: u128 = self.vregs[rd] & vectorActiveMask(q);
        for (0..lanes) |index| {
            const dst = vectorElement(result, index, elem_bits);
            const src = vectorElement(self.vregs[rn], index, elem_bits);
            const inserted = if (shift == elem_bits) 0 else src >> @intCast(shift);
            setVectorElement(&result, index, elem_bits, (dst & ~low_mask) | (inserted & low_mask));
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftByVector(self: *Cpu, insn: u32, signed: bool) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = vectorElement(self.vregs[rn], index, elem_bits);
            // The shift is the signed low byte of each Rm element.
            const shift: i16 = @as(i8, @bitCast(@as(u8, @truncate(vectorElement(self.vregs[rm], index, elem_bits)))));
            const shifted = if (shift >= 0) blk: {
                if (shift >= elem_bits) break :blk @as(u64, 0);
                break :blk (value << @intCast(shift)) & elem_mask;
            } else blk: {
                const amount: u16 = @intCast(-shift);
                if (amount >= elem_bits) {
                    if (signed and (value & signBit(@intCast(elem_bits))) != 0) break :blk elem_mask;
                    break :blk @as(u64, 0);
                }
                if (signed) {
                    const shifted_signed = signedInt(value, @intCast(elem_bits)) >> @intCast(amount);
                    break :blk @as(u64, @truncate(@as(u128, @bitCast(shifted_signed)))) & elem_mask;
                }
                break :blk value >> @intCast(amount);
            };
            setVectorElement(&result, index, elem_bits, shifted);
        }
        self.vregs[rd] = result;
    }

    fn execVectorAddSubNarrowHigh(self: *Cpu, insn: u32, subtract: bool, rounding: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const dst_bits: u7 = @as(u7, 8) << size;
        const src_bits: u7 = dst_bits * 2;
        const lanes: usize = 64 / @as(usize, dst_bits);
        const dst_base: usize = if (top) lanes else 0;
        const dst_mask = maskForBits(dst_bits);
        const src_mask = maskForBits(src_bits);
        const round_add = if (rounding) @as(u64, 1) << @intCast(dst_bits - 1) else 0;

        var result: u128 = if (top) self.vregs[rd] & std.math.maxInt(u64) else 0;
        for (0..lanes) |index| {
            const lhs = vectorElement(self.vregs[rn], index, src_bits);
            const rhs = vectorElement(self.vregs[rm], index, src_bits);
            const value = ((if (subtract) lhs -% rhs else lhs +% rhs) +% round_add) & src_mask;
            setVectorElement(&result, dst_base + index, dst_bits, (value >> @intCast(dst_bits)) & dst_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorAddSubLong(self: *Cpu, insn: u32, signed: bool, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        const dst_mask = maskForBits(dst_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs_raw = vectorElement(self.vregs[rn], src_base + index, src_bits);
            const rhs_raw = vectorElement(self.vregs[rm], src_base + index, src_bits);
            const lhs = (if (signed) signExtend(lhs_raw, src_bits) else lhs_raw) & dst_mask;
            const rhs = (if (signed) signExtend(rhs_raw, src_bits) else rhs_raw) & dst_mask;
            const value = if (subtract) lhs -% rhs else lhs +% rhs;
            setVectorElement(&result, index, dst_bits, value & dst_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorAddSubWide(self: *Cpu, insn: u32, signed: bool, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const wide_bits: u7 = elem_bits * 2;
        const lanes: usize = 64 / @as(usize, elem_bits);
        const top_half: usize = if (top) lanes else 0;
        const rn_value = self.vregs[rn];
        const rm_value = self.vregs[rm];
        const wide_mask = maskForBits(wide_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = vectorElement(rn_value, index, wide_bits);
            const rhs_narrow = vectorElement(rm_value, index + top_half, elem_bits);
            const rhs = (if (signed) signExtend(rhs_narrow, elem_bits) else rhs_narrow) & wide_mask;
            const value = if (subtract) lhs -% rhs else lhs +% rhs;
            setVectorElement(&result, index, wide_bits, value & wide_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorMultiplyLong(self: *Cpu, insn: u32, signed: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        const dst_mask = maskForBits(dst_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs_raw = vectorElement(self.vregs[rn], src_base + index, src_bits);
            const rhs_raw = vectorElement(self.vregs[rm], src_base + index, src_bits);
            const value = if (signed) blk: {
                const lhs = signedInt(lhs_raw, @intCast(src_bits));
                const rhs = signedInt(rhs_raw, @intCast(src_bits));
                break :blk @as(u64, @truncate(@as(u128, @bitCast(lhs * rhs)))) & dst_mask;
            } else blk: {
                break :blk (lhs_raw *% rhs_raw) & dst_mask;
            };
            setVectorElement(&result, index, dst_bits, value);
        }
        self.vregs[rd] = result;
    }

    /// PMULL/PMULL2: 8-bit polynomial lanes (8B -> 8H, baseline Advanced
    /// SIMD) and the 64-bit 1D -> 1Q form (FEAT_PMULL, GHASH).
    fn execVectorPolynomialMultiplyLong(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u2 = @intCast((insn >> 22) & 0x3);
        if (size == 3) {
            const lhs = vectorElement(self.vregs[rn], @intFromBool(top), 64);
            const rhs = vectorElement(self.vregs[rm], @intFromBool(top), 64);
            self.vregs[rd] = if (host_crypto.aes)
                host_crypto.op3("pmull %[d].1q, %[n].1d, %[m].1d", 0, lhs, rhs)
            else
                carrylessMultiply64(lhs, rhs);
            return;
        }
        if (size != 0) return error.UnsupportedInstruction;
        const src_base: usize = if (top) 8 else 0;
        var result: u128 = 0;
        for (0..8) |index| {
            const lhs: u8 = @intCast(vectorElement(self.vregs[rn], src_base + index, 8));
            const rhs: u8 = @intCast(vectorElement(self.vregs[rm], src_base + index, 8));
            setVectorElement(&result, index, 16, polynomialMultiply8(lhs, rhs));
        }
        self.vregs[rd] = result;
    }

    /// Cryptographic extension: AESE/AESD/AESMC/AESIMC and the SHA1/SHA256
    /// three- and two-register forms. Returns false for anything else.
    fn tryExecuteCrypto(self: *Cpu, insn: u32) !bool {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const opcode: u3 = @intCast((insn >> 12) & 0x7);
        if ((insn & 0xffff_cc00) == 0x4e28_4800) {
            const d = self.vregs[rd];
            const n = self.vregs[rn];
            self.vregs[rd] = if (host_crypto.aes) switch (opcode) {
                4 => host_crypto.op2("aese %[d].16b, %[n].16b", d, n),
                5 => host_crypto.op2("aesd %[d].16b, %[n].16b", d, n),
                6 => host_crypto.op2("aesmc %[d].16b, %[n].16b", d, n),
                7 => host_crypto.op2("aesimc %[d].16b, %[n].16b", d, n),
                else => unreachable,
            } else switch (opcode) {
                4 => aesSubBytes(aesShiftRows(d ^ n, false), &aes_sbox),
                5 => aesSubBytes(aesShiftRows(d ^ n, true), &aes_inv_sbox),
                6 => aesMixColumns(n, false),
                7 => aesMixColumns(n, true),
                else => unreachable,
            };
            return true;
        }
        if ((insn & 0xff20_8c00) == 0x5e00_0000) {
            const d = self.vregs[rd];
            const n = self.vregs[rn];
            const m = self.vregs[rm];
            if (host_crypto.sha2) {
                self.vregs[rd] = switch (opcode) {
                    0 => host_crypto.op3("sha1c %[d:q], %[n:s], %[m].4s", d, n, m),
                    1 => host_crypto.op3("sha1p %[d:q], %[n:s], %[m].4s", d, n, m),
                    2 => host_crypto.op3("sha1m %[d:q], %[n:s], %[m].4s", d, n, m),
                    3 => host_crypto.op3("sha1su0 %[d].4s, %[n].4s, %[m].4s", d, n, m),
                    4 => host_crypto.op3("sha256h %[d:q], %[n:q], %[m].4s", d, n, m),
                    5 => host_crypto.op3("sha256h2 %[d:q], %[n:q], %[m].4s", d, n, m),
                    6 => host_crypto.op3("sha256su1 %[d].4s, %[n].4s, %[m].4s", d, n, m),
                    else => return error.UnsupportedInstruction,
                };
                return true;
            }
            self.vregs[rd] = switch (opcode) {
                0, 1, 2 => sha1Hash(d, @truncate(n), m, opcode),
                3 => ((n << 64) | (d >> 64)) ^ d ^ m,
                4 => sha256Hash(d, n, m, true),
                5 => sha256Hash(n, d, m, false),
                6 => sha256ScheduleUpdate1(d, n, m),
                else => return error.UnsupportedInstruction,
            };
            return true;
        }
        if ((insn & 0xffff_cc00) == 0x5e28_0800) {
            const d = self.vregs[rd];
            const n = self.vregs[rn];
            self.vregs[rd] = if (host_crypto.sha2) switch (opcode) {
                0 => std.math.rotl(u32, @truncate(n), 30),
                1 => host_crypto.op2("sha1su1 %[d].4s, %[n].4s", d, n),
                2 => host_crypto.op2("sha256su0 %[d].4s, %[n].4s", d, n),
                else => return error.UnsupportedInstruction,
            } else switch (opcode) {
                0 => std.math.rotl(u32, @truncate(n), 30),
                1 => sha1ScheduleUpdate1(d, n),
                2 => sha256ScheduleUpdate0(d, n),
                else => return error.UnsupportedInstruction,
            };
            return true;
        }
        return false;
    }

    /// FEAT_SHA512 (SHA512H/H2/SU0/SU1) and FEAT_SHA3 (EOR3, BCAX, RAX1,
    /// XAR). Returns false for anything else in the 0xce space.
    fn tryExecuteCryptoSha512Sha3(self: *Cpu, insn: u32) !bool {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const ra: u5 = @intCast((insn >> 10) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const d = self.vregs[rd];
        const n = self.vregs[rn];
        const m = self.vregs[rm];
        if ((insn & 0xffe0_f000) == 0xce60_8000) {
            self.vregs[rd] = if (host_crypto.sha512()) switch ((insn >> 10) & 0x3) {
                0 => host_crypto.op3("sha512h %[d:q], %[n:q], %[m].2d", d, n, m),
                1 => host_crypto.op3("sha512h2 %[d:q], %[n:q], %[m].2d", d, n, m),
                2 => host_crypto.op3("sha512su1 %[d].2d, %[n].2d, %[m].2d", d, n, m),
                else => n ^ lanes64Map(m, rotl1),
            } else switch ((insn >> 10) & 0x3) {
                0 => sha512Hash(d, n, m),
                1 => sha512Hash2(d, n, m),
                2 => sha512ScheduleUpdate1(d, n, m),
                else => n ^ lanes64Map(m, rotl1),
            };
            return true;
        }
        if ((insn & 0xffff_fc00) == 0xcec0_8000) {
            self.vregs[rd] = if (host_crypto.sha512()) host_crypto.op2("sha512su0 %[d].2d, %[n].2d", d, n) else sha512ScheduleUpdate0(d, n);
            return true;
        }
        if ((insn & 0xffe0_8000) == 0xce00_0000) {
            self.vregs[rd] = n ^ m ^ self.vregs[ra];
            return true;
        }
        if ((insn & 0xffe0_8000) == 0xce20_0000) {
            self.vregs[rd] = n ^ (m & ~self.vregs[ra]);
            return true;
        }
        if ((insn & 0xffe0_0000) == 0xce80_0000) {
            const amount: u6 = @intCast((insn >> 10) & 0x3f);
            const x = n ^ m;
            const lo = std.math.rotr(u64, @truncate(x), amount);
            const hi = std.math.rotr(u64, @truncate(x >> 64), amount);
            self.vregs[rd] = (@as(u128, hi) << 64) | lo;
            return true;
        }
        return false;
    }

    /// PMUL (vector), 8-bit polynomial lanes; the low 8 bits of each product.
    fn execVectorPolynomialMultiply(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u2 = @intCast((insn >> 22) & 0x3);
        if (size != 0) return error.UnsupportedInstruction;
        const lanes: usize = if (q) 16 else 8;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs: u8 = @intCast(vectorElement(self.vregs[rn], index, 8));
            const rhs: u8 = @intCast(vectorElement(self.vregs[rm], index, 8));
            setVectorElement(&result, index, 8, polynomialMultiply8(lhs, rhs) & 0xff);
        }
        self.vregs[rd] = result;
    }

    // ---- Advanced SIMD: baseline (ARMv8.0) integer and floating-point forms ----

    const HalvingOp = enum { add, rounding_add, sub };

    /// SHADD/UHADD, SRHADD/URHADD, SHSUB/UHSUB.
    fn execVectorHalving(self: *Cpu, insn: u32, op: HalvingOp) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const signed = ((insn >> 29) & 1) == 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = laneInt(self.vregs[rn], index, elem_bits, signed);
            const rhs = laneInt(self.vregs[rm], index, elem_bits, signed);
            const raw: i128 = switch (op) {
                .add => lhs + rhs,
                .rounding_add => lhs + rhs + 1,
                .sub => lhs - rhs,
            };
            setVectorElement(&result, index, elem_bits, truncateLane(raw >> 1, elem_bits));
        }
        self.vregs[rd] = result;
    }

    /// SABD/UABD and the accumulating SABA/UABA.
    fn execVectorAbsoluteDifference(self: *Cpu, insn: u32, accumulate: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const signed = ((insn >> 29) & 1) == 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = laneInt(self.vregs[rn], index, elem_bits, signed);
            const rhs = laneInt(self.vregs[rm], index, elem_bits, signed);
            var value: i128 = @intCast(@abs(lhs - rhs));
            if (accumulate) value += vectorElement(self.vregs[rd], index, elem_bits);
            setVectorElement(&result, index, elem_bits, truncateLane(value, elem_bits));
        }
        self.vregs[rd] = result;
    }

    /// SABDL/UABDL(2) and SABAL/UABAL(2).
    fn execVectorAbsoluteDifferenceLong(self: *Cpu, insn: u32, accumulate: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const signed = ((insn >> 29) & 1) == 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = laneInt(self.vregs[rn], src_base + index, src_bits, signed);
            const rhs = laneInt(self.vregs[rm], src_base + index, src_bits, signed);
            var value: i128 = @intCast(@abs(lhs - rhs));
            if (accumulate) value += vectorElement(self.vregs[rd], index, dst_bits);
            setVectorElement(&result, index, dst_bits, truncateLane(value, dst_bits));
        }
        self.vregs[rd] = result;
    }

    /// SQDMULH/SQRDMULH (vector, and scalar when `scalar`).
    fn execSaturatingDoublingMultiplyHigh(self: *Cpu, insn: u32, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const rounding = ((insn >> 29) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = saturatingDoublingMultiplyHigh(vectorElement(self.vregs[rn], index, elem_bits), vectorElement(self.vregs[rm], index, elem_bits), elem_bits, rounding);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    /// SMAXP/SMINP.
    fn execVectorSignedMinMaxPairwise(self: *Cpu, insn: u32, max: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        const half = lanes / 2;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const src = if (index < half) self.vregs[rn] else self.vregs[rm];
            const pair = (index % half) * 2;
            const a = signedInt(vectorElement(src, pair, elem_bits), @intCast(elem_bits));
            const b = signedInt(vectorElement(src, pair + 1, elem_bits), @intCast(elem_bits));
            setVectorElement(&result, index, elem_bits, truncateLane(if (max) @max(a, b) else @min(a, b), elem_bits));
        }
        self.vregs[rd] = result;
    }

    /// SQADD/UQADD/SQSUB/UQSUB (scalar).
    fn execScalarSaturatingAddSub(self: *Cpu, insn: u32, subtract: bool) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const signed = ((insn >> 29) & 1) == 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const lhs = laneInt(self.vregs[rn], 0, elem_bits, signed);
        const rhs = laneInt(self.vregs[rm], 0, elem_bits, signed);
        const raw = if (subtract) lhs - rhs else lhs + rhs;
        self.vregs[rd] = saturateLane(raw, elem_bits, signed);
    }

    /// SQABS/SQNEG (vector, and scalar when `scalar`).
    fn execSaturatingAbsNeg(self: *Cpu, insn: u32, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const negate = ((insn >> 29) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (!scalar and size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = signedInt(vectorElement(self.vregs[rn], index, elem_bits), @intCast(elem_bits));
            const raw: i128 = if (negate) -value else @intCast(@abs(value));
            setVectorElement(&result, index, elem_bits, saturateLane(raw, elem_bits, true));
        }
        self.vregs[rd] = result;
    }

    /// SUQADD/USQADD (vector).
    fn execVectorSaturatingAccumulateMixed(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const unsigned_result = ((insn >> 29) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            // SUQADD: signed accumulator + unsigned operand; USQADD: the reverse.
            const operand = laneInt(self.vregs[rn], index, elem_bits, unsigned_result);
            const acc = laneInt(self.vregs[rd], index, elem_bits, !unsigned_result);
            setVectorElement(&result, index, elem_bits, saturateLane(acc + operand, elem_bits, !unsigned_result));
        }
        self.vregs[rd] = result;
    }

    const SaturatingNarrowKind = enum { signed, unsigned, signed_to_unsigned };

    /// SQXTN/UQXTN/SQXTUN (and the "2" upper-half forms).
    fn execVectorSaturatingNarrow(self: *Cpu, insn: u32, kind: SaturatingNarrowKind) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const dst_bits: u7 = @as(u7, 8) << size;
        const src_bits: u7 = dst_bits * 2;
        const lanes: usize = 64 / @as(usize, dst_bits);
        const dst_base: usize = if (q) lanes else 0;
        var result: u128 = if (q) self.vregs[rd] & std.math.maxInt(u64) else 0;
        for (0..lanes) |index| {
            const value = laneInt(self.vregs[rn], index, src_bits, kind != .unsigned);
            setVectorElement(&result, dst_base + index, dst_bits, saturateLane(value, dst_bits, kind == .signed));
        }
        self.vregs[rd] = result;
    }

    /// RBIT (vector): reverses the bits of every byte.
    fn execVectorReverseBits(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        var result: u128 = 0;
        const lanes: usize = if (q) 16 else 8;
        for (0..lanes) |index| setVectorByte(&result, index, @bitReverse(vectorByte(self.vregs[rn], index)));
        self.vregs[rd] = result;
    }

    /// CMLE (zero), vector.
    fn execVectorCompareLessEqualZero(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = signedInt(vectorElement(self.vregs[rn], index, elem_bits), @intCast(elem_bits));
            setVectorElement(&result, index, elem_bits, if (value <= 0) maskForBits(elem_bits) else 0);
        }
        self.vregs[rd] = result;
    }

    const NarrowShiftKind = enum { signed, unsigned, signed_to_unsigned };

    /// SQSHRN/SQRSHRN, UQSHRN/UQRSHRN, SQSHRUN/SQRSHRUN (and the "2" forms).
    fn execVectorSaturatingShiftRightNarrow(self: *Cpu, insn: u32, kind: NarrowShiftKind, rounding: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0 or (immh & 0x8) != 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const dst_bits: u7 = @as(u7, 8) << elem_shift;
        const src_bits: u7 = dst_bits * 2;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u7 = src_bits - imm;
        const lanes: usize = 64 / @as(usize, dst_bits);
        const dst_base: usize = if (q) lanes else 0;
        var result: u128 = if (q) self.vregs[rd] & std.math.maxInt(u64) else 0;
        for (0..lanes) |index| {
            var value = laneInt(self.vregs[rn], index, src_bits, kind != .unsigned);
            if (rounding) value += @as(i128, 1) << @intCast(shift - 1);
            setVectorElement(&result, dst_base + index, dst_bits, saturateLane(value >> @intCast(shift), dst_bits, kind == .signed));
        }
        self.vregs[rd] = result;
    }

    const SaturatingShiftLeftKind = enum { signed, unsigned, signed_to_unsigned };

    /// SQSHL/UQSHL (immediate) and SQSHLU, vector.
    fn execVectorSaturatingShiftLeftImmediate(self: *Cpu, insn: u32, kind: SaturatingShiftLeftKind) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u7 = imm - elem_bits;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = laneInt(self.vregs[rn], index, elem_bits, kind != .unsigned);
            setVectorElement(&result, index, elem_bits, saturateLane(saturatingShiftLeft(value, shift), elem_bits, kind == .signed));
        }
        self.vregs[rd] = result;
    }

    /// SCVTF/UCVTF (vector, fixed-point).
    fn execVectorFixedToFloat(self: *Cpu, insn: u32, unsigned: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_bits: u7 = if ((immh & 0x8) != 0) 64 else if ((immh & 0x4) != 0) 32 else return error.UnsupportedInstruction;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const fbits: u7 = @intCast(@as(u8, elem_bits) * 2 - imm);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = laneInt(self.vregs[rn], index, elem_bits, !unsigned);
            const bits: u64 = if (elem_bits == 64)
                @as(u64, @bitCast(fixedToFloat(f64, self.fpcr, value, fbits)))
            else
                @as(u32, @bitCast(fixedToFloat(f32, self.fpcr, value, fbits)));
            setVectorElement(&result, index, elem_bits, bits);
        }
        self.vregs[rd] = result;
    }

    /// FCVTZS/FCVTZU (vector, fixed-point).
    fn execVectorFloatToFixed(self: *Cpu, insn: u32, unsigned: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_bits: u7 = if ((immh & 0x8) != 0) 64 else if ((immh & 0x4) != 0) 32 else return error.UnsupportedInstruction;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const fbits: u7 = @intCast(@as(u8, elem_bits) * 2 - imm);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, elem_bits);
            const value = if (elem_bits == 64)
                floatToFixed(f64, self.fpcr, @bitCast(raw), fbits, .zero, @intCast(elem_bits), unsigned)
            else
                floatToFixed(f32, self.fpcr, @bitCast(@as(u32, @truncate(raw))), fbits, .zero, @intCast(elem_bits), unsigned);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    const LongByElementOp = enum { mlal, mlsl, mull };

    /// SMLAL/UMLAL, SMLSL/UMLSL, SMULL/UMULL (by element, and the "2" forms).
    fn execVectorLongByElement(self: *Cpu, insn: u32, op: LongByElementOp) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const signed = ((insn >> 29) & 1) == 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        const element = byElementOperand(insn, size);
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        const rhs = laneInt(self.vregs[element.rm], element.index, src_bits, signed);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const product = laneInt(self.vregs[rn], src_base + index, src_bits, signed) * rhs;
            const acc: i128 = vectorElement(self.vregs[rd], index, dst_bits);
            const value: i128 = switch (op) {
                .mlal => acc + product,
                .mlsl => acc - product,
                .mull => product,
            };
            setVectorElement(&result, index, dst_bits, truncateLane(value, dst_bits));
        }
        self.vregs[rd] = result;
    }

    /// FMLA/FMLS (by element), vector.
    fn execVectorFloatMultiplyAccumulateByElement(self: *Cpu, insn: u32, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and (!q or ((insn >> 21) & 1) != 0)) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        const elem_index: usize = if (is_double)
            @intCast((insn >> 11) & 1)
        else
            @intCast((((insn >> 11) & 1) << 1) | ((insn >> 21) & 1));
        const rhs_bits = vectorElement(self.vregs[rm], elem_index, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs_bits = vectorElement(self.vregs[rn], index, elem_bits);
            const acc_bits = vectorElement(self.vregs[rd], index, elem_bits);
            const value = if (is_double)
                fusedMulAddBits(f64, self.fpcr, lhs_bits, rhs_bits, acc_bits, subtract)
            else
                fusedMulAddBits(f32, self.fpcr, lhs_bits, rhs_bits, acc_bits, subtract);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    const FloatThreeSameOp = enum { fmla, fmls, max, min, maxnm, minnm, mulx, recps, rsqrts, acge, acgt, eq, ge, gt };

    /// Floating-point three-same forms not covered by `execVectorFloatBinary`.
    fn execVectorFloatThreeSame(self: *Cpu, insn: u32, op: FloatThreeSameOp, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (!scalar and is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = vectorElement(self.vregs[rn], index, elem_bits);
            const rhs = vectorElement(self.vregs[rm], index, elem_bits);
            const acc = vectorElement(self.vregs[rd], index, elem_bits);
            const value = if (is_double)
                floatThreeSame(f64, self.fpcr, op, lhs, rhs, acc)
            else
                floatThreeSame(f32, self.fpcr, op, lhs, rhs, acc);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    const FloatPairwiseOp = enum { add, max, min, maxnm, minnm };

    /// FADDP/FMAXP/FMINP/FMAXNMP/FMINNMP, vector or scalar (`scalar`: the two
    /// lanes of the low 64 or 128 bits of Rn).
    fn execFloatPairwise(self: *Cpu, insn: u32, op: FloatPairwiseOp, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (!scalar and is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        if (scalar) {
            const a = vectorElement(self.vregs[rn], 0, elem_bits);
            const b = vectorElement(self.vregs[rn], 1, elem_bits);
            self.vregs[rd] = if (is_double) floatPairwise(f64, self.fpcr, op, a, b) else floatPairwise(f32, self.fpcr, op, a, b);
            return;
        }
        const lanes = vectorLaneCount(q, elem_bits);
        const half = lanes / 2;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const src = if (index < half) self.vregs[rn] else self.vregs[rm];
            const pair = (index % half) * 2;
            const a = vectorElement(src, pair, elem_bits);
            const b = vectorElement(src, pair + 1, elem_bits);
            setVectorElement(&result, index, elem_bits, if (is_double) floatPairwise(f64, self.fpcr, op, a, b) else floatPairwise(f32, self.fpcr, op, a, b));
        }
        self.vregs[rd] = result;
    }

    const FloatCompareZeroOp = enum { gt, ge, eq, le, lt };

    /// FCMGT/FCMGE/FCMEQ/FCMLE/FCMLT (zero), vector or scalar.
    fn execFloatCompareZero(self: *Cpu, insn: u32, op: FloatCompareZeroOp, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (!scalar and is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, elem_bits);
            const value: f64 = if (is_double) self.fpFlush64(raw) else self.fpFlush32(raw);
            const matched = !std.math.isNan(value) and switch (op) {
                .gt => value > 0,
                .ge => value >= 0,
                .eq => value == 0,
                .le => value <= 0,
                .lt => value < 0,
            };
            setVectorElement(&result, index, elem_bits, if (matched) maskForBits(elem_bits) else 0);
        }
        self.vregs[rd] = result;
    }

    /// FRINTN/M/P/Z/A/X/I (vector).
    fn execVectorFloatRound(self: *Cpu, insn: u32, mode: FloatToIntRound) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, elem_bits);
            const value: u64 = if (is_double)
                self.fpNanResult(f64, @bitCast(roundedFloat(f64, self.fpFlush64(raw), mode)))
            else
                self.fpNanResult(f32, @as(u32, @bitCast(roundedFloat(f32, self.fpFlush32(raw), mode))));
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    /// FEAT_FRINTTS: FRINT32Z/X, FRINT64Z/X (scalar).
    fn execFloatRoundIntN(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = ((insn >> 22) & 1) != 0;
        const int64 = ((insn >> 16) & 1) != 0;
        const exact_rmode = ((insn >> 15) & 1) != 0;
        const env = fp.Env.fromFpcr(self.fpcr);
        self.vregs[rd] = if (is_double)
            if (int64) fp.roundIntN(f64, env, @truncate(self.vregs[rn]), 64, exact_rmode) else fp.roundIntN(f64, env, @truncate(self.vregs[rn]), 32, exact_rmode)
        else if (int64)
            fp.roundIntN(f32, env, @as(u32, @truncate(self.vregs[rn])), 64, exact_rmode)
        else
            fp.roundIntN(f32, env, @as(u32, @truncate(self.vregs[rn])), 32, exact_rmode);
    }

    /// FEAT_FRINTTS: FRINT32Z/X, FRINT64Z/X (vector).
    fn execVectorFloatRoundIntN(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const exact_rmode = ((insn >> 29) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        const int64 = ((insn >> 12) & 1) != 0;
        if (is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        const env = fp.Env.fromFpcr(self.fpcr);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, elem_bits);
            const value: u64 = if (is_double)
                if (int64) fp.roundIntN(f64, env, raw, 64, exact_rmode) else fp.roundIntN(f64, env, raw, 32, exact_rmode)
            else if (int64)
                fp.roundIntN(f32, env, raw, 64, exact_rmode)
            else
                fp.roundIntN(f32, env, raw, 32, exact_rmode);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    /// FEAT_RDM: SQRDMLAH / SQRDMLSH (vector, scalar, and by element).
    fn execSaturatingRoundingDoublingMulAdd(self: *Cpu, insn: u32, by_element: bool, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        const sub_op = if (by_element) ((insn >> 13) & 1) != 0 else ((insn >> 11) & 1) != 0;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes: usize = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        const elem_op = byElementOperand(insn, size);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rhs_fixed = if (by_element) laneInt(self.vregs[elem_op.rm], elem_op.index, elem_bits, true) else 0;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const e1 = laneInt(self.vregs[rn], index, elem_bits, true);
            const e2 = if (by_element) rhs_fixed else laneInt(self.vregs[rm], index, elem_bits, true);
            const e3 = laneInt(self.vregs[rd], index, elem_bits, true);
            const prod = 2 * e1 * e2;
            const acc = e3 << @intCast(elem_bits);
            const sum = if (sub_op) acc - prod else acc + prod;
            const rounded = (sum + (@as(i128, 1) << @intCast(elem_bits - 1))) >> @intCast(elem_bits);
            const clamped = clampSigned(rounded, elem_bits);
            setVectorElement(&result, index, elem_bits, truncateLane(clamped, elem_bits));
        }
        self.vregs[rd] = result;
    }

    /// FEAT_DotProd: SDOT / UDOT (vector and by element).
    fn execDotProduct(self: *Cpu, insn: u32, by_element: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const unsigned = ((insn >> 29) & 1) != 0;
        const size = (insn >> 22) & 0x3;
        if (size != 2) return error.UnsupportedInstruction;
        const elem_index: usize = if (by_element) @intCast((((insn >> 11) & 1) << 1) | ((insn >> 21) & 1)) else 0;
        const lanes: usize = if (q) 4 else 2;
        var result: u128 = 0;
        for (0..lanes) |e| {
            var acc: u32 = @truncate(vectorElement(self.vregs[rd], e, 32));
            const rhs_base: usize = if (by_element) elem_index * 4 else e * 4;
            for (0..4) |i| {
                const a_raw = vectorElement(self.vregs[rn], e * 4 + i, 8);
                const b_raw = vectorElement(self.vregs[rm], rhs_base + i, 8);
                if (unsigned) {
                    acc +%= @as(u32, @truncate(a_raw)) *% @as(u32, @truncate(b_raw));
                } else {
                    const a_s: i32 = @as(i8, @bitCast(@as(u8, @truncate(a_raw))));
                    const b_s: i32 = @as(i8, @bitCast(@as(u8, @truncate(b_raw))));
                    acc +%= @bitCast(a_s *% b_s);
                }
            }
            setVectorElement(&result, e, 32, acc);
        }
        self.vregs[rd] = result;
    }

    /// FEAT_FCMA: FCADD (vector; f32 and f64, f16 UNDEFINED without FEAT_FP16).
    fn execComplexFloatAdd(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size = (insn >> 22) & 0x3;
        if (size < 2 or (size == 3 and !q)) return error.UnsupportedInstruction;
        const is_double = size == 3;
        const rot = ((insn >> 12) & 1) != 0;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const sign = signBit(elem_bits);
        const pairs = vectorLaneCount(q, elem_bits) / 2;
        var result: u128 = 0;
        for (0..pairs) |e| {
            const a0 = vectorElement(self.vregs[rn], e * 2, elem_bits);
            const a1 = vectorElement(self.vregs[rn], e * 2 + 1, elem_bits);
            const b0 = vectorElement(self.vregs[rm], e * 2, elem_bits);
            const b1 = vectorElement(self.vregs[rm], e * 2 + 1, elem_bits);
            const rhs0 = if (!rot) b1 ^ sign else b1;
            const rhs1 = if (!rot) b0 else b0 ^ sign;
            const r0: u64 = if (is_double)
                @bitCast(VectorFloatBinaryOp.add.apply(f64, self.fpcr, @bitCast(a0), @bitCast(rhs0)))
            else
                @as(u32, @bitCast(VectorFloatBinaryOp.add.apply(f32, self.fpcr, @bitCast(@as(u32, @truncate(a0))), @bitCast(@as(u32, @truncate(rhs0))))));
            const r1: u64 = if (is_double)
                @bitCast(VectorFloatBinaryOp.add.apply(f64, self.fpcr, @bitCast(a1), @bitCast(rhs1)))
            else
                @as(u32, @bitCast(VectorFloatBinaryOp.add.apply(f32, self.fpcr, @bitCast(@as(u32, @truncate(a1))), @bitCast(@as(u32, @truncate(rhs1))))));
            setVectorElement(&result, e * 2, elem_bits, r0);
            setVectorElement(&result, e * 2 + 1, elem_bits, r1);
        }
        self.vregs[rd] = result;
    }

    /// FEAT_FCMA: FCMLA (vector and by element; f32 and f64, f16 UNDEFINED).
    fn execComplexFloatMulAdd(self: *Cpu, insn: u32, by_element: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size = (insn >> 22) & 0x3;
        if (by_element) {
            if (size != 2 or !q or ((insn >> 21) & 1) != 0) return error.UnsupportedInstruction;
        } else {
            if (size < 2 or (size == 3 and !q)) return error.UnsupportedInstruction;
        }
        const is_double = !by_element and size == 3;
        const rot: u2 = @intCast(if (by_element) (insn >> 13) & 3 else (insn >> 11) & 3);
        const idx_pair: usize = if (by_element) @intCast((insn >> 11) & 1) else 0;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const sign = signBit(elem_bits);
        const pairs = vectorLaneCount(q, elem_bits) / 2;
        var result: u128 = 0;
        for (0..pairs) |e| {
            const rhs_pair = if (by_element) idx_pair else e;
            const a0 = vectorElement(self.vregs[rn], e * 2, elem_bits);
            const a1 = vectorElement(self.vregs[rn], e * 2 + 1, elem_bits);
            const b0 = vectorElement(self.vregs[rm], rhs_pair * 2, elem_bits);
            const b1 = vectorElement(self.vregs[rm], rhs_pair * 2 + 1, elem_bits);
            const c0 = vectorElement(self.vregs[rd], e * 2, elem_bits);
            const c1 = vectorElement(self.vregs[rd], e * 2 + 1, elem_bits);
            const elems: struct { e1: u64, e2: u64, e3: u64, e4: u64 } = switch (rot) {
                0 => .{ .e1 = b0, .e2 = a0, .e3 = b1, .e4 = a0 },
                1 => .{ .e1 = b1 ^ sign, .e2 = a1, .e3 = b0, .e4 = a1 },
                2 => .{ .e1 = b0 ^ sign, .e2 = a0, .e3 = b1 ^ sign, .e4 = a0 },
                3 => .{ .e1 = b1, .e2 = a1, .e3 = b0 ^ sign, .e4 = a1 },
            };
            const r0 = if (is_double) fusedMulAdd(f64, self.fpcr, c0, elems.e2, elems.e1) else fusedMulAdd(f32, self.fpcr, c0, elems.e2, elems.e1);
            const r1 = if (is_double) fusedMulAdd(f64, self.fpcr, c1, elems.e4, elems.e3) else fusedMulAdd(f32, self.fpcr, c1, elems.e4, elems.e3);
            setVectorElement(&result, e * 2, elem_bits, r0);
            setVectorElement(&result, e * 2 + 1, elem_bits, r1);
        }
        self.vregs[rd] = result;
    }

    /// FCVT{N,M,P,Z,A}{S,U} (vector or scalar, integer).
    fn execFloatToIntRounded(self: *Cpu, insn: u32, mode: FloatToIntRound, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const unsigned = ((insn >> 29) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (!scalar and is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, elem_bits);
            const value = if (is_double)
                floatToFixed(f64, self.fpcr, @bitCast(raw), 0, mode, @intCast(elem_bits), unsigned)
            else
                floatToFixed(f32, self.fpcr, @bitCast(@as(u32, @truncate(raw))), 0, mode, @intCast(elem_bits), unsigned);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    /// FCVTL/FCVTL2: half->single or single->double from the low/high half.
    fn execVectorFloatConvertLong(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const to_double = ((insn >> 22) & 1) != 0;
        const src = if (top) self.vregs[rn] >> 64 else self.vregs[rn];
        var result: u128 = 0;
        if (to_double) {
            for (0..2) |index| {
                setVectorElement(&result, index, 64, convertFloatBitsFpcr(f32, f64, self.fpcr, vectorElement(src, index, 32)));
            }
        } else {
            for (0..4) |index| {
                setVectorElement(&result, index, 32, convertFloatBitsFpcr(f16, f32, self.fpcr, vectorElement(src, index, 16)));
            }
        }
        self.vregs[rd] = result;
    }

    /// FCVTN/FCVTN2: single->half or double->single into the low/high half.
    fn execVectorFloatConvertNarrow(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const from_double = ((insn >> 22) & 1) != 0;
        var narrowed: u64 = 0;
        if (from_double) {
            for (0..2) |index| {
                narrowed |= convertFloatBitsFpcr(f64, f32, self.fpcr, vectorElement(self.vregs[rn], index, 64)) << @intCast(index * 32);
            }
        } else {
            for (0..4) |index| {
                narrowed |= convertFloatBitsFpcr(f32, f16, self.fpcr, vectorElement(self.vregs[rn], index, 32)) << @intCast(index * 16);
            }
        }
        self.vregs[rd] = if (top)
            (self.vregs[rd] & std.math.maxInt(u64)) | (@as(u128, narrowed) << 64)
        else
            narrowed;
    }

    /// FCVTZS/FCVTZU (scalar, fixed-point, to a general register).
    fn execFloatToFixedGeneral(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const unsigned = ((insn >> 16) & 1) != 0;
        const scale: u7 = @intCast((insn >> 10) & 0x3f);
        if (width == 32 and scale < 32) return error.UnsupportedInstruction;
        const fbits: u7 = 64 - scale;
        const bits = if ((insn & 0x0040_0000) != 0)
            floatToFixed(f64, self.fpcr, @bitCast(@as(u64, @truncate(self.vregs[rn]))), fbits, .zero, width, unsigned)
        else
            floatToFixed(f32, self.fpcr, @bitCast(@as(u32, @truncate(self.vregs[rn]))), fbits, .zero, width, unsigned);
        self.writeReg(rd, width, bits);
    }

    /// Advanced SIMD scalar forms defined as element 0 of the vector form
    /// (the same encoding with bit 28 clear): runs the vector operation and
    /// keeps element 0 of the result. Returns false for other encodings.
    fn execScalarViaVector(self: *Cpu, insn: u32) !bool {
        const rd: u5 = @intCast(insn & 0x1f);
        const vector_q = insn & ~@as(u32, 0x1000_0000);
        const vector_d = vector_q & ~@as(u32, 0x4000_0000);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        // Element size named by immh (shift by immediate), 0 if reserved.
        const immh_bits: u8 = if (immh == 0) 0 else @as(u8, 8) << @intCast(31 - @clz(@as(u32, immh)));
        const imm64 = (immh & 0x8) != 0;
        var bits: u8 = 0;
        switch (insn & 0xff80_fc00) {
            0x5f00_1400, 0x7f00_1400, 0x5f00_2400, 0x7f00_2400, 0x5f00_3400, 0x7f00_3400 => {
                if (!imm64) return error.UnsupportedInstruction;
                const signed = (insn & 0x2000_0000) == 0;
                const opcode = (insn >> 12) & 0x3;
                try self.execVectorShiftRightImmediate(vector_q, signed, opcode >= 2, opcode != 2);
                bits = 64;
            },
            0x7f00_4400 => {
                if (!imm64) return error.UnsupportedInstruction;
                try self.execVectorShiftRightInsertImmediate(vector_q);
                bits = 64;
            },
            0x7f00_5400 => {
                if (!imm64) return error.UnsupportedInstruction;
                try self.execVectorShiftLeftInsertImmediate(vector_q);
                bits = 64;
            },
            0x7f00_6400, 0x5f00_7400, 0x7f00_7400 => {
                const kind: SaturatingShiftLeftKind = switch (insn & 0xff80_fc00) {
                    0x7f00_6400 => .signed_to_unsigned,
                    0x5f00_7400 => .signed,
                    else => .unsigned,
                };
                try self.execVectorSaturatingShiftLeftImmediate(vector_q, kind);
                bits = immh_bits;
            },
            0x5f00_9400, 0x5f00_9c00, 0x7f00_9400, 0x7f00_9c00, 0x7f00_8400, 0x7f00_8c00 => {
                const kind: NarrowShiftKind = switch (insn & 0xff80_f400) {
                    0x5f00_9400 => .signed,
                    0x7f00_9400 => .unsigned,
                    else => .signed_to_unsigned,
                };
                try self.execVectorSaturatingShiftRightNarrow(vector_d, kind, (insn & 0x800) != 0);
                bits = immh_bits;
            },
            0x5f00_e400, 0x7f00_e400 => {
                try self.execVectorFixedToFloat(vector_q, (insn & 0x2000_0000) != 0);
                bits = immh_bits;
            },
            0x5f00_fc00, 0x7f00_fc00 => {
                try self.execVectorFloatToFixed(vector_q, (insn & 0x2000_0000) != 0);
                bits = immh_bits;
            },
            else => {},
        }
        if (bits == 0) switch (insn & 0xff3f_fc00) {
            0x5e20_3800, 0x7e20_3800 => {
                try self.execVectorSaturatingAccumulateMixed(vector_q);
                bits = @as(u8, 8) << size;
            },
            0x5e21_4800, 0x7e21_4800, 0x7e21_2800 => {
                const kind: SaturatingNarrowKind = switch (insn & 0xff3f_fc00) {
                    0x5e21_4800 => .signed,
                    0x7e21_4800 => .unsigned,
                    else => .signed_to_unsigned,
                };
                try self.execVectorSaturatingNarrow(vector_d, kind);
                bits = @as(u8, 8) << size;
            },
            else => {},
        };
        if (bits == 0) switch (insn & 0xff00_f400) {
            0x5f00_c000, 0x5f00_d000 => {
                try self.execVectorSaturatingDoublingMultiplyHighByElement(vector_q, (insn & 0x1000) != 0);
                bits = @as(u8, 8) << size;
            },
            0x5f00_1000, 0x5f00_5000 => {
                if (size < 2) return false;
                try self.execVectorFloatMultiplyAccumulateByElement(vector_q, (insn & 0x4000) != 0);
                bits = if (size == 3) 64 else 32;
            },
            else => {},
        };
        if (bits == 0) return false;
        self.vregs[rd] &= maskForBits(@intCast(bits));
        return true;
    }

    /// SRSHL/URSHL, SQSHL/UQSHL, SQRSHL/UQRSHL (register) and, as scalars,
    /// also SSHL/USHL. Each element shifts by the signed low byte of the
    /// corresponding Rm element: left when positive, right when negative.
    fn execShiftByRegister(self: *Cpu, insn: u32, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const signed = ((insn >> 29) & 1) == 0;
        const saturating = ((insn >> 11) & 1) != 0;
        const rounding = ((insn >> 12) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (scalar and !saturating and size != 3) return error.UnsupportedInstruction;
        if (!scalar and size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value = laneInt(self.vregs[rn], index, elem_bits, signed);
            const shift: i8 = @bitCast(@as(u8, @truncate(vectorElement(self.vregs[rm], index, elem_bits))));
            var shifted: i128 = undefined;
            if (shift >= 0) {
                const amount: u7 = @intCast(shift);
                if (saturating) {
                    shifted = saturatingShiftLeft(value, @min(amount, 100));
                } else {
                    shifted = if (amount >= elem_bits) 0 else value << amount;
                }
            } else {
                const amount: u8 = @intCast(-@as(i16, shift));
                if (rounding) {
                    // |value| < 2^64, so from 66 on the rounded result is 0.
                    shifted = if (amount >= 66) 0 else (value + (@as(i128, 1) << @intCast(amount - 1))) >> @intCast(amount);
                } else {
                    shifted = value >> @intCast(@min(amount, 127));
                }
            }
            const out = if (saturating) saturateLane(shifted, elem_bits, signed) else truncateLane(shifted, elem_bits);
            setVectorElement(&result, index, elem_bits, out);
        }
        self.vregs[rd] = result;
    }

    /// SQDMULL/SQDMLAL/SQDMLSL (and the "2" forms): 2 * a * b at twice the
    /// element width, saturated, then optionally added to or subtracted from
    /// the accumulator with saturation. Vector, scalar, and by element.
    fn execSaturatingDoublingLong(self: *Cpu, insn: u32, by_element: bool, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = !scalar and ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        // Three-different opcode 1001/1011/1101, by element 0011/0111/1011.
        const opcode: u4 = @intCast((insn >> 12) & 0xf);
        const Op = enum { mull, mlal, mlsl };
        const op: Op = if (by_element) switch (opcode) {
            0x3 => .mlal,
            0x7 => .mlsl,
            0xb => .mull,
            else => return error.UnsupportedInstruction,
        } else switch (opcode) {
            0x9 => .mlal,
            0xb => .mlsl,
            0xd => .mull,
            else => return error.UnsupportedInstruction,
        };
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = if (scalar) 1 else 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        const element = byElementOperand(insn, size);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = laneInt(self.vregs[rn], src_base + index, src_bits, true);
            const rhs = if (by_element)
                laneInt(self.vregs[element.rm], element.index, src_bits, true)
            else
                laneInt(self.vregs[rm], src_base + index, src_bits, true);
            const product = clampSigned(2 * lhs * rhs, dst_bits);
            const acc = laneInt(self.vregs[rd], index, dst_bits, true);
            const value = switch (op) {
                .mull => product,
                .mlal => clampSigned(acc + product, dst_bits),
                .mlsl => clampSigned(acc - product, dst_bits),
            };
            setVectorElement(&result, index, dst_bits, truncateLane(value, dst_bits));
        }
        self.vregs[rd] = result;
    }

    /// FMULX (by element), vector or scalar.
    fn execFloatMulxByElement(self: *Cpu, insn: u32, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and ((!scalar and !q) or ((insn >> 21) & 1) != 0)) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        const elem_index: usize = if (is_double)
            @intCast((insn >> 11) & 1)
        else
            @intCast((((insn >> 11) & 1) << 1) | ((insn >> 21) & 1));
        const rhs = vectorElement(self.vregs[rm], elem_index, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = vectorElement(self.vregs[rn], index, elem_bits);
            const value = if (is_double) floatThreeSame(f64, self.fpcr, .mulx, lhs, rhs, 0) else floatThreeSame(f32, self.fpcr, .mulx, lhs, rhs, 0);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    const FloatEstimate = enum { recip, rsqrt, exponent };

    /// FRECPE/FRSQRTE (vector and scalar) and FRECPX (scalar).
    fn execFloatEstimate(self: *Cpu, insn: u32, kind: FloatEstimate, scalar: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (!scalar and is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = if (scalar) 1 else vectorLaneCount(q, elem_bits);
        const mode = self.currentFloatRoundMode();
        var result: u128 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, elem_bits);
            const value = if (is_double) self.fpEstimate(f64, kind, raw, mode) else self.fpEstimate(f32, kind, raw, mode);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    /// floatEstimate after FZ (a flushed operand, and FRECPE results too small
    /// for a normal are zero) and with DN.
    fn fpEstimate(self: *const Cpu, comptime F: type, kind: FloatEstimate, raw: u64, mode: FloatToIntRound) u64 {
        if (!fp.special(self.fpcr)) return floatEstimate(F, kind, raw, mode);
        const env = fp.Env.fromFpcr(self.fpcr);
        const operand = fp.flushInput(F, env, raw);
        if (fp.processNaNs(F, env, &.{operand})) |nan| return nan;
        if (kind == .recip and env.fz) {
            // |operand| >= 2^(emax - 1) (or infinite): the reciprocal is below
            // the normals.
            const mantissa = std.math.floatMantissaBits(F);
            const biased = (operand >> mantissa) & ((@as(u64, 1) << std.math.floatExponentBits(F)) - 1);
            if (biased >= (@as(u64, 1) << std.math.floatExponentBits(F)) - 3) return operand & signBit(@bitSizeOf(F));
        }
        return floatEstimate(F, kind, operand, mode);
    }

    /// URECPE/URSQRTE (vector, 32-bit lanes).
    fn execUnsignedEstimate(self: *Cpu, insn: u32, rsqrt: bool) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const lanes: usize = if (q) 4 else 2;
        var result: u128 = 0;
        for (0..lanes) |index| {
            const value: u32 = @truncate(vectorElement(self.vregs[rn], index, 32));
            const out: u64 = if (rsqrt) blk: {
                if ((value >> 30) == 0) break :blk 0xffff_ffff;
                break :blk @as(u64, recipSqrtEstimate(value >> 23)) << 23;
            } else blk: {
                if ((value >> 31) == 0) break :blk 0xffff_ffff;
                break :blk @as(u64, recipEstimate(value >> 23)) << 23;
            };
            setVectorElement(&result, index, 32, out);
        }
        self.vregs[rd] = result;
    }

    /// FCVTXN/FCVTXN2: double to single precision, rounding to odd.
    fn execFloatConvertNarrowOdd(self: *Cpu, insn: u32, scalar: bool) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const top = !scalar and ((insn >> 30) & 1) != 0;
        const lanes: usize = if (scalar) 1 else 2;
        var narrowed: u64 = 0;
        for (0..lanes) |index| {
            const raw = vectorElement(self.vregs[rn], index, 64);
            const single = if (fp.special(self.fpcr)) fp.convertRoundOdd(fp.Env.fromFpcr(self.fpcr), raw) else convertToSingleRoundOdd(@bitCast(raw));
            narrowed |= @as(u64, single) << @intCast(index * 32);
        }
        self.vregs[rd] = if (top)
            (self.vregs[rd] & std.math.maxInt(u64)) | (@as(u128, narrowed) << 64)
        else
            narrowed;
    }

    /// FMAXV/FMINV/FMAXNMV/FMINNMV over four single-precision lanes.
    fn execFloatMinMaxAcross(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const opcode = (insn >> 12) & 0x1f;
        if (opcode != 0x0c and opcode != 0x0f) return error.UnsupportedInstruction;
        const op: FloatMinMaxOp = if (((insn >> 23) & 1) != 0) .min else .max;
        const numeric = opcode == 0x0c;
        const src = self.vregs[rn];
        // Pairwise reduction, as the architecture defines it.
        const low = floatMinMaxLane(f32, self.fpcr, vectorElement(src, 0, 32), vectorElement(src, 1, 32), op, numeric);
        const high = floatMinMaxLane(f32, self.fpcr, vectorElement(src, 2, 32), vectorElement(src, 3, 32), op, numeric);
        self.vregs[rd] = floatMinMaxLane(f32, self.fpcr, low, high, op, numeric);
    }

    fn execVectorMultiplyLongAccumulate(self: *Cpu, insn: u32, signed: bool, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const top = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const src_bits: u7 = @as(u7, 8) << size;
        const dst_bits: u7 = src_bits * 2;
        const lanes: usize = 64 / @as(usize, src_bits);
        const src_base: usize = if (top) lanes else 0;
        const dst_mask = maskForBits(dst_bits);
        var result = self.vregs[rd];
        for (0..lanes) |index| {
            const lhs_raw = vectorElement(self.vregs[rn], src_base + index, src_bits);
            const rhs_raw = vectorElement(self.vregs[rm], src_base + index, src_bits);
            const product = if (signed) blk: {
                const lhs = signedInt(lhs_raw, @intCast(src_bits));
                const rhs = signedInt(rhs_raw, @intCast(src_bits));
                break :blk @as(u64, @truncate(@as(u128, @bitCast(lhs * rhs)))) & dst_mask;
            } else blk: {
                break :blk (lhs_raw *% rhs_raw) & dst_mask;
            };
            const acc = vectorElement(result, index, dst_bits);
            const value = if (subtract) acc -% product else acc +% product;
            setVectorElement(&result, index, dst_bits, value & dst_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorMultiplyAccumulate(self: *Cpu, insn: u32, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        if (simd_bypass.ternary(if (subtract) .mls else .mla, elem_bits, self.vregs[rd], self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        var result = self.vregs[rd] & vectorActiveMask(q);
        for (0..lanes) |index| {
            const product = (vectorElement(self.vregs[rn], index, elem_bits) *% vectorElement(self.vregs[rm], index, elem_bits)) & elem_mask;
            const acc = vectorElement(result, index, elem_bits);
            const value = if (subtract) acc -% product else acc +% product;
            setVectorElement(&result, index, elem_bits, value & elem_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorMultiplyElements(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.mul, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const product = (vectorElement(self.vregs[rn], index, elem_bits) *% vectorElement(self.vregs[rm], index, elem_bits)) & elem_mask;
            setVectorElement(&result, index, elem_bits, product);
        }
        self.vregs[rd] = result;
    }

    fn execVectorMultiplyByElement(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const element = byElementOperand(insn, size);
        const rhs = vectorElement(self.vregs[element.rm], element.index, elem_bits);
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const product = (vectorElement(self.vregs[rn], index, elem_bits) *% rhs) & elem_mask;
            setVectorElement(&result, index, elem_bits, product);
        }
        self.vregs[rd] = result;
    }

    fn execVectorMultiplyAccumulateByElement(self: *Cpu, insn: u32, subtract: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const element = byElementOperand(insn, size);
        const rhs = vectorElement(self.vregs[element.rm], element.index, elem_bits);
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result = self.vregs[rd] & vectorActiveMask(q);
        for (0..lanes) |index| {
            const product = (vectorElement(self.vregs[rn], index, elem_bits) *% rhs) & elem_mask;
            const acc = vectorElement(result, index, elem_bits);
            const value = if (subtract) acc -% product else acc +% product;
            setVectorElement(&result, index, elem_bits, value & elem_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorSaturatingDoublingMultiplyHighByElement(self: *Cpu, insn: u32, rounding: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size != 1 and size != 2) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const element = byElementOperand(insn, size);
        const rhs = vectorElement(self.vregs[element.rm], element.index, elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = vectorElement(self.vregs[rn], index, elem_bits);
            const value = saturatingDoublingMultiplyHigh(lhs, rhs, elem_bits, rounding);
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    fn execVectorAddPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        const half = lanes / 2;
        var result: u128 = 0;
        for (0..half) |index| {
            const a = vectorElement(self.vregs[rn], index * 2, elem_bits);
            const b = vectorElement(self.vregs[rn], index * 2 + 1, elem_bits);
            const c = vectorElement(self.vregs[rm], index * 2, elem_bits);
            const d = vectorElement(self.vregs[rm], index * 2 + 1, elem_bits);
            setVectorElement(&result, index, elem_bits, (a +% b) & elem_mask);
            setVectorElement(&result, index + half, elem_bits, (c +% d) & elem_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareEqualZero(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.unary(.cmeq0, elem_bits, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            setVectorElement(&result, index, elem_bits, if (vectorElement(self.vregs[rn], index, elem_bits) == 0) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareLessThanZero(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.unary(.cmlt0, elem_bits, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const less_than_zero = signedInt(vectorElement(self.vregs[rn], index, elem_bits), @intCast(elem_bits)) < 0;
            setVectorElement(&result, index, elem_bits, if (less_than_zero) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorAbs(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.unary(.abs, elem_bits, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const elem = vectorElement(self.vregs[rn], index, elem_bits);
            const abs = if ((elem & signBit(@intCast(elem_bits))) != 0) (0 -% elem) & elem_mask else elem;
            setVectorElement(&result, index, elem_bits, abs);
        }
        self.vregs[rd] = result;
    }

    fn execVectorNeg(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3 and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.unary(.neg, elem_bits, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const elem = vectorElement(self.vregs[rn], index, elem_bits);
            setVectorElement(&result, index, elem_bits, (0 -% elem) & elem_mask);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareGreaterThanZero(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.unary(.cmgt0, elem_bits, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const greater_than_zero = signedInt(vectorElement(self.vregs[rn], index, elem_bits), @intCast(elem_bits)) > 0;
            setVectorElement(&result, index, elem_bits, if (greater_than_zero) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareGreaterEqualZero(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.unary(.cmge0, elem_bits, self.vregs[rn], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const greater_equal_zero = signedInt(vectorElement(self.vregs[rn], index, elem_bits), @intCast(elem_bits)) >= 0;
            setVectorElement(&result, index, elem_bits, if (greater_equal_zero) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareEqual(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.cmeq, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const equal = vectorElement(self.vregs[rn], index, elem_bits) == vectorElement(self.vregs[rm], index, elem_bits);
            setVectorElement(&result, index, elem_bits, if (equal) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareTestBits(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.cmtst, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const bit_test = (vectorElement(self.vregs[rn], index, elem_bits) & vectorElement(self.vregs[rm], index, elem_bits)) != 0;
            setVectorElement(&result, index, elem_bits, if (bit_test) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareSigned(self: *Cpu, insn: u32, or_equal: bool) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(if (or_equal) .cmge else .cmgt, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = signedInt(vectorElement(self.vregs[rn], index, elem_bits), @intCast(elem_bits));
            const rhs = signedInt(vectorElement(self.vregs[rm], index, elem_bits), @intCast(elem_bits));
            const compare = if (or_equal) lhs >= rhs else lhs > rhs;
            setVectorElement(&result, index, elem_bits, if (compare) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareHigherSame(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.cmhs, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const higher_same = vectorElement(self.vregs[rn], index, elem_bits) >= vectorElement(self.vregs[rm], index, elem_bits);
            setVectorElement(&result, index, elem_bits, if (higher_same) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareHigher(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (simd_bypass.binary(.cmhi, elem_bits, self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const higher = vectorElement(self.vregs[rn], index, elem_bits) > vectorElement(self.vregs[rm], index, elem_bits);
            setVectorElement(&result, index, elem_bits, if (higher) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorMinMaxElements(self: *Cpu, insn: u32, signed: bool, max: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        if (size == 3) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const lhs = vectorElement(self.vregs[rn], index, elem_bits);
            const rhs = vectorElement(self.vregs[rm], index, elem_bits);
            const value = if (signed) blk: {
                const lhs_signed = signedInt(lhs, @intCast(elem_bits));
                const rhs_signed = signedInt(rhs, @intCast(elem_bits));
                break :blk if ((lhs_signed > rhs_signed) == max) lhs else rhs;
            } else if ((lhs > rhs) == max) lhs else rhs;
            setVectorElement(&result, index, elem_bits, value);
        }
        self.vregs[rd] = result;
    }

    const VectorFloatCompareOp = enum {
        eq,
        ge,
        gt,
    };

    fn execVectorFloatCompare(self: *Cpu, insn: u32, op: VectorFloatCompareOp) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const elem_mask = maskForBits(elem_bits);
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const matched = if (is_double) blk: {
                const lhs_bits = self.fpFlush(f64, vectorElement(self.vregs[rn], index, 64));
                const rhs_bits = self.fpFlush(f64, vectorElement(self.vregs[rm], index, 64));
                if (float64IsNan(lhs_bits) or float64IsNan(rhs_bits)) break :blk false;
                const lhs: f64 = @bitCast(lhs_bits);
                const rhs: f64 = @bitCast(rhs_bits);
                break :blk switch (op) {
                    .eq => lhs == rhs,
                    .ge => lhs >= rhs,
                    .gt => lhs > rhs,
                };
            } else blk: {
                const lhs_bits: u32 = @truncate(self.fpFlush(f32, vectorElement(self.vregs[rn], index, 32)));
                const rhs_bits: u32 = @truncate(self.fpFlush(f32, vectorElement(self.vregs[rm], index, 32)));
                if (float32IsNan(lhs_bits) or float32IsNan(rhs_bits)) break :blk false;
                const lhs: f32 = @bitCast(lhs_bits);
                const rhs: f32 = @bitCast(rhs_bits);
                break :blk switch (op) {
                    .eq => lhs == rhs,
                    .ge => lhs >= rhs,
                    .gt => lhs > rhs,
                };
            };
            setVectorElement(&result, index, elem_bits, if (matched) elem_mask else 0);
        }
        self.vregs[rd] = result;
    }

    const VectorFloatBinaryOp = enum {
        add,
        sub,
        mul,
        div,
        /// FABD: |n - m| (FPAbs(FPSub), so a NaN result also loses its sign).
        abd,

        /// The operation with AArch64 NaN results (see processNaNs), under
        /// FPCR's rounding mode, FZ and DN (aarch64_fp.zig when any is set).
        inline fn apply(op: VectorFloatBinaryOp, comptime T: type, fpcr: u64, lhs: T, rhs: T) T {
            if (fp.special(fpcr)) return floatFromLane(T, op.applySpecial(T, fpcr, laneFromFloat(T, lhs), laneFromFloat(T, rhs)));
            if (std.math.isNan(lhs) or std.math.isNan(rhs)) {
                const nan = floatFromLane(T, processNaNs(T, &.{ laneFromFloat(T, lhs), laneFromFloat(T, rhs) }).?);
                return if (op == .abd) @abs(nan) else nan;
            }
            const value = switch (op) {
                .add => lhs + rhs,
                .sub => lhs - rhs,
                .mul => lhs * rhs,
                .div => lhs / rhs,
                .abd => @abs(lhs - rhs),
            };
            return armResult(T, value);
        }

        fn applySpecial(op: VectorFloatBinaryOp, comptime T: type, fpcr: u64, lhs: u64, rhs: u64) u64 {
            const env = fp.Env.fromFpcr(fpcr);
            return switch (op) {
                .add => fp.add(T, env, lhs, rhs),
                .sub => fp.sub(T, env, lhs, rhs),
                .mul => fp.mul(T, env, lhs, rhs, false),
                .div => fp.div(T, env, lhs, rhs),
                .abd => fp.sub(T, env, lhs, rhs) & ~signBit(@bitSizeOf(T)),
            };
        }
    };

    const VectorFloatUnaryOp = enum {
        abs,
        neg,
        sqrt,
    };

    fn execVectorFloatUnary(self: *Cpu, insn: u32, op: VectorFloatUnaryOp) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            if (is_double) {
                const raw = vectorElement(self.vregs[rn], index, 64);
                const value = switch (op) {
                    .abs => raw & 0x7fff_ffff_ffff_ffff,
                    .neg => raw ^ 0x8000_0000_0000_0000,
                    .sqrt => @as(u64, @bitCast(armSqrt(f64, self.fpcr, @bitCast(raw)))),
                };
                setVectorElement(&result, index, 64, value);
            } else {
                const raw: u32 = @truncate(vectorElement(self.vregs[rn], index, 32));
                const value = switch (op) {
                    .abs => raw & 0x7fff_ffff,
                    .neg => raw ^ 0x8000_0000,
                    .sqrt => @as(u32, @bitCast(armSqrt(f32, self.fpcr, @bitCast(raw)))),
                };
                setVectorElement(&result, index, 32, value);
            }
        }
        self.vregs[rd] = result;
    }

    fn execVectorIntConvertToFloat(self: *Cpu, insn: u32, unsigned: bool) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        if (fp.special(self.fpcr)) {
            var converted: u128 = 0;
            for (0..lanes) |index| {
                setVectorElement(&converted, index, elem_bits, self.intToFloatBits(is_double, laneInt(self.vregs[rn], index, elem_bits, !unsigned), 0));
            }
            self.vregs[rd] = converted;
            return;
        }
        var result: u128 = 0;
        for (0..lanes) |index| {
            if (is_double) {
                const src = vectorElement(self.vregs[rn], index, 64);
                const value: f64 = if (unsigned)
                    @floatFromInt(src)
                else
                    @floatFromInt(@as(i64, @bitCast(src)));
                setVectorElement(&result, index, 64, @as(u64, @bitCast(value)));
            } else {
                const src: u32 = @truncate(vectorElement(self.vregs[rn], index, 32));
                const value: f32 = if (unsigned)
                    @floatFromInt(src)
                else
                    @floatFromInt(@as(i32, @bitCast(src)));
                setVectorElement(&result, index, 32, @as(u32, @bitCast(value)));
            }
        }
        self.vregs[rd] = result;
    }

    fn execVectorFloatBinary(self: *Cpu, insn: u32, op: VectorFloatBinaryOp) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and !q) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            if (is_double) {
                const lhs: f64 = @bitCast(vectorElement(self.vregs[rn], index, 64));
                const rhs: f64 = @bitCast(vectorElement(self.vregs[rm], index, 64));
                const value = op.apply(f64, self.fpcr, lhs, rhs);
                setVectorElement(&result, index, 64, @as(u64, @bitCast(value)));
            } else {
                const lhs: f32 = @bitCast(@as(u32, @truncate(vectorElement(self.vregs[rn], index, 32))));
                const rhs: f32 = @bitCast(@as(u32, @truncate(vectorElement(self.vregs[rm], index, 32))));
                const value = op.apply(f32, self.fpcr, lhs, rhs);
                setVectorElement(&result, index, 32, @as(u32, @bitCast(value)));
            }
        }
        self.vregs[rd] = result;
    }

    /// Scalar AdvSIMD three-same float op (e.g. FABD Sd/Dd); upper bits of Vd are zeroed.
    fn execScalarFloatBinary(self: *Cpu, insn: u32, op: VectorFloatBinaryOp) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if (((insn >> 22) & 1) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(op.apply(f64, self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(op.apply(f32, self.fpcr, lhs, rhs)));
        }
    }

    fn execScalarFloatMultiplyByElement(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and ((insn >> 21) & 1) != 0) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const elem_index: usize = if (is_double)
            @intCast((insn >> 11) & 1)
        else
            @intCast((((insn >> 11) & 1) << 1) | ((insn >> 21) & 1));
        const rhs_bits = vectorElement(self.vregs[rm], elem_index, elem_bits);
        if (is_double) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(rhs_bits);
            self.vregs[rd] = @as(u64, @bitCast(VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(rhs_bits)));
            self.vregs[rd] = @as(u32, @bitCast(VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs)));
        }
    }

    fn execVectorFloatMultiplyByElement(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const is_double = ((insn >> 22) & 1) != 0;
        if (is_double and (!q or ((insn >> 21) & 1) != 0)) return error.UnsupportedInstruction;
        const elem_bits: u7 = if (is_double) 64 else 32;
        const lanes = vectorLaneCount(q, elem_bits);
        const elem_index: usize = if (is_double)
            @intCast((insn >> 11) & 1)
        else
            @intCast((((insn >> 11) & 1) << 1) | ((insn >> 21) & 1));
        const rhs_bits = vectorElement(self.vregs[rm], elem_index, elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            if (is_double) {
                const lhs: f64 = @bitCast(vectorElement(self.vregs[rn], index, 64));
                const rhs: f64 = @bitCast(rhs_bits);
                setVectorElement(&result, index, 64, @as(u64, @bitCast(VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs))));
            } else {
                const lhs: f32 = @bitCast(@as(u32, @truncate(vectorElement(self.vregs[rn], index, 32))));
                const rhs: f32 = @bitCast(@as(u32, @truncate(rhs_bits)));
                setVectorElement(&result, index, 32, @as(u32, @bitCast(VectorFloatBinaryOp.mul.apply(@TypeOf(lhs), self.fpcr, lhs, rhs))));
            }
        }
        self.vregs[rd] = result;
    }

    fn execVectorUnsignedMaxPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        const half = lanes / 2;
        var result: u128 = 0;
        for (0..half) |index| {
            const a = @max(vectorElement(self.vregs[rn], index * 2, elem_bits), vectorElement(self.vregs[rn], index * 2 + 1, elem_bits));
            const b = @max(vectorElement(self.vregs[rm], index * 2, elem_bits), vectorElement(self.vregs[rm], index * 2 + 1, elem_bits));
            setVectorElement(&result, index, elem_bits, a);
            setVectorElement(&result, index + half, elem_bits, b);
        }
        self.vregs[rd] = result;
    }

    fn execVectorUnsignedMinPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const lanes = vectorLaneCount(q, elem_bits);
        const half = lanes / 2;
        var result: u128 = 0;
        for (0..half) |index| {
            const a = @min(vectorElement(self.vregs[rn], index * 2, elem_bits), vectorElement(self.vregs[rn], index * 2 + 1, elem_bits));
            const b = @min(vectorElement(self.vregs[rm], index * 2, elem_bits), vectorElement(self.vregs[rm], index * 2 + 1, elem_bits));
            setVectorElement(&result, index, elem_bits, a);
            setVectorElement(&result, index + half, elem_bits, b);
        }
        self.vregs[rd] = result;
    }

    fn execVectorBit(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.ternary(.bit, 8, self.vregs[rd], self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const active = vectorActiveMask(q);
        const mask = self.vregs[rm] & active;
        self.vregs[rd] = ((self.vregs[rd] & active & ~mask) | (self.vregs[rn] & active & mask)) & active;
    }

    fn execVectorBsl(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.ternary(.bsl, 8, self.vregs[rd], self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const active = vectorActiveMask(q);
        const mask = self.vregs[rd] & active;
        self.vregs[rd] = ((self.vregs[rn] & active & mask) | (self.vregs[rm] & active & ~mask)) & active;
    }

    fn execVectorBif(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        if (simd_bypass.ternary(.bif, 8, self.vregs[rd], self.vregs[rn], self.vregs[rm], q)) |result| {
            self.vregs[rd] = result;
            return;
        }
        const active = vectorActiveMask(q);
        const mask = self.vregs[rm] & active;
        self.vregs[rd] = ((self.vregs[rd] & active & mask) | (self.vregs[rn] & active & ~mask)) & active;
    }

    fn execVectorBicImmediate(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        var result = self.vregs[rd];
        result &= vectorActiveMask(q);
        const lanes: usize = if (q) 8 else 4;
        for (0..lanes) |index| {
            const shift: u7 = @intCast(index * 16);
            const lane: u16 = @truncate((result >> shift) & 0xffff);
            result &= ~(@as(u128, 0xffff) << shift);
            result |= @as(u128, lane & ~@as(u16, 0x0f00)) << shift;
        }
        self.vregs[rd] = result;
    }

    fn execVectorLoadStoreUnsigned(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const bytes = decodeVectorLoadStoreBytes(size, opc) orelse return error.UnsupportedInstruction;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm12 = (insn >> 10) & 0xfff;
        const scale: u6 = @intCast(std.math.log2_int(u8, bytes));
        const addr = (try self.addressBase(rn)) +% (@as(u64, imm12) << scale);
        try self.vectorLoadStoreSized(mem, rt, addr, bytes, vectorLoadStoreIsLoad(size, opc));
    }

    fn execVectorLoadStoreUnscaled(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const bytes = decodeVectorLoadStoreBytes(size, opc) orelse return error.UnsupportedInstruction;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const offset = signExtend((insn >> 12) & 0x1ff, 9);
        const mode = (insn >> 10) & 0x3;
        if (mode == 2) return error.UnsupportedInstruction;
        const base = (try self.addressBase(rn));
        const addr = if (mode == 1) base else base +% offset;
        try self.vectorLoadStoreSized(mem, rt, addr, bytes, vectorLoadStoreIsLoad(size, opc));
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% offset);
    }

    fn execVectorLoadStoreRegisterOffset(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const bytes = decodeVectorLoadStoreBytes(size, opc) orelse return error.UnsupportedInstruction;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const option: u3 = @intCast((insn >> 13) & 0x7);
        const scaled = ((insn >> 12) & 1) != 0;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const scale: u3 = @intCast(std.math.log2_int(u8, bytes));
        const offset = extendRegOffset(self.readReg(rm, 64), option, if (scaled) scale else 0) orelse return error.UnsupportedInstruction;
        const addr = (try self.addressBase(rn)) +% offset;
        try self.vectorLoadStoreSized(mem, rt, addr, bytes, vectorLoadStoreIsLoad(size, opc));
    }

    fn execVectorLoadStorePair(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const opc = (insn >> 30) & 0x3;
        if (opc > 2) return error.UnsupportedInstruction;
        const width_bytes: u8 = switch (opc) {
            0 => 4,
            1 => 8,
            2 => 16,
            else => unreachable,
        };
        const scale: u6 = switch (opc) {
            0 => 2,
            1 => 3,
            2 => 4,
            else => unreachable,
        };
        const is_load = ((insn >> 22) & 1) != 0;
        const mode = (insn >> 23) & 0x3;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt2: u5 = @intCast((insn >> 10) & 0x1f);
        const imm = signExtend((insn >> 15) & 0x7f, 7) << scale;
        const base = (try self.addressBase(rn));
        const addr = if (mode == 1) base else base +% imm;
        if (width_bytes == 16) {
            if (is_load) {
                if (try self.loadVectorPair128(mem, addr)) |pair| {
                    self.vregs[rt] = pair[0];
                    self.vregs[rt2] = pair[1];
                } else {
                    self.vregs[rt] = try self.loadVector128(mem, addr);
                    self.vregs[rt2] = try self.loadVector128(mem, addr +% 16);
                }
            } else if (!try self.storeVectorPair128(mem, addr, self.vregs[rt], self.vregs[rt2])) {
                try self.storeVector128(mem, addr, self.vregs[rt]);
                try self.storeVector128(mem, addr +% 16, self.vregs[rt2]);
            }
        } else {
            try self.vectorLoadStoreSized(mem, rt, addr, width_bytes, is_load);
            try self.vectorLoadStoreSized(mem, rt2, addr +% @as(u64, width_bytes), width_bytes, is_load);
        }
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% imm);
    }

    fn vectorLoadStore(self: *Cpu, mem: *memory.MachineMemory, rt: u5, addr: u64, is_load: bool) !void {
        if (is_load) {
            self.vregs[rt] = try self.loadVector128(mem, addr);
        } else {
            try self.storeVector128(mem, addr, self.vregs[rt]);
        }
    }

    fn vectorLoadStore64(self: *Cpu, mem: *memory.MachineMemory, rt: u5, addr: u64, is_load: bool) !void {
        if (is_load) {
            self.vregs[rt] = try self.load(mem, u64, addr, .read);
        } else {
            try self.store(mem, u64, addr, @truncate(self.vregs[rt]));
        }
    }

    fn vectorLoadStoreSized(self: *Cpu, mem: *memory.MachineMemory, rt: u5, addr: u64, bytes: u8, is_load: bool) !void {
        switch (bytes) {
            1 => if (is_load) {
                self.vregs[rt] = try self.load(mem, u8, addr, .read);
            } else {
                try self.store(mem, u8, addr, @truncate(self.vregs[rt]));
            },
            2 => if (is_load) {
                self.vregs[rt] = try self.load(mem, u16, addr, .read);
            } else {
                try self.store(mem, u16, addr, @truncate(self.vregs[rt]));
            },
            4 => if (is_load) {
                self.vregs[rt] = try self.load(mem, u32, addr, .read);
            } else {
                try self.store(mem, u32, addr, @truncate(self.vregs[rt]));
            },
            8 => try self.vectorLoadStore64(mem, rt, addr, is_load),
            16 => try self.vectorLoadStore(mem, rt, addr, is_load),
            else => return error.UnsupportedInstruction,
        }
    }

    fn loadVector128(self: *Cpu, mem: *memory.MachineMemory, addr: u64) !u128 {
        if (!accessCrossesMinPage(addr, 16)) {
            const vtag = self.pageCacheTag(addr);
            if (self.readFastCacheEntry(vtag)) |entry| {
                const paddr = entry.paddr_base + (addr & min_page_mask);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .read);
                    mem.countPhysicalAccess(paddr + 8, .read);
                }
                const offset: usize = @intCast(addr & min_page_mask);
                return readVector128(entry.page_ptr[offset..][0..16]);
            }
            const entry = self.readCacheEntry(addr);
            if (entry.tag == vtag) {
                self.rememberReadFastEntry(entry.*);
                const paddr = entry.paddr_base + (addr & min_page_mask);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .read);
                    mem.countPhysicalAccess(paddr + 8, .read);
                }
                const offset: usize = @intCast(addr & min_page_mask);
                return readVector128(entry.page_ptr[offset..][0..16]);
            }

            const paddr = self.translateAddress(mem, addr, .read) catch |err| {
                self.debug_fault_addr = addr;
                self.debug_fault_access = .read;
                return err;
            };
            if (mem.physicalPagePtr(paddr)) |page_ptr| {
                const new_entry: PageCacheEntry = .{
                    .tag = self.pageCacheTag(addr),
                    .paddr_base = paddr & ~min_page_mask,
                    .page_ptr = page_ptr,
                    .epoch = self.cache_epoch,
                };
                self.readCacheEntry(addr).* = new_entry;
                self.rememberReadFastEntry(new_entry);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .read);
                    mem.countPhysicalAccess(paddr + 8, .read);
                }
                const offset: usize = @intCast(paddr & min_page_mask);
                return readVector128(page_ptr[offset..][0..16]);
            }
        }
        const lo = try self.load(mem, u64, addr, .read);
        const hi = try self.load(mem, u64, addr +% 8, .read);
        return @as(u128, lo) | (@as(u128, hi) << 64);
    }

    fn loadVectorPair128(self: *Cpu, mem: *memory.MachineMemory, addr: u64) !?[2]u128 {
        if (accessCrossesMinPage(addr, 32)) return null;

        const vtag = self.pageCacheTag(addr);
        if (self.readFastCacheEntry(vtag)) |entry| {
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .read);
                mem.countPhysicalAccess(paddr + 8, .read);
                mem.countPhysicalAccess(paddr + 16, .read);
                mem.countPhysicalAccess(paddr + 24, .read);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            return .{
                readVector128(entry.page_ptr[offset..][0..16]),
                readVector128(entry.page_ptr[offset + 16 ..][0..16]),
            };
        }
        const entry = self.readCacheEntry(addr);
        if (entry.tag == vtag) {
            self.rememberReadFastEntry(entry.*);
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .read);
                mem.countPhysicalAccess(paddr + 8, .read);
                mem.countPhysicalAccess(paddr + 16, .read);
                mem.countPhysicalAccess(paddr + 24, .read);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            return .{
                readVector128(entry.page_ptr[offset..][0..16]),
                readVector128(entry.page_ptr[offset + 16 ..][0..16]),
            };
        }

        const paddr = self.translateAddress(mem, addr, .read) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .read;
            return err;
        };
        const page_ptr = mem.physicalPagePtr(paddr) orelse return null;
        const new_entry: PageCacheEntry = .{
            .tag = self.pageCacheTag(addr),
            .paddr_base = paddr & ~min_page_mask,
            .page_ptr = page_ptr,
            .epoch = self.cache_epoch,
        };
        self.readCacheEntry(addr).* = new_entry;
        self.rememberReadFastEntry(new_entry);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            @branchHint(.unlikely);
            mem.countPhysicalAccess(paddr, .read);
            mem.countPhysicalAccess(paddr + 8, .read);
            mem.countPhysicalAccess(paddr + 16, .read);
            mem.countPhysicalAccess(paddr + 24, .read);
        }
        const offset: usize = @intCast(paddr & min_page_mask);
        return .{
            readVector128(page_ptr[offset..][0..16]),
            readVector128(page_ptr[offset + 16 ..][0..16]),
        };
    }

    fn storeVector128(self: *Cpu, mem: *memory.MachineMemory, addr: u64, value: u128) !void {
        if (!accessCrossesMinPage(addr, 16)) {
            const vtag = self.pageCacheTag(addr);
            if (self.writeFastCacheEntry(vtag)) |entry| {
                const paddr = entry.paddr_base + (addr & min_page_mask);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .write);
                    mem.countPhysicalAccess(paddr + 8, .write);
                }
                const offset: usize = @intCast(addr & min_page_mask);
                writeVector128(entry.page_ptr[offset..][0..16], value);
                self.invalidateDecodedForStore(paddr);
                self.recordWatchedStore(u64, addr, paddr, @truncate(value));
                self.recordWatchedStore(u64, addr +% 8, paddr +% 8, @truncate(value >> 64));
                return;
            }
            const entry = self.writeCacheEntry(addr);
            if (entry.tag == vtag) {
                self.rememberWriteFastEntry(entry.*);
                const paddr = entry.paddr_base + (addr & min_page_mask);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .write);
                    mem.countPhysicalAccess(paddr + 8, .write);
                }
                const offset: usize = @intCast(addr & min_page_mask);
                writeVector128(entry.page_ptr[offset..][0..16], value);
                self.invalidateDecodedForStore(paddr);
                self.recordWatchedStore(u64, addr, paddr, @truncate(value));
                self.recordWatchedStore(u64, addr +% 8, paddr +% 8, @truncate(value >> 64));
                return;
            }

            const paddr = self.translateAddress(mem, addr, .write) catch |err| {
                self.debug_fault_addr = addr;
                self.debug_fault_access = .write;
                return err;
            };
            if (mem.physicalPagePtr(paddr)) |page_ptr| {
                const new_entry: PageCacheEntry = .{
                    .tag = self.pageCacheTag(addr),
                    .paddr_base = paddr & ~min_page_mask,
                    .page_ptr = page_ptr,
                    .epoch = self.cache_epoch,
                };
                self.writeCacheEntry(addr).* = new_entry;
                self.rememberWriteFastEntry(new_entry);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .write);
                    mem.countPhysicalAccess(paddr + 8, .write);
                }
                const offset: usize = @intCast(paddr & min_page_mask);
                writeVector128(page_ptr[offset..][0..16], value);
                self.invalidateDecodedForStore(paddr);
                self.recordWatchedStore(u64, addr, paddr, @truncate(value));
                self.recordWatchedStore(u64, addr +% 8, paddr +% 8, @truncate(value >> 64));
                return;
            }
        }
        try self.store(mem, u64, addr, @truncate(value));
        try self.store(mem, u64, addr +% 8, @truncate(value >> 64));
    }

    fn storeVectorPair128(self: *Cpu, mem: *memory.MachineMemory, addr: u64, first: u128, second: u128) !bool {
        if (accessCrossesMinPage(addr, 32)) return false;

        const vtag = self.pageCacheTag(addr);
        if (self.writeFastCacheEntry(vtag)) |entry| {
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .write);
                mem.countPhysicalAccess(paddr + 8, .write);
                mem.countPhysicalAccess(paddr + 16, .write);
                mem.countPhysicalAccess(paddr + 24, .write);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            writeVector128(entry.page_ptr[offset..][0..16], first);
            writeVector128(entry.page_ptr[offset + 16 ..][0..16], second);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedVectorPairStore(addr, paddr, first, second);
            return true;
        }
        const entry = self.writeCacheEntry(addr);
        if (entry.tag == vtag) {
            self.rememberWriteFastEntry(entry.*);
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .write);
                mem.countPhysicalAccess(paddr + 8, .write);
                mem.countPhysicalAccess(paddr + 16, .write);
                mem.countPhysicalAccess(paddr + 24, .write);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            writeVector128(entry.page_ptr[offset..][0..16], first);
            writeVector128(entry.page_ptr[offset + 16 ..][0..16], second);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedVectorPairStore(addr, paddr, first, second);
            return true;
        }

        const paddr = self.translateAddress(mem, addr, .write) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .write;
            return err;
        };
        const page_ptr = mem.physicalPagePtr(paddr) orelse return false;
        const new_entry: PageCacheEntry = .{
            .tag = self.pageCacheTag(addr),
            .paddr_base = paddr & ~min_page_mask,
            .page_ptr = page_ptr,
            .epoch = self.cache_epoch,
        };
        self.writeCacheEntry(addr).* = new_entry;
        self.rememberWriteFastEntry(new_entry);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            @branchHint(.unlikely);
            mem.countPhysicalAccess(paddr, .write);
            mem.countPhysicalAccess(paddr + 8, .write);
            mem.countPhysicalAccess(paddr + 16, .write);
            mem.countPhysicalAccess(paddr + 24, .write);
        }
        const offset: usize = @intCast(paddr & min_page_mask);
        writeVector128(page_ptr[offset..][0..16], first);
        writeVector128(page_ptr[offset + 16 ..][0..16], second);
        self.invalidateDecodedForStore(paddr);
        self.recordWatchedVectorPairStore(addr, paddr, first, second);
        return true;
    }

    inline fn recordWatchedVectorPairStore(self: *Cpu, addr: u64, paddr: u64, first: u128, second: u128) void {
        self.recordWatchedStore(u64, addr, paddr, @truncate(first));
        self.recordWatchedStore(u64, addr +% 8, paddr +% 8, @truncate(first >> 64));
        self.recordWatchedStore(u64, addr +% 16, paddr +% 16, @truncate(second));
        self.recordWatchedStore(u64, addr +% 24, paddr +% 24, @truncate(second >> 64));
    }

    inline fn readVector128(bytes: *const [16]u8) u128 {
        const V = @Vector(16, u8);
        const vector: V = bytes.*;
        return @bitCast(vector);
    }

    inline fn writeVector128(bytes: *[16]u8, value: u128) void {
        const V = @Vector(16, u8);
        const vector: V = @bitCast(value);
        bytes.* = vector;
    }

    /// HVC/SMC, handled as PSCI firmware calls. Both are UNDEFINED at EL0.
    fn handlePsciCall(self: *Cpu) !void {
        if (self.current_el == 0) return error.UnsupportedInstruction;
        const function_id: u32 = @truncate(self.regs[0]);
        if (self.smpShared()) |shared| return self.smpPsciCall(shared, function_id);
        switch (function_id) {
            0x8400_0000 => self.regs[0] = 0x0001_0000,
            0x8400_000a => self.regs[0] = 0,
            0x8400_0002, 0x8400_0008, 0x8400_0009 => {
                self.regs[0] = 0;
                self.power_down = true;
            },
            else => self.regs[0] = @bitCast(@as(i64, -1)),
        }
    }

    inline fn execMrs(self: *Cpu, rt: u5, sysreg: u16) !void {
        if (self.current_el == 0) try self.checkEl0SysregAccess(sysreg, false);
        self.recordDebugSysreg(sysreg);
        self.writeReg(rt, 64, self.readSysReg(sysreg));
    }

    inline fn execMsr(self: *Cpu, rt: u5, sysreg: u16) !void {
        if (self.current_el == 0) try self.checkEl0SysregAccess(sysreg, true);
        self.recordDebugSysreg(sysreg);
        self.writeSysReg(sysreg, self.readReg(rt, 64));
    }

    /// The registers EL0 may access, with Linux's EL0 controls: NZCV, FPCR,
    /// FPSR and TPIDR_EL0 always; DAIF with SCTLR_EL1.UMA; CTR_EL0 with UCT;
    /// the virtual counter and its frequency (CNTKCTL_EL1.EL0VCTEN, which
    /// Linux sets and tinyarm does not model) but not the physical counter or
    /// the timers. A disabled control traps to EL1 (EC 0x18); every other
    /// register is UNDEFINED at EL0. Reading the ID registers is UNDEFINED
    /// too, and the kernel emulates it.
    fn checkEl0SysregAccess(self: *const Cpu, sysreg: u16, write: bool) !void {
        switch (sysreg) {
            sys_nzcv, sys_dit, sys_fpcr, sys_fpsr, sys_tpidr_el0 => return,
            sys_tpidrro_el0, sys_dczid_el0, sys_cntfrq_el0, sys_cntvct_el0 => if (!write) return,
            sys_daif => return if ((self.sctlr_el1 & sctlr_uma) != 0) {} else error.SystemAccessTrap,
            sys_ctr_el0 => if (!write) return if ((self.sctlr_el1 & sctlr_uct) != 0) {} else error.SystemAccessTrap,
            sys_cntpct_el0 => if (!write) return error.SystemAccessTrap,
            sys_cntp_tval_el0, sys_cntp_ctl_el0, sys_cntp_cval_el0, sys_cntv_tval_el0, sys_cntv_ctl_el0, sys_cntv_cval_el0 => return error.SystemAccessTrap,
            else => {},
        }
        return error.UnsupportedInstruction;
    }

    /// SYS/SYSL and MSR (immediate) at EL0: cache maintenance by VA to the
    /// point of coherency/unification/persistence with SCTLR_EL1.UCI, DC ZVA
    /// with DZE, MSR DAIFSet/DAIFClr with UMA (trapping to EL1 when the control
    /// is clear), MSR DIT / CFINV / AXFLAG / XAFLAG always. Hints and barriers
    /// execute. Everything else is UNDEFINED.
    fn checkEl0SystemInstruction(self: *const Cpu, insn: u32) !void {
        const l = (insn >> 21) & 1;
        const op0 = (insn >> 19) & 0x3;
        const op1 = (insn >> 16) & 0x7;
        const crn = (insn >> 12) & 0xf;
        const crm = (insn >> 8) & 0xf;
        const op2 = (insn >> 5) & 0x7;
        if (l == 0 and op0 == 0) {
            if (crn != 4) return; // hints, barriers, CLREX, SB
            if (op1 == 0 and crm == 0 and (op2 == 0 or op2 == 1 or op2 == 2)) return; // CFINV, XAFLAG, AXFLAG
            if (op1 == 3 and op2 == 2) return; // MSR DIT, #imm
            if (op1 == 3 and (op2 == 6 or op2 == 7)) {
                return if ((self.sctlr_el1 & sctlr_uma) != 0) {} else error.SystemAccessTrap;
            }
            return error.UnsupportedInstruction;
        }
        if (l == 0 and op0 == 1 and op1 == 3 and crn == 7 and op2 == 1) {
            switch (crm) {
                4 => return if ((self.sctlr_el1 & sctlr_dze) != 0) {} else error.SystemAccessTrap, // DC ZVA
                5, 10, 11, 12, 13, 14 => return if ((self.sctlr_el1 & sctlr_uci) != 0) {} else error.SystemAccessTrap, // IC IVAU, DC CVAC/CVAU/CVAP/CVADP/CIVAC
                else => {},
            }
        }
        return error.UnsupportedInstruction;
    }

    /// ESR_ELx.ISS of a trapped MSR/MRS/SYS (EC 0x18): Op0, Op2, Op1, CRn,
    /// Rt, CRm and the direction (1: read).
    fn sysTrapIss(insn: u32) u64 {
        const op0: u64 = (insn >> 19) & 0x3;
        const op1: u64 = (insn >> 16) & 0x7;
        const crn: u64 = (insn >> 12) & 0xf;
        const crm: u64 = (insn >> 8) & 0xf;
        const op2: u64 = (insn >> 5) & 0x7;
        const rt: u64 = insn & 0x1f;
        const read: u64 = (insn >> 21) & 1;
        return (op0 << 20) | (op2 << 17) | (op1 << 14) | (crn << 10) | (rt << 5) | (crm << 1) | read;
    }

    /// ERET: UNDEFINED at EL0.
    fn execEret(self: *Cpu, mem: *memory.MachineMemory) !void {
        if (self.current_el == 0) return error.UnsupportedInstruction;
        self.pc = self.branchTarget(self.elr_el1);
        self.nzcv = @truncate(self.spsr_el1 & (flag_n | flag_z | flag_c | flag_v));
        self.dit = (self.spsr_el1 & pstate_dit_bit) != 0;
        self.noteIrqUnmask(self.spsr_el1 & 0x3c0);
        self.daif = self.spsr_el1 & 0x3c0;
        self.setCurrentEl(switch (self.spsr_el1 & 0xf) {
            0 => 0,
            else => 1,
        });
        if (cpu_profile_options.runtime_debug_trace_enabled and self.debug_trace_execve and self.current_el == 0 and self.debug_trace_pending_execve > 0) {
            self.debug_trace_pending_execve -= 1;
            if (self.debugUserEntryLooksPlausible(mem)) {
                self.debug_trace_pending_execve = 0;
                self.debugTraceUserEntry(mem);
            }
        }
        if (cpu_profile_options.runtime_debug_trace_enabled and self.current_el == 0 and self.debug_trace_pending_syscall) {
            self.debugTraceSyscallReturn();
        }
    }

    fn readSysReg(self: *Cpu, sysreg: u16) u64 {
        return switch (sysreg) {
            sys_midr_el1 => 0x410f_d034,
            // Multi-core: bit 31 (RES1) and the core's affinity in one cluster.
            sys_mpidr_el1 => if (self.smpShared() != null) 0x8000_0000 | gicv3.affinity(self.cpu_index) else 0,
            // GIC (bits 27:24) = 1 on multi-core machines: the GICv3 system
            // register interface. DIT (bits 51:48) = 1 (FEAT_DIT).
            sys_id_aa64pfr0_el1 => if (self.smpShared() != null) 0x0001_0000_0100_0011 else 0x0001_0000_0000_0011,
            sys_id_aa64pfr1_el1 => 0,
            sys_id_aa64dfr0_el1 => 0x0000_0000_0000_0006,
            // AES = 2 (AES + 64-bit PMULL), SHA1 = 1, SHA2 = 2 (SHA256 + SHA512),
            // CRC32 = 1, Atomic = 2 (FEAT_LSE), RDM = 1 (FEAT_RDM), SHA3 = 1,
            // DP = 1 (FEAT_DotProd), TS = 2 (FEAT_FlagM + FEAT_FlagM2).
            sys_id_aa64isar0_el1 => 0x0020_1001_1021_2120,
            // DPB = 2 (FEAT_DPB + FEAT_DPB2), JSCVT = 1, FCMA = 1 (FEAT_FCMA),
            // LRCPC = 2 (FEAT_LRCPC + FEAT_LRCPC2), FRINTTS = 1, SB = 1.
            sys_id_aa64isar1_el1 => 0x0000_0011_0021_1002,
            sys_id_aa64isar2_el1 => 0,
            sys_id_aa64mmfr0_el1 => 0x0000_0000_0000_0005,
            sys_id_aa64mmfr1_el1 => 0,
            // AT (bits 35:32) = 1 (FEAT_LSE2, unaligned single-copy atomics).
            sys_id_aa64mmfr2_el1 => 0x0000_0001_0000_0000,
            sys_currentel => @as(u64, self.current_el) << 2,
            sys_spsr_el1 => self.spsr_el1,
            sys_elr_el1 => self.elr_el1,
            sys_sp_el0 => self.sp_el0,
            sys_sctlr_el1 => self.sctlr_el1,
            sys_ttbr0_el1 => self.ttbr0_el1,
            sys_ttbr1_el1 => self.ttbr1_el1,
            sys_tcr_el1 => self.tcr_el1,
            sys_esr_el1 => self.esr_el1,
            sys_far_el1 => self.far_el1,
            sys_par_el1 => self.par_el1,
            sys_mair_el1 => self.mair_el1,
            sys_vbar_el1 => self.vbar_el1,
            sys_contextidr_el1 => self.contextidr_el1,
            sys_tpidr_el1 => self.tpidr_el1,
            sys_cpacr_el1 => self.cpacr_el1,
            sys_csselr_el1 => self.csselr_el1,
            sys_ctr_el0 => 0x8444_c004,
            sys_dczid_el0 => 4,
            sys_nzcv => self.nzcv,
            sys_daif => self.daif,
            sys_dit => if (self.dit) pstate_dit_bit else 0,
            sys_icc_pmr_el1 => self.icc_pmr_el1,
            sys_icc_iar1_el1 => if (self.smpShared()) |shared| blk: {
                const intid = shared.gic.acknowledge(self.cpu_index, self.icc_pmr_el1);
                const stats = &shared.per_cpu[self.cpu_index].stats;
                stats.acks += 1;
                stats.last_ack = intid;
                if (intid == gicv3.spurious) stats.spurious_acks += 1;
                break :blk intid;
            } else 0,
            sys_icc_hppir1_el1 => if (self.smpShared()) |shared| shared.gic.highestPendingId(self.cpu_index) else 0,
            sys_icc_rpr_el1 => if (self.smpShared()) |shared| shared.gic.runningPriority(self.cpu_index) else 0,
            sys_icc_ctlr_el1 => if (self.smpShared()) |shared| shared.gic.readCpuRegister(self.cpu_index, .ctlr) else 0,
            sys_icc_igrpen1_el1 => if (self.smpShared()) |shared| shared.gic.readCpuRegister(self.cpu_index, .igrpen1) else 0,
            sys_icc_bpr1_el1 => if (self.smpShared()) |shared| shared.gic.readCpuRegister(self.cpu_index, .bpr1) else 0,
            // SRE, DFB, DIB: system registers only.
            sys_icc_sre_el1 => if (self.smpShared() != null) 0x7 else 0,
            sys_fpcr => self.fpcr,
            sys_fpsr => self.fpsr,
            sys_tpidr_el0 => self.tpidr_el0,
            sys_tpidrro_el0 => self.tpidrro_el0,
            sys_cntfrq_el0 => boot.arch_timer_freq,
            sys_cntpct_el0 => self.genericTimerCounter(),
            sys_cntvct_el0 => self.genericTimerCounter(),
            sys_cntp_tval_el0 => self.cntp_tval_el0,
            sys_cntp_ctl_el0 => self.timerCtlValue(self.cntp_ctl_el0, self.cntp_cval_el0),
            sys_cntp_cval_el0 => self.cntp_cval_el0,
            sys_cntv_tval_el0 => self.cntv_tval_el0,
            sys_cntv_ctl_el0 => self.timerCtlValue(self.cntv_ctl_el0, self.cntv_cval_el0),
            sys_cntv_cval_el0 => self.cntv_cval_el0,
            else => 0,
        };
    }

    fn writeSysReg(self: *Cpu, sysreg: u16, value: u64) void {
        switch (sysreg) {
            sys_spsr_el1 => self.spsr_el1 = value,
            sys_elr_el1 => self.elr_el1 = value,
            sys_sp_el0 => self.sp_el0 = value,
            sys_sctlr_el1 => {
                if (self.sctlr_el1 != value) self.flushTlb();
                self.sctlr_el1 = value;
            },
            sys_ttbr0_el1 => {
                if (self.ttbr0_el1 != value) self.flushTlb();
                self.ttbr0_el1 = value;
                self.smpPublishAsid();
            },
            sys_ttbr1_el1 => {
                if (self.ttbr1_el1 != value) self.flushTlb();
                self.ttbr1_el1 = value;
                self.smpPublishAsid();
            },
            sys_tcr_el1 => {
                if (self.tcr_el1 != value) self.flushTlb();
                self.tcr_el1 = value;
                self.smpPublishAsid();
            },
            sys_esr_el1 => self.esr_el1 = value,
            sys_far_el1 => self.far_el1 = value,
            sys_par_el1 => self.par_el1 = value,
            sys_mair_el1 => self.mair_el1 = value,
            sys_vbar_el1 => self.vbar_el1 = value,
            sys_contextidr_el1 => self.contextidr_el1 = value,
            sys_tpidr_el1 => self.tpidr_el1 = value,
            sys_cpacr_el1 => self.cpacr_el1 = value,
            sys_csselr_el1 => self.csselr_el1 = value,
            sys_nzcv => self.nzcv = @truncate(value & (flag_n | flag_z | flag_c | flag_v)),
            sys_daif => {
                self.noteIrqUnmask(value & 0x3c0);
                self.daif = value & 0x3c0;
            },
            sys_dit => self.dit = (value & pstate_dit_bit) != 0,
            sys_icc_pmr_el1 => self.icc_pmr_el1 = value & 0xff,
            // Without AArch32, FP16 or FP exception traps only AHP, DN, FZ
            // and RMode of FPCR, and QC and the cumulative flags of FPSR,
            // exist; the other bits are RES0 (or RAZ/WI).
            sys_fpcr => self.fpcr = value & fpcr_writable,
            sys_fpsr => self.fpsr = value & fpsr_writable,
            sys_tpidr_el0 => self.tpidr_el0 = value,
            sys_tpidrro_el0 => self.tpidrro_el0 = value,
            sys_cntp_tval_el0 => {
                self.cntp_tval_el0 = @truncate(value);
                self.cntp_cval_el0 = self.genericTimerCounter() +% signExtend(value, 32);
            },
            sys_cntp_ctl_el0 => self.cntp_ctl_el0 = @truncate(value & 0x3),
            sys_cntp_cval_el0 => self.cntp_cval_el0 = value,
            sys_cntv_tval_el0 => {
                self.cntv_tval_el0 = @truncate(value);
                self.cntv_cval_el0 = self.genericTimerCounter() +% signExtend(value, 32);
            },
            sys_cntv_ctl_el0 => self.cntv_ctl_el0 = @truncate(value & 0x3),
            sys_cntv_cval_el0 => self.cntv_cval_el0 = value,
            sys_icc_eoir1_el1 => if (self.smpShared()) |shared| shared.gic.endOfInterrupt(self.cpu_index, value),
            sys_icc_dir_el1 => if (self.smpShared()) |shared| shared.gic.deactivate(self.cpu_index, value),
            sys_icc_sgi1r_el1 => if (self.smpShared()) |shared| shared.gic.sendSgi(self.cpu_index, value),
            sys_icc_ctlr_el1 => if (self.smpShared()) |shared| shared.gic.writeCpuRegister(self.cpu_index, .ctlr, value),
            sys_icc_igrpen1_el1 => if (self.smpShared()) |shared| shared.gic.writeCpuRegister(self.cpu_index, .igrpen1, value),
            sys_icc_bpr1_el1 => if (self.smpShared()) |shared| shared.gic.writeCpuRegister(self.cpu_index, .bpr1, value),
            else => {},
        }
    }

    fn timerCtlValue(self: *Cpu, ctl: u32, cval: u64) u64 {
        return @as(u64, ctl & 0x3) | if (self.timerDue(ctl, cval)) @as(u64, 1 << 2) else 0;
    }

    fn timerDue(self: *Cpu, ctl: u32, cval: u64) bool {
        return (ctl & 0x3) == 0x1 and self.genericTimerCounter() >= cval;
    }

    pub fn genericTimerCounter(self: *Cpu) u64 {
        if (!self.timer_started) return self.insn_counter;
        if (self.timer_io) |io| {
            // The awake clock is monotonic, so the counter never goes back.
            self.timer_last_ns = @max(self.timer_last_ns, std.Io.Timestamp.now(io, .awake).toNanoseconds());
        }
        const elapsed_ns_signed = self.timer_last_ns - self.timer_start_ns;
        if (elapsed_ns_signed <= 0) return self.insn_counter;

        const elapsed_ns: u128 = @intCast(elapsed_ns_signed);
        const elapsed_ticks = (elapsed_ns * boot.arch_timer_freq) / std.time.ns_per_s;
        const capped_elapsed: u64 = @intCast(@min(elapsed_ticks, std.math.maxInt(u64)));
        return self.timer_start_insn +| capped_elapsed;
    }

    inline fn fetchCodeWord(self: *Cpu, mem: *memory.MachineMemory, addr: u64) !u32 {
        if ((addr & 3) != 0) {
            // BR/BLR/RET/ERET to a misaligned address: PC alignment fault.
            @branchHint(.cold);
            self.debug_fault_addr = addr;
            return error.PcAlignmentFault;
        }
        const vtag = self.pageCacheTag(addr);
        const page_offset = addr & min_page_mask;
        if (self.code_cache_vtag == vtag) {
            @branchHint(.likely);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(self.code_cache_paddr_base + page_offset, .execute);
            }
            const offset: usize = @intCast(page_offset);
            return std.mem.readInt(u32, self.code_cache_page_ptr[offset..][0..@sizeOf(u32)], .little);
        }

        const entry = self.codeCacheEntry(addr);
        if (entry.tag == vtag) {
            self.code_cache_vtag = vtag;
            self.code_cache_paddr_base = entry.paddr_base;
            self.code_cache_page_ptr = entry.page_ptr;
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(entry.paddr_base + page_offset, .execute);
            }
            const offset: usize = @intCast(page_offset);
            return std.mem.readInt(u32, entry.page_ptr[offset..][0..@sizeOf(u32)], .little);
        }

        const paddr = self.translateAddress(mem, addr, .execute) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .execute;
            return err;
        };
        if (mem.physicalPagePtr(paddr)) |page_ptr| {
            entry.* = .{
                .tag = vtag,
                .paddr_base = paddr & ~min_page_mask,
                .page_ptr = page_ptr,
                .epoch = self.cache_epoch,
            };
            self.code_cache_vtag = vtag;
            self.code_cache_paddr_base = entry.paddr_base;
            self.code_cache_page_ptr = page_ptr;
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .execute);
            }
            const offset: usize = @intCast(page_offset);
            return std.mem.readInt(u32, page_ptr[offset..][0..@sizeOf(u32)], .little);
        }
        return mem.readInt(u32, paddr, .execute) catch |err| {
            self.debug_fault_addr = paddr;
            self.debug_fault_access = .execute;
            return err;
        };
    }

    inline fn codeCacheEntry(self: *Cpu, addr: u64) *PageCacheEntry {
        const index: usize = @intCast((addr >> page_shift) & (page_cache_size - 1));
        return &self.code_cache[index];
    }

    /// .full: any access, translating and filling the page caches as needed.
    /// .fast: page-cache hits only. Anything else fails with ThreadedSlowPath
    /// before changing guest state, so the instruction can be re-run on the
    /// .full path. Threaded handlers use .fast to keep calls (and the register
    /// spills they force) off their common path.
    const MemPath = enum { full, fast };

    inline fn loadVia(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, addr: u64) !u64 {
        if (path == .full) return self.load(mem, T, addr, .read);
        return self.readCachedInt(mem, T, addr) orelse error.ThreadedSlowPath;
    }

    inline fn storeVia(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, addr: u64, value: u64) !void {
        if (path == .full) return self.store(mem, T, addr, value);
        if (!self.writeCachedInt(mem, T, addr, @truncate(value))) return error.ThreadedSlowPath;
        self.recordWatchedStore(T, addr, 0, value);
    }

    inline fn load(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, access: memory.Access) !u64 {
        if (accessCrossesMinPage(addr, @sizeOf(T))) {
            @branchHint(.unlikely);
            return self.loadCrossPage(mem, T, addr, access);
        }
        if (access == .read) {
            if (self.readCachedInt(mem, T, addr)) |value| return value;
        }
        const paddr = self.translateAddress(mem, addr, access) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = access;
            return err;
        };
        if (access == .read) {
            if (mem.physicalPagePtr(paddr)) |page_ptr| {
                const entry: PageCacheEntry = .{
                    .tag = self.pageCacheTag(addr),
                    .paddr_base = paddr & ~min_page_mask,
                    .page_ptr = page_ptr,
                    .epoch = self.cache_epoch,
                };
                self.readCacheEntry(addr).* = entry;
                self.rememberReadFastEntry(entry);
                if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                    @branchHint(.unlikely);
                    mem.countPhysicalAccess(paddr, .read);
                }
                const offset: usize = @intCast(paddr & min_page_mask);
                return std.mem.readInt(T, page_ptr[offset..][0..@sizeOf(T)], .little);
            }
        }
        return mem.readInt(T, paddr, access) catch |err| {
            self.debug_fault_addr = paddr;
            self.debug_fault_access = access;
            return err;
        };
    }

    fn loadCrossPage(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, access: memory.Access) !u64 {
        var result: u64 = 0;
        var index: usize = 0;
        while (index < @sizeOf(T)) : (index += 1) {
            const vaddr = addr +% index;
            const paddr = self.translateAddress(mem, vaddr, access) catch |err| {
                self.debug_fault_addr = vaddr;
                self.debug_fault_access = access;
                return err;
            };
            const byte = mem.readInt(u8, paddr, access) catch |err| {
                self.debug_fault_addr = paddr;
                self.debug_fault_access = access;
                return err;
            };
            result |= @as(u64, byte) << @intCast(index * 8);
        }
        return result;
    }

    inline fn store(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, value: u64) !void {
        if (accessCrossesMinPage(addr, @sizeOf(T))) {
            @branchHint(.unlikely);
            return self.storeCrossPage(mem, T, addr, value);
        }
        if (self.writeCachedInt(mem, T, addr, @truncate(value))) {
            self.recordWatchedStore(T, addr, 0, value);
            return;
        }
        const paddr = self.translateAddress(mem, addr, .write) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .write;
            return err;
        };
        if (mem.physicalPagePtr(paddr)) |page_ptr| {
            const entry: PageCacheEntry = .{
                .tag = self.pageCacheTag(addr),
                .paddr_base = paddr & ~min_page_mask,
                .page_ptr = page_ptr,
                .epoch = self.cache_epoch,
            };
            self.writeCacheEntry(addr).* = entry;
            self.rememberWriteFastEntry(entry);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .write);
            }
            const offset: usize = @intCast(paddr & min_page_mask);
            std.mem.writeInt(T, page_ptr[offset..][0..@sizeOf(T)], @truncate(value), .little);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedStore(T, addr, paddr, value);
            return;
        }
        mem.writeInt(T, paddr, @truncate(value)) catch |err| {
            self.debug_fault_addr = paddr;
            self.debug_fault_access = .write;
            return err;
        };
        self.invalidateDecodedForStore(paddr);
        self.recordWatchedStore(T, addr, paddr, value);
    }

    fn storeCrossPage(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, value: u64) !void {
        var paddrs: [@sizeOf(T)]u64 = undefined;
        var index: usize = 0;
        while (index < @sizeOf(T)) : (index += 1) {
            const vaddr = addr +% index;
            paddrs[index] = self.translateAddress(mem, vaddr, .write) catch |err| {
                self.debug_fault_addr = vaddr;
                self.debug_fault_access = .write;
                return err;
            };
        }
        index = 0;
        while (index < @sizeOf(T)) : (index += 1) {
            const byte: u8 = @truncate(value >> @intCast(index * 8));
            mem.writeInt(u8, paddrs[index], byte) catch |err| {
                self.debug_fault_addr = paddrs[index];
                self.debug_fault_access = .write;
                return err;
            };
            self.invalidateDecodedForStore(paddrs[index]);
        }
        self.recordWatchedStore(T, addr, paddrs[0], value);
    }

    inline fn loadPairFast(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, addr: u64) !?[2]u64 {
        const stride = @sizeOf(T);
        if (accessCrossesMinPage(addr, stride * 2)) return null;

        const vtag = self.pageCacheTag(addr);
        if (self.readFastCacheEntry(vtag)) |entry| {
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .read);
                mem.countPhysicalAccess(paddr + stride, .read);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            return .{
                std.mem.readInt(T, entry.page_ptr[offset..][0..stride], .little),
                std.mem.readInt(T, entry.page_ptr[offset + stride ..][0..stride], .little),
            };
        }
        const entry = self.readCacheEntry(addr);
        if (entry.tag == vtag) {
            self.rememberReadFastEntry(entry.*);
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .read);
                mem.countPhysicalAccess(paddr + stride, .read);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            return .{
                std.mem.readInt(T, entry.page_ptr[offset..][0..stride], .little),
                std.mem.readInt(T, entry.page_ptr[offset + stride ..][0..stride], .little),
            };
        }

        if (path == .fast) return error.ThreadedSlowPath;
        const paddr = self.translateAddress(mem, addr, .read) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .read;
            return err;
        };
        const page_ptr = mem.physicalPagePtr(paddr) orelse return null;
        const new_entry: PageCacheEntry = .{
            .tag = self.pageCacheTag(addr),
            .paddr_base = paddr & ~min_page_mask,
            .page_ptr = page_ptr,
            .epoch = self.cache_epoch,
        };
        self.readCacheEntry(addr).* = new_entry;
        self.rememberReadFastEntry(new_entry);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            @branchHint(.unlikely);
            mem.countPhysicalAccess(paddr, .read);
            mem.countPhysicalAccess(paddr + stride, .read);
        }
        const offset: usize = @intCast(paddr & min_page_mask);
        return .{
            std.mem.readInt(T, page_ptr[offset..][0..stride], .little),
            std.mem.readInt(T, page_ptr[offset + stride ..][0..stride], .little),
        };
    }

    inline fn storePairFast(self: *Cpu, comptime path: MemPath, mem: *memory.MachineMemory, comptime T: type, addr: u64, a: u64, b: u64) !bool {
        const stride = @sizeOf(T);
        if (accessCrossesMinPage(addr, stride * 2)) return false;

        const vtag = self.pageCacheTag(addr);
        if (self.writeFastCacheEntry(vtag)) |entry| {
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .write);
                mem.countPhysicalAccess(paddr + stride, .write);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            std.mem.writeInt(T, entry.page_ptr[offset..][0..stride], @truncate(a), .little);
            std.mem.writeInt(T, entry.page_ptr[offset + stride ..][0..stride], @truncate(b), .little);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedStore(T, addr, paddr, a);
            self.recordWatchedStore(T, addr +% stride, paddr + stride, b);
            return true;
        }
        const entry = self.writeCacheEntry(addr);
        if (entry.tag == vtag) {
            self.rememberWriteFastEntry(entry.*);
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .write);
                mem.countPhysicalAccess(paddr + stride, .write);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            std.mem.writeInt(T, entry.page_ptr[offset..][0..stride], @truncate(a), .little);
            std.mem.writeInt(T, entry.page_ptr[offset + stride ..][0..stride], @truncate(b), .little);
            self.invalidateDecodedForStore(paddr);
            self.recordWatchedStore(T, addr, paddr, a);
            self.recordWatchedStore(T, addr +% stride, paddr + stride, b);
            return true;
        }

        if (path == .fast) return error.ThreadedSlowPath;
        const paddr = self.translateAddress(mem, addr, .write) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .write;
            return err;
        };
        const page_ptr = mem.physicalPagePtr(paddr) orelse return false;
        const new_entry: PageCacheEntry = .{
            .tag = self.pageCacheTag(addr),
            .paddr_base = paddr & ~min_page_mask,
            .page_ptr = page_ptr,
            .epoch = self.cache_epoch,
        };
        self.writeCacheEntry(addr).* = new_entry;
        self.rememberWriteFastEntry(new_entry);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            @branchHint(.unlikely);
            mem.countPhysicalAccess(paddr, .write);
            mem.countPhysicalAccess(paddr + stride, .write);
        }
        const offset: usize = @intCast(paddr & min_page_mask);
        std.mem.writeInt(T, page_ptr[offset..][0..stride], @truncate(a), .little);
        std.mem.writeInt(T, page_ptr[offset + stride ..][0..stride], @truncate(b), .little);
        self.invalidateDecodedForStore(paddr);
        self.recordWatchedStore(T, addr, paddr, a);
        self.recordWatchedStore(T, addr +% stride, paddr + stride, b);
        return true;
    }

    /// A page cache hit for an access of T at addr, or null (also for an
    /// access that crosses a page: see lastByte).
    inline fn readCachedInt(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64) ?u64 {
        // The fast slots are not indexed by page: they need the crossing check.
        if (if (accessCrossesMinPage(addr, @sizeOf(T))) null else self.readFastCacheEntry(self.pageCacheTag(addr))) |entry| {
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .read);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            return std.mem.readInt(T, entry.page_ptr[offset..][0..@sizeOf(T)], .little);
        }
        const entry = self.readCacheEntry(addr);
        if (entry.tag != self.pageCacheTag(lastByte(addr, @sizeOf(T)))) {
            @branchHint(.unlikely);
            return null;
        }
        self.rememberReadFastEntry(entry.*);
        const paddr = entry.paddr_base + (addr & min_page_mask);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            @branchHint(.unlikely);
            mem.countPhysicalAccess(paddr, .read);
        }
        const offset: usize = @intCast(addr & min_page_mask);
        return std.mem.readInt(T, entry.page_ptr[offset..][0..@sizeOf(T)], .little);
    }

    inline fn writeCachedInt(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, value: T) bool {
        if (if (accessCrossesMinPage(addr, @sizeOf(T))) null else self.writeFastCacheEntry(self.pageCacheTag(addr))) |entry| {
            const paddr = entry.paddr_base + (addr & min_page_mask);
            if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
                @branchHint(.unlikely);
                mem.countPhysicalAccess(paddr, .write);
            }
            const offset: usize = @intCast(addr & min_page_mask);
            std.mem.writeInt(T, entry.page_ptr[offset..][0..@sizeOf(T)], value, .little);
            self.invalidateDecodedForStore(paddr);
            return true;
        }
        const entry = self.writeCacheEntry(addr);
        if (entry.tag != self.pageCacheTag(lastByte(addr, @sizeOf(T)))) {
            @branchHint(.unlikely);
            return false;
        }
        self.rememberWriteFastEntry(entry.*);
        const paddr = entry.paddr_base + (addr & min_page_mask);
        if (cpu_profile_options.runtime_profile_enabled and mem.profile != null) {
            @branchHint(.unlikely);
            mem.countPhysicalAccess(paddr, .write);
        }
        const offset: usize = @intCast(addr & min_page_mask);
        std.mem.writeInt(T, entry.page_ptr[offset..][0..@sizeOf(T)], value, .little);
        self.invalidateDecodedForStore(paddr);
        return true;
    }

    inline fn readCacheEntry(self: *Cpu, addr: u64) *PageCacheEntry {
        const index: usize = @intCast((addr >> page_shift) & (page_cache_size - 1));
        return &self.page_caches[index].read;
    }

    inline fn writeCacheEntry(self: *Cpu, addr: u64) *PageCacheEntry {
        const index: usize = @intCast((addr >> page_shift) & (page_cache_size - 1));
        return &self.page_caches[index].write;
    }

    inline fn readFastCacheEntry(self: *Cpu, vtag: u64) ?*PageCacheEntry {
        if (comptime page_fast_slots == 0) return null;
        inline for (0..page_fast_slots) |slot| {
            const entry = &self.read_fast_cache[slot];
            if (entry.tag == vtag) return entry;
        }
        return null;
    }

    inline fn writeFastCacheEntry(self: *Cpu, vtag: u64) ?*PageCacheEntry {
        if (comptime page_fast_slots == 0) return null;
        inline for (0..page_fast_slots) |slot| {
            const entry = &self.write_fast_cache[slot];
            if (entry.tag == vtag) return entry;
        }
        return null;
    }

    inline fn rememberReadFastEntry(self: *Cpu, entry: PageCacheEntry) void {
        if (comptime page_fast_slots == 0) return;
        if (self.read_fast_cache[0].tag == entry.tag and self.read_fast_cache[0].epoch == entry.epoch) {
            self.read_fast_cache[0] = entry;
            return;
        }
        if (page_fast_slots > 1 and self.read_fast_cache[1].tag == entry.tag and self.read_fast_cache[1].epoch == entry.epoch) {
            self.read_fast_cache[1] = self.read_fast_cache[0];
            self.read_fast_cache[0] = entry;
            return;
        }
        if (page_fast_slots > 1) self.read_fast_cache[1] = self.read_fast_cache[0];
        self.read_fast_cache[0] = entry;
    }

    inline fn rememberWriteFastEntry(self: *Cpu, entry: PageCacheEntry) void {
        if (comptime page_fast_slots == 0) return;
        if (self.write_fast_cache[0].tag == entry.tag and self.write_fast_cache[0].epoch == entry.epoch) {
            self.write_fast_cache[0] = entry;
            return;
        }
        if (page_fast_slots > 1 and self.write_fast_cache[1].tag == entry.tag and self.write_fast_cache[1].epoch == entry.epoch) {
            self.write_fast_cache[1] = self.write_fast_cache[0];
            self.write_fast_cache[0] = entry;
            return;
        }
        if (page_fast_slots > 1) self.write_fast_cache[1] = self.write_fast_cache[0];
        self.write_fast_cache[0] = entry;
    }

    inline fn recordWatchedStore(self: *Cpu, comptime T: type, vaddr: u64, paddr: u64, value: u64) void {
        if (!cpu_profile_options.runtime_debug_trace_enabled) return;
        if (!self.debug_trace_execve and !self.debug_trace_syscalls and !self.debug_user_trace_enabled) return;
        const watch_page_tables = paddr >= 0x406a_0000 and paddr < 0x4071_0000;
        const watch_user_exit_list = vaddr >= 0x49f3c8 and vaddr < 0x49f420;
        const watch_user_exit_page = paddr >= 0x4086_5000 and paddr < 0x4086_6000;
        if (!watch_page_tables and !watch_user_exit_list and !watch_user_exit_page) return;
        self.debug_watch_writes +|= 1;
        self.debug_last_watch_vaddr = vaddr;
        self.debug_last_watch_pc = self.pc -% 4;
        self.debug_last_watch_addr = paddr;
        self.debug_last_watch_value = value;
        self.debug_last_watch_size = @sizeOf(T);
    }

    pub fn translateAddress(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, access: memory.Access) !u64 {
        mem.countMmuTranslation();
        if ((self.sctlr_el1 & sctlr_m) == 0) return vaddr;
        const params = self.translationParams(vaddr, access) orelse return error.AddressSizeFault;
        if (params.epd or !validVaForRegion(vaddr, params.input_bits, params.addr_bits, params.select)) {
            // A level 0 translation fault (no walk).
            self.debug_pt_level = 0;
            return error.TranslationFault;
        }
        if (self.lookupTlb(vaddr, access)) |paddr| {
            mem.countTlb(access, true);
            return paddr;
        }
        mem.countTlb(access, false);
        // Multi-core: a walk that lost a race for a descriptor walks again.
        if (comptime !smp.enabled) return self.walkTranslation(mem, vaddr, access, params);
        while (true) {
            return self.walkTranslation(mem, vaddr, access, params) catch |err| switch (err) {
                error.DescriptorChanged => continue,
                else => |e| return e,
            };
        }
    }

    fn walkTranslation(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, access: memory.Access, params: TranslationParams) !u64 {
        var level = translationStartLevel(params.input_bits, params.stride) orelse return error.TranslationFault;
        const grain_index_mask = maskForBits(@intCast(params.stride + 3));
        var index_mask = maskForBits(@intCast(params.input_bits - params.stride * (4 - level)));
        var table_addr = (params.ttbr & maskForBits(48)) & ~index_mask;
        const desc_addr_mask = maskForBits(48) & ~grain_index_mask;

        while (level <= 3) {
            const shift: u6 = @intCast(params.stride * (4 - level));
            const desc_addr = (table_addr | ((vaddr >> shift) & index_mask)) & ~@as(u64, 7);
            mem.countMmuPageWalkStep();
            self.debug_pt_addr = desc_addr;
            self.debug_pt_level = @intCast(level);
            var desc = mem.readInt(u64, desc_addr, .read) catch |err| {
                self.debug_fault_addr = desc_addr;
                self.debug_fault_access = .read;
                return err;
            };
            self.debug_pt_desc = desc;
            if ((desc & pte_valid) == 0 or ((desc & pte_table) == 0 and level == 3)) {
                return error.TranslationFault;
            }
            const table_or_page = (desc & pte_table) != 0;
            if (table_or_page and level < 3) {
                table_addr = desc & desc_addr_mask;
                level += 1;
                index_mask = grain_index_mask;
                continue;
            }

            {
                try self.markAccessFlag(mem, desc_addr, &desc);
                try self.checkDescriptorPermissions(desc, access);
                const result_page_shift: u6 = @intCast(params.stride * (4 - level) + 3);
                const offset_mask = maskForBits(result_page_shift);
                const paddr = (desc & desc_addr_mask) | (vaddr & offset_mask);
                self.insertTlb(vaddr, paddr, offset_mask, access);
                return paddr;
            }
        }
        return error.TranslationFault;
    }

    inline fn lookupTlb(self: *Cpu, vaddr: u64, access: memory.Access) ?u64 {
        const entry = self.tlbEntry(access, vaddr);
        if (entry.tag == tlb_invalid_tag or entry.el != self.current_el) return null;
        if (entry.tag != (vaddr & ~entry.mask)) return null;
        return entry.paddr_base | (vaddr & entry.mask);
    }

    fn insertTlb(self: *Cpu, vaddr: u64, paddr: u64, mask: u64, access: memory.Access) void {
        if (mask > min_page_mask and (vaddr >> 55) & 1 == 0) self.user_block_cached = true;
        self.tlbEntry(access, vaddr).* = .{
            .tag = vaddr & ~mask,
            .paddr_base = paddr & ~mask,
            .mask = mask,
            .el = self.current_el,
        };
    }

    inline fn tlbEntry(self: *Cpu, access: memory.Access, vaddr: u64) *TlbEntry {
        const index: usize = @intCast((vaddr >> page_shift) & (tlb_size - 1));
        return switch (access) {
            .read => &self.tlb_read[index],
            .write => &self.tlb_write[index],
            .execute => &self.tlb_execute[index],
        };
    }

    fn flushTlb(self: *Cpu) void {
        self.user_block_cached = false;
        for (&self.tlb_read) |*entry| entry.tag = tlb_invalid_tag;
        for (&self.tlb_write) |*entry| entry.tag = tlb_invalid_tag;
        for (&self.tlb_execute) |*entry| entry.tag = tlb_invalid_tag;
        self.bumpPageCacheEpoch();
    }

    /// The page of a TLBI that flushTlbUserPage can handle: VAE1, VAAE1, VALE1
    /// or VAALE1 (local, inner or outer shareable) for a user (TTBR0) address
    /// while no user block mapping is cached. Null: flush everything.
    inline fn tlbiUserPage(self: *const Cpu, op1: u32, crm: u32, op2: u32, xt: u64) ?u64 {
        if (op1 != 0 or (crm != 1 and crm != 3 and crm != 7)) return null;
        if (op2 != 1 and op2 != 3 and op2 != 5 and op2 != 7) return null;
        // Xt[43:0] is VA[55:12]; VA[55] selects TTBR1.
        if ((xt >> 43) & 1 != 0 or self.user_block_cached) return null;
        return (xt & 0xfff_ffff_ffff) << page_shift;
    }

    /// TLBI by VA for user page `va` (4 KB mappings only, see tlbiUserPage):
    /// drops that page's translations, of every ASID and top-byte tag, and
    /// keeps the rest. Decoded blocks need revalidating only when blocks may
    /// have come from that page.
    fn flushTlbUserPage(self: *Cpu, va: u64) void {
        const va_bits: u64 = 0x00ff_ffff_ffff_ffff;
        inline for (.{ &self.tlb_read, &self.tlb_write, &self.tlb_execute }) |tlb| {
            for (tlb) |*entry| {
                if (entry.tag != tlb_invalid_tag and ((entry.tag ^ va) & va_bits & ~entry.mask) == 0) entry.tag = tlb_invalid_tag;
            }
        }
        // The page caches are indexed by VA[21:12] alone (tags and ELs share
        // the slot), and the fast slots and the code cache hold any page.
        const slot: usize = @intCast((va >> page_shift) & (page_cache_size - 1));
        self.page_caches[slot].read.tag = tlb_invalid_tag;
        self.page_caches[slot].write.tag = tlb_invalid_tag;
        self.code_cache[slot].tag = tlb_invalid_tag;
        for (&self.read_fast_cache) |*entry| entry.tag = tlb_invalid_tag;
        for (&self.write_fast_cache) |*entry| entry.tag = tlb_invalid_tag;
        self.invalidateCodeCache();
        if (self.fast_engine) |fe| fe.flushTlbUserPage(va);
        self.tlbi_pages +%= 1;
        if (self.decodedVpageMarked(va)) {
            self.block_generation +%= 1;
            self.refreshBlockValidity();
        }
    }

    inline fn decodedVpageBit(va: u64) usize {
        const vpage = (va & 0x00ff_ffff_ffff_ffff) >> page_shift;
        return @intCast((vpage ^ (vpage >> 20) ^ (vpage >> 40)) & (decoded_vpage_bits - 1));
    }

    inline fn markDecodedVpage(self: *Cpu, va: u64) void {
        const bit = decodedVpageBit(va);
        self.decoded_cache.code_vpage_bits[bit / 64] |= @as(u64, 1) << @intCast(bit % 64);
    }

    inline fn decodedVpageMarked(self: *const Cpu, va: u64) bool {
        const bit = decodedVpageBit(va);
        return self.decoded_cache.code_vpage_bits[bit / 64] & (@as(u64, 1) << @intCast(bit % 64)) != 0;
    }

    /// Invalidates cached translations. Decoded blocks survive: one decoded
    /// under an older epoch is revalidated on its next lookup (same physical
    /// code), so TLB flushes and context switches do not force re-decoding.
    inline fn bumpPageCacheEpoch(self: *Cpu) void {
        self.cache_epoch +%= 1;
        if (self.cache_epoch == 0) self.cache_epoch = 1;
        self.clearPageCaches();
        self.invalidateCodeCache();
        self.block_generation +%= 1;
        self.refreshBlockValidity();
    }

    /// A block decoded under an older translation epoch is still correct if
    /// its pc still translates (with execute permission at the current EL) to
    /// the same physical code: changes to that code are tracked separately by
    /// the code-page bitmap and decoded_epoch. Faults are left to the refill.
    fn revalidateDecodedBlock(self: *Cpu, mem: *memory.MachineMemory, block: *DecodedBlock, pc: u64) bool {
        const word = self.fetchCodeWord(mem, pc) catch return false;
        if (word != block.insns[0].insn) return false;
        if ((self.code_cache_paddr_base | (pc & min_page_mask)) != block.paddr) return false;
        block.cache_epoch = self.cache_epoch;
        block.decoded_epoch = self.decoded_epoch;
        block.validity = self.block_validity;
        self.decoded_revalidations +%= 1;
        return true;
    }

    /// Drops every page cache entry (pageCacheTag).
    noinline fn clearPageCaches(self: *Cpu) void {
        for (&self.code_cache) |*entry| entry.tag = tlb_invalid_tag;
        for (&self.page_caches) |*slot| {
            slot.read.tag = tlb_invalid_tag;
            slot.write.tag = tlb_invalid_tag;
        }
        for (&self.read_fast_cache) |*entry| entry.tag = tlb_invalid_tag;
        for (&self.write_fast_cache) |*entry| entry.tag = tlb_invalid_tag;
    }

    fn invalidateCodeCache(self: *Cpu) void {
        self.code_cache_vtag = tlb_invalid_tag;
    }

    /// Marks a physical page as holding decoded code. Returns false when the
    /// page is outside the tracked range; such blocks must not be cached.
    pub inline fn trackDecodedCodePage(self: *Cpu, paddr_base: u64) bool {
        const page = paddr_base >> page_shift;
        if (page >= decoded_code_page_limit) return false;
        if (self.decoded_last_non_code_store_page == (paddr_base & ~min_page_mask)) self.decoded_last_non_code_store_page = tlb_invalid_tag;
        const word = &self.code_page_bits[@intCast(page / 64)];
        const bit = @as(u64, 1) << @intCast(page % 64);
        if (self.smpShared() != null) {
            // Other CPUs clear bits concurrently. Set before the caller
            // re-reads the code (fillDecodedBlock), so a store either lands
            // before that read or sees the bit.
            _ = @atomicRmw(u64, word, .Or, bit, .seq_cst);
        } else {
            word.* |= bit;
        }
        return true;
    }

    pub inline fn isTrackedCodePage(self: *const Cpu, paddr_base: u64) bool {
        const page = paddr_base >> page_shift;
        if (page >= decoded_code_page_limit) return false;
        const word = &self.code_page_bits[@intCast(page / 64)];
        const bit = @as(u64, 1) << @intCast(page % 64);
        if (self.smpShared() != null) {
            return (@atomicLoad(u64, word, .acquire) & bit) != 0;
        }
        return (word.* & bit) != 0;
    }

    inline fn invalidateDecodedForStore(self: *Cpu, paddr: u64) void {
        if (!cpu_profile_options.decode_cache_enabled) return;
        if (self.smpShared() == null and self.decoded_last_non_code_store_page == paddr & ~min_page_mask) return;
        self.checkStoreCodePage(paddr);
    }

    /// A store to another page than the last one known to hold no decoded
    /// code. Out of line: inlined into every store site it would bloat AOT
    /// region code.
    noinline fn checkStoreCodePage(self: *Cpu, paddr: u64) void {
        const page = paddr >> page_shift;
        if (page >= decoded_code_page_limit) return;
        const word = &self.code_page_bits[@intCast(page / 64)];
        const bit = @as(u64, 1) << @intCast(page % 64);
        if (self.smpShared() != null) {
            if (@atomicLoad(u64, word, .acquire) & bit == 0) return;
            // Only the CPU that clears the bit invalidates.
            if (@atomicRmw(u64, word, .And, ~bit, .seq_cst) & bit == 0) return;
        } else {
            if (word.* & bit == 0) {
                self.decoded_last_non_code_store_page = paddr & ~min_page_mask;
                return;
            }
            word.* &= ~bit;
        }
        self.decoded_code_writes +%= 1;
        self.invalidateDecodedPage(paddr);
    }

    /// Code in physical page `paddr` changed: blocks decoded from it before
    /// now are stale (on every CPU, once it syncs its decoded epoch).
    fn invalidateDecodedPage(self: *Cpu, paddr: u64) void {
        const pa_page = paddr & ~min_page_mask;
        if (self.smpShared()) |shared| {
            // Allocate epoch FIRST, update code_write_epoch and unlink from
            // SharedFastPagePool BEFORE publishing shared.decoded_epoch, so no
            // reader can sync the new epoch and still hit a stale FastPage.
            const new_epoch = shared.decoded_epoch_alloc.fetchAdd(1, .seq_cst) + 1;
            _ = @atomicRmw(u64, &self.code_write_epoch[codeWriteSlot(paddr)], .Max, new_epoch, .seq_cst);
            if (shared.fast_pages) |pool| pool.invalidateCodePage(pa_page);
            _ = shared.decoded_epoch.fetchMax(new_epoch, .seq_cst);
            self.decoded_epoch = @max(self.decoded_epoch, new_epoch);
            self.decoded_last_non_code_store_page = tlb_invalid_tag;
            self.block_generation +%= 1;
            self.refreshBlockValidity();
            if (self.fast_engine) |fe| {
                fe.bumpExecGen();
                fe.seen_decoded_epoch = self.decoded_epoch;
                fe.state.tlb_done = self.decoded_epoch;
            }
            const per = &shared.per_cpu[self.cpu_index];
            if (per.code_done.load(.monotonic) < self.decoded_epoch) {
                per.code_done.store(self.decoded_epoch, .seq_cst);
            }
        } else {
            self.bumpDecodedEpoch();
            self.code_write_epoch[codeWriteSlot(paddr)] = self.decoded_epoch;
            if (self.fast_engine) |fe| {
                fe.invalidateCodePage(pa_page);
                fe.seen_decoded_epoch = self.decoded_epoch;
                fe.state.tlb_done = self.decoded_epoch;
            }
        }
    }

    inline fn bumpDecodedEpoch(self: *Cpu) void {
        self.decoded_last_non_code_store_page = tlb_invalid_tag;
        if (self.smpShared()) |shared| {
            const new_epoch = shared.decoded_epoch_alloc.fetchAdd(1, .seq_cst) + 1;
            _ = shared.decoded_epoch.fetchMax(new_epoch, .seq_cst);
            self.decoded_epoch = @max(self.decoded_epoch, new_epoch);
            const per = &shared.per_cpu[self.cpu_index];
            if (per.code_done.load(.monotonic) < self.decoded_epoch) {
                per.code_done.store(self.decoded_epoch, .seq_cst);
            }
        } else {
            self.decoded_epoch +%= 1;
            if (self.decoded_epoch == 0) self.decoded_epoch = 1;
        }
        self.block_generation +%= 1;
        self.refreshBlockValidity();
    }

    fn translationParams(self: *const Cpu, vaddr: u64, access: memory.Access) ?TranslationParams {
        const select: u1 = @intCast((vaddr >> 55) & 1);
        var tbi = @as(u2, @intCast((self.tcr_el1 >> 37) & 0x3));
        if (access == .execute) {
            const tbid: u2 = @intCast((self.tcr_el1 >> 51) & 0x3);
            tbi &= ~tbid;
        }

        if (select == 0) {
            const tsz: u6 = @intCast(self.tcr_el1 & 0x3f);
            return .{
                .ttbr = self.ttbr0_el1,
                .input_bits = inputBitsFromTsz(tsz),
                .addr_bits = if (((tbi >> 0) & 1) != 0) 56 else 64,
                .select = 0,
                .epd = ((self.tcr_el1 >> 7) & 1) != 0,
                .stride = translationStride(((self.tcr_el1 >> 14) & 1) != 0, ((self.tcr_el1 >> 15) & 1) != 0),
            };
        }

        const tg1 = (self.tcr_el1 >> 30) & 0x3;
        const tsz: u6 = @intCast((self.tcr_el1 >> 16) & 0x3f);
        return .{
            .ttbr = self.ttbr1_el1,
            .input_bits = inputBitsFromTsz(tsz),
            .addr_bits = if (((tbi >> 1) & 1) != 0) 56 else 64,
            .select = 1,
            .epd = ((self.tcr_el1 >> 23) & 1) != 0,
            .stride = translationStride(tg1 == 3, tg1 == 1),
        };
    }

    fn markAccessFlag(self: *Cpu, mem: *memory.MachineMemory, desc_addr: u64, desc: *u64) !void {
        if ((desc.* & pte_af) != 0) return;
        if (self.smpShared() != null) {
            // Another core (the kernel) may be changing the descriptor: set
            // AF only if it is still the one walked, else walk again.
            if (mem.physicalPagePtr(desc_addr)) |page| {
                const ptr: *u64 = @ptrCast(@alignCast(page + (desc_addr & min_page_mask)));
                mem.countMmuAdUpdate();
                if (@cmpxchgStrong(u64, ptr, desc.*, desc.* | pte_af, .seq_cst, .seq_cst) != null) return error.DescriptorChanged;
                desc.* |= pte_af;
                return;
            }
        }
        desc.* |= pte_af;
        mem.countMmuAdUpdate();
        mem.writeInt(u64, desc_addr, desc.*) catch |err| {
            self.debug_fault_addr = desc_addr;
            self.debug_fault_access = .write;
            return err;
        };
    }

    fn checkDescriptorPermissions(self: *Cpu, desc: u64, access: memory.Access) !void {
        if (self.current_el == 0 and (desc & pte_ap_unprivileged) == 0) return error.PermissionFault;
        if (access == .write and (desc & pte_ap_read_only) != 0) return error.PermissionFault;
        if (access == .execute) {
            if (self.current_el == 0 and (desc & pte_uxn) != 0) return error.PermissionFault;
            if (self.current_el != 0 and (desc & pte_pxn) != 0) return error.PermissionFault;
        }
    }

    // -- Multi-core machines (smp.zig) -------------------------------------
    //
    // Everything below runs only when `smp` is set; single-core machines keep
    // the original paths (one pointer test).

    /// The SMP machine, or null; comptime null where multi-core is not
    /// built (smp.enabled), so its code is not even compiled there.
    pub inline fn smpShared(self: *const Cpu) ?*smp.Shared {
        if (comptime !smp.enabled) return null;
        return self.smp;
    }

    pub fn attachSmp(self: *Cpu, shared: *smp.Shared, index: u32) void {
        self.smp = shared;
        self.cpu_index = index;
        if (self.fast_engine) |fe| {
            if (shared.fast_pages) |pool| fe.attachSharedPool(pool);
        }
        if (index == 0) {
            shared.decoded_epoch.store(self.decoded_epoch, .seq_cst);
            shared.decoded_epoch_alloc.store(self.decoded_epoch, .seq_cst);
            shared.per_cpu[0].code_done.store(self.decoded_epoch, .seq_cst);
            return;
        }
        const boot_cpu = shared.cpus[0];
        self.code_page_bits = boot_cpu.code_page_bits;
        self.code_write_epoch = boot_cpu.code_write_epoch;
        self.threaded_enabled = boot_cpu.threaded_enabled;
        self.aot_enabled = boot_cpu.aot_enabled;
        self.fast_enabled = boot_cpu.fast_enabled;
        // AOT block profiling (-Daot-profile): all cores count into one table.
        self.aot_profile = boot_cpu.aot_profile;
        self.decoded_epoch = shared.decoded_epoch.load(.seq_cst);
        shared.per_cpu[index].code_done.store(self.decoded_epoch, .seq_cst);
        if (self.fast_engine) |fe| fe.resetCaches();
        self.bumpPageCacheEpoch();
    }

    pub fn detachSmp(self: *Cpu) void {
        if (self.fast_engine) |fe| fe.detachSharedPool();
        self.smp = null;
        self.cpu_index = 0;
        self.smp_ic_generation = 0;
        self.smp_ic_last_page = tlb_invalid_tag;
        self.smp_ic_targets = 0;
    }

    /// PSCI CPU_ON: the core's architectural state from reset, at EL1 with
    /// the MMU off, entering `entry` with `context` in x0. Host-side state
    /// (caches, links to the machine) and the shared clock carry over.
    pub fn powerOnReset(self: *Cpu, entry: u64, context: u64) void {
        const shared = self.smpShared().?;
        const boot_cpu = shared.cpus[0];
        const saved = .{
            .decoded_cache = self.decoded_cache,
            .decoded_cache_allocator = self.decoded_cache_allocator,
            .code_page_bits = self.code_page_bits,
            .code_write_epoch = self.code_write_epoch,
            .cpu_index = self.cpu_index,
            .threaded_enabled = self.threaded_enabled,
            .aot_enabled = self.aot_enabled,
            .fast_enabled = self.fast_enabled,
            .fast_engine = self.fast_engine,
            .aot_profile = self.aot_profile,
            .insn_profile = self.insn_profile,
            .insn_counter = self.insn_counter,
            .aot_blocks_installed = self.aot_blocks_installed,
            .decoded_fills = self.decoded_fills,
            .decoded_conflicts = self.decoded_conflicts,
            .decoded_revalidations = self.decoded_revalidations,
            .decoded_code_writes = self.decoded_code_writes,
            // Blocks and page cache entries of an earlier power-on carry
            // older values, so these must only grow.
            .block_generation = self.block_generation,
            .cache_epoch = self.cache_epoch,
        };
        self.* = .{};
        inline for (@typeInfo(@TypeOf(saved)).@"struct".field_names) |name| @field(self, name) = @field(saved, name);
        self.smp = shared;
        self.pc = entry;
        self.regs[0] = context;
        self.decoded_epoch = shared.decoded_epoch.load(.seq_cst);
        if (self.fast_engine) |fe| fe.resetCaches();
        self.bumpPageCacheEpoch();
        // One clock for the machine: the boot core's.
        self.timer_started = boot_cpu.timer_started;
        self.timer_start_ns = boot_cpu.timer_start_ns;
        self.timer_start_insn = boot_cpu.timer_start_insn;
        self.timer_last_ns = boot_cpu.timer_last_ns;
        self.timer_io = boot_cpu.timer_io orelse shared.io;
        const per = &shared.per_cpu[self.cpu_index];
        self.smp_tlb_done = per.tlb_request.load(.seq_cst);
        self.smp_tlb_seq_done = per.tlb_seq.load(.seq_cst);
        per.tlb_done.store(self.smp_tlb_done, .seq_cst);
        per.code_done.store(self.decoded_epoch, .seq_cst);
        per.asid.store(0, .seq_cst);
    }

    /// Between chunks: TLB requests, code other cores changed, machine stop,
    /// power-off.
    fn smpService(self: *Cpu, hooks: ?StepHooks) !void {
        const shared = self.smpShared().?;
        self.smpServiceTlb();
        self.smpSyncDecodedEpoch();
        // The page another core may since have decoded code from.
        self.decoded_last_non_code_store_page = tlb_invalid_tag;
        if (shared.stop.load(.monotonic)) {
            self.power_down = true;
            return;
        }
        // The boot core saves a snapshot meanwhile (Shared.pauseOthers).
        if (self.cpu_index != 0 and shared.pause_requested.load(.monotonic)) shared.pausePoint(self);
        if (self.smp_parked) {
            try shared.park(self, hooks);
            return;
        }
        self.smp_chunks +%= 1;
        if (self.smp_chunks % 256 == 0) shared.sampleHostCpu(self.cpu_index);
    }

    /// Acts on TLB flush requests from other cores' broadcast TLBIs.
    pub fn smpServiceTlb(self: *Cpu) void {
        const shared = self.smpShared().?;
        const per = &shared.per_cpu[self.cpu_index];
        const request = per.tlb_request.load(.seq_cst);
        if (request == self.smp_tlb_done) return;
        // The pages queued for this core since the last service; a full
        // flush when one is missing (overwritten, or not yet written by a
        // requester that already counted it) or asks for everything.
        const seq = per.tlb_seq.load(.seq_cst);
        var full = seq -% self.smp_tlb_seq_done > smp.tlb_page_slots;
        var next = self.smp_tlb_seq_done +% 1;
        while (!full and next <= seq) : (next +%= 1) {
            const page = per.tlbQueuedPage(next) orelse {
                full = true;
                break;
            };
            if (self.user_block_cached) {
                full = true;
                break;
            }
            self.flushTlbUserPage(page);
        }
        if (full) self.flushTlb();
        self.smp_tlb_seq_done = seq;
        self.smp_tlb_done = request;
        per.tlb_done.store(request, .seq_cst);
        per.stats.tlb_flushes += 1;
    }

    /// Takes the newest decoded epoch: blocks decoded from code changed since
    /// are refetched or revalidated on their next use, and FastEngine drops
    /// its stale exec_cache + RAS.
    pub fn smpSyncDecodedEpoch(self: *Cpu) void {
        const shared = self.smpShared().?;
        const epoch = shared.decoded_epoch.load(.seq_cst);
        const per = &shared.per_cpu[self.cpu_index];
        if (epoch != self.decoded_epoch) {
            self.decoded_epoch = epoch;
            self.decoded_last_non_code_store_page = tlb_invalid_tag;
            self.block_generation +%= 1;
            self.refreshBlockValidity();
            if (self.fast_engine) |fe| {
                fe.bumpExecGen();
                fe.seen_decoded_epoch = epoch;
                fe.state.tlb_done = epoch;
            }
        }
        if (per.code_done.load(.monotonic) < epoch) {
            per.code_done.store(epoch, .seq_cst);
        }
    }

    fn smpTryTakeIrq(self: *Cpu, shared: *smp.Shared) bool {
        self.smpRefreshTimers(shared);
        if (self.vbar_el1 == 0 or (self.daif & 0x80) != 0) return false;
        if (shared.gic.signal[self.cpu_index].load(.monotonic) >= self.icc_pmr_el1) return false;
        const vector_offset: u64 = if (self.current_el == 0) 0x480 else 0x280;
        self.elr_el1 = self.pc;
        self.spsr_el1 = self.currentPstate();
        self.daif |= 0x3c0;
        self.pc = self.vbar_el1 + vector_offset;
        self.setCurrentEl(1);
        // Exception entry is context synchronizing (IPIs that ask for it,
        // like membarrier's, rely on that).
        self.smpSyncDecodedEpoch();
        shared.per_cpu[self.cpu_index].stats.irqs_taken += 1;
        return true;
    }

    /// The generic timers drive this core's PPIs; the GIC only hears changes.
    pub fn smpRefreshTimers(self: *Cpu, shared: *smp.Shared) void {
        const levels: u2 = @as(u2, @intFromBool(self.timerDue(self.cntp_ctl_el0, self.cntp_cval_el0))) |
            (@as(u2, @intFromBool(self.timerDue(self.cntv_ctl_el0, self.cntv_cval_el0))) << 1);
        const changed = levels ^ self.smp_timer_levels;
        if (changed == 0) return;
        self.smp_timer_levels = levels;
        if (changed & 1 != 0) shared.gic.setPpiLevel(self.cpu_index, gic_intid_phys_timer, levels & 1 != 0);
        if (changed & 2 != 0) shared.gic.setPpiLevel(self.cpu_index, gic_intid_virt_timer, levels & 2 != 0);
    }

    /// WFI, or WFE. On a multi-core machine WFE spins: the events that end it
    /// (another core's store to a monitored address, SEV) are not modeled,
    /// and waiting for an interrupt instead would stall spinlocks for a tick.
    inline fn waitHint(self: *Cpu, insn: u32) void {
        if (self.smpShared() != null and insn == 0xd503_205f) {
            self.smp_wfe_count +%= 1;
            if (self.smp_wfe_count % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            return;
        }
        self.wfi_wait = true;
    }

    /// DMB, DSB and ISB: no-ops on a single core. With several, memory
    /// barriers become host barriers, DSB completes broadcast TLBIs and ISB
    /// picks up code other cores changed.
    inline fn execBarrier(self: *Cpu, insn: u32) void {
        if (self.smpShared() == null) return;
        self.smpBarrier(insn);
    }

    fn smpBarrier(self: *Cpu, insn: u32) void {
        const op2 = (insn >> 5) & 0x7;
        const option = (insn >> 8) & 0x3;
        switch (op2) {
            4 => {
                smp.fenceFull();
                const shared = self.smpShared().?;
                if (self.smp_tlbi_targets != 0) {
                    shared.waitTlbFlush(self, self.smp_tlbi_generation, self.smp_tlbi_targets);
                    self.smp_tlbi_targets = 0;
                }
                if (self.smp_ic_targets != 0) {
                    const gen = self.smp_ic_generation;
                    shared.waitCodeFlush(self, gen, self.smp_ic_targets);
                    self.smp_ic_generation = 0;
                    self.smp_ic_targets = 0;
                }
                self.smp_ic_last_page = tlb_invalid_tag;
            },
            5 => switch (option) {
                1 => smp.fenceAcquire(),
                2 => smp.fenceStore(),
                else => smp.fenceFull(),
            },
            6 => self.smpSyncDecodedEpoch(),
            else => {},
        }
    }

    /// TLBI (already done locally): the broadcast forms reach the other
    /// cores. Encodings: CRm 3 inner shareable, 1 outer shareable, 2 and 5
    /// their range forms; 6 and 7 are local.
    fn smpBroadcastTlbi(self: *Cpu, shared: *smp.Shared, op1: u32, crm: u32, op2: u32, xt: u64) void {
        if (op1 != 0) return;
        if (crm != 1 and crm != 2 and crm != 3 and crm != 5) return;
        // ASID-tagged operations on user addresses (VA[55], Xt bit 43, clear)
        // only concern cores running that ASID.
        const has_asid = op2 == 1 or op2 == 2 or op2 == 5;
        const user_va = op2 == 2 or (xt >> 43) & 1 == 0;
        const asid_mask: u16 = if ((self.tcr_el1 >> 36) & 1 != 0) 0xffff else 0xff;
        const scope: smp.Shared.TlbScope = if (has_asid and user_va) .{ .asid = @as(u16, @truncate(xt >> 48)) & asid_mask } else .all;
        // A user page goes to the other cores as a page; they still flush
        // everything if they hold a user block mapping.
        const page: ?u64 = if (op2 == 1 or op2 == 3 or op2 == 5 or op2 == 7) (if (user_va) (xt & 0xfff_ffff_ffff) << page_shift else null) else null;
        const request = shared.requestTlbFlush(self.cpu_index, scope, page);
        self.smp_tlbi_generation = request.generation;
        self.smp_tlbi_targets |= request.targets;
    }

    fn smpBroadcastCodeFlush(self: *Cpu, shared: *smp.Shared, generation: u64) void {
        var targets: u64 = 0;
        for (0..shared.cpu_count) |index| {
            if (index == self.cpu_index) continue;
            const per = &shared.per_cpu[index];
            if (per.running.load(.seq_cst) != 0 and per.code_done.load(.seq_cst) < generation) {
                targets |= @as(u64, 1) << @intCast(index);
            }
        }
        if (generation > self.smp_ic_generation) self.smp_ic_generation = generation;
        self.smp_ic_targets |= targets;
    }

    fn smpInvalidateAllDecoded(self: *Cpu) void {
        if (self.smpShared()) |shared| {
            const new_epoch = shared.decoded_epoch_alloc.fetchAdd(1, .seq_cst) + 1;
            for (self.code_write_epoch) |*slot| _ = @atomicRmw(u64, slot, .Max, new_epoch, .seq_cst);
            _ = shared.decoded_epoch.fetchMax(new_epoch, .seq_cst);
            self.decoded_epoch = @max(self.decoded_epoch, new_epoch);
            self.decoded_last_non_code_store_page = tlb_invalid_tag;
            self.block_generation +%= 1;
            self.refreshBlockValidity();
            if (self.fast_engine) |fe| {
                fe.bumpExecGen();
                fe.seen_decoded_epoch = self.decoded_epoch;
                fe.state.tlb_done = self.decoded_epoch;
            }
            const per = &shared.per_cpu[self.cpu_index];
            if (per.code_done.load(.monotonic) < self.decoded_epoch) {
                per.code_done.store(self.decoded_epoch, .seq_cst);
            }
            self.smpBroadcastCodeFlush(shared, new_epoch);
        } else {
            self.bumpDecodedEpoch();
            for (self.code_write_epoch) |*slot| slot.* = self.decoded_epoch;
        }
    }

    pub fn smpInvalidateDecodedAt(self: *Cpu, paddr: u64) void {
        const shared = self.smpShared() orelse return;
        const pa_page = paddr & ~min_page_mask;
        // Deduplicate consecutive IC IVAU cache-line ops to the same 4 KiB page
        // within a single IC-loop batch (reset on every DSB).
        if (pa_page == self.smp_ic_last_page) return;
        // Order any preceding RAM code writes before invalidating code caches.
        smp.fenceFull();
        const page = paddr >> page_shift;
        if (page < decoded_code_page_limit) {
            const word = &self.code_page_bits[@intCast(page / 64)];
            const bit = @as(u64, 1) << @intCast(page % 64);
            if (@atomicLoad(u64, word, .acquire) & bit != 0) {
                _ = @atomicRmw(u64, word, .And, ~bit, .seq_cst);
            }
        }
        // Unconditionally allocate a fresh epoch, unlink `pa_page`, publish
        // `decoded_epoch`, and arm DSB ISH to wait for all running cores —
        // even if another writer concurrently cleared `code_page_bits`!
        self.decoded_code_writes +%= 1;
        self.invalidateDecodedPage(paddr);
        self.smp_ic_last_page = pa_page;
        self.smpBroadcastCodeFlush(shared, self.decoded_epoch);
    }

    fn smpPsciCall(self: *Cpu, shared: *smp.Shared, function_id: u32) void {
        switch (function_id) {
            0x8400_0000 => self.regs[0] = 0x0001_0000,
            0x8400_000a => {
                const queried: u32 = @truncate(self.regs[1]);
                self.regs[0] = switch (queried) {
                    0x8400_0000, 0x8400_0002, 0x8400_0003, 0xc400_0003, 0x8400_0004, 0xc400_0004, 0x8400_0006, 0x8400_0008, 0x8400_0009, 0x8400_000a => 0,
                    else => @bitCast(@as(i64, -1)),
                };
            },
            // CPU_OFF: does not return. Leave the block; the run loop parks.
            0x8400_0002 => {
                self.smp_parked = true;
                self.wfi_wait = true;
            },
            0x8400_0003, 0xc400_0003 => self.regs[0] = shared.cpuOn(self.regs[1], self.regs[2], self.regs[3]),
            0x8400_0004, 0xc400_0004 => self.regs[0] = shared.affinityInfo(self.regs[1], self.regs[2]),
            // MIGRATE_INFO_TYPE: no trusted OS to migrate.
            0x8400_0006 => self.regs[0] = 2,
            0x8400_0008, 0x8400_0009 => {
                self.regs[0] = 0;
                self.power_down = true;
                shared.systemOff();
            },
            else => self.regs[0] = @bitCast(@as(i64, -1)),
        }
    }

    const SmpAtomicTarget = struct { ptr: [*]u8, paddr: u64 };

    /// Host memory for an atomic access to `addr` (aligned, translated for
    /// write), or null for MMIO, which takes the ordinary path.
    fn smpAtomicPtr(self: *Cpu, mem: *memory.MachineMemory, addr: u64) !?SmpAtomicTarget {
        const paddr = self.translateAddress(mem, addr, .write) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .write;
            return err;
        };
        const page = mem.physicalPagePtr(paddr) orelse return null;
        return .{ .ptr = page + @as(usize, @intCast(paddr & min_page_mask)), .paddr = paddr };
    }

    /// Compare-and-swap of 1 << size bytes; returns the old value.
    fn smpCompareAndSwap(self: *Cpu, mem: *memory.MachineMemory, size: u2, addr: u64, expected: u64, new: u64) !u64 {
        const target = try self.smpAtomicPtr(mem, addr) orelse {
            const old = try self.loadSized(mem, size, addr);
            if (old == expected) try self.storeSized(mem, size, addr, new);
            return old;
        };
        const bytes: usize = @as(usize, 1) << size;
        const old: u64 = if ((target.paddr & (bytes - 1)) != 0) blk: {
            // FEAT_LSE2 misaligned access within a 16-byte granule.
            const lock = &smp_cas128_locks[@intCast((target.paddr >> 4) & (smp_cas128_locks.len - 1))];
            while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
            defer lock.store(0, .release);
            break :blk switch (size) {
                inline else => |s| inner: {
                    const T = @Int(.unsigned, @as(u16, 8) << s);
                    const cur = std.mem.readInt(T, target.ptr[0..@sizeOf(T)], .little);
                    if (cur == @as(T, @truncate(expected))) {
                        std.mem.writeInt(T, target.ptr[0..@sizeOf(T)], @truncate(new), .little);
                    }
                    break :inner cur;
                },
            };
        } else switch (size) {
            inline else => |s| blk: {
                const T = @Int(.unsigned, @as(u16, 8) << s);
                const ptr: *T = @ptrCast(@alignCast(target.ptr));
                break :blk @cmpxchgStrong(T, ptr, @truncate(expected), @truncate(new), .seq_cst, .seq_cst) orelse @as(T, @truncate(expected));
            },
        };
        if (old == expected) self.invalidateDecodedForStore(target.paddr);
        return old;
    }

    fn smpStoreExclusivePair(self: *Cpu, mem: *memory.MachineMemory, addr: u64, width: u8, lo: u64, hi: u64) !bool {
        const target = try self.smpAtomicPtr(mem, addr) orelse {
            if (width == 64) {
                try self.store(mem, u64, addr, lo);
                try self.store(mem, u64, addr +% 8, hi);
            } else {
                try self.store(mem, u32, addr, lo);
                try self.store(mem, u32, addr +% 4, hi);
            }
            return true;
        };
        const old = smpCasPair(target, width == 64, self.exclusive_value, self.exclusive_value_hi, lo, hi);
        const success = old[0] == self.exclusive_value and old[1] == self.exclusive_value_hi;
        if (success) self.invalidateDecodedForStore(target.paddr);
        return success;
    }

    /// The current ASID: from TTBR1 with TCR_EL1.A1 (as Linux sets it), else
    /// TTBR0; 8 bits unless TCR_EL1.AS.
    fn currentAsid(self: *const Cpu) u16 {
        const ttbr = if ((self.tcr_el1 >> 22) & 1 != 0) self.ttbr1_el1 else self.ttbr0_el1;
        const mask: u16 = if ((self.tcr_el1 >> 36) & 1 != 0) 0xffff else 0xff;
        return @as(u16, @truncate(ttbr >> 48)) & mask;
    }

    /// Tells TLB shootdowns which ASID this core's TLB holds entries for.
    pub inline fn smpPublishAsid(self: *Cpu) void {
        const shared = self.smpShared() orelse return;
        shared.per_cpu[self.cpu_index].asid.store(self.currentAsid(), .seq_cst);
        // Shootdowns read the ASID before the issuer's page table stores
        // become visible; this core's walks must read them after it.
        smp.fenceFull();
    }

    /// Before DAIF becomes `new_daif`: an IRQ unmask ends the block.
    inline fn noteIrqUnmask(self: *Cpu, new_daif: u64) void {
        if ((self.daif & 0x80) != 0 and (new_daif & 0x80) == 0 and self.irqPendingNow()) self.irq_window = true;
    }

    /// Whether the interrupt controller signals an IRQ to this core now
    /// (timer levels as of the last refresh).
    fn irqPendingNow(self: *const Cpu) bool {
        if (self.smpShared()) |shared| return shared.gic.signal[self.cpu_index].load(.monotonic) < self.icc_pmr_el1;
        const bus = self.irq_bus orelse return false;
        return self.icc_pmr_el1 > @as(u64, gic_default_irq_priority) and bus.hasPendingGicIrq();
    }

    fn setExclusive(self: *Cpu, addr: u64, size: u8) void {
        self.exclusive_valid = true;
        self.exclusive_addr = addr;
        self.exclusive_size = size;
    }

    fn clearExclusive(self: *Cpu) void {
        self.exclusive_valid = false;
        self.exclusive_addr = 0;
        self.exclusive_size = 0;
    }

    /// Whether a store-exclusive to `addr` passes the local monitor, which
    /// marks the load-exclusive's reservation granule (64 bytes: CTR_EL0.ERG
    /// reads 4). Another address or size in the granule is CONSTRAINED
    /// UNPREDICTABLE; hardware lets the store succeed, and so does tinyarm.
    fn exclusiveMatches(self: *Cpu, addr: u64, size: u8) bool {
        _ = size;
        return self.exclusive_valid and (self.exclusive_addr >> exclusive_granule_shift) == (addr >> exclusive_granule_shift);
    }

    inline fn readReg(self: *Cpu, reg: u5, width: u8) u64 {
        if (reg == 31) return 0;
        return self.regs[reg] & maskForWidth(width);
    }

    /// addressBase for a MemPath. The .fast path leaves any misaligned SP to
    /// the .full one: it raises only ThreadedSlowPath (no fault code to carry
    /// in AOT regions), and an aligned SP base with an aligned offset is known
    /// not to cross a page.
    inline fn addressBaseVia(self: *Cpu, comptime path: MemPath, rn: u5) !u64 {
        if (path == .full or rn != 31) return self.addressBase(rn);
        const sp = self.currentSp();
        if ((sp & 0xf) != 0) return error.ThreadedSlowPath;
        return sp;
    }

    /// The base register of a load or store. With SCTLR_EL1.SA0 (EL0) or SA
    /// (EL1) set, an SP base must be 16-byte aligned.
    inline fn addressBase(self: *Cpu, rn: u5) !u64 {
        if (rn != 31) return self.regs[rn];
        const sp = self.currentSp();
        if ((sp & 0xf) != 0) {
            @branchHint(.unlikely);
            const check: u64 = if (self.current_el == 0) sctlr_sa0 else sctlr_sa;
            if ((self.sctlr_el1 & check) != 0) return error.SpAlignmentFault;
        }
        return sp;
    }

    /// FEAT_LSE2 (ARMv8.4): single-copy atomics, exclusives and
    /// acquire/release accesses succeed anywhere within a 16-byte aligned
    /// block, and raise an Alignment fault before translation when crossing
    /// a 16-byte boundary. Store-exclusives still translate when aligned so
    /// unmapped addresses fault even if the monitor check fails.
    inline fn checkAlignment(self: *Cpu, mem: *memory.MachineMemory, addr: u64, bytes: u8, access: memory.Access, store_exclusive: bool) !void {
        if ((addr & 15) + bytes > 16) {
            self.debug_fault_addr = addr;
            self.debug_fault_access = access;
            return error.AlignmentFault;
        }
        if (store_exclusive) {
            _ = self.translateAddress(mem, addr, access) catch |err| {
                self.debug_fault_addr = addr;
                self.debug_fault_access = access;
                return err;
            };
        }
    }

    inline fn readRegOrSp(self: *Cpu, reg: u5, width: u8) u64 {
        const value = if (reg == 31) self.currentSp() else self.regs[reg];
        return value & maskForWidth(width);
    }

    inline fn writeReg(self: *Cpu, reg: u5, width: u8, value: u64) void {
        if (reg == 31) return;
        self.regs[reg] = value & maskForWidth(width);
    }

    inline fn writeRegOrSp(self: *Cpu, reg: u5, width: u8, value: u64) void {
        const masked = value & maskForWidth(width);
        if (reg == 31) {
            self.setCurrentSp(masked);
        } else {
            self.regs[reg] = masked;
        }
    }

    fn currentSp(self: *const Cpu) u64 {
        return if (self.current_el == 0) self.sp_el0 else self.sp;
    }

    fn setCurrentSp(self: *Cpu, value: u64) void {
        if (self.current_el == 0) {
            self.sp_el0 = value;
        } else {
            self.sp = value;
        }
    }

    inline fn setNzFlags(self: *Cpu, result: u64, width: u8) void {
        const masked = result & maskForWidth(width);
        self.nzcv = 0;
        if ((masked & signBit(width)) != 0) self.nzcv |= flag_n;
        if (masked == 0) self.nzcv |= flag_z;
    }

    inline fn setAddFlags(self: *Cpu, lhs: u64, rhs: u64, result: u64, width: u8) void {
        const mask = maskForWidth(width);
        const a = lhs & mask;
        const b = rhs & mask;
        const r = result & mask;
        self.setNzFlags(r, width);
        if (@as(u128, a) + @as(u128, b) > @as(u128, mask)) self.nzcv |= flag_c;
        if (((~(a ^ b) & (a ^ r)) & signBit(width)) != 0) self.nzcv |= flag_v;
    }

    inline fn setSubFlags(self: *Cpu, lhs: u64, rhs: u64, result: u64, width: u8) void {
        const mask = maskForWidth(width);
        const a = lhs & mask;
        const b = rhs & mask;
        const r = result & mask;
        self.setNzFlags(r, width);
        if (a >= b) self.nzcv |= flag_c;
        if (((a ^ b) & (a ^ r) & signBit(width)) != 0) self.nzcv |= flag_v;
    }

    fn setFloatCompareFlags(self: *Cpu, lhs: anytype, rhs: @TypeOf(lhs)) void {
        if (lhs == rhs) {
            self.nzcv = flag_z | flag_c;
        } else if (lhs < rhs) {
            self.nzcv = flag_n;
        } else {
            self.nzcv = flag_c;
        }
    }

    /// An FP operand as FPUnpack sees it: with FPCR.FZ a single or double
    /// precision denormal is a zero.
    inline fn fpFlush(self: *const Cpu, comptime F: type, bits: u64) u64 {
        if ((self.fpcr & (1 << 24)) == 0) return bits;
        return fp.flushInput(F, fp.Env.fromFpcr(self.fpcr), bits);
    }

    /// value / 2^fbits as a double or single under a non-default FPCR.
    fn intToFloatBits(self: *const Cpu, is_double: bool, value: i128, fbits: u7) u64 {
        const env = fp.Env.fromFpcr(self.fpcr);
        return if (is_double) fp.fromInt(f64, env, value, fbits) else fp.fromInt(f32, env, value, fbits);
    }

    /// A NaN result is the default NaN with FPCR.DN.
    inline fn fpNanResult(self: *const Cpu, comptime F: type, bits: u64) u64 {
        if ((self.fpcr & (1 << 25)) == 0) return bits;
        return fp.nanResult(F, fp.Env.fromFpcr(self.fpcr), bits);
    }

    inline fn fpFlush64(self: *const Cpu, reg: u128) f64 {
        return @bitCast(self.fpFlush(f64, @truncate(reg)));
    }

    inline fn fpFlush32(self: *const Cpu, reg: u128) f32 {
        return @bitCast(@as(u32, @truncate(self.fpFlush(f32, @as(u32, @truncate(reg))))));
    }

    fn currentFloatRoundMode(self: *const Cpu) FloatToIntRound {
        return switch ((self.fpcr >> 22) & 0x3) {
            0 => .nearest_even,
            1 => .plus,
            2 => .minus,
            else => .zero,
        };
    }

    fn addWithCarry(self: *Cpu, lhs: u64, rhs: u64, carry: u1, width: u8, set_flags: bool) u64 {
        const mask = maskForWidth(width);
        const a = lhs & mask;
        const b = rhs & mask;
        const unsigned_sum = @as(u128, a) + @as(u128, b) + carry;
        const result = @as(u64, @truncate(unsigned_sum)) & mask;
        if (set_flags) {
            const signed_sum = signedInt(a, width) + signedInt(b, width) + carry;
            self.setNzFlags(result, width);
            if (unsigned_sum > mask) self.nzcv |= flag_c;
            if (signed_sum != signedInt(result, width)) self.nzcv |= flag_v;
        }
        return result;
    }

    inline fn conditionHolds(self: *const Cpu, cond: u4) bool {
        const nzcv = self.nzcv;
        return switch (cond) {
            0x0 => (nzcv & flag_z) != 0,
            0x1 => (nzcv & flag_z) == 0,
            0x2 => (nzcv & flag_c) != 0,
            0x3 => (nzcv & flag_c) == 0,
            0x4 => (nzcv & flag_n) != 0,
            0x5 => (nzcv & flag_n) == 0,
            0x6 => (nzcv & flag_v) != 0,
            0x7 => (nzcv & flag_v) == 0,
            0x8 => (nzcv & flag_c) != 0 and (nzcv & flag_z) == 0,
            0x9 => (nzcv & flag_c) == 0 or (nzcv & flag_z) != 0,
            0xa => ((nzcv ^ (nzcv << 3)) & flag_n) == 0,
            0xb => ((nzcv ^ (nzcv << 3)) & flag_n) != 0,
            0xc => (nzcv & flag_z) == 0 and ((nzcv ^ (nzcv << 3)) & flag_n) == 0,
            0xd => (nzcv & flag_z) != 0 or ((nzcv ^ (nzcv << 3)) & flag_n) != 0,
            // AL and NV both mean "always" in AArch64.
            0xe, 0xf => true,
        };
    }
};

/// LSE LD<op>/SWP (`opc` null) as one host atomic; returns the old value.
fn smpAtomicRmw(target: Cpu.SmpAtomicTarget, size: u2, opc: ?u3, source: u64) u64 {
    const bytes: usize = @as(usize, 1) << size;
    if ((target.paddr & (bytes - 1)) != 0) {
        // FEAT_LSE2 misaligned atomic within a 16-byte granule.
        const lock = &smp_cas128_locks[@intCast((target.paddr >> 4) & (smp_cas128_locks.len - 1))];
        while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        defer lock.store(0, .release);
        switch (size) {
            inline else => |s| {
                const bits = @as(u16, 8) << s;
                const U = @Int(.unsigned, bits);
                const I = @Int(.signed, bits);
                const old = std.mem.readInt(U, target.ptr[0..@sizeOf(U)], .little);
                const src: U = @truncate(source);
                const next: U = if (opc) |op| switch (op) {
                    0 => old +% src,
                    1 => old & ~src,
                    2 => old ^ src,
                    3 => old | src,
                    4 => @bitCast(@max(@as(I, @bitCast(old)), @as(I, @bitCast(src)))),
                    5 => @bitCast(@min(@as(I, @bitCast(old)), @as(I, @bitCast(src)))),
                    6 => @max(old, src),
                    7 => @min(old, src),
                } else src;
                std.mem.writeInt(U, target.ptr[0..@sizeOf(U)], next, .little);
                return old;
            },
        }
    }
    switch (size) {
        inline else => |s| {
            const bits = @as(u16, 8) << s;
            const U = @Int(.unsigned, bits);
            const I = @Int(.signed, bits);
            const ptr: *U = @ptrCast(@alignCast(target.ptr));
            const src: U = @truncate(source);
            const old: U = if (opc) |op| switch (op) {
                0 => @atomicRmw(U, ptr, .Add, src, .seq_cst),
                1 => @atomicRmw(U, ptr, .And, ~src, .seq_cst),
                2 => @atomicRmw(U, ptr, .Xor, src, .seq_cst),
                3 => @atomicRmw(U, ptr, .Or, src, .seq_cst),
                4 => @bitCast(@atomicRmw(I, @as(*I, @ptrCast(ptr)), .Max, @bitCast(src), .seq_cst)),
                5 => @bitCast(@atomicRmw(I, @as(*I, @ptrCast(ptr)), .Min, @bitCast(src), .seq_cst)),
                6 => @atomicRmw(U, ptr, .Max, src, .seq_cst),
                7 => @atomicRmw(U, ptr, .Min, src, .seq_cst),
            } else @atomicRmw(U, ptr, .Xchg, src, .seq_cst);
            return old;
        },
    }
}

/// Striped spinlocks for 128-bit pair CAS on targets without native 128-bit
/// atomics (e.g. x86_64 baseline without CMPXCHG16B) and LSE2 misaligned atomics.
var smp_cas128_locks: [64]std.atomic.Value(u32) = @splat(.init(0));

/// Compare-and-swap of a register pair (CASP, store-exclusive pair): 2 x 64
/// bits as one 128-bit operation, 2 x 32 as one 64-bit. Returns the old pair.
fn smpCasPair(target: Cpu.SmpAtomicTarget, wide: bool, expected_lo: u64, expected_hi: u64, new_lo: u64, new_hi: u64) [2]u64 {
    if (wide) {
        const has_atomic_u128 = comptime (builtin.target.cpu.arch != .x86_64 or
            std.Target.x86.featureSetHas(builtin.cpu.features, .cx16)) and
            !builtin.target.cpu.arch.isWasm();
        if (has_atomic_u128) {
            const ptr: *u128 = @ptrCast(@alignCast(target.ptr));
            const expected = (@as(u128, expected_hi) << 64) | expected_lo;
            const new = (@as(u128, new_hi) << 64) | new_lo;
            const old = @cmpxchgStrong(u128, ptr, expected, new, .seq_cst, .seq_cst) orelse expected;
            return .{ @truncate(old), @truncate(old >> 64) };
        }
        const lock = &smp_cas128_locks[@intCast((target.paddr >> 4) & (smp_cas128_locks.len - 1))];
        while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        defer lock.store(0, .release);
        const ptr: *[2]u64 = @ptrCast(@alignCast(target.ptr));
        const old_lo = @atomicLoad(u64, &ptr[0], .seq_cst);
        const old_hi = @atomicLoad(u64, &ptr[1], .seq_cst);
        if (old_lo == expected_lo and old_hi == expected_hi) {
            @atomicStore(u64, &ptr[0], new_lo, .seq_cst);
            @atomicStore(u64, &ptr[1], new_hi, .seq_cst);
        }
        return .{ old_lo, old_hi };
    }
    if ((target.paddr & 7) != 0) {
        // FEAT_LSE2 misaligned 64-bit pair within a 16-byte granule.
        const lock = &smp_cas128_locks[@intCast((target.paddr >> 4) & (smp_cas128_locks.len - 1))];
        while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        defer lock.store(0, .release);
        const old = std.mem.readInt(u64, target.ptr[0..8], .little);
        const expected = (expected_hi << 32) | (expected_lo & 0xffff_ffff);
        const new = (new_hi << 32) | (new_lo & 0xffff_ffff);
        if (old == expected) std.mem.writeInt(u64, target.ptr[0..8], new, .little);
        return .{ old & 0xffff_ffff, old >> 32 };
    }
    const ptr: *u64 = @ptrCast(@alignCast(target.ptr));
    const expected = (expected_hi << 32) | (expected_lo & 0xffff_ffff);
    const new = (new_hi << 32) | (new_lo & 0xffff_ffff);
    const old = @cmpxchgStrong(u64, ptr, expected, new, .seq_cst, .seq_cst) orelse expected;
    return .{ old & 0xffff_ffff, old >> 32 };
}

fn isBarrier(insn: u32) bool {
    return (insn & 0xffff_f0ff) == 0xd503_309f or
        (insn & 0xffff_f0ff) == 0xd503_30bf or
        (insn & 0xffff_f0ff) == 0xd503_30df or
        (insn & 0xffff_f0ff) == 0xd503_30ff;
}

/// Scalar floating-point data processing on half-precision operands (ftype
/// 11, and the reserved 10) needs FEAT_FP16, which is not advertised. FCVT
/// to and from half precision and FMOV Xd, Vn.D[1] (ftype 10) are base
/// instructions and stay allowed.
fn isHalfPrecisionScalarFp(insn: u32) bool {
    if ((insn & 0x7f00_0000) != 0x1e00_0000 and (insn & 0x7f00_0000) != 0x1f00_0000) return false;
    if (((insn >> 22) & 0x3) < 2) return false;
    if ((insn & 0xff3e_7c00) == 0x1e22_4000) return false;
    if ((insn & 0xfffe_fc00) == 0x9eae_0000) return false;
    return true;
}

fn isFpSimdInstruction(insn: u32) bool {
    const major = insn & 0x0e00_0000;
    return major == 0x0e00_0000 or major == 0x0c00_0000;
}

inline fn maskForWidth(width: u8) u64 {
    return if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
}

inline fn maskForBits(bits: u7) u64 {
    return if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

/// The last byte of an access. Page cache lookups index by the first byte
/// and compare the tag of the last one: an access that crosses a page never
/// hits (the slot of its first page cannot hold the next page), so the hit
/// check covers the crossing check.
inline fn lastByte(addr: u64, size: usize) u64 {
    return addr +% (size - 1);
}

inline fn accessCrossesMinPage(addr: u64, size: usize) bool {
    return size > 1 and (addr & min_page_mask) + @as(u64, @intCast(size)) > min_page_size;
}

fn signBit(width: u8) u64 {
    return @as(u64, 1) << @intCast(width - 1);
}

fn crc32Update(accumulator: u32, value: u64, bytes: u4, reflected_poly: u32) u32 {
    const table = if (reflected_poly == 0x82f6_3b78) &crc32c_table else &crc32_table;
    var crc = accumulator;
    const count: usize = @intCast(bytes);
    for (0..count) |index| {
        const byte: u8 = @truncate(value >> @intCast(index * 8));
        crc = (crc >> 8) ^ table[@as(u8, @truncate(crc)) ^ byte];
    }
    return crc;
}

fn crc32Table(comptime reflected_poly: u32) [256]u32 {
    @setEvalBranchQuota(10_000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*entry, i| {
        var crc: u32 = i;
        for (0..8) |_| crc = (crc >> 1) ^ if ((crc & 1) != 0) reflected_poly else 0;
        entry.* = crc;
    }
    return table;
}

const crc32_table = crc32Table(0xedb8_8320);
const crc32c_table = crc32Table(0x82f6_3b78);

inline fn signExtend(value: u64, bits: u7) u64 {
    if (bits == 64) return value;
    const mask = maskForBits(bits);
    const sign = @as(u64, 1) << @intCast(bits - 1);
    const masked = value & mask;
    return if ((masked & sign) != 0) masked | ~mask else masked;
}

/// SLI on every lane of a 128-bit value: keep dst's low `shift` bits, insert
/// src << shift above them.
inline fn sliLanes(comptime T: type, dst: u128, src: u128, shift: u6) u128 {
    const lanes = 128 / @bitSizeOf(T);
    const V = @Vector(lanes, T);
    const S = std.math.Log2Int(T);
    const amount: S = @intCast(shift);
    const low_mask: T = if (amount == 0) 0 else (@as(T, std.math.maxInt(T)) >> @intCast(@bitSizeOf(T) - @as(u8, amount)));
    const d: V = @bitCast(dst);
    const s: V = @bitCast(src);
    const out = (d & @as(V, @splat(low_mask))) | (s << @as(@Vector(lanes, S), @splat(amount)));
    return @bitCast(out);
}

/// USHR/SSHR (and USRA/SSRA with `accumulate`) on every lane; `shift` is
/// 1..bit width (a full-width shift yields 0, or the sign for signed).
inline fn shrLanes(comptime T: type, src: u128, acc: u128, shift: u8, signed: bool, accumulate: bool) u128 {
    const bits = @bitSizeOf(T);
    const lanes = 128 / bits;
    const V = @Vector(lanes, T);
    const S = std.math.Log2Int(T);
    const I = @Int(.signed, bits);
    const VI = @Vector(lanes, I);
    const s: V = @bitCast(src);
    const shifted: V = if (signed) blk: {
        const amount: S = @intCast(@min(shift, bits - 1));
        const si: VI = @bitCast(s);
        break :blk @bitCast(si >> @as(@Vector(lanes, S), @splat(amount)));
    } else if (shift >= bits) @splat(0) else s >> @as(@Vector(lanes, S), @splat(@as(S, @intCast(shift))));
    if (!accumulate) return @bitCast(shifted);
    const a: V = @bitCast(acc);
    return @bitCast(a +% shifted);
}

fn vectorByte(value: u128, index: usize) u8 {
    return @truncate((value >> @intCast(index * 8)) & 0xff);
}

fn setVectorByte(value: *u128, index: usize, byte: u8) void {
    const shift: u7 = @intCast(index * 8);
    value.* &= ~(@as(u128, 0xff) << shift);
    value.* |= @as(u128, byte) << shift;
}

/// `value` clamped to the range of a signed `bits`-bit integer.
fn clampSigned(value: i128, bits: u7) i128 {
    const min = -(@as(i128, 1) << @intCast(bits - 1));
    const max = (@as(i128, 1) << @intCast(bits - 1)) - 1;
    return @max(min, @min(max, value));
}

/// RecipEstimate(): `a` in 256..511 represents [0.5, 1.0) in steps of 1/512;
/// returns 1/a in 256..511 representing [1.0, 2.0).
fn recipEstimate(a_in: u32) u32 {
    const a = a_in * 2 + 1;
    const b = (@as(u32, 1) << 19) / a;
    return (b + 1) / 2;
}

/// RecipSqrtEstimate(): `a` in 128..511 represents [0.25, 1.0); returns
/// 1/sqrt(a) in 256..511 representing [1.0, 2.0).
fn recipSqrtEstimate(a_in: u32) u32 {
    var a: u64 = a_in;
    if (a < 256) {
        a = a * 2 + 1;
    } else {
        a = (a >> 1) << 1;
        a = (a + 1) * 2;
    }
    var b: u64 = 512;
    while (a * (b + 1) * (b + 1) < (1 << 28)) b += 1;
    return @intCast((b + 1) / 2);
}

/// FPRecipEstimate, FPRSqrtEstimate and FPRecpX (FPCR.FZ and FPCR.DN clear).
fn floatEstimate(comptime F: type, kind: Cpu.FloatEstimate, raw: u64, mode: FloatToIntRound) u64 {
    const bits = @bitSizeOf(F);
    const exp_bits = if (F == f64) 11 else 8;
    const frac_bits = bits - exp_bits - 1;
    const U = @Int(.unsigned, bits);
    const op: U = @truncate(raw);
    const sign: U = op & (@as(U, 1) << (bits - 1));
    const exp_mask: U = (@as(U, 1) << exp_bits) - 1;
    const exponent: U = (op >> frac_bits) & exp_mask;
    const fraction: U = op & ((@as(U, 1) << frac_bits) - 1);
    const quiet: U = @as(U, 1) << (frac_bits - 1);
    const inf: U = exp_mask << frac_bits;
    if (exponent == exp_mask and fraction != 0) return op | quiet; // NaN, quietened
    switch (kind) {
        .exponent => {
            if (exponent == 0) return sign | ((exp_mask - 1) << frac_bits);
            return sign | ((~exponent & exp_mask) << frac_bits);
        },
        .recip => {
            if (exponent == exp_mask) return sign; // +-inf -> +-0
            if (exponent == 0 and fraction == 0) return sign | inf;
            // 52-bit fraction, as the pseudocode works in double precision.
            var frac52: u64 = @as(u64, fraction) << (52 - frac_bits);
            var exp: i32 = @intCast(exponent);
            if (exp == 0) {
                // Too small: the reciprocal overflows.
                if ((frac52 >> 50) == 0) {
                    const to_inf = switch (mode) {
                        .nearest_even, .nearest_away => true,
                        .plus => sign == 0,
                        .minus => sign != 0,
                        .zero => false,
                    };
                    return if (to_inf) sign | inf else sign | (inf - 1);
                }
                if ((frac52 >> 51) == 0) {
                    exp = -1;
                    frac52 = (frac52 << 2) & ((1 << 52) - 1);
                } else {
                    frac52 = (frac52 << 1) & ((1 << 52) - 1);
                }
            }
            const scaled: u32 = @intCast((1 << 8) | (frac52 >> 44));
            var result_exp: i32 = (if (F == f64) @as(i32, 2045) else 253) - exp;
            const estimate = recipEstimate(scaled);
            var out_frac: u64 = @as(u64, estimate & 0xff) << 44;
            if (result_exp == 0) {
                out_frac = (1 << 51) | (out_frac >> 1);
            } else if (result_exp == -1) {
                out_frac = (1 << 50) | (out_frac >> 2);
                result_exp = 0;
            }
            return sign | (@as(U, @intCast(result_exp)) << frac_bits) | @as(U, @intCast(out_frac >> (52 - frac_bits)));
        },
        .rsqrt => {
            if (exponent == 0 and fraction == 0) return sign | inf;
            if (sign != 0) return inf | quiet; // default NaN
            if (exponent == exp_mask) return 0;
            var frac52: u64 = @as(u64, fraction) << (52 - frac_bits);
            var exp: i32 = @intCast(exponent);
            if (exp == 0) {
                while ((frac52 >> 51) == 0) {
                    frac52 = (frac52 << 1) & ((1 << 52) - 1);
                    exp -= 1;
                }
                frac52 = (frac52 << 1) & ((1 << 52) - 1);
            }
            const scaled: u32 = if ((exp & 1) == 0)
                @intCast((1 << 8) | (frac52 >> 44))
            else
                @intCast((1 << 7) | (frac52 >> 45));
            const result_exp: i32 = @divFloor((if (F == f64) @as(i32, 3068) else 380) - exp, 2);
            const estimate = recipSqrtEstimate(scaled);
            return (@as(U, @intCast(result_exp)) << frac_bits) | (@as(U, estimate & 0xff) << (frac_bits - 8));
        },
    }
}

/// FCVT/FCVTL/FCVTN between half, single and double precision (FPCR.DN
/// clear). A NaN is FPConvertNaN'ed: sign and the top fraction bits kept,
/// quietened. The host does not do that everywhere: x86_64 without F16C
/// converts half precision in compiler_rt, which keeps a NaN signalling.
/// FCVT/FCVTL/FCVTN: convertFloatBits, or under a non-default FPCR (with
/// AHP for half precision) aarch64_fp.zig.
fn convertFloatBitsFpcr(comptime Src: type, comptime Dst: type, fpcr: u64, bits: u64) u64 {
    if (fp.special(fpcr)) return fp.convert(Src, Dst, fp.Env.fromFpcr(fpcr), bits & maskForBits(@bitSizeOf(Src)));
    return convertFloatBits(Src, Dst, bits);
}

fn convertFloatBits(comptime Src: type, comptime Dst: type, bits: u64) u64 {
    const src_bits = @bitSizeOf(Src);
    const raw = bits & maskForBits(src_bits);
    const value = floatFromLane(Src, raw);
    if (!std.math.isNan(value)) return laneFromFloat(Dst, @floatCast(value));
    const src_mantissa = std.math.floatMantissaBits(Src);
    const dst_mantissa = std.math.floatMantissaBits(Dst);
    const frac = raw & ((@as(u64, 1) << src_mantissa) - 1);
    const dst_frac = if (dst_mantissa >= src_mantissa) frac << (dst_mantissa - src_mantissa) else frac >> (src_mantissa - dst_mantissa);
    const sign = (raw >> (src_bits - 1)) << (@bitSizeOf(Dst) - 1);
    const exponent = ((@as(u64, 1) << std.math.floatExponentBits(Dst)) - 1) << dst_mantissa;
    return sign | exponent | dst_frac | (@as(u64, 1) << (dst_mantissa - 1));
}

/// Double to single precision rounded to odd (FCVTXN): truncate, then set
/// the lowest bit if the conversion was inexact.
fn convertToSingleRoundOdd(value: f64) u32 {
    if (std.math.isNan(value) or std.math.isInf(value)) return @intCast(convertFloatBits(f64, f32, @bitCast(value)));
    var single: f32 = @floatCast(value);
    if (@abs(@as(f64, single)) > @abs(value)) {
        // Rounded away from zero: step one unit towards zero (inf -> max).
        single = @bitCast(@as(u32, @bitCast(single)) - 1);
    }
    var bits: u32 = @bitCast(single);
    if (@as(f64, single) != value) bits |= 1;
    return bits;
}

/// Carry-less (GF(2) polynomial) product of two bytes.
/// The host's own cryptographic instructions, when the build target has
/// them (an AArch64 host: Apple silicon Macs and iPhones): one guest crypto
/// instruction runs as the same host instruction. The software versions
/// below are the fallback and the specification.
const host_crypto = struct {
    const has = builtin.cpu.arch == .aarch64;
    // Every Apple AArch64 CPU (A7 on) has AES, PMULL, SHA1 and SHA256, even
    // when the build targets the baseline CPU (the iOS library does).
    const apple = has and builtin.os.tag.isDarwin();
    const aes = has and (apple or std.Target.aarch64.featureSetHas(builtin.cpu.features, .aes));
    const sha2 = has and (apple or std.Target.aarch64.featureSetHas(builtin.cpu.features, .sha2));
    // SHA512 (with SHA3, A13/M1 on): known at build time, or asked of the
    // kernel once on Apple hosts.
    const sha512_static = has and std.Target.aarch64.featureSetHas(builtin.cpu.features, .sha3);
    var sha512_probe = std.atomic.Value(u8).init(0); // 0 unknown, 1 no, 2 yes

    inline fn sha512() bool {
        if (sha512_static) return true;
        if (!apple) return false;
        const known = sha512_probe.load(.monotonic);
        if (known != 0) return known == 2;
        return probeSha512();
    }

    fn probeSha512() bool {
        var value: i32 = 0;
        var len: usize = @sizeOf(i32);
        const ok = std.c.sysctlbyname("hw.optional.armv8_2_sha512", &value, &len, null, 0) == 0 and value != 0;
        sha512_probe.store(if (ok) 2 else 1, .monotonic);
        return ok;
    }
    const V = @Vector(2, u64);

    /// `d` is both the destination and an input (the accumulator forms).
    inline fn op2(comptime template: []const u8, d: u128, n: u128) u128 {
        return @bitCast(asm (".arch_extension aes\n.arch_extension sha2\n.arch_extension sha3\n" ++ template
            : [d] "=w" (-> V),
            : [d_in] "0" (@as(V, @bitCast(d))),
              [n] "w" (@as(V, @bitCast(n))),
        ));
    }

    inline fn op3(comptime template: []const u8, d: u128, n: u128, m: u128) u128 {
        return @bitCast(asm (".arch_extension aes\n.arch_extension sha2\n.arch_extension sha3\n" ++ template
            : [d] "=w" (-> V),
            : [d_in] "0" (@as(V, @bitCast(d))),
              [n] "w" (@as(V, @bitCast(n))),
              [m] "w" (@as(V, @bitCast(m))),
        ));
    }
};

fn carrylessMultiply64(lhs: u64, rhs: u64) u128 {
    var result: u128 = 0;
    var bits = rhs;
    var shifted: u128 = lhs;
    while (bits != 0) : (bits >>= 1) {
        if (bits & 1 != 0) result ^= shifted;
        shifted <<= 1;
    }
    return result;
}

fn gfMultiply(lhs: u8, rhs: u8) u8 {
    var a = lhs;
    var b = rhs;
    var result: u8 = 0;
    while (b != 0) : (b >>= 1) {
        if (b & 1 != 0) result ^= a;
        a = (a << 1) ^ (if (a & 0x80 != 0) @as(u8, 0x1b) else 0);
    }
    return result;
}

fn aesSbox(comptime inverse: bool) [256]u8 {
    @setEvalBranchQuota(20_000);
    // Powers of the generator 3 give the multiplicative inverse as
    // 3^(255 - log a); the affine transform follows.
    var exp: [255]u8 = undefined;
    var log: [256]u8 = undefined;
    var power: u8 = 1;
    for (0..255) |i| {
        exp[i] = power;
        log[power] = @intCast(i);
        power = gfMultiply(power, 3);
    }
    var forward: [256]u8 = undefined;
    for (0..256) |index| {
        const inv: u8 = if (index == 0) 0 else exp[(255 - @as(usize, log[index])) % 255];
        forward[index] = inv ^ std.math.rotl(u8, inv, 1) ^ std.math.rotl(u8, inv, 2) ^
            std.math.rotl(u8, inv, 3) ^ std.math.rotl(u8, inv, 4) ^ 0x63;
    }
    if (!inverse) return forward;
    var backward: [256]u8 = undefined;
    for (forward, 0..) |value, index| backward[value] = @intCast(index);
    return backward;
}

const aes_sbox = aesSbox(false);
const aes_inv_sbox = aesSbox(true);

/// The state's byte i is row i % 4 of column i / 4; ShiftRows rotates row r
/// left by r columns.
fn aesShiftRows(state: u128, inverse: bool) u128 {
    const in: [16]u8 = @bitCast(state);
    var out: [16]u8 = undefined;
    for (0..16) |i| {
        const shift = 4 * (i % 4);
        out[i] = in[if (inverse) (i + 16 - shift) % 16 else (i + shift) % 16];
    }
    return @bitCast(out);
}

fn aesSubBytes(state: u128, box: *const [256]u8) u128 {
    var bytes: [16]u8 = @bitCast(state);
    for (&bytes) |*byte| byte.* = box[byte.*];
    return @bitCast(bytes);
}

fn aesMixColumns(state: u128, inverse: bool) u128 {
    const in: [16]u8 = @bitCast(state);
    const coeffs: [4]u8 = if (inverse) .{ 14, 11, 13, 9 } else .{ 2, 3, 1, 1 };
    var out: [16]u8 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            var acc: u8 = 0;
            for (0..4) |k| acc ^= gfMultiply(coeffs[(k + 4 - row) % 4], in[col * 4 + k]);
            out[col * 4 + row] = acc;
        }
    }
    return @bitCast(out);
}

fn lane32(value: u128, index: u7) u32 {
    return @truncate(value >> (index * 32));
}

/// SHA1C (op 0, choose), SHA1P (op 1, parity), SHA1M (op 2, majority).
fn sha1Hash(abcd: u128, e_in: u32, w: u128, op: u3) u128 {
    var x = abcd;
    var y = e_in;
    for (0..4) |index| {
        const b = lane32(x, 1);
        const c = lane32(x, 2);
        const d = lane32(x, 3);
        const t = switch (op) {
            0 => ((c ^ d) & b) ^ d,
            1 => b ^ c ^ d,
            else => (b & c) | ((b | c) & d),
        };
        y +%= std.math.rotl(u32, lane32(x, 0), 5) +% t +% lane32(w, @intCast(index));
        x = (x & ~(@as(u128, 0xffff_ffff) << 32)) | (@as(u128, std.math.rotl(u32, b, 30)) << 32);
        // ROL(Y:X, 32) over the 160-bit concatenation.
        const top = lane32(x, 3);
        x = (x << 32) | y;
        y = top;
    }
    return x;
}

fn sha1ScheduleUpdate1(d: u128, n: u128) u128 {
    const t = d ^ (n >> 32);
    var result: u128 = 0;
    for (0..4) |index| {
        var lane = std.math.rotl(u32, lane32(t, @intCast(index)), 1);
        if (index == 3) lane ^= std.math.rotl(u32, lane32(t, 0), 2);
        result |= @as(u128, lane) << @intCast(index * 32);
    }
    return result;
}

fn sha256Hash(x_in: u128, y_in: u128, w: u128, part1: bool) u128 {
    var x = x_in;
    var y = y_in;
    const ror = std.math.rotr;
    for (0..4) |index| {
        const choose = ((lane32(y, 1) ^ lane32(y, 2)) & lane32(y, 0)) ^ lane32(y, 2);
        const majority = (lane32(x, 0) & lane32(x, 1)) | ((lane32(x, 0) | lane32(x, 1)) & lane32(x, 2));
        const y0 = lane32(y, 0);
        const sigma1 = ror(u32, y0, 6) ^ ror(u32, y0, 11) ^ ror(u32, y0, 25);
        const t = lane32(y, 3) +% sigma1 +% choose +% lane32(w, @intCast(index));
        const x0 = lane32(x, 0);
        const sigma0 = ror(u32, x0, 2) ^ ror(u32, x0, 13) ^ ror(u32, x0, 22);
        const x3 = t +% lane32(x, 3);
        const y3 = t +% sigma0 +% majority;
        // ROL(Y:X, 32) over the 256-bit concatenation.
        x = (x << 32) | y3;
        y = (y << 32) | x3;
    }
    return if (part1) x else y;
}

fn sha256ScheduleUpdate0(d: u128, n: u128) u128 {
    const t = (n << 96) | (d >> 32);
    var result: u128 = 0;
    for (0..4) |index| {
        const elt = lane32(t, @intCast(index));
        const sigma = std.math.rotr(u32, elt, 7) ^ std.math.rotr(u32, elt, 18) ^ (elt >> 3);
        result |= @as(u128, sigma +% lane32(d, @intCast(index))) << @intCast(index * 32);
    }
    return result;
}

fn sha256ScheduleUpdate1(d: u128, n: u128, m: u128) u128 {
    const t0 = (m << 96) | (n >> 32);
    var t1 = m >> 64;
    var result: u128 = 0;
    for (0..4) |index| {
        if (index == 2) t1 = result;
        const elt = lane32(t1, @intCast(index % 2));
        const sigma = std.math.rotr(u32, elt, 17) ^ std.math.rotr(u32, elt, 19) ^ (elt >> 10);
        const lane = sigma +% lane32(d, @intCast(index)) +% lane32(t0, @intCast(index));
        result |= @as(u128, lane) << @intCast(index * 32);
    }
    return result;
}

fn rotl1(value: u64) u64 {
    return std.math.rotl(u64, value, 1);
}

fn lanes64Map(value: u128, comptime f: fn (u64) u64) u128 {
    return (@as(u128, f(@truncate(value >> 64))) << 64) | f(@truncate(value));
}

fn hi64(value: u128) u64 {
    return @truncate(value >> 64);
}

fn lo64(value: u128) u64 {
    return @truncate(value);
}

fn join64(hi: u64, lo: u64) u128 {
    return (@as(u128, hi) << 64) | lo;
}

fn sha512Sigma1(x: u64) u64 {
    return std.math.rotr(u64, x, 14) ^ std.math.rotr(u64, x, 18) ^ std.math.rotr(u64, x, 41);
}

fn sha512Sigma0(x: u64) u64 {
    return std.math.rotr(u64, x, 28) ^ std.math.rotr(u64, x, 34) ^ std.math.rotr(u64, x, 39);
}

/// SHA512H Qd, Qn, Vm.2D: W = Vd, X = Vn, Y = Vm.
fn sha512Hash(w: u128, x: u128, y: u128) u128 {
    const y_hi = hi64(y);
    var hi = (y_hi & lo64(x)) ^ (~y_hi & hi64(x));
    hi = hi +% sha512Sigma1(y_hi) +% hi64(w);
    const t = hi +% lo64(y);
    var lo = (t & y_hi) ^ (~t & lo64(x));
    lo = lo +% sha512Sigma1(t) +% lo64(w);
    return join64(hi, lo);
}

/// SHA512H2 Qd, Qn, Vm.2D: W = Vd, X = Vn, Y = Vm.
fn sha512Hash2(w: u128, x: u128, y: u128) u128 {
    const y_hi = hi64(y);
    const y_lo = lo64(y);
    var hi = (lo64(x) & y_hi) ^ (lo64(x) & y_lo) ^ (y_hi & y_lo);
    hi = hi +% sha512Sigma0(y_lo) +% hi64(w);
    var lo = (hi & y_lo) ^ (hi & y_hi) ^ (y_hi & y_lo);
    lo = lo +% sha512Sigma0(hi) +% lo64(w);
    return join64(hi, lo);
}

fn sha512LowerSigma0(x: u64) u64 {
    return std.math.rotr(u64, x, 1) ^ std.math.rotr(u64, x, 8) ^ (x >> 7);
}

fn sha512LowerSigma1(x: u64) u64 {
    return std.math.rotr(u64, x, 19) ^ std.math.rotr(u64, x, 61) ^ (x >> 6);
}

/// SHA512SU0 Vd.2D, Vn.2D: W = Vd, X = Vn.
fn sha512ScheduleUpdate0(w: u128, x: u128) u128 {
    return join64(hi64(w) +% sha512LowerSigma0(lo64(x)), lo64(w) +% sha512LowerSigma0(hi64(w)));
}

/// SHA512SU1 Vd.2D, Vn.2D, Vm.2D: W = Vd, X = Vn, Y = Vm.
fn sha512ScheduleUpdate1(w: u128, x: u128, y: u128) u128 {
    return join64(
        hi64(w) +% sha512LowerSigma1(hi64(x)) +% hi64(y),
        lo64(w) +% sha512LowerSigma1(lo64(x)) +% lo64(y),
    );
}

/// FJCVTZS: the double truncated toward zero, modulo 2^32 (JavaScript's
/// ToInt32); `exact` (the Z flag) when the double is an int32 exactly and not
/// -0, a NaN or a subnormal (per Arm A64 FPToFixedJS, +subnormal clears Z even
/// when FPCR.FZ flushes it to +0.0: `sign == '0' && value == 0.0 && !IsZero(op<51:0>)`).
fn javascriptToInt32(bits: u64, flush_to_zero: bool) struct { value: u32, exact: bool } {
    _ = flush_to_zero;
    const negative = bits >> 63 != 0;
    const biased: u11 = @truncate(bits >> 52);
    const fraction = bits & ((@as(u64, 1) << 52) - 1);
    if (biased == 0x7ff) return .{ .value = 0, .exact = false };
    if (biased < 1023) return .{ .value = 0, .exact = biased == 0 and fraction == 0 and !negative };
    const mantissa = fraction | (@as(u64, 1) << 52);
    const shift: i32 = @as(i32, biased) - 1075;
    var magnitude: u64 = undefined;
    var inexact = false;
    if (shift >= 0) {
        magnitude = if (shift >= 64) 0 else mantissa << @intCast(shift);
    } else {
        magnitude = mantissa >> @intCast(-shift);
        inexact = mantissa & ((@as(u64, 1) << @intCast(-shift)) - 1) != 0;
    }
    const low: u32 = @truncate(magnitude);
    const value = if (negative) 0 -% low else low;
    const unbiased = @as(i32, biased) - 1023;
    const in_range = unbiased < 31 or (unbiased == 31 and negative and fraction == 0);
    return .{ .value = value, .exact = in_range and !inexact };
}

fn polynomialMultiply8(lhs: u8, rhs: u8) u64 {
    var product: u64 = 0;
    for (0..8) |bit| {
        if ((rhs >> @intCast(bit)) & 1 != 0) product ^= @as(u64, lhs) << @intCast(bit);
    }
    return product;
}

/// Lane `index` of `value` as a signed or unsigned integer.
fn laneInt(value: u128, index: usize, elem_bits: u7, signed: bool) i128 {
    const raw = vectorElement(value, index, elem_bits);
    return if (signed) signedInt(raw, @intCast(elem_bits)) else @intCast(raw);
}

/// The low `elem_bits` bits of `value` (two's complement).
fn truncateLane(value: i128, elem_bits: u7) u64 {
    return @as(u64, @truncate(@as(u128, @bitCast(value)))) & maskForBits(elem_bits);
}

/// `value` clamped to the signed or unsigned range of an `elem_bits` lane.
fn saturateLane(value: i128, elem_bits: u7, signed: bool) u64 {
    const min: i128 = if (signed) -(@as(i128, 1) << @intCast(elem_bits - 1)) else 0;
    const max: i128 = if (signed) (@as(i128, 1) << @intCast(elem_bits - 1)) - 1 else (@as(i128, 1) << @intCast(elem_bits)) - 1;
    return truncateLane(@max(min, @min(max, value)), elem_bits);
}

/// `value << shift` for |value| < 2^64 and shift < 64, clamped so it cannot
/// overflow i128 (anything that large saturates every lane width anyway).
fn saturatingShiftLeft(value: i128, shift: u7) i128 {
    if (shift == 0 or value == 0) return value;
    const limit: u7 = 126 - shift;
    if ((@abs(value) >> limit) != 0) return if (value < 0) -(@as(i128, 1) << 126) else @as(i128, 1) << 126;
    return value << shift;
}

const ByElementOperand = struct { rm: u5, index: usize };

/// Rm and lane index of an integer "by element" instruction: for 16-bit lanes
/// Rm is 4 bits and the index is H:L:M; for 32-bit lanes Rm is M:Rm and the
/// index is H:L.
fn byElementOperand(insn: u32, size: u3) ByElementOperand {
    const h = (insn >> 11) & 1;
    const l = (insn >> 21) & 1;
    const m = (insn >> 20) & 1;
    if (size == 1) return .{ .rm = @intCast((insn >> 16) & 0xf), .index = @intCast((h << 2) | (l << 1) | m) };
    return .{ .rm = @intCast((insn >> 16) & 0x1f), .index = @intCast((h << 1) | l) };
}

fn floatFromLane(comptime F: type, bits: u64) F {
    return @bitCast(@as(@Int(.unsigned, @bitSizeOf(F)), @truncate(bits)));
}

fn laneFromFloat(comptime F: type, value: F) u64 {
    return @as(@Int(.unsigned, @bitSizeOf(F)), @bitCast(value));
}

/// FMAX/FMIN/FMAXNM/FMINNM of one lane; FZ flushes the operands and DN
/// replaces a NaN result.
fn floatMinMaxLane(comptime F: type, fpcr: u64, lhs_in: u64, rhs_in: u64, op: FloatMinMaxOp, numeric_nan: bool) u64 {
    var lhs = lhs_in;
    var rhs = rhs_in;
    if (fp.special(fpcr)) {
        const env = fp.Env.fromFpcr(fpcr);
        lhs = fp.flushInput(F, env, lhs);
        rhs = fp.flushInput(F, env, rhs);
        const result: u64 = if (F == f64) floatMinMaxBits64(lhs, rhs, op, numeric_nan) else floatMinMaxBits32(@truncate(lhs), @truncate(rhs), op, numeric_nan);
        return fp.nanResult(F, env, result);
    }
    return if (F == f64) floatMinMaxBits64(lhs, rhs, op, numeric_nan) else floatMinMaxBits32(@truncate(lhs), @truncate(rhs), op, numeric_nan);
}

/// acc + lhs*rhs (or acc - lhs*rhs) with a single rounding.
fn fusedMulAddBits(comptime F: type, fpcr: u64, lhs_bits: u64, rhs_bits: u64, acc_bits: u64, subtract: bool) u64 {
    const sign = signBit(@bitSizeOf(F));
    return fusedMulAdd(F, fpcr, acc_bits, if (subtract) lhs_bits ^ sign else lhs_bits, rhs_bits);
}

/// FPMulAdd: addend + op1*op2 with a single rounding and AArch64 NaN
/// results. A quiet NaN addend with inf * 0 gives the default NaN.
fn fusedMulAdd(comptime F: type, fpcr: u64, addend_bits: u64, op1_bits: u64, op2_bits: u64) u64 {
    if (fp.special(fpcr)) return fp.mulAdd(F, fp.Env.fromFpcr(fpcr), addend_bits, op1_bits, op2_bits, 0);
    const addend = floatFromLane(F, addend_bits);
    const op1 = floatFromLane(F, op1_bits);
    const op2 = floatFromLane(F, op2_bits);
    if (processNaNs(F, &.{ addend_bits, op1_bits, op2_bits })) |nan| {
        const addend_quiet_nan = std.math.isNan(addend) and nan == addend_bits;
        if (addend_quiet_nan and infTimesZero(F, op1, op2)) return defaultNaN(F);
        return nan;
    }
    return laneFromFloat(F, armResult(F, mulAddExact(F, op1, op2, addend)));
}

/// Whether @mulAdd compiles to a fused multiply-add instruction. Without
/// one it calls compiler_rt's software fma, which is not exact: Zig 0.17's
/// f64 fma returns NaN when the product is far below the addend (it scales
/// the addend by the exponent gap, overflowing it to inf), and its f32 fma
/// rounds twice (through f64).
const host_has_fma = switch (builtin.target.cpu.arch) {
    .aarch64, .aarch64_be => true,
    .x86_64, .x86 => std.Target.x86.featureSetHas(builtin.target.cpu.features, .fma),
    else => false,
};

/// x*y + z rounded once to nearest even (FPCR.RMode is not modelled for
/// arithmetic), on every host. NaN operands are the caller's business.
inline fn mulAddExact(comptime F: type, x: F, y: F, z: F) F {
    if (host_has_fma) return @mulAdd(F, x, y, z);
    return softMulAdd(F, x, y, z);
}

/// FMA in integer arithmetic: the exact product and sum in a 200-bit window
/// below the larger operand's top bit, anything further down folded into a
/// sticky bit, then rounded once.
fn softMulAdd(comptime F: type, x: F, y: F, z: F) F {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return x * y + z;
    // A finite product cannot change an infinite addend (x * y may overflow).
    if (std.math.isInf(z) or std.math.isNan(z)) return z;
    // The product is an exact zero: +-0 + z follows the IEEE sign rules.
    if (x == 0 or y == 0) return x * y + z;

    const window = 200;
    const product_sig = @as(u256, softFloatSig(F, x)) * softFloatSig(F, y);
    const product_exp = softFloatExp(F, x) + softFloatExp(F, y);
    const product_neg = std.math.signbit(x) != std.math.signbit(y);
    if (z == 0) return softRound(F, product_neg, product_sig, product_exp);

    const addend_sig: u256 = softFloatSig(F, z);
    const addend_exp = softFloatExp(F, z);
    const addend_neg = std.math.signbit(z);
    const top = @max(product_exp + softBitLen(product_sig), addend_exp + softBitLen(addend_sig));
    const base = top - window;
    const product = softAlign(product_sig, product_exp - base);
    const addend = softAlign(addend_sig, addend_exp - base);
    if (product_neg == addend_neg) return softRound(F, product_neg, product + addend, base);
    if (product == addend) return 0.0;
    if (product > addend) return softRound(F, product_neg, product - addend, base);
    return softRound(F, addend_neg, addend - product, base);
}

/// Integer significand of a finite F (value = sig * 2^exp).
fn softFloatSig(comptime F: type, value: F) u64 {
    const mantissa_bits = std.math.floatMantissaBits(F);
    const bits: u64 = laneFromFloat(F, value);
    const frac = bits & ((@as(u64, 1) << mantissa_bits) - 1);
    return if (softBiasedExp(F, bits) == 0) frac else frac | (@as(u64, 1) << mantissa_bits);
}

fn softFloatExp(comptime F: type, value: F) i32 {
    const biased = softBiasedExp(F, laneFromFloat(F, value));
    const bias = (1 << (std.math.floatExponentBits(F) - 1)) - 1;
    return @as(i32, @max(biased, 1)) - bias - std.math.floatMantissaBits(F);
}

fn softBiasedExp(comptime F: type, bits: u64) i32 {
    const mask = (@as(u64, 1) << std.math.floatExponentBits(F)) - 1;
    return @intCast((bits >> std.math.floatMantissaBits(F)) & mask);
}

fn softBitLen(value: u256) i32 {
    return 256 - @as(i32, @clz(value));
}

/// value * 2^shift; a negative shift folds the bits it drops into bit 0
/// (sticky), which keeps the final rounding exact as long as bit 0 is at
/// least two bits below the rounding position.
fn softAlign(value: u256, shift: i32) u256 {
    if (shift >= 0) return value << @intCast(shift);
    if (shift <= -256) return @intFromBool(value != 0);
    const right: u8 = @intCast(-shift);
    const lost = value & ((@as(u256, 1) << right) - 1);
    return (value >> right) | @intFromBool(lost != 0);
}

/// (-1)^neg * mag * 2^exp (mag != 0) rounded to nearest even as an F.
fn softRound(comptime F: type, neg: bool, mag: u256, exp: i32) F {
    const mantissa_bits = std.math.floatMantissaBits(F);
    const exponent_bits = std.math.floatExponentBits(F);
    const bias = (1 << (exponent_bits - 1)) - 1;
    const Bits = @Int(.unsigned, @bitSizeOf(F));
    const sign: Bits = if (neg) @as(Bits, 1) << (@bitSizeOf(F) - 1) else 0;
    const len = softBitLen(mag);
    var lead = exp + len - 1;
    const normal = lead >= 1 - bias;
    // Bits of `mag` below the result's last significand bit.
    const shift: i32 = if (normal) len - (mantissa_bits + 1) else (1 - bias - mantissa_bits) - exp;
    var q: u256 = undefined;
    if (shift <= 0) {
        q = mag << @intCast(-shift);
    } else if (shift > len) {
        q = 0; // below half the smallest subnormal
    } else {
        const s: u8 = @intCast(shift);
        q = mag >> s;
        const rem = mag & ((@as(u256, 1) << s) - 1);
        const half = @as(u256, 1) << (s - 1);
        if (rem > half or (rem == half and q & 1 == 1)) q += 1;
    }
    var bits: Bits = undefined;
    if (normal) {
        if (q == @as(u256, 1) << (mantissa_bits + 1)) {
            q >>= 1;
            lead += 1;
        }
        const biased = lead + bias;
        if (biased >= (1 << exponent_bits) - 1) return @bitCast(sign | (@as(Bits, (1 << exponent_bits) - 1) << mantissa_bits));
        bits = (@as(Bits, @intCast(biased)) << mantissa_bits) | @as(Bits, @intCast(q & ((@as(u256, 1) << mantissa_bits) - 1)));
    } else {
        // Up to 2^mantissa_bits, which is the smallest normal's encoding.
        bits = @intCast(q);
    }
    return @bitCast(sign | bits);
}

/// FPProcessNaNs with FPCR.DN clear: the first signalling NaN operand, else
/// the first quiet NaN operand, quietened; null when no operand is a NaN.
/// Host float arithmetic does not choose the same NaN everywhere (x86_64
/// keeps the first operand, and the optimizer may commute or negate
/// operands), so operations resolve NaN operands with this first.
fn processNaNs(comptime F: type, operands: []const u64) ?u64 {
    const bits = @bitSizeOf(F);
    const quiet: u64 = @as(u64, 1) << (std.math.floatMantissaBits(F) - 1);
    for (operands) |operand| {
        const value: u64 = operand & maskForBits(bits);
        if (std.math.isNan(floatFromLane(F, value)) and (value & quiet) == 0) return value | quiet;
    }
    for (operands) |operand| {
        const value: u64 = operand & maskForBits(bits);
        if (std.math.isNan(floatFromLane(F, value))) return value;
    }
    return null;
}

/// FSQRT: a NaN operand is quietened; the square root of a negative number
/// is the default NaN. That case is decided from the operand: x86_64 makes a
/// negative NaN, and since LLVM may give a NaN result any NaN bits it folds
/// "NaN result -> default NaN" (armResult) on @sqrt's result away in
/// optimized builds.
fn armSqrt(comptime F: type, fpcr: u64, value: F) F {
    if (fp.special(fpcr)) return floatFromLane(F, fp.sqrt(F, fp.Env.fromFpcr(fpcr), laneFromFloat(F, value)));
    if (processNaNs(F, &.{laneFromFloat(F, value)})) |nan| return floatFromLane(F, nan);
    if (value < 0) return floatFromLane(F, defaultNaN(F));
    return @sqrt(value);
}

fn defaultNaN(comptime F: type) u64 {
    return laneFromFloat(F, std.math.nan(F));
}

/// A NaN computed from non-NaN operands (inf - inf, 0 * inf, sqrt(-1)) is
/// the default NaN; x86_64 produces a negative one.
inline fn armResult(comptime F: type, value: F) F {
    return if (std.math.isNan(value)) std.math.nan(F) else value;
}

fn infTimesZero(comptime F: type, lhs: F, rhs: F) bool {
    return (std.math.isInf(lhs) and rhs == 0) or (lhs == 0 and std.math.isInf(rhs));
}

fn floatThreeSame(comptime F: type, fpcr: u64, op: Cpu.FloatThreeSameOp, lhs_in: u64, rhs_in: u64, acc_bits: u64) u64 {
    var lhs_bits = lhs_in;
    var rhs_bits = rhs_in;
    if (fp.special(fpcr)) {
        const env = fp.Env.fromFpcr(fpcr);
        switch (op) {
            .mulx => return fp.mul(F, env, lhs_bits, rhs_bits, true),
            .recps => return fp.recipStep(F, env, lhs_bits, rhs_bits),
            .rsqrts => return fp.rsqrtStep(F, env, lhs_bits, rhs_bits),
            // Compares see flushed operands; FMLA/FMLS and min/max handle
            // FPCR themselves.
            .acge, .acgt, .eq, .ge, .gt => {
                lhs_bits = fp.flushInput(F, env, lhs_bits);
                rhs_bits = fp.flushInput(F, env, rhs_bits);
            },
            else => {},
        }
    }
    const lhs = floatFromLane(F, lhs_bits);
    const rhs = floatFromLane(F, rhs_bits);
    const all_ones = maskForBits(@bitSizeOf(F));
    return switch (op) {
        .fmla => fusedMulAddBits(F, fpcr, lhs_bits, rhs_bits, acc_bits, false),
        .fmls => fusedMulAddBits(F, fpcr, lhs_bits, rhs_bits, acc_bits, true),
        .max => floatMinMaxLane(F, fpcr, lhs_bits, rhs_bits, .max, false),
        .min => floatMinMaxLane(F, fpcr, lhs_bits, rhs_bits, .min, false),
        .maxnm => floatMinMaxLane(F, fpcr, lhs_bits, rhs_bits, .max, true),
        .minnm => floatMinMaxLane(F, fpcr, lhs_bits, rhs_bits, .min, true),
        .mulx => if (processNaNs(F, &.{ lhs_bits, rhs_bits })) |nan|
            nan
        else if (infTimesZero(F, lhs, rhs))
            laneFromFloat(F, if (std.math.signbit(lhs) != std.math.signbit(rhs)) @as(F, -2.0) else @as(F, 2.0))
        else
            laneFromFloat(F, lhs * rhs),
        // FRECPS/FRSQRTS negate the first operand before looking at NaNs.
        .recps => if (processNaNs(F, &.{ lhs_bits ^ signBit(@bitSizeOf(F)), rhs_bits })) |nan|
            nan
        else if (infTimesZero(F, lhs, rhs))
            laneFromFloat(F, 2.0)
        else
            laneFromFloat(F, mulAddExact(F, -lhs, rhs, 2.0)),
        .rsqrts => if (processNaNs(F, &.{ lhs_bits ^ signBit(@bitSizeOf(F)), rhs_bits })) |nan|
            nan
        else if (infTimesZero(F, lhs, rhs))
            laneFromFloat(F, 1.5)
        else
            laneFromFloat(F, reciprocalSqrtStep(F, lhs, rhs)),
        .acge => if (!std.math.isNan(lhs) and !std.math.isNan(rhs) and @abs(lhs) >= @abs(rhs)) all_ones else 0,
        .acgt => if (!std.math.isNan(lhs) and !std.math.isNan(rhs) and @abs(lhs) > @abs(rhs)) all_ones else 0,
        .eq => if (lhs == rhs) all_ones else 0,
        .ge => if (lhs >= rhs) all_ones else 0,
        .gt => if (lhs > rhs) all_ones else 0,
    };
}

/// (3 - lhs*rhs) / 2 rounded once. Halving the larger-magnitude operand is
/// exact (when it is tiny the product cannot affect the rounded result).
fn reciprocalSqrtStep(comptime F: type, lhs: F, rhs: F) F {
    if (@abs(lhs) >= @abs(rhs)) return mulAddExact(F, -lhs * 0.5, rhs, 1.5);
    return mulAddExact(F, -lhs, rhs * 0.5, 1.5);
}

fn floatPairwise(comptime F: type, fpcr: u64, op: Cpu.FloatPairwiseOp, a: u64, b: u64) u64 {
    return switch (op) {
        .add => laneFromFloat(F, Cpu.VectorFloatBinaryOp.add.apply(F, fpcr, floatFromLane(F, a), floatFromLane(F, b))),
        .max => floatMinMaxLane(F, fpcr, a, b, .max, false),
        .min => floatMinMaxLane(F, fpcr, a, b, .min, false),
        .maxnm => floatMinMaxLane(F, fpcr, a, b, .max, true),
        .minnm => floatMinMaxLane(F, fpcr, a, b, .min, true),
    };
}

/// value / 2^fbits, rounded once to F.
fn fixedToFloat(comptime F: type, fpcr: u64, value: i128, fbits: u7) F {
    if (fp.special(fpcr)) return floatFromLane(F, fp.fromInt(F, fp.Env.fromFpcr(fpcr), value, fbits));
    return std.math.ldexp(@as(F, @floatFromInt(value)), -@as(i32, fbits));
}

/// value * 2^fbits rounded with `mode` and saturated to a `width`-bit integer.
fn floatToFixed(comptime F: type, fpcr: u64, value_in: F, fbits: u7, mode: FloatToIntRound, width: u8, unsigned: bool) u64 {
    const value = if (fp.special(fpcr)) floatFromLane(F, fp.flushInput(F, fp.Env.fromFpcr(fpcr), laneFromFloat(F, value_in))) else value_in;
    if (std.math.isNan(value)) return 0;
    const rounded = roundedFloat(F, std.math.ldexp(value, @as(i32, fbits)), mode);
    return if (unsigned) unsignedIntFromFloat(F, rounded, width) else signedIntFromFloat(F, rounded, width);
}

fn vectorElement(value: u128, index: usize, elem_bits: u7) u64 {
    return @truncate((value >> @intCast(index * @as(usize, elem_bits))) & maskForBits(elem_bits));
}

fn setVectorElement(value: *u128, index: usize, elem_bits: u7, elem: u64) void {
    const shift: u7 = @intCast(index * @as(usize, elem_bits));
    const mask = @as(u128, maskForBits(elem_bits)) << shift;
    value.* = (value.* & ~mask) | ((@as(u128, elem) << shift) & mask);
}

fn vectorActiveMask(q: bool) u128 {
    return if (q) std.math.maxInt(u128) else std.math.maxInt(u64);
}

fn vectorLaneCount(q: bool, elem_bits: u7) usize {
    return (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
}

fn countLeadingZeros(value: u64, width: u7) u64 {
    var count: u64 = 0;
    var bit: u7 = width;
    while (bit > 0) {
        bit -= 1;
        if (((value >> @intCast(bit)) & 1) != 0) break;
        count += 1;
    }
    return count;
}

fn replicateElement(elem: u64, elem_bits: u7) u128 {
    const elem_mask = maskForBits(elem_bits);
    const masked = elem & elem_mask;
    var value: u128 = 0;
    const lanes: usize = 128 / @as(usize, elem_bits);
    for (0..lanes) |index| value |= @as(u128, masked) << @intCast(index * @as(usize, elem_bits));
    return value;
}

fn vector4x32(a: u32, b: u32, c: u32, d: u32) u128 {
    return @as(u128, a) |
        (@as(u128, b) << 32) |
        (@as(u128, c) << 64) |
        (@as(u128, d) << 96);
}

fn asimdImmConst(imm8: u8, cmode: u4, op: bool) u64 {
    var imm: u32 = imm8;
    switch (cmode) {
        0, 1 => {},
        2, 3 => imm <<= 8,
        4, 5 => imm <<= 16,
        6, 7 => imm <<= 24,
        8, 9 => imm |= imm << 16,
        10, 11 => imm = (imm << 8) | (imm << 24),
        12 => imm = (imm << 8) | 0xff,
        13 => imm = (imm << 16) | 0xffff,
        14 => {
            if (op) {
                var imm64: u64 = 0;
                for (0..8) |index| {
                    if ((imm8 & (@as(u8, 1) << @intCast(index))) != 0) {
                        imm64 |= @as(u64, 0xff) << @intCast(index * 8);
                    }
                }
                return imm64;
            }
            imm |= (imm << 8) | (imm << 16) | (imm << 24);
        },
        15 => {
            if (op) {
                var imm64 = @as(u64, imm8 & 0x3f) << 48;
                if ((imm8 & 0x80) != 0) imm64 |= 0x8000_0000_0000_0000;
                imm64 |= if ((imm8 & 0x40) != 0) 0x3fc0_0000_0000_0000 else 0x4000_0000_0000_0000;
                return imm64;
            }
            imm = (@as(u32, imm8 & 0x80) << 24) |
                (@as(u32, imm8 & 0x3f) << 19) |
                if ((imm8 & 0x40) != 0) (@as(u32, 0x1f) << 25) else (@as(u32, 1) << 30);
        },
    }
    if (op) imm = ~imm;
    return @as(u64, imm) | (@as(u64, imm) << 32);
}

fn decodeVectorLoadStoreBytes(size: u3, opc: u32) ?u8 {
    if (size == 0 and (opc == 2 or opc == 3)) return 16;
    if (opc == 0 or opc == 1) return @as(u8, 1) << size;
    return null;
}

fn vectorLoadStoreIsLoad(size: u3, opc: u32) bool {
    return if (size == 0 and (opc == 2 or opc == 3)) opc == 3 else opc == 1;
}

fn float64IsNan(bits: u64) bool {
    return (bits & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000 and (bits & 0x000f_ffff_ffff_ffff) != 0;
}

fn float32IsNan(bits: u32) bool {
    return (bits & 0x7f80_0000) == 0x7f80_0000 and (bits & 0x007f_ffff) != 0;
}

const FloatMinMaxOp = enum { min, max };

fn floatMinMaxBits64(lhs_bits: u64, rhs_bits: u64, op: FloatMinMaxOp, numeric_nan: bool) u64 {
    const lhs_nan = float64IsNan(lhs_bits);
    const rhs_nan = float64IsNan(rhs_bits);
    if (lhs_nan or rhs_nan) {
        const quiet: u64 = 0x0008_0000_0000_0000;
        const lhs_snan = lhs_nan and (lhs_bits & quiet) == 0;
        const rhs_snan = rhs_nan and (rhs_bits & quiet) == 0;
        // FMINNM/FMAXNM prefer the number over a quiet NaN.
        if (numeric_nan and !lhs_snan and !rhs_snan) {
            if (!lhs_nan) return lhs_bits;
            if (!rhs_nan) return rhs_bits;
        }
        // Otherwise the first signalling, then the first quiet NaN, quietened.
        if (lhs_snan) return lhs_bits | quiet;
        if (rhs_snan) return rhs_bits | quiet;
        return if (lhs_nan) lhs_bits else rhs_bits;
    }
    const lhs: f64 = @bitCast(lhs_bits);
    const rhs: f64 = @bitCast(rhs_bits);
    if (lhs == rhs) {
        return switch (op) {
            .min => if ((lhs_bits & (1 << 63)) != 0) lhs_bits else rhs_bits,
            .max => if ((lhs_bits & (1 << 63)) == 0) lhs_bits else rhs_bits,
        };
    }
    return switch (op) {
        .min => if (lhs < rhs) lhs_bits else rhs_bits,
        .max => if (lhs > rhs) lhs_bits else rhs_bits,
    };
}

fn floatMinMaxBits32(lhs_bits: u32, rhs_bits: u32, op: FloatMinMaxOp, numeric_nan: bool) u32 {
    const lhs_nan = float32IsNan(lhs_bits);
    const rhs_nan = float32IsNan(rhs_bits);
    if (lhs_nan or rhs_nan) {
        const quiet: u32 = 0x0040_0000;
        const lhs_snan = lhs_nan and (lhs_bits & quiet) == 0;
        const rhs_snan = rhs_nan and (rhs_bits & quiet) == 0;
        // FMINNM/FMAXNM prefer the number over a quiet NaN.
        if (numeric_nan and !lhs_snan and !rhs_snan) {
            if (!lhs_nan) return lhs_bits;
            if (!rhs_nan) return rhs_bits;
        }
        // Otherwise the first signalling, then the first quiet NaN, quietened.
        if (lhs_snan) return lhs_bits | quiet;
        if (rhs_snan) return rhs_bits | quiet;
        return if (lhs_nan) lhs_bits else rhs_bits;
    }
    const lhs: f32 = @bitCast(lhs_bits);
    const rhs: f32 = @bitCast(rhs_bits);
    if (lhs == rhs) {
        return switch (op) {
            .min => if ((lhs_bits & (1 << 31)) != 0) lhs_bits else rhs_bits,
            .max => if ((lhs_bits & (1 << 31)) == 0) lhs_bits else rhs_bits,
        };
    }
    return switch (op) {
        .min => if (lhs < rhs) lhs_bits else rhs_bits,
        .max => if (lhs > rhs) lhs_bits else rhs_bits,
    };
}

fn vfpExpandImm64(imm8: u8) u64 {
    const sign = @as(u64, (imm8 >> 7) & 1) << 63;
    const b = (imm8 >> 6) & 1;
    const exp = (@as(u64, 1 - b) << 10) | (if (b != 0) @as(u64, 0xff) << 2 else 0) | @as(u64, (imm8 >> 4) & 0x3);
    const frac = @as(u64, imm8 & 0xf) << 48;
    return sign | (exp << 52) | frac;
}

fn vfpExpandImm32(imm8: u8) u32 {
    const sign = @as(u32, (imm8 >> 7) & 1) << 31;
    const b = (imm8 >> 6) & 1;
    const exp = (@as(u32, 1 - b) << 7) | (if (b != 0) @as(u32, 0x1f) << 2 else 0) | @as(u32, (imm8 >> 4) & 0x3);
    const frac = @as(u32, imm8 & 0xf) << 19;
    return sign | (exp << 23) | frac;
}

fn signedIntFromFloat(comptime Float: type, value: Float, width: u8) u64 {
    if (std.math.isNan(value)) return 0;
    if (width == 64) {
        const min_value: Float = @floatFromInt(std.math.minInt(i64));
        const max_value: Float = @floatFromInt(std.math.maxInt(i64));
        if (value <= min_value) return @bitCast(@as(i64, std.math.minInt(i64)));
        if (value >= max_value) return @bitCast(@as(i64, std.math.maxInt(i64)));
        return @bitCast(@as(i64, @intFromFloat(value)));
    }
    const min_value: Float = @floatFromInt(std.math.minInt(i32));
    const max_value: Float = @floatFromInt(std.math.maxInt(i32));
    if (value <= min_value) return @as(u32, @bitCast(@as(i32, std.math.minInt(i32))));
    if (value >= max_value) return @as(u32, @bitCast(@as(i32, std.math.maxInt(i32))));
    return @as(u32, @bitCast(@as(i32, @intFromFloat(value))));
}

fn unsignedIntFromFloat(comptime Float: type, value: Float, width: u8) u64 {
    if (std.math.isNan(value) or value <= 0) return 0;
    if (width == 64) {
        const max_value: Float = @floatFromInt(std.math.maxInt(u64));
        if (value >= max_value) return std.math.maxInt(u64);
        return @intFromFloat(value);
    }
    const max_value: Float = @floatFromInt(std.math.maxInt(u32));
    if (value >= max_value) return std.math.maxInt(u32);
    return @intFromFloat(value);
}

fn roundedFloat(comptime Float: type, value: Float, mode: FloatToIntRound) Float {
    // FRINT* quieten a signalling NaN. The host's floor/ceil/trunc do not
    // when they are compiler_rt calls (x86_64 without SSE4.1).
    if (std.math.isNan(value)) return floatFromLane(Float, processNaNs(Float, &.{laneFromFloat(Float, value)}).?);
    return switch (mode) {
        .nearest_even => roundNearestEven(Float, value),
        .nearest_away => roundNearestAway(Float, value),
        .minus => @floor(value),
        .plus => @ceil(value),
        .zero => @trunc(value),
    };
}

fn roundNearestEven(comptime Float: type, value: Float) Float {
    if (value == std.math.inf(Float) or value == -std.math.inf(Float)) return value;
    const lower = @floor(value);
    const upper = @ceil(value);
    if (lower == upper) return value;
    const lower_distance = value - lower;
    const upper_distance = upper - value;
    if (lower_distance < upper_distance) return lower;
    if (lower_distance > upper_distance) return upper;
    return if (@mod(lower, @as(Float, 2.0)) == 0) lower else upper;
}

fn roundNearestAway(comptime Float: type, value: Float) Float {
    if (value == std.math.inf(Float) or value == -std.math.inf(Float)) return value;
    // value - trunc(value) is exact, unlike value + 0.5 near 2^mantissa.
    const truncated = @trunc(value);
    if (@abs(value - truncated) < 0.5) return truncated;
    return truncated + std.math.copysign(@as(Float, 1.0), value);
}

fn depositBits(original: u64, field: u64, pos: u6, len: u7) u64 {
    const mask = maskForBits(len) << pos;
    return (original & ~mask) | ((field << pos) & mask);
}

fn signedInt(value: u64, width: u8) i128 {
    const masked = value & maskForWidth(width);
    const positive: i128 = @intCast(masked);
    if ((masked & signBit(width)) == 0) return positive;
    return positive - (@as(i128, 1) << @intCast(width));
}

fn saturatingSignedAddSub(lhs: u64, rhs: u64, width: u7, subtract: bool) u64 {
    const lhs_signed = signedInt(lhs, width);
    const rhs_signed = signedInt(rhs, width);
    const raw = if (subtract) lhs_signed - rhs_signed else lhs_signed + rhs_signed;
    const min = -(@as(i128, 1) << @intCast(width - 1));
    const max = (@as(i128, 1) << @intCast(width - 1)) - 1;
    const clamped = @max(min, @min(max, raw));
    if (clamped >= 0) return @intCast(clamped);
    return @as(u64, @truncate(@as(u128, @bitCast(clamped)))) & maskForBits(width);
}

fn saturatingDoublingMultiplyHigh(lhs: u64, rhs: u64, width: u7, rounding: bool) u64 {
    var raw = signedInt(lhs, width) * signedInt(rhs, width) * 2;
    if (rounding) raw += @as(i128, 1) << @intCast(width - 1);
    const shifted = raw >> @intCast(width);
    const min = -(@as(i128, 1) << @intCast(width - 1));
    const max = (@as(i128, 1) << @intCast(width - 1)) - 1;
    const clamped = @max(min, @min(max, shifted));
    if (clamped >= 0) return @intCast(clamped);
    return @as(u64, @truncate(@as(u128, @bitCast(clamped)))) & maskForBits(width);
}

const TranslationParams = struct {
    ttbr: u64,
    input_bits: u7,
    addr_bits: u7,
    select: u1,
    epd: bool,
    stride: u7,
};

fn inputBitsFromTsz(raw_tsz: u6) u7 {
    const tsz = @max(@as(u6, 16), @min(raw_tsz, @as(u6, 39)));
    return 64 - @as(u7, tsz);
}

fn translationStride(using64k: bool, using16k: bool) u7 {
    if (using64k) return 13;
    if (using16k) return 11;
    return 9;
}

fn validVaForRegion(vaddr: u64, input_bits: u7, addr_bits: u7, select: u1) bool {
    if (input_bits >= addr_bits) return true;
    const top_width: u7 = addr_bits - input_bits;
    const top = (vaddr >> @intCast(input_bits)) & maskForBits(top_width);
    return if (select == 0) top == 0 else top == maskForBits(top_width);
}

fn translationStartLevel(input_bits: u7, stride: u7) ?u3 {
    if (input_bits < 4) return null;
    const raw = 4 - @divTrunc(@as(i16, input_bits) - 4, @as(i16, stride));
    if (raw < 0 or raw > 3) return null;
    return @intCast(raw);
}

fn shiftValue(value: u64, width: u8, shift_type: u2, amount: u6) u64 {
    const masked = value & maskForWidth(width);
    if (amount == 0) return masked;
    return switch (shift_type) {
        0 => (masked << amount) & maskForWidth(width),
        1 => masked >> amount,
        2 => @bitCast(@as(i64, @bitCast(masked << @intCast(64 - width))) >> @intCast(@as(u8, amount) + 64 - width)),
        3 => rotateRight(masked, amount, width),
    };
}

fn rotateRight(value: u64, amount: u6, width: u8) u64 {
    const mask = maskForWidth(width);
    const rot: u6 = @intCast(@as(u7, amount) % @as(u7, @intCast(width)));
    if (rot == 0) return value & mask;
    const left: u6 = @intCast(width - rot);
    return ((value >> rot) | (value << left)) & mask;
}

fn decodeLogicalImmediate(width: u8, n: u1, immr: u6, imms: u6) ?u64 {
    if (width == 32 and n != 0) return null;
    const selector = (@as(u32, n) << 6) | (~@as(u32, imms) & 0x3f);
    const len = highestSetBit7(selector) orelse return null;
    if (len == 0) return null;
    const levels = (@as(u32, 1) << @intCast(len)) - 1;
    const s = @as(u32, imms) & levels;
    const r = @as(u32, immr) & levels;
    if (s == levels) return null;
    const esize: u8 = @as(u8, 1) << @intCast(len);
    const pattern = rotateRight(maskForBits(@intCast(s + 1)), @intCast(r), esize);
    var out: u64 = 0;
    var pos: u8 = 0;
    while (pos < width) : (pos += esize) {
        out |= pattern << @intCast(pos);
    }
    return out & maskForWidth(width);
}

const BitfieldMasks = struct {
    wmask: u64,
    tmask: u64,
};

fn decodeBitfieldMasks(width: u8, n: u1, immr: u6, imms: u6) ?BitfieldMasks {
    if (width == 32 and (n != 0 or immr >= 32 or imms >= 32)) return null;
    if (width == 64 and n != 1) return null;
    const selector = (@as(u32, n) << 6) | (~@as(u32, imms) & 0x3f);
    const len = highestSetBit7(selector) orelse return null;
    const levels = (@as(u32, 1) << @intCast(len)) - 1;
    const s = @as(u32, imms) & levels;
    const r = @as(u32, immr) & levels;
    const diff = (s -% r) & levels;
    const esize: u8 = @as(u8, 1) << @intCast(len);
    const wmask = replicatePattern(rotateRight(maskForBits(@intCast(s + 1)), @intCast(r), esize), esize, width);
    const tmask = replicatePattern(maskForBits(@intCast(diff + 1)), esize, width);
    return .{
        .wmask = wmask,
        .tmask = tmask,
    };
}

fn replicatePattern(pattern: u64, esize: u8, width: u8) u64 {
    const masked = pattern & maskForBits(@intCast(esize));
    var out: u64 = 0;
    var pos: u8 = 0;
    while (pos < width) : (pos += esize) {
        out |= masked << @intCast(pos);
    }
    return out & maskForWidth(width);
}

fn extendRegister(value: u64, option: u3, width: u8) ?u64 {
    return switch (option) {
        0 => value & 0xff,
        1 => value & 0xffff,
        2 => value & 0xffff_ffff,
        3 => value & maskForWidth(width),
        4 => signExtend(value, 8),
        5 => signExtend(value, 16),
        6 => signExtend(value, 32),
        7 => signExtend(value, @intCast(width)),
    };
}

fn extendRegOffset(value: u64, option: u3, shift: u3) ?u64 {
    if (option != 2 and option != 3 and option != 6 and option != 7) return null;
    const extended = extendRegister(value, option, 64).?;
    return extended << @intCast(shift);
}

fn highestSetBit7(value: u32) ?u4 {
    var i: u4 = 7;
    while (i > 0) {
        i -= 1;
        if (((value >> i) & 1) != 0) return i;
    }
    return null;
}

fn signedDiv(dividend: u64, divisor: u64, width: u8) u64 {
    if (width == 32) {
        const a: i32 = @bitCast(@as(u32, @truncate(dividend)));
        const b: i32 = @bitCast(@as(u32, @truncate(divisor)));
        if (a == std.math.minInt(i32) and b == -1) return @as(u32, @bitCast(a));
        return @as(u32, @bitCast(@divTrunc(a, b)));
    }
    const a: i64 = @bitCast(dividend);
    const b: i64 = @bitCast(divisor);
    if (a == std.math.minInt(i64) and b == -1) return @bitCast(a);
    return @bitCast(@divTrunc(a, b));
}

fn reverseBits(value: u64, width: u8) u64 {
    return @bitReverse(value) >> @intCast(64 - width);
}

fn reverseBytes(value: u64, width: u8) u64 {
    const reversed = @byteSwap(value);
    return if (width == 64) reversed else (reversed >> 32) & maskForWidth(width);
}

fn reverseBytes16(value: u64, width: u8) u64 {
    var out: u64 = 0;
    var pos: u8 = 0;
    while (pos < width) : (pos += 16) {
        const half = (value >> @intCast(pos)) & 0xffff;
        out |= (((half & 0xff) << 8) | (half >> 8)) << @intCast(pos);
    }
    return out & maskForWidth(width);
}

fn reverseBytes32(value: u64) u64 {
    const lo = @as(u64, @byteSwap(@as(u32, @truncate(value))));
    const hi = @as(u64, @byteSwap(@as(u32, @truncate(value >> 32))));
    return (hi << 32) | lo;
}

fn countLeadingSignBits(value: u64, width: u8) u64 {
    const sign = (value & signBit(width)) != 0;
    var count: u64 = 0;
    var bit = width - 1;
    while (bit > 0) {
        bit -= 1;
        if ((((value >> @intCast(bit)) & 1) != 0) != sign) break;
        count += 1;
    }
    return count;
}

fn writeInsn(ram: []u8, addr: u64, insn: u32) void {
    const offset: usize = @intCast(addr - boot.ram_base_addr);
    std.mem.writeInt(u32, ram[offset..][0..4], insn, .little);
}

fn testMemory() !struct { low: []u8, ram: []u8, mem: memory.MachineMemory } {
    const allocator = std.testing.allocator;
    const low = try allocator.alloc(u8, @intCast(boot.low_ram_size));
    errdefer allocator.free(low);
    const ram = try allocator.alloc(u8, 16 * 1024);
    errdefer allocator.free(ram);
    @memset(low, 0);
    @memset(ram, 0);
    return .{
        .low = low,
        .ram = ram,
        .mem = .{ .low_ram = low, .ram = ram },
    };
}

test "aarch64 hot kernel preempt helper fast path" {
    if (!cpu_profile_options.kernel_helper_fastpath_enabled or
        cpu_profile_options.enabled or
        cpu_profile_options.runtime_debug_trace_enabled)
    {
        return error.SkipZigTest;
    }

    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);

    var block = DecodedBlock{};
    block.len = hot_kernel_preempt_helper_insns.len;
    inline for (hot_kernel_preempt_helper_insns, 0..) |insn, index| {
        block.insns[index] = Cpu.decodeInsnPayload(insn);
    }

    var cpu = Cpu.init(0, 0);
    const per_cpu_addr: u64 = 0x100;
    cpu.tpidr_el1 = per_cpu_addr -% hot_kernel_preempt_helper_percpu_base;
    cpu.sp_el0 = 0x200;
    cpu.regs[30] = 0x1234_5678_9abc_def0;
    try fixture.mem.writeInt(u32, per_cpu_addr, 0xdead_beef);
    try fixture.mem.writeInt(u32, cpu.sp_el0 + 8, 7);

    const steps = cpu.runKernelPreemptHelperFast(&fixture.mem, &block, hot_kernel_preempt_helper_steps) orelse return error.FastPathDidNotRun;
    try std.testing.expectEqual(hot_kernel_preempt_helper_steps, steps);
    try std.testing.expectEqual(hot_kernel_preempt_helper_steps, cpu.insn_counter);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), cpu.pc);
    try std.testing.expectEqual(@as(u64, 0xdead_beef), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 7), cpu.regs[1]);
    try std.testing.expectEqual(hot_kernel_preempt_helper_percpu_base, cpu.regs[3]);

    var wrapper_block = DecodedBlock{};
    wrapper_block.len = hot_kernel_preempt_wrapper_one_arg_insns.len;
    inline for (hot_kernel_preempt_wrapper_one_arg_insns, 0..) |insn, index| {
        wrapper_block.insns[index] = Cpu.decodeInsnPayload(insn);
    }
    cpu.regs[30] = 0x0fed_cba9_8765_4321;
    const wrapper_steps = cpu.runKernelPreemptWrapperFast(
        &fixture.mem,
        &wrapper_block,
        hot_kernel_preempt_wrapper_one_arg_steps,
        hot_kernel_preempt_wrapper_one_arg_insns,
        hot_kernel_preempt_wrapper_one_arg_ret_pc,
        hot_kernel_preempt_wrapper_one_arg_steps,
    ) orelse return error.FastPathDidNotRun;
    try std.testing.expectEqual(hot_kernel_preempt_wrapper_one_arg_steps, wrapper_steps);
    try std.testing.expectEqual(hot_kernel_preempt_helper_steps + hot_kernel_preempt_wrapper_one_arg_steps, cpu.insn_counter);
    try std.testing.expectEqual(@as(u64, 0x0fed_cba9_8765_4321), cpu.pc);
    try std.testing.expectEqual(@as(u64, 0xdead_beef), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 7), cpu.regs[1]);
    try std.testing.expectEqual(hot_kernel_preempt_helper_percpu_base, cpu.regs[3]);

    try fixture.mem.writeInt(u32, cpu.sp_el0 + 8, 0);
    try std.testing.expect(cpu.runKernelPreemptHelperFast(&fixture.mem, &block, hot_kernel_preempt_helper_steps) == null);
}

test "aarch64 move add sub and flags" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd282_4680);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf2b5_79a0);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9100_1401);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xf100_1422);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(@as(u64, 0xabcd_1234), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0xabcd_1239), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 0xabcd_1234), cpu.regs[2]);
    try std.testing.expect((cpu.nzcv & flag_z) == 0);
    try std.testing.expect((cpu.nzcv & flag_c) != 0);
}

test "aarch64 branches and compare branch" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1400_0002);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd280_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd280_0040);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xb400_0040);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xd280_0061);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xd280_0081);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(@as(u64, 2), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[1]);
}

test "aarch64 load store register and pair" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[2] = 0x1122_3344_5566_7788;
    cpu.regs[5] = boot.ram_base_addr + 128;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xf900_04a2);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf940_04a6);
    cpu.regs[0] = 0xaa;
    cpu.regs[1] = 0xbb;
    cpu.sp = boot.ram_base_addr + 256;
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xa9bf_07e0);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xa8c1_0fe4);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(cpu.regs[2], cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0xaa), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0xbb), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 256), cpu.sp);
}

test "aarch64 ldpsw sign-extends word pair" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x300;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    try fixture.mem.writeInt(u32, data + 20, 0xffff_ff80);
    try fixture.mem.writeInt(u32, data + 24, 0x0000_007f);
    writeInsn(fixture.ram, boot.ram_base_addr, 0x6942_9003);

    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ff80), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0x7f), cpu.regs[4]);
}

test "aarch64 load store indexed and register offset" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x400;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    cpu.regs[2] = 24;
    try fixture.mem.writeInt(u64, data + 24, 0x1111_2222_3333_4444);
    cpu.regs[4] = data;
    cpu.regs[5] = 4;
    try fixture.mem.writeInt(u64, data + 32, 0x5555_6666_7777_8888);
    cpu.regs[11] = data;
    cpu.regs[12] = 3;
    try fixture.mem.writeInt(u32, data + 12, 0xaabb_ccdd);
    cpu.regs[14] = data + 64;
    cpu.regs[15] = @as(u32, @bitCast(@as(i32, -2)));
    try fixture.mem.writeInt(u64, data + 48, 0x9999_aaaa_bbbb_cccc);
    cpu.regs[6] = 0x1234_5678_9abc_def0;
    cpu.regs[7] = data + 80;
    cpu.regs[9] = data + 88;
    try fixture.mem.writeInt(u64, data + 104, 0x0102_0304_0506_0708);
    cpu.regs[16] = 0xfeed_beef;
    cpu.regs[17] = data + 120;
    cpu.regs[19] = data + 124;
    try fixture.mem.writeInt(u8, data + 124, 0x7e);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xf862_6820);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf865_7883);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xb86c_596a);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xf86f_d9cd);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xf800_84e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xf841_0d28);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0xb81f_ce30);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x3840_1672);

    try cpu.runFor(&fixture.mem, 8);
    try std.testing.expectEqual(@as(u64, 0x1111_2222_3333_4444), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0xaabb_ccdd), cpu.regs[10]);
    try std.testing.expectEqual(@as(u64, 0x9999_aaaa_bbbb_cccc), cpu.regs[13]);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), try fixture.mem.readInt(u64, data + 80, .read));
    try std.testing.expectEqual(@as(u64, data + 88), cpu.regs[7]);
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), cpu.regs[8]);
    try std.testing.expectEqual(@as(u64, data + 104), cpu.regs[9]);
    try std.testing.expectEqual(@as(u32, 0xfeed_beef), try fixture.mem.readInt(u32, data + 116, .read));
    try std.testing.expectEqual(@as(u64, data + 116), cpu.regs[17]);
    try std.testing.expectEqual(@as(u64, 0x7e), cpu.regs[18]);
    try std.testing.expectEqual(@as(u64, data + 125), cpu.regs[19]);
}

test "aarch64 decoded pair store loop trace" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x500;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.regs[3] = 32;
    cpu.regs[4] = 0;
    cpu.regs[6] = 0x0102_0304_0506_0708;
    cpu.regs[8] = data;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd100_2067);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf827_6906);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd100_4063);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xf823_6906);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xeb03_009f);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x54ff_ff63);

    try cpu.runFor(&fixture.mem, 12);

    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 24), cpu.pc);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 8), cpu.regs[7]);
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try fixture.mem.readInt(u64, data + 0, .read));
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try fixture.mem.readInt(u64, data + 8, .read));
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try fixture.mem.readInt(u64, data + 16, .read));
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try fixture.mem.readInt(u64, data + 24, .read));
}

test "aarch64 decoded byte compare loop trace" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const lhs = boot.ram_base_addr + 0x600;
    const rhs = boot.ram_base_addr + 0x640;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.regs[1] = 0;
    cpu.regs[3] = lhs;
    cpu.regs[9] = rhs;
    @memcpy(fixture.ram[0x600..0x604], "abc\x00");
    @memcpy(fixture.ram[0x640..0x644], "abc\x00");

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x3861_6864);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x3861_6927);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6b07_009f);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x54ff_fd41);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x9100_0421);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x35ff_ff64);

    try cpu.runFor(&fixture.mem, 24);

    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 24), cpu.pc);
    try std.testing.expectEqual(@as(u64, 4), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[7]);
    try std.testing.expect((cpu.nzcv & flag_z) != 0);
}

test "aarch64 decoded u32 decimal loop trace" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x700;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.regs[4] = 10;
    cpu.regs[5] = 0;
    cpu.regs[8] = data;
    cpu.regs[13] = 1234;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd100_04a5);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xaa0d_03e9);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x2a09_03ed);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9100_3cae);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xd299_99af);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xf2b9_998f);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x9b0f_7dad);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0xd363_fdad);
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0x1b04_a5a9);
    writeInsn(fixture.ram, boot.ram_base_addr + 36, 0x321c_0529);
    writeInsn(fixture.ram, boot.ram_base_addr + 40, 0x382e_6909);
    writeInsn(fixture.ram, boot.ram_base_addr + 44, 0x35ff_fead);

    try cpu.runFor(&fixture.mem, 48);

    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 48), cpu.pc);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[13]);
    const bytes = try fixture.mem.slice(data + 11, 4, .read);
    try std.testing.expectEqualStrings("1234", bytes);
}

test "aarch64 load store unprivileged immediate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x500;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    cpu.regs[1] = data + 32;
    cpu.regs[2] = data + 64;
    try fixture.mem.writeInt(u64, data, 0xffff_ffff_ffff_ffff);
    try fixture.mem.writeInt(u64, data + 32, 0x1122_3344_5566_7788);
    try fixture.mem.writeInt(u64, data + 56, 0x9999_aaaa_bbbb_cccc);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xf800_081f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf840_0823);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xb840_0824);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x7840_0825);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x3840_0826);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xf81f_885f);
    try cpu.runFor(&fixture.mem, 6);

    try std.testing.expectEqual(@as(u64, 0), try fixture.mem.readInt(u64, data, .read));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0x5566_7788), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0x7788), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 0x88), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0), try fixture.mem.readInt(u64, data + 56, .read));
}

test "aarch64 minimal vector memset operations" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x600;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    cpu.regs[1] = 0xab;
    cpu.regs[4] = data + 0x20;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e01_0c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e08_3c01);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x3d80_0000);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x3c9f_0080);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xad01_0000);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(@as(u64, 0xabab_abab_abab_abab), cpu.regs[1]);
    for (0..64) |index| {
        try std.testing.expectEqual(@as(u8, 0xab), fixture.ram[0x600 + index]);
    }
}

test "aarch64 vector q-bit and element-size semantics" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[1] = std.math.maxInt(u128);
    cpu.vregs[2] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x1122_3344_5566_7788;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0e22_1c20);

    cpu.vregs[4] = (@as(u128, 0xcccc_cccc_cccc_cccc) << 64) | 0xaaaa_aaaa_aaaa_aaaa;
    cpu.vregs[5] = (@as(u128, 0xdddd_dddd_dddd_dddd) << 64) | 0x5555_5555_5555_5555;
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x2e25_1c83);

    cpu.vregs[9] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0807_0605_0403_0201;
    cpu.vregs[10] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0101_0101_0101_0101;
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x0e2a_8528);

    cpu.vregs[12] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0002_0000_0001_0000;
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x0e60_998b);

    cpu.vregs[14] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0004_0003_0002_0001;
    cpu.vregs[15] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0004_0000_0002_0009;
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x2e6f_8dcd);

    cpu.vregs[17] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0004_0003_0002_0001;
    cpu.vregs[18] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0005_0002_0002_0000;
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x2e72_3e30);

    cpu.vregs[20] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0807_0605_0403_0201;
    cpu.vregs[21] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x5046_3c32_2820_140a;
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x0e35_be93);

    cpu.vregs[23] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0008_0001_0007_0002;
    cpu.vregs[24] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0003_0009_0004_0005;
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x2e78_a6f6);

    cpu.vregs[26] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0008_0001_0007_0002;
    cpu.vregs[27] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0003_0009_0004_0005;
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0x2e7b_af59);

    cpu.vregs[28] = (@as(u128, std.math.maxInt(u64)) << 64) | 0xaaaa_aaaa_aaaa_aaaa;
    cpu.vregs[29] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x5555_5555_5555_5555;
    cpu.vregs[30] = (@as(u128, std.math.maxInt(u64)) << 64) | 0xffff_0000_ffff_0000;
    writeInsn(fixture.ram, boot.ram_base_addr + 36, 0x2ebe_1fbc);

    cpu.vregs[7] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0123_4567_89ab_cdef;
    writeInsn(fixture.ram, boot.ram_base_addr + 40, 0x0ea7_1ce6);

    cpu.vregs[31] = (@as(u128, std.math.maxInt(u64)) << 64) | 10;
    writeInsn(fixture.ram, boot.ram_base_addr + 44, 0x5eff_87f4);

    try cpu.runFor(&fixture.mem, 12);

    try std.testing.expectEqual(@as(u128, 0x1122_3344_5566_7788), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0xffff_ffff_ffff_ffff), cpu.vregs[3]);
    try std.testing.expectEqual(@as(u128, 0x0908_0706_0504_0302), cpu.vregs[8]);

    var expected_cmeqz: u128 = 0;
    setVectorElement(&expected_cmeqz, 0, 16, 0xffff);
    setVectorElement(&expected_cmeqz, 2, 16, 0xffff);
    try std.testing.expectEqual(expected_cmeqz, cpu.vregs[11]);

    var expected_cmeq: u128 = 0;
    setVectorElement(&expected_cmeq, 1, 16, 0xffff);
    setVectorElement(&expected_cmeq, 3, 16, 0xffff);
    try std.testing.expectEqual(expected_cmeq, cpu.vregs[13]);

    var expected_cmhs: u128 = 0;
    setVectorElement(&expected_cmhs, 0, 16, 0xffff);
    setVectorElement(&expected_cmhs, 1, 16, 0xffff);
    setVectorElement(&expected_cmhs, 2, 16, 0xffff);
    try std.testing.expectEqual(expected_cmhs, cpu.vregs[16]);

    try std.testing.expectEqual(@as(u128, 0x966e_481e_0f0b_0703), cpu.vregs[19]);

    var expected_umaxp: u128 = 0;
    setVectorElement(&expected_umaxp, 0, 16, 7);
    setVectorElement(&expected_umaxp, 1, 16, 8);
    setVectorElement(&expected_umaxp, 2, 16, 5);
    setVectorElement(&expected_umaxp, 3, 16, 9);
    try std.testing.expectEqual(expected_umaxp, cpu.vregs[22]);

    var expected_uminp: u128 = 0;
    setVectorElement(&expected_uminp, 0, 16, 2);
    setVectorElement(&expected_uminp, 1, 16, 1);
    setVectorElement(&expected_uminp, 2, 16, 4);
    setVectorElement(&expected_uminp, 3, 16, 3);
    try std.testing.expectEqual(expected_uminp, cpu.vregs[25]);

    const expected_bit = (0xaaaa_aaaa_aaaa_aaaa & ~@as(u64, 0xffff_0000_ffff_0000)) |
        (0x5555_5555_5555_5555 & 0xffff_0000_ffff_0000);
    try std.testing.expectEqual(@as(u128, expected_bit), cpu.vregs[28]);
    try std.testing.expectEqual(@as(u128, 0x0123_4567_89ab_cdef), cpu.vregs[6]);
    try std.testing.expectEqual(@as(u128, 20), cpu.vregs[20]);
}

test "aarch64 vector move immediate zero" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = std.math.maxInt(u128);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4f00_0400);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0), cpu.vregs[0]);
}

test "aarch64 vector duplicate selected element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = vector4x32(1, 2, 3, 4);
    cpu.vregs[4] = 0x0807_0605_0403_0201;
    cpu.vregs[6] = (@as(u128, 0x1122_3344_5566_7788) << 64) | 0x99aa_bbcc_ddee_ff00;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e1c_0400);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x0e05_0483);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4e18_04c5);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(vector4x32(4, 4, 4, 4), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0x0303_0303_0303_0303), cpu.vregs[3]);
    try std.testing.expectEqual((@as(u128, 0x1122_3344_5566_7788) << 64) | 0x1122_3344_5566_7788, cpu.vregs[5]);
}

test "aarch64 vector modified immediate byte and mvni" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4f00_e45f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6f00_0400);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(replicateElement(0x02, 8), cpu.vregs[31]);
    try std.testing.expectEqual(replicateElement(0xffff_ffff, 32), cpu.vregs[0]);
}

test "aarch64 fmov between general and scalar fp registers" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 0xffff_ffff_89ab_cdef;
    cpu.regs[6] = 0xdead_beef_cafe_babe;
    cpu.vregs[2] = 0x1122_3344_5566_7788;
    cpu.vregs[7] = 0x1111_2222_3333_4444;
    cpu.vregs[8] = (@as(u128, 0x8877_6655_4433_2211) << 64) | 0x99aa_bbcc_ddee_ff00;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e27_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e26_0043);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e27_03e4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e67_5005);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x9eaf_00c7);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x9eae_0109);
    try cpu.runFor(&fixture.mem, 6);

    try std.testing.expectEqual(@as(u128, 0x89ab_cdef), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u64, 0x5566_7788), cpu.regs[3]);
    try std.testing.expectEqual(@as(u128, 0), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 26.0))), @as(u64, @truncate(cpu.vregs[5])));
    try std.testing.expectEqual((@as(u128, 0xdead_beef_cafe_babe) << 64) | 0x1111_2222_3333_4444, cpu.vregs[7]);
    try std.testing.expectEqual(@as(u64, 0x8877_6655_4433_2211), cpu.regs[9]);
}

test "aarch64 vector move element to general register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[8] = (@as(u128, 0x1122_3344_5566_7788) << 64) | 0x99aa_bbcc_ddee_ff00;
    cpu.vregs[9] = (@as(u128, 0x5555_6666_7777_8888) << 64) | 0x1111_2222_3333_4444;
    cpu.vregs[11] = (@as(u128, 0x1514_1312_1110_0f0e) << 64) | 0x0d0c_0b0a_0908_0706;
    cpu.vregs[31] = 0xf3;
    cpu.vregs[1] = vector4x32(0, 0xffff_ff80, 0, 0);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e08_3d05);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e18_3d06);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x0e14_3d27);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x0e1b_3d6a);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x0e01_2ff3);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x4e0c_2c20);
    try cpu.runFor(&fixture.mem, 6);

    try std.testing.expectEqual(@as(u64, 0x99aa_bbcc_ddee_ff00), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0x7777_8888), cpu.regs[7]);
    try std.testing.expectEqual(@as(u64, 0x13), cpu.regs[10]);
    try std.testing.expectEqual(@as(u64, 0xffff_fff3), cpu.regs[19]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ff80), cpu.regs[0]);
}

test "aarch64 vector move element from general register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[3] = 0xffff_ffff_ffff_ffff_eeee_eeee_eeee_eeee;
    cpu.regs[9] = 0x1122_3344_5566_7788;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e03_1d23);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e0a_1d23);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4e1c_1d23);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4e18_1d23);
    try cpu.runFor(&fixture.mem, 4);

    var expected: u128 = 0xffff_ffff_ffff_ffff_eeee_eeee_eeee_eeee;
    setVectorElement(&expected, 1, 8, 0x88);
    setVectorElement(&expected, 2, 16, 0x7788);
    setVectorElement(&expected, 3, 32, 0x5566_7788);
    setVectorElement(&expected, 1, 64, 0x1122_3344_5566_7788);
    try std.testing.expectEqual(expected, cpu.vregs[3]);
}

test "aarch64 vector move element between vector registers" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[2] = 0x1122_3344_5566_7788_99aa_bbcc_ddee_ff00;
    cpu.vregs[3] = 0xffff_ffff_ffff_ffff_eeee_eeee_eeee_eeee;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e05_0443);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6e06_3443);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6e14_2443);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x6e18_0443);
    try cpu.runFor(&fixture.mem, 4);

    var expected: u128 = 0xffff_ffff_ffff_ffff_eeee_eeee_eeee_eeee;
    setVectorElement(&expected, 2, 8, 0x00);
    setVectorElement(&expected, 1, 16, 0x99aa);
    setVectorElement(&expected, 2, 32, 0xddee_ff00);
    setVectorElement(&expected, 1, 64, 0x99aa_bbcc_ddee_ff00);
    try std.testing.expectEqual(expected, cpu.vregs[3]);
}

test "aarch64 scalar move from vector element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = (@as(u128, 0x1122_3344_5566_7788) << 64) | 0x99aa_bbcc_ddee_ff00;
    cpu.vregs[30] = std.math.maxInt(u128);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x5e18_07fe);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x1122_3344_5566_7788), cpu.vregs[30]);
}

test "aarch64 fmov scalar immediate double small value" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e6d_1001);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 0.75))), @as(u64, @truncate(cpu.vregs[1])));
}

test "aarch64 fmov scalar register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0x1122_3344_5566_7788;
    cpu.vregs[1] = 0xffff_ffff_aabb_ccdd;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e60_400f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e20_4022);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0x1122_3344_5566_7788), cpu.vregs[15]);
    try std.testing.expectEqual(@as(u128, 0xaabb_ccdd), cpu.vregs[2]);
}

test "aarch64 scalar fp neg and sqrt" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 12.5)));
    cpu.vregs[1] = @as(u32, @bitCast(@as(f32, -4.25)));
    cpu.vregs[2] = @as(u64, @bitCast(@as(f64, 81.0)));
    cpu.vregs[3] = @as(u32, @bitCast(@as(f32, 16.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e61_4000);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e21_4021);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e61_c042);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e21_c063);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -12.5))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 4.25))), @as(u32, @truncate(cpu.vregs[1])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 9.0))), @as(u64, @truncate(cpu.vregs[2])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 4.0))), @as(u32, @truncate(cpu.vregs[3])));
}

test "aarch64 scalar fp fused multiply add variants" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, 2.0)));
    cpu.vregs[2] = @as(u64, @bitCast(@as(f64, 3.0)));
    cpu.vregs[3] = @as(u64, @bitCast(@as(f64, 4.0)));
    cpu.vregs[5] = @as(u64, @bitCast(@as(f64, 2.0)));
    cpu.vregs[6] = @as(u64, @bitCast(@as(f64, 3.0)));
    cpu.vregs[7] = @as(u64, @bitCast(@as(f64, 4.0)));
    cpu.vregs[9] = @as(u64, @bitCast(@as(f64, 2.0)));
    cpu.vregs[10] = @as(u64, @bitCast(@as(f64, 3.0)));
    cpu.vregs[11] = @as(u64, @bitCast(@as(f64, 4.0)));
    cpu.vregs[13] = @as(u64, @bitCast(@as(f64, 2.0)));
    cpu.vregs[14] = @as(u64, @bitCast(@as(f64, 3.0)));
    cpu.vregs[15] = @as(u64, @bitCast(@as(f64, 4.0)));
    cpu.vregs[21] = @as(u32, @bitCast(@as(f32, 2.0)));
    cpu.vregs[22] = @as(u32, @bitCast(@as(f32, 3.0)));
    cpu.vregs[23] = @as(u32, @bitCast(@as(f32, 4.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1f42_0c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1f46_9ca4);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1f6a_2d28);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1f6e_bdac);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x1f36_deb4);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 10.0))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -2.0))), @as(u64, @truncate(cpu.vregs[4])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -10.0))), @as(u64, @truncate(cpu.vregs[8])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 2.0))), @as(u64, @truncate(cpu.vregs[12])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 2.0))), @as(u32, @truncate(cpu.vregs[20])));
}

test "aarch64 scalar fp negated multiply" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, -4.0)));
    cpu.vregs[3] = @as(u64, @bitCast(@as(f64, 3.0)));
    cpu.vregs[4] = @as(u64, @bitCast(@as(f64, 5.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e60_8820);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e64_8862);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 10.0))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -15.0))), @as(u64, @truncate(cpu.vregs[2])));
}

test "aarch64 scalar fp multiply by element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[4] = @as(u32, @bitCast(@as(f32, 3.0)));
    setVectorElement(&cpu.vregs[0], 1, 32, @as(u32, @bitCast(@as(f32, 2.5))));
    cpu.vregs[6] = @as(u64, @bitCast(@as(f64, -3.0)));
    setVectorElement(&cpu.vregs[7], 1, 64, @as(u64, @bitCast(@as(f64, 4.5))));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x5fa0_9084);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x5fc7_98c5);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 7.5))), @as(u32, @truncate(cpu.vregs[4])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -13.5))), @as(u64, @truncate(cpu.vregs[5])));
}

test "aarch64 scalar fp min and max" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 3.0)));
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, -2.0)));
    cpu.vregs[4] = 0x7fc0_0001;
    cpu.vregs[5] = @as(u32, @bitCast(@as(f32, 5.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e61_4802);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e61_5800);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e25_7883);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e25_6886);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -2.0))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 3.0))), @as(u64, @truncate(cpu.vregs[2])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 5.0))), @as(u32, @truncate(cpu.vregs[3])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 5.0))), @as(u32, @truncate(cpu.vregs[6])));
}

test "aarch64 scalar fp conditional select" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.nzcv = flag_n;
    cpu.vregs[31] = @as(u64, @bitCast(@as(f64, 7.0)));
    cpu.vregs[30] = @as(u64, @bitCast(@as(f64, 11.0)));
    cpu.vregs[0] = @as(u32, @bitCast(@as(f32, 13.0)));
    cpu.vregs[1] = @as(u32, @bitCast(@as(f32, 17.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e7e_4fff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e21_5c02);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 7.0))), @as(u64, @truncate(cpu.vregs[31])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 17.0))), @as(u32, @truncate(cpu.vregs[2])));
}

test "aarch64 scalar fp precision convert" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = @as(u32, @bitCast(@as(f32, 1.5)));
    cpu.vregs[28] = @as(u64, @bitCast(@as(f64, -2.25)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e22_c3de);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e62_439d);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.5))), @as(u64, @truncate(cpu.vregs[30])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, -2.25))), @as(u32, @truncate(cpu.vregs[29])));
}

test "aarch64 scalar fp load abs compare and store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x740;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    try fixture.mem.writeInt(u64, data, 0xbff8_0000_0000_0000);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xfd40_0000);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e60_c001);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e61_2020);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e60_2008);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xfd00_0001);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(data, cpu.regs[0]);
    try std.testing.expectEqual(@as(u128, 0xbff8_0000_0000_0000), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0x3ff8_0000_0000_0000), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u32, flag_n), cpu.nzcv);
    try std.testing.expectEqual(@as(u64, 0x3ff8_0000_0000_0000), try fixture.mem.readInt(u64, data, .read));
}

test "aarch64 signed integer convert to scalar fp" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[3] = @bitCast(@as(i64, -42));
    cpu.regs[6] = 24;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x9e62_0060);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9e63_00c1);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -42.0))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 24.0))), @as(u64, @truncate(cpu.vregs[1])));
}

test "aarch64 fixed point integer convert to fp" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 100;
    cpu.regs[3] = @as(u32, @bitCast(@as(i32, -12)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9e43_f81f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e02_fc62);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 25.0))), @as(u64, @truncate(cpu.vregs[31])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, -6.0))), @as(u32, @truncate(cpu.vregs[2])));
}

test "aarch64 scalar simd integer convert to fp" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[15] = @as(u64, @bitCast(@as(i64, -42)));
    cpu.vregs[14] = 123;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x5e61_d9fe);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x7e21_d9dd);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -42.0))), @as(u64, @truncate(cpu.vregs[30])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 123.0))), @as(u32, @truncate(cpu.vregs[29])));
}

test "aarch64 scalar fp convert to signed integer" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, -42.75)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e78_0001);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 0xffff_ffd6), cpu.regs[1]);
}

test "aarch64 scalar simd fp convert to integer" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u32, @bitCast(@as(f32, -42.75)));
    cpu.vregs[6] = @as(u64, @bitCast(@as(f64, 123.75)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x5ea1_b800);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x7ee1_b8c5);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0xffff_ffd6), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 123), cpu.vregs[5]);
}

test "aarch64 scalar fp convert to unsigned integer" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 123.75)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x9e79_0000);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 123), cpu.regs[0]);
}

test "aarch64 scalar fp convert to unsigned integer round minus" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[28] = @as(u64, @bitCast(@as(f64, 12.75)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x9e71_0381);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 12), cpu.regs[1]);
}

test "aarch64 scalar fp convert to integer round plus and signed minus" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[29] = @as(u64, @bitCast(@as(f64, 12.25)));
    cpu.vregs[28] = @as(u64, @bitCast(@as(f64, -12.25)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9e69_03a1);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9e68_0382);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9e70_0383);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u64, 13), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -12))), cpu.regs[2]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -13))), cpu.regs[3]);
}

test "aarch64 scalar fp convert to integer round nearest away" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[1] = @as(u32, @bitCast(@as(f32, -2.5)));
    cpu.vregs[2] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[3] = @as(u32, @bitCast(@as(f32, 2.5)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9e64_0002);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e24_0023);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9e65_0044);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e25_0065);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, 3), cpu.regs[2]);
    try std.testing.expectEqual(@as(u64, 0xffff_fffd), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[5]);
}

test "aarch64 scalar fp add" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 1.25)));
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[2] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[3] = @as(u64, @bitCast(@as(f64, 8.0)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e62_2800);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e62_3862);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e62_0821);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1f42_0023);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 3.75))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 5.5))), @as(u64, @truncate(cpu.vregs[2])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 13.75))), @as(u64, @truncate(cpu.vregs[1])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 79.375))), @as(u64, @truncate(cpu.vregs[3])));
}

test "aarch64 scalar fp divide" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = @as(u64, @bitCast(@as(f64, 7.5)));
    cpu.vregs[30] = @as(u64, @bitCast(@as(f64, 2.5)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e7e_1bff);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 3.0))), @as(u64, @truncate(cpu.vregs[31])));
}

test "aarch64 scalar fp compare signaling encoding" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 2.0)));
    cpu.vregs[31] = @as(u64, @bitCast(@as(f64, 3.0)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e7f_2010);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u32, flag_n), cpu.nzcv);
}

test "aarch64 scalar fp conditional compare" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.nzcv = flag_z;
    cpu.vregs[15] = @as(u64, @bitCast(@as(f64, 1.0)));
    cpu.vregs[31] = @as(u64, @bitCast(@as(f64, 2.0)));
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 10.0)));
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, 20.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e7f_05f8);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e61_0402);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u32, flag_c), cpu.nzcv);
}

test "aarch64 scalar fp round toward minus infinity" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = @as(u64, @bitCast(@as(f64, -2.25)));
    cpu.vregs[29] = @as(u32, @bitCast(@as(f32, 3.75)));
    cpu.vregs[28] = @as(u32, @bitCast(@as(f32, 3.25)));
    cpu.vregs[27] = @as(u64, @bitCast(@as(f64, -3.75)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e65_43ff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e25_43be);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e24_c39c);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e65_c37b);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -3.0))), @as(u64, @truncate(cpu.vregs[31])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 3.0))), @as(u32, @truncate(cpu.vregs[30])));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 4.0))), @as(u32, @truncate(cpu.vregs[28])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -3.0))), @as(u64, @truncate(cpu.vregs[27])));
}

test "aarch64 scalar fp round nearest and current mode" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 12.5)));
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, 12.5)));
    cpu.vregs[2] = @as(u64, @bitCast(@as(f64, 3.75)));
    cpu.vregs[3] = @as(u64, @bitCast(@as(f64, -3.25)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e64_401f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e66_403e);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e67_c05d);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e67_407c);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 12.0))), @as(u64, @truncate(cpu.vregs[31])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 13.0))), @as(u64, @truncate(cpu.vregs[30])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 4.0))), @as(u64, @truncate(cpu.vregs[29])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -3.0))), @as(u64, @truncate(cpu.vregs[28])));

    var plus_cpu = Cpu.init(boot.ram_base_addr, 0);
    plus_cpu.fpcr = @as(u64, 1) << 22;
    plus_cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 3.25)));
    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e67_c01f);
    try plus_cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 4.0))), @as(u64, @truncate(plus_cpu.vregs[31])));
}

test "aarch64 vector ld1 and pre-index q load" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x700;
    const first_lo: u64 = 0x0706_0504_0302_0100;
    const first_hi: u64 = 0x0f0e_0d0c_0b0a_0908;
    const second_lo: u64 = 0x1716_1514_1312_1110;
    const second_hi: u64 = 0x1f1e_1d1c_1b1a_1918;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[2] = data + 0x10;
    try fixture.mem.writeInt(u64, data + 0x10, first_lo);
    try fixture.mem.writeInt(u64, data + 0x18, first_hi);
    try fixture.mem.writeInt(u64, data + 0x20, second_lo);
    try fixture.mem.writeInt(u64, data + 0x28, second_hi);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4c40_7041);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x3cc1_0c42);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, first_lo) | (@as(u128, first_hi) << 64), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, second_lo) | (@as(u128, second_hi) << 64), cpu.vregs[2]);
    try std.testing.expectEqual(data + 0x20, cpu.regs[2]);
}

test "aarch64 vector ld1 two registers post-index" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x780;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[3] = data;
    try fixture.mem.writeInt(u64, data + 0x00, 0x0706_0504_0302_0100);
    try fixture.mem.writeInt(u64, data + 0x08, 0x0f0e_0d0c_0b0a_0908);
    try fixture.mem.writeInt(u64, data + 0x10, 0x1716_1514_1312_1110);
    try fixture.mem.writeInt(u64, data + 0x18, 0x1f1e_1d1c_1b1a_1918);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4cdf_a061);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0f0e_0d0c_0b0a_0908) << 64 | 0x0706_0504_0302_0100, cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x1f1e_1d1c_1b1a_1918) << 64 | 0x1716_1514_1312_1110, cpu.vregs[2]);
    try std.testing.expectEqual(data + 32, cpu.regs[3]);
}

test "aarch64 vector ld1 two registers four s arrangement" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x7a0;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[11] = data;
    try fixture.mem.writeInt(u64, data + 0x00, 0x0706_0504_0302_0100);
    try fixture.mem.writeInt(u64, data + 0x08, 0x0f0e_0d0c_0b0a_0908);
    try fixture.mem.writeInt(u64, data + 0x10, 0x1716_1514_1312_1110);
    try fixture.mem.writeInt(u64, data + 0x18, 0x1f1e_1d1c_1b1a_1918);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4c40_a97e);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0f0e_0d0c_0b0a_0908) << 64 | 0x0706_0504_0302_0100, cpu.vregs[30]);
    try std.testing.expectEqual(@as(u128, 0x1f1e_1d1c_1b1a_1918) << 64 | 0x1716_1514_1312_1110, cpu.vregs[31]);
}

test "aarch64 vector st1 four registers post-index" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x8c0;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    cpu.vregs[0] = 0x0f0e_0d0c_0b0a_0908_0706_0504_0302_0100;
    cpu.vregs[1] = 0x1f1e_1d1c_1b1a_1918_1716_1514_1312_1110;
    cpu.vregs[2] = 0x2f2e_2d2c_2b2a_2928_2726_2524_2322_2120;
    cpu.vregs[3] = 0x3f3e_3d3c_3b3a_3938_3736_3534_3332_3130;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4c9f_2020);
    try cpu.runFor(&fixture.mem, 1);

    for (0..64) |index| {
        try std.testing.expectEqual(@as(u8, @intCast(index)), fixture.ram[0x8c0 + index]);
    }
    try std.testing.expectEqual(data + 64, cpu.regs[1]);
}

test "aarch64 scalar vector pair load stores words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x900;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[19] = data;
    try fixture.mem.writeInt(u32, data + 0x40, 0x1122_3344);
    try fixture.mem.writeInt(u32, data + 0x44, 0x5566_7788);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x2d48_027e);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x1122_3344), cpu.vregs[30]);
    try std.testing.expectEqual(@as(u128, 0x5566_7788), cpu.vregs[0]);
}

test "aarch64 vector pair load stores q registers" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x940;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[3] = data;
    cpu.regs[6] = data;
    try fixture.mem.writeInt(u64, data + 0x00, 0x0706_0504_0302_0100);
    try fixture.mem.writeInt(u64, data + 0x08, 0x0f0e_0d0c_0b0a_0908);
    try fixture.mem.writeInt(u64, data + 0x10, 0x1716_1514_1312_1110);
    try fixture.mem.writeInt(u64, data + 0x18, 0x1f1e_1d1c_1b1a_1918);
    cpu.vregs[4] = 0x3333_3333_3333_3333_2222_2222_2222_2222;
    cpu.vregs[5] = 0x5555_5555_5555_5555_4444_4444_4444_4444;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xacc1_0861);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xad02_14c4);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0x0f0e_0d0c_0b0a_0908) << 64 | 0x0706_0504_0302_0100, cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x1f1e_1d1c_1b1a_1918) << 64 | 0x1716_1514_1312_1110, cpu.vregs[2]);
    try std.testing.expectEqual(data + 32, cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0x2222_2222_2222_2222), try fixture.mem.readInt(u64, data + 0x40, .read));
    try std.testing.expectEqual(@as(u64, 0x3333_3333_3333_3333), try fixture.mem.readInt(u64, data + 0x48, .read));
    try std.testing.expectEqual(@as(u64, 0x4444_4444_4444_4444), try fixture.mem.readInt(u64, data + 0x50, .read));
    try std.testing.expectEqual(@as(u64, 0x5555_5555_5555_5555), try fixture.mem.readInt(u64, data + 0x58, .read));
}

test "aarch64 vector register-offset load store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x900;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    cpu.regs[3] = data + 0x40;
    cpu.regs[4] = 0x10;
    cpu.regs[6] = data;
    cpu.regs[7] = 0x18;
    cpu.regs[9] = data;
    cpu.regs[10] = 4;
    cpu.regs[11] = 0;
    cpu.vregs[2] = 0x1122_3344_5566_7788_99aa_bbcc_ddee_ff00;
    try fixture.mem.writeInt(u64, data + 0x00, 0x0807_0605_0403_0201);
    try fixture.mem.writeInt(u64, data + 0x08, 0x100f_0e0d_0c0b_0a09);
    try fixture.mem.writeInt(u64, data + 0x18, 0x8877_6655_4433_2211);
    try fixture.mem.writeInt(u32, data + 0x10, 0xdead_beef);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x3ceb_6821);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x3ca4_6862);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xfc67_68c5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xbc6a_5928);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(data, cpu.regs[1]);
    try std.testing.expectEqual(@as(u128, 0x100f_0e0d_0c0b_0a09_0807_0605_0403_0201), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u64, 0x99aa_bbcc_ddee_ff00), try fixture.mem.readInt(u64, data + 0x50, .read));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), try fixture.mem.readInt(u64, data + 0x58, .read));
    try std.testing.expectEqual(@as(u128, 0x8877_6655_4433_2211), cpu.vregs[5]);
    try std.testing.expectEqual(@as(u128, 0xdead_beef), cpu.vregs[8]);
}

test "aarch64 vector ld4r four replicated words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x7c0;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[10] = data;
    try fixture.mem.writeInt(u32, data + 0, 0x1111_1111);
    try fixture.mem.writeInt(u32, data + 4, 0x2222_2222);
    try fixture.mem.writeInt(u32, data + 8, 0x3333_3333);
    try fixture.mem.writeInt(u32, data + 12, 0x4444_4444);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4d60_e940);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x1111_1111_1111_1111_1111_1111_1111_1111), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0x2222_2222_2222_2222_2222_2222_2222_2222), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x3333_3333_3333_3333_3333_3333_3333_3333), cpu.vregs[2]);
    try std.testing.expectEqual(@as(u128, 0x4444_4444_4444_4444_4444_4444_4444_4444), cpu.vregs[3]);

    cpu.regs[0] = data;
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4dff_e804);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u128, 0x1111_1111_1111_1111_1111_1111_1111_1111), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u128, 0x4444_4444_4444_4444_4444_4444_4444_4444), cpu.vregs[7]);
    try std.testing.expectEqual(data + 16, cpu.regs[0]);
}

test "aarch64 vector ld1r replicated word from sp" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x800;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.sp = data;
    try fixture.mem.writeInt(u32, data, 0xaabb_ccdd);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4d40_cbec);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0xaabb_ccdd_aabb_ccdd_aabb_ccdd_aabb_ccdd), cpu.vregs[12]);
}

test "aarch64 vector ld1r replicated word q0" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x810;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[8] = data;
    try fixture.mem.writeInt(u32, data, 0x1122_3344);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x0d40_c900);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x1122_3344_1122_3344), cpu.vregs[0]);
}

test "aarch64 vector ld1r replicated byte" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x820;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[20] = data;
    try fixture.mem.writeInt(u8, data, 0xa5);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4d40_c29f);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0xa5a5_a5a5_a5a5_a5a5_a5a5_a5a5_a5a5_a5a5), cpu.vregs[31]);
}

test "aarch64 vector ld1r post-index immediate and register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x820;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    try fixture.mem.writeInt(u8, data, 0x5a);
    try fixture.mem.writeInt(u32, data + 0x10, 0x1122_3344);
    try fixture.mem.writeInt(u64, data + 0x20, 0x0102_0304_0506_0708);
    cpu.regs[11] = data;
    cpu.regs[2] = data + 0x10;
    cpu.regs[3] = 0x40;
    cpu.regs[4] = data + 0x20;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4ddf_c160); // ld1r {v0.16b}, [x11], #1
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4dc3_c841); // ld1r {v1.4s}, [x2], x3
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4ddf_cc82); // ld1r {v2.2d}, [x4], #8
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u128, 0x5a5a_5a5a_5a5a_5a5a_5a5a_5a5a_5a5a_5a5a), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0x1122_3344_1122_3344_1122_3344_1122_3344), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x0102_0304_0506_0708_0102_0304_0506_0708), cpu.vregs[2]);
    try std.testing.expectEqual(data + 1, cpu.regs[11]);
    try std.testing.expectEqual(data + 0x50, cpu.regs[2]);
    try std.testing.expectEqual(data + 0x28, cpu.regs[4]);
}

test "aarch64 vector single structure lane load store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x840;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[2] = data;
    cpu.regs[3] = data + 8;
    cpu.regs[4] = data + 16;
    cpu.regs[6] = data + 24;
    cpu.regs[8] = data + 32;
    cpu.vregs[31] = 0x1111_2222_3333_4444_5555_6666_7777_8888;
    cpu.vregs[1] = (@as(u128, 0xaaaa_bbbb_cccc_dddd) << 64) | 0x1122_3344_5566_7788;
    try fixture.mem.writeInt(u64, data, 0xdead_beef_cafe_babe);
    try fixture.mem.writeInt(u32, data + 16, 0xaabb_ccdd);
    try fixture.mem.writeInt(u16, data + 24, 0xeeff);
    try fixture.mem.writeInt(u8, data + 32, 0x99);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4d40_845f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x0d00_8461);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4d40_9082);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4d40_58c5);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x4d40_1d07);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual((@as(u128, 0xdead_beef_cafe_babe) << 64) | 0x5555_6666_7777_8888, cpu.vregs[31]);
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), try fixture.mem.readInt(u64, data + 8, .read));
    try std.testing.expectEqual(@as(u64, 0xaabb_ccdd), vectorElement(cpu.vregs[2], 3, 32));
    try std.testing.expectEqual(@as(u64, 0xeeff), vectorElement(cpu.vregs[5], 7, 16));
    try std.testing.expectEqual(@as(u64, 0x99), vectorElement(cpu.vregs[7], 15, 8));
}

test "aarch64 vector unsigned min pairwise" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[1] = 0x70_01_80_02_90_03_a0_04_b0_05_c0_06_d0_07_e0_08;
    cpu.vregs[2] = 0x08_e0_07_d0_06_c0_05_b0_04_a0_03_90_02_80_01_70;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6e22_ac20);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x08_07_06_05_04_03_02_01_01_02_03_04_05_06_07_08), cpu.vregs[0]);
}

test "aarch64 vector min max elements" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    const lhs_bytes = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 100, 200, 250, 255, 128 };
    const rhs_bytes = [_]u8{ 1, 1, 3, 2, 5, 1, 7, 0, 20, 9, 11, 150, 100, 10, 255, 200 };
    var lhs: u128 = 0;
    var rhs: u128 = 0;
    var expected_umin: u128 = 0;
    for (lhs_bytes, rhs_bytes, 0..) |lhs_byte, rhs_byte, index| {
        setVectorByte(&lhs, index, lhs_byte);
        setVectorByte(&rhs, index, rhs_byte);
        setVectorByte(&expected_umin, index, @min(lhs_byte, rhs_byte));
    }
    cpu.vregs[28] = lhs;
    cpu.vregs[29] = rhs;

    cpu.vregs[3] = 0;
    cpu.vregs[4] = 0;
    const umax_lhs = [_]u16{ 0, 0xffff, 0x7000, 0x8000, 10, 500, 0x1234, 0xf000 };
    const umax_rhs = [_]u16{ 1, 0xfffe, 0x9000, 0x7fff, 20, 400, 0x5678, 0x1000 };
    const umax_expected = [_]u16{ 1, 0xffff, 0x9000, 0x8000, 20, 500, 0x5678, 0xf000 };
    var expected_umax: u128 = 0;
    for (umax_lhs, umax_rhs, umax_expected, 0..) |lhs_elem, rhs_elem, expected, index| {
        setVectorElement(&cpu.vregs[3], index, 16, lhs_elem);
        setVectorElement(&cpu.vregs[4], index, 16, rhs_elem);
        setVectorElement(&expected_umax, index, 16, expected);
    }

    cpu.vregs[7] = vector4x32(0xffff_fffe, 0, 0x7fff_ffff, 0x8000_0000);
    cpu.vregs[8] = vector4x32(0xffff_fffd, 1, 0xffff_ffff, 0x7fff_ffff);
    const expected_smax = vector4x32(0xffff_fffe, 1, 0x7fff_ffff, 0x7fff_ffff);

    cpu.vregs[10] = vector4x32(0xffff_fffe, 0, 0x7fff_ffff, 0x8000_0000);
    cpu.vregs[11] = vector4x32(0xffff_fffd, 1, 0xffff_ffff, 0x7fff_ffff);
    const expected_smin = vector4x32(0xffff_fffd, 0, 0xffff_ffff, 0x8000_0000);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e3d_6f9e);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6e64_6462);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4ea8_64e5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4eab_6d49);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(expected_umin, cpu.vregs[30]);
    try std.testing.expectEqual(expected_umax, cpu.vregs[2]);
    try std.testing.expectEqual(expected_smax, cpu.vregs[5]);
    try std.testing.expectEqual(expected_smin, cpu.vregs[9]);
}

test "aarch64 vector unsigned compare higher" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[2] = vector4x32(5, 5, 4, 9);
    cpu.vregs[0] = vector4x32(4, 5, 5, 1);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6ea0_3442);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(vector4x32(0xffff_ffff, 0, 0, 0xffff_ffff), cpu.vregs[2]);
}

test "aarch64 vector compare test bits" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = (@as(u128, 0x8000_0000_0000_0000) << 64) | 0;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4eff_8fff);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, std.math.maxInt(u64)) << 64, cpu.vregs[31]);
}

test "aarch64 vector signed compare greater" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[29] = vector4x32(0xffff_fffe, 0, 5, 7);
    cpu.vregs[31] = vector4x32(0xffff_fffd, 0, 6, 7);
    cpu.vregs[6] = vector4x32(3, 3, 0xffff_ffff, 0x8000_0000);
    cpu.vregs[7] = vector4x32(2, 3, 0xffff_fffe, 0x7fff_ffff);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4ebf_3fbf);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea7_34c5);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(vector4x32(0xffff_ffff, 0xffff_ffff, 0, 0xffff_ffff), cpu.vregs[31]);
    try std.testing.expectEqual(vector4x32(0xffff_ffff, 0, 0xffff_ffff, 0), cpu.vregs[5]);
}

test "aarch64 vector floating compare register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const one_d = @as(u64, @bitCast(@as(f64, 1.0)));
    const nan_d: u64 = 0x7ff8_0000_0000_0001;
    cpu.vregs[31] = (@as(u128, nan_d) << 64) | one_d;
    cpu.vregs[28] = vector4x32(
        @as(u32, @bitCast(@as(f32, 1.0))),
        @as(u32, @bitCast(@as(f32, 2.0))),
        0x7fc0_0001,
        @as(u32, @bitCast(@as(f32, -1.0))),
    );
    cpu.vregs[29] = vector4x32(
        @as(u32, @bitCast(@as(f32, 1.0))),
        @as(u32, @bitCast(@as(f32, 3.0))),
        @as(u32, @bitCast(@as(f32, 0.0))),
        @as(u32, @bitCast(@as(f32, -2.0))),
    );
    cpu.vregs[26] = vector4x32(
        @as(u32, @bitCast(@as(f32, 5.0))),
        @as(u32, @bitCast(@as(f32, -1.0))),
        0xaaaa_aaaa,
        0xbbbb_bbbb,
    );
    cpu.vregs[25] = vector4x32(
        @as(u32, @bitCast(@as(f32, 4.0))),
        @as(u32, @bitCast(@as(f32, -1.0))),
        0xcccc_cccc,
        0xdddd_dddd,
    );

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e7f_e7ff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6e3d_e79e);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x2eb9_e75b);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u128, std.math.maxInt(u64)), cpu.vregs[31]);
    try std.testing.expectEqual(vector4x32(0xffff_ffff, 0, 0, 0xffff_ffff), cpu.vregs[30]);
    try std.testing.expectEqual(vector4x32(0xffff_ffff, 0, 0, 0), cpu.vregs[27]);
}

test "aarch64 vector floating arithmetic" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[2] = (@as(u128, @as(u64, @bitCast(@as(f64, 9.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 7.5)));
    cpu.vregs[3] = (@as(u128, @as(u64, @bitCast(@as(f64, 3.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[4] = vector4x32(
        @as(u32, @bitCast(@as(f32, 8.0))),
        @as(u32, @bitCast(@as(f32, -9.0))),
        @as(u32, @bitCast(@as(f32, 7.5))),
        @as(u32, @bitCast(@as(f32, -2.0))),
    );
    cpu.vregs[5] = vector4x32(
        @as(u32, @bitCast(@as(f32, 2.0))),
        @as(u32, @bitCast(@as(f32, 3.0))),
        @as(u32, @bitCast(@as(f32, 2.5))),
        @as(u32, @bitCast(@as(f32, -4.0))),
    );

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e63_d447);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ee3_d448);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6e63_dc49);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x6e63_fc42);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x4e25_d48a);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x4ea5_d48b);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x6e25_dc8c);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x6e25_fc86);
    try cpu.runFor(&fixture.mem, 8);

    const expected_add_d = (@as(u128, @as(u64, @bitCast(@as(f64, 12.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 10.0)));
    const expected_sub_d = (@as(u128, @as(u64, @bitCast(@as(f64, 6.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 5.0)));
    const expected_mul_d = (@as(u128, @as(u64, @bitCast(@as(f64, 27.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 18.75)));
    const expected_d = (@as(u128, @as(u64, @bitCast(@as(f64, 3.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 3.0)));
    const expected_add_s = vector4x32(
        @as(u32, @bitCast(@as(f32, 10.0))),
        @as(u32, @bitCast(@as(f32, -6.0))),
        @as(u32, @bitCast(@as(f32, 10.0))),
        @as(u32, @bitCast(@as(f32, -6.0))),
    );
    const expected_sub_s = vector4x32(
        @as(u32, @bitCast(@as(f32, 6.0))),
        @as(u32, @bitCast(@as(f32, -12.0))),
        @as(u32, @bitCast(@as(f32, 5.0))),
        @as(u32, @bitCast(@as(f32, 2.0))),
    );
    const expected_mul_s = vector4x32(
        @as(u32, @bitCast(@as(f32, 16.0))),
        @as(u32, @bitCast(@as(f32, -27.0))),
        @as(u32, @bitCast(@as(f32, 18.75))),
        @as(u32, @bitCast(@as(f32, 8.0))),
    );
    const expected_s = vector4x32(
        @as(u32, @bitCast(@as(f32, 4.0))),
        @as(u32, @bitCast(@as(f32, -3.0))),
        @as(u32, @bitCast(@as(f32, 3.0))),
        @as(u32, @bitCast(@as(f32, 0.5))),
    );
    try std.testing.expectEqual(expected_add_d, cpu.vregs[7]);
    try std.testing.expectEqual(expected_sub_d, cpu.vregs[8]);
    try std.testing.expectEqual(expected_mul_d, cpu.vregs[9]);
    try std.testing.expectEqual(expected_d, cpu.vregs[2]);
    try std.testing.expectEqual(expected_add_s, cpu.vregs[10]);
    try std.testing.expectEqual(expected_sub_s, cpu.vregs[11]);
    try std.testing.expectEqual(expected_mul_s, cpu.vregs[12]);
    try std.testing.expectEqual(expected_s, cpu.vregs[6]);
}

test "aarch64 floating absolute difference" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[2] = (@as(u128, @as(u64, @bitCast(@as(f64, 1.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[3] = (@as(u128, @as(u64, @bitCast(@as(f64, 3.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 7.5)));
    cpu.vregs[4] = vector4x32(
        @as(u32, @bitCast(@as(f32, 8.0))),
        @as(u32, @bitCast(@as(f32, -9.0))),
        @as(u32, @bitCast(@as(f32, 2.5))),
        @as(u32, @bitCast(@as(f32, -2.0))),
    );
    cpu.vregs[5] = vector4x32(
        @as(u32, @bitCast(@as(f32, 2.0))),
        @as(u32, @bitCast(@as(f32, 3.0))),
        @as(u32, @bitCast(@as(f32, 7.5))),
        @as(u32, @bitCast(@as(f32, -4.0))),
    );
    cpu.vregs[13] = ~@as(u128, 0);
    cpu.vregs[14] = ~@as(u128, 0);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6ee3_d447); // fabd v7.2d, v2.2d, v3.2d
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6ea5_d48a); // fabd v10.4s, v4.4s, v5.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x7ee3_d44d); // fabd d13, d2, d3
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x7ea5_d48e); // fabd s14, s4, s5
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, 2.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 5.0))), cpu.vregs[7]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 6.0))),
        @as(u32, @bitCast(@as(f32, 12.0))),
        @as(u32, @bitCast(@as(f32, 5.0))),
        @as(u32, @bitCast(@as(f32, 2.0))),
    ), cpu.vregs[10]);
    try std.testing.expectEqual(@as(u128, @as(u64, @bitCast(@as(f64, 5.0)))), cpu.vregs[13]);
    try std.testing.expectEqual(@as(u128, @as(u32, @bitCast(@as(f32, 6.0)))), cpu.vregs[14]);
}

test "aarch64 vector floating multiply by element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = vector4x32(
        @as(u32, @bitCast(@as(f32, 1.5))),
        @as(u32, @bitCast(@as(f32, -2.0))),
        @as(u32, @bitCast(@as(f32, 7.0))),
        @as(u32, @bitCast(@as(f32, -8.0))),
    );
    cpu.vregs[31] = vector4x32(
        @as(u32, @bitCast(@as(f32, 2.0))),
        @as(u32, @bitCast(@as(f32, -3.0))),
        @as(u32, @bitCast(@as(f32, 4.0))),
        @as(u32, @bitCast(@as(f32, -5.0))),
    );
    cpu.vregs[1] = vector4x32(
        @as(u32, @bitCast(@as(f32, 2.0))),
        @as(u32, @bitCast(@as(f32, -4.0))),
        @as(u32, @bitCast(@as(f32, 1.5))),
        @as(u32, @bitCast(@as(f32, 0.25))),
    );
    cpu.vregs[2] = (@as(u128, @as(u64, @bitCast(@as(f64, -2.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 1.5)));
    cpu.vregs[18] = (@as(u128, @as(u64, @bitCast(@as(f64, -0.5)))) << 64) |
        @as(u64, @bitCast(@as(f64, 4.0)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0f9f_93de);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4fbf_9823);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4fd2_9844);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 3.0))),
        @as(u32, @bitCast(@as(f32, -4.0))),
        0,
        0,
    ), cpu.vregs[30]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, -10.0))),
        @as(u32, @bitCast(@as(f32, 20.0))),
        @as(u32, @bitCast(@as(f32, -7.5))),
        @as(u32, @bitCast(@as(f32, -1.25))),
    ), cpu.vregs[3]);
    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, 1.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, -0.75))), cpu.vregs[4]);
}

test "aarch64 vector floating unary arithmetic" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[1] = (@as(u128, @as(u64, @bitCast(@as(f64, -4.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[3] = vector4x32(
        @as(u32, @bitCast(@as(f32, -1.0))),
        @as(u32, @bitCast(@as(f32, 0.0))),
        @as(u32, @bitCast(@as(f32, 9.0))),
        @as(u32, @bitCast(@as(f32, -16.0))),
    );
    cpu.vregs[7] = (@as(u128, @as(u64, @bitCast(@as(f64, -6.25)))) << 64) |
        @as(u64, @bitCast(@as(f64, 3.5)));
    cpu.vregs[9] = vector4x32(
        @as(u32, @bitCast(@as(f32, -2.0))),
        @as(u32, @bitCast(@as(f32, -0.0))),
        @as(u32, @bitCast(@as(f32, 7.0))),
        @as(u32, @bitCast(@as(f32, -8.0))),
    );
    cpu.vregs[11] = (@as(u128, @as(u64, @bitCast(@as(f64, 81.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 25.0)));
    cpu.vregs[13] = vector4x32(
        @as(u32, @bitCast(@as(f32, 4.0))),
        @as(u32, @bitCast(@as(f32, 9.0))),
        @as(u32, @bitCast(@as(f32, 16.0))),
        @as(u32, @bitCast(@as(f32, 25.0))),
    );

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6ee0_f820);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6ea0_f862);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4ee0_f8e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4ea0_f928);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x6ee1_f96a);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x6ea1_f9ac);
    try cpu.runFor(&fixture.mem, 6);

    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, 4.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, -2.5))), cpu.vregs[0]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 1.0))),
        @as(u32, @bitCast(@as(f32, -0.0))),
        @as(u32, @bitCast(@as(f32, -9.0))),
        @as(u32, @bitCast(@as(f32, 16.0))),
    ), cpu.vregs[2]);
    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, 6.25)))) << 64) |
        @as(u64, @bitCast(@as(f64, 3.5))), cpu.vregs[6]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 2.0))),
        @as(u32, @bitCast(@as(f32, 0.0))),
        @as(u32, @bitCast(@as(f32, 7.0))),
        @as(u32, @bitCast(@as(f32, 8.0))),
    ), cpu.vregs[8]);
    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, 9.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 5.0))), cpu.vregs[10]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 2.0))),
        @as(u32, @bitCast(@as(f32, 3.0))),
        @as(u32, @bitCast(@as(f32, 4.0))),
        @as(u32, @bitCast(@as(f32, 5.0))),
    ), cpu.vregs[12]);
}

test "aarch64 vector integer convert to float" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = (@as(u128, @as(u64, @bitCast(@as(i64, -8)))) << 64) | 3;
    cpu.vregs[1] = vector4x32(0, 0xffff_fffe, 42, 0xffff_ff80);
    cpu.vregs[3] = vector4x32(0, 1, 42, 128);
    cpu.vregs[5] = (@as(u128, 9) << 64) | 3;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e61_dbde);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e21_d820);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6e21_d862);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x6e61_d8a4);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, -8.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 3.0))), cpu.vregs[30]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 0.0))),
        @as(u32, @bitCast(@as(f32, -2.0))),
        @as(u32, @bitCast(@as(f32, 42.0))),
        @as(u32, @bitCast(@as(f32, -128.0))),
    ), cpu.vregs[0]);
    try std.testing.expectEqual(vector4x32(
        @as(u32, @bitCast(@as(f32, 0.0))),
        @as(u32, @bitCast(@as(f32, 1.0))),
        @as(u32, @bitCast(@as(f32, 42.0))),
        @as(u32, @bitCast(@as(f32, 128.0))),
    ), cpu.vregs[2]);
    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(f64, 9.0)))) << 64) |
        @as(u64, @bitCast(@as(f64, 3.0))), cpu.vregs[4]);
}

test "aarch64 vector signed compare less than zero" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const bytes = [_]u8{ 0x80, 0x7f, 0xff, 0x00, 0x01, 0xfe, 0x40, 0xc0, 0x10, 0x90, 0x70, 0xf0, 0x08, 0x88, 0x78, 0xf8 };
    for (bytes, 0..) |byte, index| setVectorElement(&cpu.vregs[3], index, 8, byte);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4e20_a863);
    try cpu.runFor(&fixture.mem, 1);

    for (bytes, 0..) |byte, index| {
        try std.testing.expectEqual(if ((byte & 0x80) != 0) @as(u64, 0xff) else 0, vectorElement(cpu.vregs[3], index, 8));
    }
}

test "aarch64 vector abs and neg" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = vector4x32(1, 0xffff_fffe, 0x8000_0000, 0x7fff_ffff);
    cpu.vregs[30] = (@as(u128, 3) << 64) | @as(u128, @as(u64, @bitCast(@as(i64, -5))));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x2ea0_bbfd);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea0_bbfc);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6ee0_bbdb);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(vector4x32(0xffff_ffff, 2, 0, 0), cpu.vregs[29]);
    try std.testing.expectEqual(vector4x32(1, 2, 0x8000_0000, 0x7fff_ffff), cpu.vregs[28]);
    try std.testing.expectEqual((@as(u128, @as(u64, @bitCast(@as(i64, -3)))) << 64) | 5, cpu.vregs[27]);
}

test "aarch64 scalar abs and neg doublewords" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[31] = (@as(u128, 0xdead_beef_dead_beef) << 64) | @as(u64, @bitCast(@as(i64, -5)));
    cpu.vregs[30] = (@as(u128, 0x1234_5678_9abc_def0) << 64) | @as(u64, @bitCast(@as(i64, -7)));
    cpu.vregs[28] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 0x8000_0000_0000_0000;
    cpu.vregs[27] = (@as(u128, 0x1111_2222_3333_4444) << 64) | 42;
    cpu.vregs[26] = (@as(u128, 0xaaaa_bbbb_cccc_dddd) << 64) | 100;
    cpu.vregs[25] = (@as(u128, 0xeeee_ffff_1111_2222) << 64) | 16;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x7ee0_bbff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x5ee0_bbdd);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x5ee0_bb9c);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x7ee0_bb7b);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x7ef9_875a);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(@as(u128, 5), cpu.vregs[31]);
    try std.testing.expectEqual(@as(u128, 7), cpu.vregs[29]);
    try std.testing.expectEqual(@as(u128, 0x8000_0000_0000_0000), cpu.vregs[28]);
    try std.testing.expectEqual(@as(u128, @as(u64, @bitCast(@as(i64, -42)))), cpu.vregs[27]);
    try std.testing.expectEqual(@as(u128, 84), cpu.vregs[26]);
}

test "aarch64 vector signed compare against zero greater forms" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const bytes = [_]u8{ 0x80, 0x7f, 0xff, 0x00, 0x01, 0xfe, 0x40, 0xc0, 0x10, 0x90, 0x70, 0xf0, 0x08, 0x88, 0x78, 0xf8 };
    for (bytes, 0..) |byte, index| {
        setVectorElement(&cpu.vregs[31], index, 8, byte);
        setVectorElement(&cpu.vregs[2], index, 8, byte);
    }

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e20_8bff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e20_8842);
    try cpu.runFor(&fixture.mem, 2);

    for (bytes, 0..) |byte, index| {
        const signed = @as(i8, @bitCast(byte));
        try std.testing.expectEqual(if (signed >= 0) @as(u64, 0xff) else 0, vectorElement(cpu.vregs[31], index, 8));
        try std.testing.expectEqual(if (signed > 0) @as(u64, 0xff) else 0, vectorElement(cpu.vregs[2], index, 8));
    }
}

test "aarch64 scalar signed compare against zero" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[1] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 0;
    cpu.vregs[3] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 1;
    cpu.vregs[5] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 0;
    cpu.vregs[7] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | std.math.maxInt(u64);
    cpu.vregs[9] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 0;
    cpu.vregs[11] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | std.math.maxInt(u64);
    cpu.vregs[13] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 0;
    cpu.vregs[15] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 5;
    cpu.vregs[17] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 1;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x7ee0_8800 | (@as(u32, 1) << 5) | 0);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x5ee0_8800 | (@as(u32, 3) << 5) | 2);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x5ee0_9800 | (@as(u32, 5) << 5) | 4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x5ee0_a800 | (@as(u32, 7) << 5) | 6);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x7ee0_9800 | (@as(u32, 9) << 5) | 8);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x7ee0_8800 | (@as(u32, 11) << 5) | 10);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x5ee0_8800 | (@as(u32, 13) << 5) | 12);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x5ee0_a800 | (@as(u32, 15) << 5) | 14);
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0x7ee0_9800 | (@as(u32, 17) << 5) | 16);
    try cpu.runFor(&fixture.mem, 9);

    inline for (.{ 0, 2, 4, 6, 8 }) |reg| {
        try std.testing.expectEqual(@as(u128, std.math.maxInt(u64)), cpu.vregs[reg]);
    }
    inline for (.{ 10, 12, 14, 16 }) |reg| {
        try std.testing.expectEqual(@as(u128, 0), cpu.vregs[reg]);
    }
}

test "aarch64 scalar compare register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[0] = 9;
    cpu.vregs[1] = 7;
    cpu.vregs[4] = std.math.maxInt(u64);
    cpu.vregs[5] = 5;
    cpu.vregs[7] = 0x1234;
    cpu.vregs[8] = 0x1234;
    cpu.vregs[10] = @as(u64, @bitCast(@as(i64, -2)));
    cpu.vregs[11] = 4;
    cpu.vregs[13] = @as(u64, @bitCast(@as(i64, -2)));
    cpu.vregs[14] = @as(u64, @bitCast(@as(i64, -2)));
    cpu.vregs[16] = 0x1000;
    cpu.vregs[17] = 0x0100;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x7ee1_3402);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x7ee5_3c83);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x7ee8_8ce6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x5eeb_3549);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x5eee_3dac);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x5ef1_8e0f);
    try cpu.runFor(&fixture.mem, 6);

    inline for (.{ 2, 3, 6, 12 }) |reg| {
        try std.testing.expectEqual(@as(u128, std.math.maxInt(u64)), cpu.vregs[reg]);
    }
    inline for (.{ 9, 15 }) |reg| {
        try std.testing.expectEqual(@as(u128, 0), cpu.vregs[reg]);
    }
}

test "aarch64 vector zero scan strlen idiom" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x900;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    @memcpy((try fixture.mem.slice(data, 16, .write))[0..16], "--no-freeze-flag");
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4c40_7000);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e20_9800);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6e20_a400);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x6e20_a400);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x9e66_0001);

    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(@as(u64, 0), cpu.regs[1]);
}

test "aarch64 vector across-lane reductions" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[1] = 0x00_10_22_33_44_55_66_77_88_99_aa_bb_cc_dd_ee_ff;
    cpu.vregs[4] = 0x05_04_03_02_01_00_7f_80_ff_fe_fd_fc_fb_fa_f9_f8;
    cpu.vregs[6] = 0x01_01_01_01_01_01_01_01_01_01_01_01_01_01_01_01;
    cpu.vregs[8] = 0x0001_0002_0003_0004_0005_0006_0007_0008;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e30_a822);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6e31_a883);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4e30_a884);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4e31_b8c5);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x4e71_b907);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(@as(u128, 0xff), cpu.vregs[2]);
    try std.testing.expectEqual(@as(u128, 0x00), cpu.vregs[3]);
    try std.testing.expectEqual(@as(u128, 0x7f), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u128, 0x10), cpu.vregs[5]);
    try std.testing.expectEqual(@as(u128, 36), cpu.vregs[7]);
}

test "aarch64 vector pairwise add long" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[1] = 0x10_0f_0e_0d_0c_0b_0a_09_08_07_06_05_04_03_02_01;
    cpu.vregs[3] = 0x80_7f_ff_01_fe_02_10_f0_7f_01_00_00_ff_01_01_ff;
    cpu.vregs[5] = 0x0008_0007_0006_0005_0004_0003_0002_0001;
    cpu.vregs[7] = replicateElement(10, 32);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e20_2800 | (@as(u32, 1) << 5) | 2);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e20_2800 | (@as(u32, 3) << 5) | 4);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6e20_6800 | (@as(u32, 1) << 22) | (@as(u32, 5) << 5) | 6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4e20_6800 | (@as(u32, 1) << 22) | (@as(u32, 5) << 5) | 7);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u128, 0x001f_001b_0017_0013_000f_000b_0007_0003), cpu.vregs[2]);
    try std.testing.expectEqual(@as(u128, 0xffff_0000_0000_0000_0080_0000_0000_0000), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u128, 0x0000_000f_0000_000b_0000_0007_0000_0003), cpu.vregs[6]);
    try std.testing.expectEqual(replicateElement(10, 32) + @as(u128, 0x0000_000f_0000_000b_0000_0007_0000_0003), cpu.vregs[7]);
}

test "aarch64 vector permute unzip transpose and zip words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = vector4x32(0x10, 0x20, 0x30, 0x40);
    cpu.vregs[1] = vector4x32(0xa0, 0xb0, 0xc0, 0xd0);
    cpu.vregs[2] = vector4x32(0xaa01, 0xbb02, 0xcc03, 0xdd04);
    cpu.vregs[31] = vector4x32(0x11, 0x22, 0x33, 0x44);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e82_1be2);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e81_6803);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4e81_7804);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(vector4x32(0x11, 0x33, 0xaa01, 0xcc03), cpu.vregs[2]);
    try std.testing.expectEqual(vector4x32(0x20, 0xb0, 0x40, 0xd0), cpu.vregs[3]);
    try std.testing.expectEqual(vector4x32(0x30, 0xc0, 0x40, 0xd0), cpu.vregs[4]);
}

test "aarch64 vector add elements" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[12] = 0x0000_0004_0000_0003_0000_0002_0000_0001;
    cpu.vregs[30] = 0x0000_0040_0000_0030_0000_0020_0000_0010;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4ebe_858c);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0000_0044_0000_0033_0000_0022_0000_0011), cpu.vregs[12]);
}

test "aarch64 scalar add pairwise doublewords" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[28] = (@as(u128, 0x0102_0304_0506_0708) << 64) | 0xffff_ffff_ffff_fff0;
    cpu.vregs[31] = std.math.maxInt(u128);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x5ef1_bb9f);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0102_0304_0506_06f8), cpu.vregs[31]);
}

test "aarch64 vector sub elements doublewords" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[28] = (@as(u128, 40) << 64) | 10;
    cpu.vregs[30] = (@as(u128, 7) << 64) | 3;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6efe_879c);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual((@as(u128, 33) << 64) | 7, cpu.vregs[28]);
}

test "aarch64 vector saturating add and subtract" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    const lhs_bytes = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 100, 200, 250, 255, 128 };
    const rhs_bytes = [_]u8{ 1, 1, 3, 2, 5, 1, 7, 0, 20, 9, 11, 150, 100, 10, 255, 200 };
    var lhs: u128 = 0;
    var rhs: u128 = 0;
    var expected_uqsub: u128 = 0;
    for (lhs_bytes, rhs_bytes, 0..) |lhs_byte, rhs_byte, index| {
        setVectorByte(&lhs, index, lhs_byte);
        setVectorByte(&rhs, index, rhs_byte);
        setVectorByte(&expected_uqsub, index, if (lhs_byte < rhs_byte) 0 else lhs_byte - rhs_byte);
    }
    cpu.vregs[1] = lhs;
    cpu.vregs[6] = rhs;

    cpu.vregs[3] = 0;
    cpu.vregs[4] = 0;
    const uqadd_lhs = [_]u16{ 0xfffe, 1, 0x7000, 0x8000, 0, 100, 0xffff, 0x1234 };
    const uqadd_rhs = [_]u16{ 2, 2, 0x1000, 0x9000, 0xffff, 200, 1, 0xedcb };
    const uqadd_expected = [_]u16{ 0xffff, 3, 0x8000, 0xffff, 0xffff, 300, 0xffff, 0xffff };
    var expected_uqadd: u128 = 0;
    for (uqadd_lhs, uqadd_rhs, uqadd_expected, 0..) |lhs_elem, rhs_elem, expected, index| {
        setVectorElement(&cpu.vregs[3], index, 16, lhs_elem);
        setVectorElement(&cpu.vregs[4], index, 16, rhs_elem);
        setVectorElement(&expected_uqadd, index, 16, expected);
    }

    cpu.vregs[7] = vector4x32(0x7fff_ffff, 0x7fff_fff0, 0x8000_0000, 0xffff_fff0);
    cpu.vregs[8] = vector4x32(1, 0x20, 0xffff_ffff, 0xffff_fff0);
    const expected_sqadd = vector4x32(0x7fff_ffff, 0x7fff_ffff, 0x8000_0000, 0xffff_ffe0);

    cpu.vregs[10] = (@as(u128, 0x7fff_ffff_ffff_ffff) << 64) | 0x8000_0000_0000_0000;
    cpu.vregs[11] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 1;
    const expected_sqsub = (@as(u128, 0x7fff_ffff_ffff_ffff) << 64) | 0x8000_0000_0000_0000;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e26_2c21);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6e64_0c62);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4ea8_0ce5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4eeb_2d49);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(expected_uqsub, cpu.vregs[1]);
    try std.testing.expectEqual(expected_uqadd, cpu.vregs[2]);
    try std.testing.expectEqual(expected_sqadd, cpu.vregs[5]);
    try std.testing.expectEqual(expected_sqsub, cpu.vregs[9]);
}

test "aarch64 vector widening add and subtract" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = (@as(u128, 20) << 64) | 10;
    cpu.vregs[31] = vector4x32(3, 4, 5, 6);
    cpu.vregs[2] = (@as(u128, 200) << 64) | 100;
    cpu.vregs[3] = vector4x32(1, 2, 3, 4);
    cpu.vregs[5] = vector4x32(10, 20, 30, 40);
    cpu.vregs[6] = 0x0004_fffd_0002_ffff;
    cpu.vregs[8] = replicateElement(100, 16);
    cpu.vregs[9] = 0x0807_0605_0403_0201;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x2ebf_13de);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6ea3_1041);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x0e66_10a4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x2e29_3107);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual((@as(u128, 24) << 64) | 13, cpu.vregs[30]);
    try std.testing.expectEqual((@as(u128, 204) << 64) | 103, cpu.vregs[1]);
    try std.testing.expectEqual(vector4x32(9, 22, 27, 44), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u128, 0x005c_005d_005e_005f_0060_0061_0062_0063), cpu.vregs[7]);
}

test "aarch64 vector widening add and subtract long" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[16] = vector4x32(0xffff_fffe, 0x0000_0005, 0x7fff_fffe, 0x8000_0000);
    cpu.vregs[19] = vector4x32(0x0000_0003, 0xffff_fffc, 0x0000_0003, 0xffff_ffff);
    cpu.vregs[20] = 0x00ff_0001_0080_007f_0004_0003_0002_0001;
    cpu.vregs[21] = 0x0001_00ff_0002_0081_0003_0004_0001_0002;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0e20_0000 | (@as(u32, 2) << 22) | (@as(u32, 19) << 16) | (@as(u32, 16) << 5) | 1);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e20_0000 | (@as(u32, 2) << 22) | (@as(u32, 19) << 16) | (@as(u32, 16) << 5) | 2);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x2e20_0000 | (@as(u32, 1) << 22) | (@as(u32, 21) << 16) | (@as(u32, 20) << 5) | 3);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x0e20_2000 | (@as(u32, 2) << 22) | (@as(u32, 19) << 16) | (@as(u32, 16) << 5) | 4);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x2e20_2000 | (@as(u32, 1) << 22) | (@as(u32, 21) << 16) | (@as(u32, 20) << 5) | 5);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual((@as(u128, 1) << 64) | 1, cpu.vregs[1]);
    try std.testing.expectEqual((@as(u128, 0xffff_ffff_7fff_ffff) << 64) | 0x0000_0000_8000_0001, cpu.vregs[2]);
    try std.testing.expectEqual(@as(u128, 0x0000_0007_0000_0007_0000_0003_0000_0003), cpu.vregs[3]);
    try std.testing.expectEqual((@as(u128, 9) << 64) | 0xffff_ffff_ffff_fffb, cpu.vregs[4]);
    try std.testing.expectEqual(@as(u128, 0x0000_0001_ffff_ffff_0000_0001_ffff_ffff), cpu.vregs[5]);
}

test "aarch64 vector widening multiply" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = vector4x32(0xffff_fffe, 3, 0, 0);
    cpu.vregs[1] = vector4x32(4, 0xffff_fffb, 0, 0);
    cpu.vregs[3] = vector4x32(1, 2, 0xffff_fffa, 7);
    cpu.vregs[4] = vector4x32(0, 0, 0xffff_fff8, 9);
    cpu.vregs[6] = vector4x32(10, 20, 0, 0);
    cpu.vregs[7] = vector4x32(3, 4, 0, 0);
    cpu.vregs[9] = vector4x32(0, 0, 5, 6);
    cpu.vregs[10] = vector4x32(0, 0, 7, 8);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0ea1_c001);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea4_c062);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x2ea7_c0c5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x6eaa_c128);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual((@as(u128, 0xffff_ffff_ffff_fff1) << 64) | 0xffff_ffff_ffff_fff8, cpu.vregs[1]);
    try std.testing.expectEqual((@as(u128, 63) << 64) | 48, cpu.vregs[2]);
    try std.testing.expectEqual((@as(u128, 80) << 64) | 30, cpu.vregs[5]);
    try std.testing.expectEqual((@as(u128, 48) << 64) | 35, cpu.vregs[8]);
}

test "aarch64 vector polynomial multiply" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[16] = 0x40e7_9d10_c355_ff02_8711_0001_0f80_03ff;
    cpu.vregs[3] = 0x8081_6b10_3c55_0102_0b11_7ea5_f002_03ff;

    // pmull v17.8h, v16.8b, v3.8b
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0e23_e211);
    // pmull2 v18.8h, v16.16b, v3.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e23_e212);
    // pmul v19.16b, v16.16b, v3.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6e23_9e13);
    // pmul v20.8b, v16.8b, v3.8b
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x2e23_9e14);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u128, 0x05b1_0101_0000_00a5_0550_0100_0005_5555), cpu.vregs[17]);
    try std.testing.expectEqual(@as(u128, 0x2000_7367_31af_0100_1144_1111_00ff_0004), cpu.vregs[18]);
    try std.testing.expectEqual(@as(u128, 0x0067_af00_4411_ff04_b101_00a5_5000_0555), cpu.vregs[19]);
    try std.testing.expectEqual(@as(u128, 0xb101_00a5_5000_0555), cpu.vregs[20]);
}

test "aarch64 vector integer halving, absolute difference and saturating forms" {
    // Expected values come from an AArch64 CPU (Linux, Advanced SIMD baseline).
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0x7f80_01fe_8000_7fff_0123_4567_89ab_cdef;
    cpu.vregs[1] = 0x8001_fe02_7fff_8000_fedc_ba98_7654_3210;
    cpu.vregs[2] = 0x4000_c000_7fff_8001_1234_edcb_0080_ff7f;
    cpu.vregs[3] = 0xc000_4000_8000_7fff_5678_a987_ff80_0081;
    cpu.vregs[4] = 0x80ff_017f_7f80_0001_fe02_8081_0000_ffff;
    cpu.vregs[19] = 0x0102_0304_0506_0708_090a_0b0c_0d0e_0f10;
    cpu.vregs[24] = 0x1111_2222_3333_4444_5555_6666_7777_8888;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e21_0410); // uhadd v16.16b, v0.16b, v1.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e61_1411); // srhadd v17.8h, v0.8h, v1.8h
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6ea1_7412); // uabd v18.4s, v0.4s, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4e21_7c13); // saba v19.16b, v0.16b, v1.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x6e21_7014); // uabdl2 v20.8h, v0.16b, v1.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x6e63_b455); // sqrdmulh v21.8h, v2.8h, v3.8h
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x4ea3_b456); // sqdmulh v22.4s, v2.4s, v3.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x0e21_4857); // sqxtn v23.8b, v2.8h
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0x6e21_2878); // sqxtun2 v24.16b, v3.8h
    writeInsn(fixture.ram, boot.ram_base_addr + 36, 0x2e61_4859); // uqxtn v25.4h, v2.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 40, 0x2f0d_845a); // sqshrun v26.8b, v2.8h, #3
    writeInsn(fixture.ram, boot.ram_base_addr + 44, 0x2f17_9c7b); // uqrshrn v27.4h, v3.4s, #9
    writeInsn(fixture.ram, boot.ram_base_addr + 48, 0x6f14_645c); // sqshlu v28.8h, v2.8h, #4
    writeInsn(fixture.ram, boot.ram_base_addr + 52, 0x6e60_581d); // rbit v29.16b, v0.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 56, 0x4e20_789e); // sqabs v30.16b, v4.16b
    writeInsn(fixture.ram, boot.ram_base_addr + 60, 0x4ea1_a41f); // smaxp v31.4s, v0.4s, v1.4s
    try cpu.runFor(&fixture.mem, 16);

    try std.testing.expectEqual(@as(u128, 0x7f40_7f80_7f7f_7f7f_7f7f_7f7f_7f7f_7f7f), cpu.vregs[16]); // uhadd
    try std.testing.expectEqual(@as(u128, 0xffc1_0000_0000_0000_0000_0000_0000_0000), cpu.vregs[17]); // srhadd
    try std.testing.expectEqual(@as(u128, 0x0081_fc04_0000_ffff_fdb9_7531_1357_9bdf), cpu.vregs[18]); // uabd
    try std.testing.expectEqual(@as(u128, 0x0083_0608_0407_0609_0c51_96db_fab7_7431), cpu.vregs[19]); // saba
    try std.testing.expectEqual(@as(u128, 0x0001_007f_00fd_00fc_0001_00ff_0001_00ff), cpu.vregs[20]); // uabdl2
    try std.testing.expectEqual(@as(u128, 0xe000_e000_8001_8002_0c4c_0c4d_0000_ffff), cpu.vregs[21]); // sqrdmulh
    try std.testing.expectEqual(@as(u128, 0xdfff_c000_8000_fffd_0c4c_b980_ffff_7f01), cpu.vregs[22]); // sqdmulh
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_7f80_7f80_7f80_7f80), cpu.vregs[23]); // sqxtn
    try std.testing.expectEqual(@as(u128, 0x00ff_00ff_ff00_0081_5555_6666_7777_8888), cpu.vregs[24]); // sqxtun2
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_ffff_ffff_ffff_ffff), cpu.vregs[25]); // uqxtn
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_ff00_ff00_ff00_1000), cpu.vregs[26]); // sqshrun
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_ffff_ffff_ffff_ffff), cpu.vregs[27]); // uqrshrn
    try std.testing.expectEqual(@as(u128, 0xffff_0000_ffff_0000_ffff_0000_0800_0000), cpu.vregs[28]); // sqshlu
    try std.testing.expectEqual(@as(u128, 0xfe01_807f_0100_feff_80c4_a2e6_91d5_b3f7), cpu.vregs[29]); // rbit
    try std.testing.expectEqual(@as(u128, 0x7f01_017f_7f7f_0001_0202_7f7f_0000_0101), cpu.vregs[30]); // sqabs
    try std.testing.expectEqual(@as(u128, 0x7fff_8000_7654_3210_7f80_01fe_0123_4567), cpu.vregs[31]); // smaxp
}

test "aarch64 vector floating-point fused, rounding and conversion forms" {
    // Expected values come from an AArch64 CPU (Linux, FPCR = 0).
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0xbecc_cccd_5015_02f9_c010_0000_3fc0_0000;
    cpu.vregs[1] = 0x4020_0000_c0f8_0000_3f00_0000_4040_0000;
    cpu.vregs[2] = 0x7e37_e43c_8800_759c_c00c_0000_0000_0000;
    cpu.vregs[3] = 0xbfe0_0000_0000_0000_4004_0000_0000_0000;
    cpu.vregs[4] = 0x0000_0000_0000_0005_ffff_ffff_ffff_fb2e;
    cpu.vregs[16] = 0x4220_0000_41f0_0000_41a0_0000_4120_0000;
    cpu.vregs[17] = 0xc020_0000_0000_0000_3ff4_0000_0000_0000;
    cpu.vregs[18] = 0xc080_0000_c040_0000_c000_0000_bf80_0000;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e21_cc10); // fmla v16.4s, v0.4s, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ee3_cc51); // fmls v17.2d, v2.2d, v3.2d
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4fa1_1812); // fmla v18.4s, v0.4s, v1.s[3]
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4e21_c413); // fmaxnm v19.4s, v0.4s, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x6e21_d414); // faddp v20.4s, v0.4s, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x4ea1_b815); // fcvtzs v21.4s, v0.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x6e61_a876); // fcvtnu v22.2d, v3.2d
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x4e21_c837); // fcvtas v23.4s, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0x4f3c_fc18); // fcvtzs v24.4s, v0.4s, #4
    writeInsn(fixture.ram, boot.ram_base_addr + 36, 0x4f78_e499); // scvtf v25.2d, v4.2d, #8
    writeInsn(fixture.ram, boot.ram_base_addr + 40, 0x4e61_781a); // fcvtl2 v26.2d, v0.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 44, 0x0e21_683b); // fcvtn v27.4h, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 48, 0x4e21_883c); // frintn v28.4s, v1.4s
    writeInsn(fixture.ram, boot.ram_base_addr + 52, 0x6e61_887d); // frinta v29.2d, v3.2d
    writeInsn(fixture.ram, boot.ram_base_addr + 56, 0x4ea0_e81e); // fcmlt v30.4s, v0.4s, #0.0
    writeInsn(fixture.ram, boot.ram_base_addr + 60, 0x6ea1_ec1f); // facgt v31.4s, v0.4s, v1.4s
    try cpu.runFor(&fixture.mem, 16);

    try std.testing.expectEqual(@as(u128, 0x421c_0000_d190_5ae1_4197_0000_4168_0000), cpu.vregs[16]); // fmla
    try std.testing.expectEqual(@as(u128, 0x7e27_e43c_8800_759c_4024_0000_0000_0000), cpu.vregs[17]); // fmls
    try std.testing.expectEqual(@as(u128, 0xc0a0_0000_50ba_43b7_c0f4_0000_4030_0000), cpu.vregs[18]); // fmla
    try std.testing.expectEqual(@as(u128, 0x4020_0000_5015_02f9_3f00_0000_4040_0000), cpu.vregs[19]); // fmaxnm
    try std.testing.expectEqual(@as(u128, 0xc0a8_0000_4060_0000_5015_02f9_bf40_0000), cpu.vregs[20]); // faddp
    try std.testing.expectEqual(@as(u128, 0x0000_0000_7fff_ffff_ffff_fffe_0000_0001), cpu.vregs[21]); // fcvtzs
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_0000_0000_0000_0002), cpu.vregs[22]); // fcvtnu
    try std.testing.expectEqual(@as(u128, 0x0000_0003_ffff_fff8_0000_0001_0000_0003), cpu.vregs[23]); // fcvtas
    try std.testing.expectEqual(@as(u128, 0xffff_fffa_7fff_ffff_ffff_ffdc_0000_0018), cpu.vregs[24]); // fcvtzs
    try std.testing.expectEqual(@as(u128, 0x3f94_0000_0000_0000_c013_4800_0000_0000), cpu.vregs[25]); // scvtf
    try std.testing.expectEqual(@as(u128, 0xbfd9_9999_a000_0000_4202_a05f_2000_0000), cpu.vregs[26]); // fcvtl2
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_4100_c7c0_3800_4200), cpu.vregs[27]); // fcvtn
    try std.testing.expectEqual(@as(u128, 0x4000_0000_c100_0000_0000_0000_4040_0000), cpu.vregs[28]); // frintn
    try std.testing.expectEqual(@as(u128, 0xbff0_0000_0000_0000_4008_0000_0000_0000), cpu.vregs[29]); // frinta
    try std.testing.expectEqual(@as(u128, 0xffff_ffff_0000_0000_ffff_ffff_0000_0000), cpu.vregs[30]); // fcmlt
    try std.testing.expectEqual(@as(u128, 0x0000_0000_ffff_ffff_ffff_ffff_0000_0000), cpu.vregs[31]); // facgt
}

test "aarch64 by-element long, 32-bit by-element Rm and scalar fp conversion forms" {
    // Expected values come from an AArch64 CPU. `mul ... v24.s[1]` needs the M bit as
    // part of Rm; `fcsel ..., nv` selects the first operand (NV means always).
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0x7f80_01fe_8000_7fff_0123_4567_89ab_cdef;
    cpu.vregs[1] = 0x8001_fe02_7fff_8000_fedc_ba98_7654_3210;
    cpu.vregs[2] = 0x401c_0000_0000_0000_c004_0000_0000_0000;
    cpu.vregs[3] = 0xbfe8_0000_0000_0000_430c_6bf5_2634_0000;
    cpu.vregs[24] = 0x0000_0005_0000_0003_0000_0007_0000_0009;
    cpu.regs[2] = 0x0000_0000_8000_0000;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0f51_2810); // smlal v16.4s, v0.4h, v1.h[5]
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6f81_a811); // umull2 v17.2d, v0.4s, v1.s[2]
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x6f71_0812); // mla v18.8h, v0.8h, v1.h[7]
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4fb8_8013); // mul v19.4s, v0.4s, v24.s[1]
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x4f41_6014); // smlsl2 v20.4s, v0.8h, v1.h[0]
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x1e63_c055); // fcvt h21, d2
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x1ee2_4016); // fcvt s22, h0
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x1e63_fc57); // fcsel d23, d2, d3, nv
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0x1e60_0040); // fcvtns w0, d2
    writeInsn(fixture.ram, boot.ram_base_addr + 36, 0x9e58_d861); // fcvtzs x1, d3, #10
    writeInsn(fixture.ram, boot.ram_base_addr + 40, 0x9e62_0059); // scvtf d25, x2
    writeInsn(fixture.ram, boot.ram_base_addr + 44, 0x1e59_b063); // fcvtzu w3, d3, #20
    try cpu.runFor(&fixture.mem, 12);

    try std.testing.expectEqual(@as(u128, 0x0091_7edd_22b3_3a99_c4d5_f655_e6f7_b211), cpu.vregs[16]); // smlal
    try std.testing.expectEqual(@as(u128, 0x3fbf_c13e_ff01_0000_3fff_ffff_4000_8000), cpu.vregs[17]); // umull2
    try std.testing.expectEqual(@as(u128, 0x7f80_01fe_8000_ffff_8123_c567_09ab_4def), cpu.vregs[18]); // mla
    try std.testing.expectEqual(@as(u128, 0x7c80_0df2_8003_7ff9_07f6_e5d1_c3b2_a189), cpu.vregs[19]); // mul
    try std.testing.expectEqual(@as(u128, 0xe711_0800_ff9c_4420_1908_0000_e6f8_3210), cpu.vregs[20]); // smlsl2
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_0000_0000_0000_c100), cpu.vregs[21]); // fcvt
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_0000_0000_c1bd_e000), cpu.vregs[22]); // fcvt
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_c004_0000_0000_0000), cpu.vregs[23]); // fcsel
    try std.testing.expectEqual(@as(u64, 0x0000_0000_ffff_fffe), cpu.regs[0]); // fcvtns
    try std.testing.expectEqual(@as(u64, 0x0e35_fa93_1a00_0000), cpu.regs[1]); // fcvtzs
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_41e0_0000_0000_0000), cpu.vregs[25]); // scvtf
    try std.testing.expectEqual(@as(u64, 0x0000_0000_ffff_ffff), cpu.regs[3]); // fcvtzu
}

test "aarch64 vector load/store single structure, two to four registers" {
    // Expected values come from an AArch64 CPU.
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x800;
    for (0..128) |i| fixture.ram[0x800 + i] = @truncate(i * 37 + 11);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0x0f0e_0d0c_0b0a_0908_0706_0504_0302_0100;
    cpu.vregs[1] = 0x1f1e_1d1c_1b1a_1918_1716_1514_1312_1110;
    cpu.vregs[2] = 0x2f2e_2d2c_2b2a_2928_2726_2524_2322_2120;
    cpu.vregs[3] = 0x3f3e_3d3c_3b3a_3938_3736_3534_3332_3130;
    for (16..25) |r| cpu.vregs[r] = 0xaaaa_aaaa_aaaa_aaaa_aaaa_aaaa_aaaa_aaaa;
    cpu.regs[5] = data + 0x0;
    cpu.regs[6] = data + 0x40;
    cpu.regs[7] = data + 0x50;
    cpu.regs[8] = data + 0x60;
    cpu.regs[9] = 12;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0d20_b0a0); // st4 {v0.s, v1.s, v2.s, v3.s}[1], [x5]
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4d40_68d0); // ld3 {v16.h, v17.h, v18.h}[5], [x6]
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4dff_c4f3); // ld2r {v19.8h, v20.8h}, [x7], #4
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x4de9_2515); // ld4 {v21.b, v22.b, v23.b, v24.b}[9], [x8], x9
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0x05, 0x06, 0x07, 0x14, 0x15, 0x16, 0x17, 0x24, 0x25, 0x26, 0x27, 0x34, 0x35, 0x36, 0x37 }, fixture.ram[0x800..0x810]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_704b_aaaa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[16]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_ba95_aaaa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[17]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_04df_aaaa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[18]);
    try std.testing.expectEqual(@as(u128, 0xc09b_c09b_c09b_c09b_c09b_c09b_c09b_c09b), cpu.vregs[19]);
    try std.testing.expectEqual(@as(u128, 0x0ae5_0ae5_0ae5_0ae5_0ae5_0ae5_0ae5_0ae5), cpu.vregs[20]);
    try std.testing.expectEqual(data + 0x54, cpu.regs[7]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_aaaa_ebaa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[21]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_aaaa_10aa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[22]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_aaaa_35aa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[23]);
    try std.testing.expectEqual(@as(u128, 0xaaaa_aaaa_aaaa_5aaa_aaaa_aaaa_aaaa_aaaa), cpu.vregs[24]);
    try std.testing.expectEqual(data + 0x6c, cpu.regs[8]);
}

test "aarch64 vector widening multiply accumulate long" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[0] = 0x0006_0005_0004_0003_0000_0000_0000_0000;
    cpu.vregs[1] = 0x000a_0009_0008_0007_0000_0000_0000_0000;
    cpu.vregs[3] = vector4x32(100, 200, 300, 400);
    cpu.vregs[2] = 0x0807_0605_fc03_02ff;
    cpu.vregs[4] = 0x0908_0706_05fe_0302;
    cpu.vregs[5] = replicateElement(100, 16);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e61_8003);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x0e24_a045);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(vector4x32(121, 232, 345, 460), cpu.vregs[3]);
    try std.testing.expectEqual(@as(u128, 0x001c_002c_003a_0046_0078_006a_005e_0066), cpu.vregs[5]);
}

test "aarch64 vector saturating doubling multiply high by element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[0] = 0x8000_0000;
    cpu.vregs[1] = (@as(u128, 0x4000_0000) << 32) | 0x8000_0000;
    setVectorElement(&cpu.vregs[3], 5, 16, 0x4000);
    cpu.vregs[7] = 0x7fff_0001_8000_4000;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0f80_c022);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x0f53_d8e6);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0xc000_0000_7fff_ffff), cpu.vregs[2]);
    try std.testing.expectEqual(@as(u128, 0x4000_0001_c000_2000), cpu.vregs[6]);
}

test "aarch64 vector multiply accumulate by element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[0] = @as(u128, 7) << 32;
    cpu.vregs[1] = vector4x32(10, 20, 0, 0);
    cpu.vregs[2] = vector4x32(3, 4, 0, 0);
    setVectorElement(&cpu.vregs[3], 5, 16, 4);
    cpu.vregs[6] = 0x0064_0064_0064_0064;
    cpu.vregs[7] = 0x0004_0003_0002_0001;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x2fa0_0041);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x2f53_48e6);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(vector4x32(31, 48, 0, 0), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x0054_0058_005c_0060), cpu.vregs[6]);
}

test "aarch64 vector multiply by element" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    cpu.vregs[5] = vector4x32(2, 3, 4, 5);
    cpu.vregs[6] = vector4x32(0, 0, 7, 0);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4f86_88a6);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(vector4x32(14, 21, 28, 35), cpu.vregs[6]);

    setVectorElement(&cpu.vregs[3], 5, 16, 4);
    cpu.vregs[7] = 0x0004_0003_0002_0001;

    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x0f53_88e6);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u128, 0x0010_000c_0008_0004), cpu.vregs[6]);
}

test "aarch64 vector multiply accumulate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = vector4x32(10, 20, 30, 40);
    cpu.vregs[1] = vector4x32(1, 2, 0, 0);
    cpu.vregs[2] = vector4x32(5, 6, 0, 0);
    cpu.vregs[3] = vector4x32(10, 20, 30, 40);
    cpu.vregs[4] = vector4x32(1, 2, 3, 4);
    cpu.vregs[5] = vector4x32(5, 6, 7, 8);
    cpu.vregs[6] = vector4x32(100, 100, 0, 0);
    cpu.vregs[7] = vector4x32(7, 8, 0, 0);
    cpu.vregs[8] = vector4x32(3, 4, 0, 0);
    cpu.vregs[18] = 0;
    cpu.vregs[19] = vector4x32(2, 3, 0, 0);
    cpu.vregs[20] = vector4x32(4, 5, 0, 0);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0ea2_9420);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea5_9483);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x2ea8_94e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x0eb4_9e72);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(vector4x32(15, 32, 0, 0), cpu.vregs[0]);
    try std.testing.expectEqual(vector4x32(15, 32, 51, 72), cpu.vregs[3]);
    try std.testing.expectEqual(vector4x32(79, 68, 0, 0), cpu.vregs[6]);
    try std.testing.expectEqual(vector4x32(8, 15, 0, 0), cpu.vregs[18]);
}

test "aarch64 vector eor" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[13] = std.math.maxInt(u128);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6e2d_1dad);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0), cpu.vregs[13]);
}

test "aarch64 vector bitwise not" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = 0x1122_3344_5566_7788_99aa_bbcc_ddee_ff00;
    cpu.vregs[3] = (@as(u128, 0xffff_ffff_ffff_ffff) << 64) | 0x0102_0304_0506_0708;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e20_5bff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x2e20_5862);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0xeedd_ccbb_aa99_8877_6655_4433_2211_00ff), cpu.vregs[31]);
    try std.testing.expectEqual(@as(u128, 0xfefd_fcfb_faf9_f8f7), cpu.vregs[2]);
}

test "aarch64 vector rev16 bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = 0x1122_3344_5566_7788_99aa_bbcc_ddee_ff00;
    cpu.vregs[1] = (@as(u128, std.math.maxInt(u64)) << 64) | 0x0102_0304_0506_0708;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e20_1bfe);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x0e20_1820);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0x2211_4433_6655_8877_aa99_ccbb_eedd_00ff), cpu.vregs[30]);
    try std.testing.expectEqual(@as(u128, 0x0201_0403_0605_0807), cpu.vregs[0]);
}

test "aarch64 vector rev32 halfwords" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[12] = 0x0008_0007_0006_0005_0004_0003_0002_0001;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6e60_098c);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0007_0008_0005_0006_0003_0004_0001_0002), cpu.vregs[12]);
}

test "aarch64 vector rev64 words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = vector4x32(0x11, 0x22, 0x33, 0x44);
    cpu.vregs[30] = vector4x32(0xaa, 0xbb, 0xcc, 0xdd);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0ea0_0bff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea0_0bde);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(vector4x32(0x22, 0x11, 0, 0), cpu.vregs[31]);
    try std.testing.expectEqual(vector4x32(0xbb, 0xaa, 0xdd, 0xcc), cpu.vregs[30]);
}

test "aarch64 vector count bits bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0xffff_ffff_ffff_ffff_80_7f_55_33_0f_03_01_00;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x0e20_5800);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x01_07_04_04_04_02_01_00), cpu.vregs[0]);
}

test "aarch64 vector count leading bits" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    const clz_input = [_]u8{ 0, 1, 2, 3, 4, 8, 0x0f, 0x10, 0x7f, 0x80, 0xff, 0x55, 0x20, 0x40, 0x01, 0xf0 };
    const clz_expected = [_]u8{ 8, 7, 6, 6, 5, 4, 4, 3, 1, 0, 0, 1, 2, 1, 7, 0 };
    const cls_input = [_]u8{ 0xff, 0xfe, 0xfc, 0x80, 0xc0, 0x00, 0x01, 0x03, 0x3f, 0x7f, 0x55, 0xaa, 0xf0, 0x0f, 0x81, 0x7e };
    const cls_expected = [_]u8{ 7, 6, 5, 0, 1, 7, 6, 5, 1, 0, 0, 0, 3, 3, 0, 0 };
    var expected_clz: u128 = 0;
    var expected_cls: u128 = 0;
    for (clz_input, clz_expected, cls_input, cls_expected, 0..) |clz_value, clz_count, cls_value, cls_count, index| {
        setVectorByte(&cpu.vregs[28], index, clz_value);
        setVectorByte(&expected_clz, index, clz_count);
        setVectorByte(&cpu.vregs[3], index, cls_value);
        setVectorByte(&expected_cls, index, cls_count);
    }

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e20_4b9c);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e20_4862);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(expected_clz, cpu.vregs[28]);
    try std.testing.expectEqual(expected_cls, cpu.vregs[2]);
}

test "aarch64 vector unsigned add long across bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0xffff_ffff_ffff_ffff_01_07_04_04_04_02_01_00;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x2e30_3800);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x17), cpu.vregs[0]);
}

test "aarch64 vector shift left immediate words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = 0x0000_0004_8000_0003_0000_0002_0000_0001;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4f2c_57c4);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0000_4000_0000_3000_0000_2000_0000_1000), cpu.vregs[4]);
}

test "aarch64 vector shift left insert immediate halfwords" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = 0xaaaa_aaaa_aaaa_aaaa;
    cpu.vregs[31] = 0x0008_0007_0006_0005;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x2f1c_57fe);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x8aaa_7aaa_6aaa_5aaa), cpu.vregs[30]);
}

test "aarch64 vector shift left long bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const bytes = [_]u8{ 0x80, 0x7f, 0xff, 0x00, 0x01, 0xfe, 0x40, 0xc0 };
    for (bytes, 0..) |byte, index| {
        setVectorElement(&cpu.vregs[31], index, 8, byte);
        setVectorElement(&cpu.vregs[30], index, 8, byte);
    }

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0f08_a7fd);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x2f08_a7de);
    try cpu.runFor(&fixture.mem, 2);

    for (bytes, 0..) |byte, index| {
        const signed = @as(i16, @as(i8, @bitCast(byte)));
        try std.testing.expectEqual(@as(u64, @as(u16, @bitCast(signed))), vectorElement(cpu.vregs[29], index, 16));
        try std.testing.expectEqual(@as(u64, byte), vectorElement(cpu.vregs[30], index, 16));
    }
}

test "aarch64 vector shift left long by element width" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[2] = vector4x32(0x1122_3344, 0x5566_7788, 0x99aa_bbcc, 0xddee_ff00);
    cpu.vregs[11] = vector4x32(0x0102_0304, 0x1112_1314, 0x2122_2324, 0x3132_3334);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x2ea1_3842);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x6ea1_396a);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual((@as(u128, 0x5566_7788_0000_0000) << 64) | 0x1122_3344_0000_0000, cpu.vregs[2]);
    try std.testing.expectEqual((@as(u128, 0x3132_3334_0000_0000) << 64) | 0x2122_2324_0000_0000, cpu.vregs[10]);
}

test "aarch64 vector shift right insert immediate words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[4] = 0xaaaa_aaaa_bbbb_bbbb_cccc_cccc_dddd_dddd;
    cpu.vregs[30] = 0x1234_5678_89ab_cdef_0bad_f00d_fedc_ba98;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6f2c_47c4);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0xaaaa_a123_bbbb_b89a_cccc_c0ba_dddd_dfed), cpu.vregs[4]);
}

test "aarch64 vector immediate right shifts" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const bytes = [_]u8{ 0xff, 0x80, 0x7f, 0x10, 0x01, 0xfe, 0x40, 0xc0, 0x11, 0x90, 0x70, 0xf0, 0x08, 0x88, 0x78, 0xf8 };
    for (bytes, 0..) |byte, index| {
        setVectorElement(&cpu.vregs[0], index, 8, byte);
        setVectorElement(&cpu.vregs[1], index, 8, byte);
    }

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6f0c_0400);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4f0c_0421);
    try cpu.runFor(&fixture.mem, 2);

    for (bytes, 0..) |byte, index| {
        const signed_shifted = signedInt(byte, 8) >> 4;
        try std.testing.expectEqual(@as(u64, byte >> 4), vectorElement(cpu.vregs[0], index, 8));
        try std.testing.expectEqual(@as(u64, @truncate(@as(u128, @bitCast(signed_shifted)))) & 0xff, vectorElement(cpu.vregs[1], index, 8));
    }
}

test "aarch64 vector immediate right shift accumulate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const halfwords = [_]u16{ 0x0004, 0x0008, 0x0010, 0x0100, 0xfffc, 0x8000, 0x7fff, 0x1234 };
    for (halfwords, 0..) |value, index| setVectorElement(&cpu.vregs[29], index, 16, value);
    cpu.vregs[31] = replicateElement(3, 16);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6f1e_17bf);
    try cpu.runFor(&fixture.mem, 1);

    for (halfwords, 0..) |value, index| {
        try std.testing.expectEqual(@as(u64, (3 + (value >> 2)) & 0xffff), vectorElement(cpu.vregs[31], index, 16));
    }
}

test "aarch64 vector shift right narrow immediate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const halfwords = [_]u16{ 0x0010, 0x00ff, 0x0100, 0x1234, 0xfff0, 0x8000, 0x0007, 0x0008 };
    for (halfwords, 0..) |value, index| {
        setVectorElement(&cpu.vregs[4], index, 16, value);
        setVectorElement(&cpu.vregs[5], index, 16, value);
    }
    cpu.vregs[6] = 0x1111_2222_3333_4444;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0f0c_8484);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4f0c_8ca6);
    try cpu.runFor(&fixture.mem, 2);

    var expected_lower: u128 = 0;
    var expected_upper: u128 = 0x1111_2222_3333_4444;
    for (halfwords, 0..) |value, index| {
        setVectorElement(&expected_lower, index, 8, (value >> 4) & 0xff);
        setVectorElement(&expected_upper, index + 8, 8, ((@as(u32, value) + 8) >> 4) & 0xff);
    }
    try std.testing.expectEqual(expected_lower, cpu.vregs[4]);
    try std.testing.expectEqual(expected_upper, cpu.vregs[6]);
}

test "aarch64 scalar immediate right shifts" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[31] = 0xff00_0000_0000_0000;
    cpu.vregs[2] = 0xf000_0000_0000_0000;
    cpu.vregs[30] = 3;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x7f48_07ff);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x5f7d_0441);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x5f52_57c5);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u128, 0xff), cpu.vregs[31]);
    try std.testing.expectEqual(@as(u128, 0xfe00_0000_0000_0000), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 3 << 18), cpu.vregs[5]);
}

test "aarch64 vector variable shifts" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = (@as(u128, 0x8000_0000_0000_0000) << 64) | 4;
    cpu.vregs[3] = (@as(u128, 0xffff_ffff_ffff_fffc) << 64) | 2;
    cpu.vregs[8] = vector4x32(0xffff_fff0, 0x4000_0000, 1, 2);
    cpu.vregs[9] = vector4x32(0xffff_fffe, 1, 33, 0xffff_ffd8);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6ee3_4403);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea9_4507);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual((@as(u128, 0x0800_0000_0000_0000) << 64) | 16, cpu.vregs[3]);
    try std.testing.expectEqual(vector4x32(0xffff_fffc, 0x8000_0000, 0, 0), cpu.vregs[7]);
}

test "aarch64 vector narrow lower and upper halves" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[3] = (@as(u128, 0x1111_2222_3333_4444) << 64) | 0xaaaa_bbbb_cccc_dddd;
    cpu.vregs[9] = (@as(u128, 0x5555_6666_7777_8888) << 64) | 0x9999_aaaa_bbbb_cccc;
    cpu.vregs[8] = 0x1234_5678_9abc_def0;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0ea1_2863);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4ea1_2928);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, 0x3333_4444_cccc_dddd), cpu.vregs[3]);
    try std.testing.expectEqual((@as(u128, 0x7777_8888_bbbb_cccc) << 64) | 0x1234_5678_9abc_def0, cpu.vregs[8]);
}

test "aarch64 vector add and subtract high narrow" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const add_lhs = [_]u16{ 0x00ff, 0x0001, 0x0180, 0x8000, 0x0100, 0xffff, 0x0000, 0x7fff };
    const add_rhs = [_]u16{ 0x0001, 0x00ff, 0x0000, 0x8000, 0xff00, 0x0001, 0xffff, 0x0001 };
    const sub_lhs = [_]u16{ 0x0200, 0x0000, 0x1000, 0x8000, 0x7fff, 0x0001, 0xffff, 0x1234 };
    const sub_rhs = [_]u16{ 0x0100, 0x0001, 0x2000, 0x7fff, 0x8000, 0xffff, 0x0001, 0x0234 };
    for (add_lhs, add_rhs, sub_lhs, sub_rhs, 0..) |a, b, c, d, index| {
        setVectorElement(&cpu.vregs[1], index, 16, a);
        setVectorElement(&cpu.vregs[2], index, 16, b);
        setVectorElement(&cpu.vregs[5], index, 16, c);
        setVectorElement(&cpu.vregs[6], index, 16, d);
    }
    cpu.vregs[4] = 0x8877_6655_4433_2211;
    cpu.vregs[7] = 0x1122_3344_5566_7788;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x0e20_4000 | (@as(u32, 2) << 16) | (@as(u32, 1) << 5) | 10);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x2e20_4000 | (@as(u32, 2) << 16) | (@as(u32, 1) << 5) | 11);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x4e20_6000 | (@as(u32, 6) << 16) | (@as(u32, 5) << 5) | 4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x6e20_6000 | (@as(u32, 6) << 16) | (@as(u32, 5) << 5) | 7);
    try cpu.runFor(&fixture.mem, 4);

    var expected_add: u128 = 0;
    var expected_radd: u128 = 0;
    var expected_sub: u128 = 0x8877_6655_4433_2211;
    var expected_rsub: u128 = 0x1122_3344_5566_7788;
    for (add_lhs, add_rhs, sub_lhs, sub_rhs, 0..) |a, b, c, d, index| {
        const sum = a +% b;
        const rounded_sum = sum +% 0x80;
        const diff = c -% d;
        const rounded_diff = diff +% 0x80;
        setVectorElement(&expected_add, index, 8, sum >> 8);
        setVectorElement(&expected_radd, index, 8, rounded_sum >> 8);
        setVectorElement(&expected_sub, index + 8, 8, diff >> 8);
        setVectorElement(&expected_rsub, index + 8, 8, rounded_diff >> 8);
    }
    try std.testing.expectEqual(expected_add, cpu.vregs[10]);
    try std.testing.expectEqual(expected_radd, cpu.vregs[11]);
    try std.testing.expectEqual(expected_sub, cpu.vregs[4]);
    try std.testing.expectEqual(expected_rsub, cpu.vregs[7]);
}

test "aarch64 vector extract bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    for (0..16) |index| {
        setVectorByte(&cpu.vregs[8], index, @intCast(0x10 + index));
        setVectorByte(&cpu.vregs[4], index, @intCast(0x40 + index));
    }
    for (0..8) |index| {
        setVectorByte(&cpu.vregs[5], index, @intCast(0x80 + index));
    }

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x6e04_7901);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x2e05_3883);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u8, 0x1f), vectorByte(cpu.vregs[1], 0));
    for (1..16) |index| try std.testing.expectEqual(@as(u8, @intCast(0x3f + index)), vectorByte(cpu.vregs[1], index));
    try std.testing.expectEqual(@as(u8, 0x47), vectorByte(cpu.vregs[3], 0));
    for (1..8) |index| try std.testing.expectEqual(@as(u8, @intCast(0x7f + index)), vectorByte(cpu.vregs[3], index));
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @truncate(cpu.vregs[3] >> 64)));
}

test "aarch64 vector table lookup single register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    var table: u128 = 0;
    var indices: u128 = 0;
    for (0..16) |index| {
        setVectorByte(&table, index, @intCast(0xa0 + index));
        setVectorByte(&indices, index, @intCast(if (index < 8) 15 - index else 16 + index));
    }
    cpu.vregs[12] = table;
    cpu.vregs[31] = indices;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4e1f_018c);
    try cpu.runFor(&fixture.mem, 1);

    var expected: u128 = 0;
    for (0..16) |index| {
        const value: u8 = if (index < 8) @intCast(0xa0 + 15 - index) else 0;
        setVectorByte(&expected, index, value);
    }
    try std.testing.expectEqual(expected, cpu.vregs[12]);
}

test "aarch64 bitfield and extract aliases" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 0xb0;
    cpu.regs[3] = 0x0123_4567_89ab_cdef;
    cpu.regs[5] = 0xfedc_ba98_7654_3210;
    cpu.regs[7] = 0xffff_ffff_ffff_fe00;
    cpu.regs[21] = 0x8000;
    cpu.regs[22] = 0xffff_0000_0000_ff00;
    cpu.regs[23] = 0x0ab0;
    cpu.regs[25] = 0x0123_4567_89ab_cdef;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd343_1c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd37c_ec62);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd348_fca4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9349_fce6);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x9348_3eb4);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xb344_2ef6);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x93d9_3738);
    try cpu.runFor(&fixture.mem, 7);
    try std.testing.expectEqual(@as(u64, 0x16), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), cpu.regs[2]);
    try std.testing.expectEqual(@as(u64, 0x00fe_dcba_9876_5432), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ff80), cpu.regs[20]);
    try std.testing.expectEqual(@as(u64, 0xffff_0000_0000_ffab), cpu.regs[22]);
    try std.testing.expectEqual(rotateRight(0x0123_4567_89ab_cdef, 13, 64), cpu.regs[24]);
}

test "aarch64 bfm preserves destination outside inserted mask" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[5] = 5;
    cpu.regs[9] = 25;
    cpu.regs[16] = 0x0050_0070_b559_3519;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xb340_1530);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xb360_08b0);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, 0x0050_0075_b559_3519), cpu.regs[16]);
}

test "aarch64 data processing one source clz" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[9] = 0x7f_ffff_ffff;

    writeInsn(fixture.ram, boot.ram_base_addr, 0xdac0_1129);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 25), cpu.regs[9]);
}

test "aarch64 conditional select variants" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 11;
    cpu.regs[2] = 22;
    cpu.regs[4] = 33;
    cpu.regs[5] = 40;
    cpu.regs[7] = 55;
    cpu.regs[8] = 0x00ff_00ff_00ff_00ff;
    cpu.regs[10] = 66;
    cpu.regs[11] = 77;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9a82_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9a85_1483);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xda88_a0e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xda8b_b549);

    cpu.nzcv = flag_z | flag_n;
    try cpu.step(&fixture.mem);
    cpu.nzcv = flag_z;
    try cpu.step(&fixture.mem);
    cpu.nzcv = flag_n;
    try cpu.step(&fixture.mem);
    cpu.nzcv = 0;
    try cpu.step(&fixture.mem);

    try std.testing.expectEqual(@as(u64, 11), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 41), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0xff00_ff00_ff00_ff00), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffb3), cpu.regs[9]);
}

test "aarch64 add sub extended register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 100;
    cpu.regs[2] = 3;
    cpu.sp = 1000;
    cpu.regs[4] = 24;
    cpu.regs[6] = 100;
    cpu.regs[7] = @as(u32, @bitCast(@as(i32, -5)));
    cpu.regs[11] = std.math.maxInt(u64);
    cpu.regs[12] = 1;
    cpu.regs[13] = 10;
    cpu.regs[14] = 20;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x8b22_4c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x8b24_63e3);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xcb27_c8c5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xab2c_616a);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xeb2e_c1bf);
    try cpu.runFor(&fixture.mem, 5);
    try std.testing.expectEqual(@as(u64, 124), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 1024), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 120), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[10]);
    try std.testing.expect((cpu.nzcv & flag_n) != 0);
    try std.testing.expect((cpu.nzcv & flag_z) == 0);
    try std.testing.expect((cpu.nzcv & flag_c) == 0);
}

test "aarch64 variable shift register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[16] = 3;
    cpu.regs[17] = 4;
    cpu.regs[19] = 0x1000;
    cpu.regs[20] = 8;
    cpu.regs[22] = 0xffff_ffff_ffff_f000;
    cpu.regs[23] = 8;
    cpu.regs[25] = 0x0123_4567_89ab_cdef;
    cpu.regs[26] = 8;
    cpu.regs[1] = 3;
    cpu.regs[2] = 4;
    cpu.regs[4] = 0xffff_f000;
    cpu.regs[5] = 8;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9ad1_220f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9ad4_2672);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9ad7_2ad5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9ada_2f38);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x1ac2_2020);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x1ac5_2883);
    try cpu.runFor(&fixture.mem, 6);
    try std.testing.expectEqual(@as(u64, 48), cpu.regs[15]);
    try std.testing.expectEqual(@as(u64, 0x10), cpu.regs[18]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_fff0), cpu.regs[21]);
    try std.testing.expectEqual(rotateRight(0x0123_4567_89ab_cdef, 8, 64), cpu.regs[24]);
    try std.testing.expectEqual(@as(u64, 48), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0xffff_fff0), cpu.regs[3]);
}

test "aarch64 divide register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 52;
    cpu.regs[1] = @as(u64, @bitCast(@as(i64, -45)));
    cpu.regs[24] = 8;
    cpu.regs[25] = 4;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9ad8_0800);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9ad9_0c21);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, 6), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -11))), cpu.regs[1]);
}

test "aarch64 crc32 register variants" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    const accumulator: u64 = 0x1234_5678;
    const data: u64 = 0x1122_3344_5566_7788;
    inline for (.{ 2, 5, 8, 11, 14, 17, 20, 23 }) |reg| cpu.regs[reg] = accumulator;
    inline for (.{ 3, 6, 9, 12, 15, 18, 21, 24 }) |reg| cpu.regs[reg] = data;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1ac3_4041);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1ac6_44a4);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1ac9_4907);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9acc_4d6a);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x1acf_51cd);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x1ad2_5630);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x1ad5_5a93);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x9ad8_5ef6);
    try cpu.runFor(&fixture.mem, 8);

    try std.testing.expectEqual(@as(u64, 0xbdaf_c64a), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 0x58d5_e3d7), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0xdfdc_d195), cpu.regs[7]);
    try std.testing.expectEqual(@as(u64, 0xc26d_f9b6), cpu.regs[10]);
    try std.testing.expectEqual(@as(u64, 0xf37c_5b23), cpu.regs[13]);
    try std.testing.expectEqual(@as(u64, 0x964c_3197), cpu.regs[16]);
    try std.testing.expectEqual(@as(u64, 0xf164_2438), cpu.regs[19]);
    try std.testing.expectEqual(@as(u64, 0x693b_8e8b), cpu.regs[22]);
}

test "aarch64 add sub with carry" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.nzcv = flag_c;
    cpu.regs[1] = 10;
    cpu.regs[2] = 20;
    cpu.regs[4] = std.math.maxInt(u64);
    cpu.regs[5] = 0;
    cpu.regs[7] = 50;
    cpu.regs[8] = 8;
    cpu.regs[10] = 0;
    cpu.regs[11] = 1;
    cpu.regs[13] = 1;
    cpu.regs[14] = 2;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9a02_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xba05_0083);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xda08_00e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xfa0b_0149);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x1a0e_01ac);
    try cpu.runFor(&fixture.mem, 5);
    try std.testing.expectEqual(@as(u64, 31), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[6]);
    try std.testing.expectEqual(std.math.maxInt(u64), cpu.regs[9]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[12]);
    try std.testing.expect((cpu.nzcv & flag_n) != 0);
    try std.testing.expect((cpu.nzcv & flag_c) == 0);
}

test "aarch64 multiply aliases" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 7;
    cpu.regs[4] = 6;
    cpu.regs[7] = 5;
    cpu.regs[8] = 3;
    cpu.regs[9] = 40;
    cpu.regs[11] = 4;
    cpu.regs[23] = @as(u32, @bitCast(@as(i32, -2)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9b04_7c25);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9b08_1ce6);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9b0b_252a);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9b24_06e4);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, 42), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 20), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 200), cpu.regs[10]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), cpu.regs[4]);
}

test "aarch64 conditional compare register and immediate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 5;
    cpu.regs[2] = 5;
    cpu.regs[4] = 1;
    cpu.regs[5] = 2;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xfa42_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xba45_1864);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x7a45_b088);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x3a47_a8c2);

    cpu.nzcv = flag_z;
    try cpu.step(&fixture.mem);
    try std.testing.expect((cpu.nzcv & flag_z) != 0);
    try std.testing.expect((cpu.nzcv & flag_c) != 0);

    cpu.nzcv = flag_z;
    try cpu.step(&fixture.mem);
    try std.testing.expectEqual(@as(u32, flag_z), cpu.nzcv);

    cpu.nzcv = flag_n;
    try cpu.step(&fixture.mem);
    try std.testing.expect((cpu.nzcv & flag_n) != 0);
    try std.testing.expect((cpu.nzcv & flag_c) == 0);

    cpu.nzcv = flag_n;
    try cpu.step(&fixture.mem);
    try std.testing.expectEqual(@as(u32, flag_c), cpu.nzcv);
}

test "aarch64 exclusive acquire release load store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x500;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    try fixture.mem.writeInt(u64, data, 0x1111_2222_3333_4444);
    cpu.regs[5] = data + 16;
    try fixture.mem.writeInt(u64, data + 16, 0x5555_6666_7777_8888);
    cpu.regs[7] = 0x9999_aaaa_bbbb_cccc;
    cpu.regs[8] = data + 32;
    cpu.regs[13] = 0xdddd_eeee_ffff_0001;
    cpu.regs[14] = data + 40;
    cpu.regs[17] = data + 48;
    try fixture.mem.writeInt(u64, data + 48, 0x1234);
    try fixture.mem.writeInt(u64, data + 56, 0x5678);
    cpu.regs[22] = 0xabcd;
    cpu.regs[23] = 0xef01;
    cpu.regs[24] = data + 64;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xc85f_7c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xc85f_fca4);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xc85f_7d09);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xc806_7d07);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xc85f_7dca);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xc80c_fdcd);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0xc87f_422f);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0xc87f_4f12);
    writeInsn(fixture.ram, boot.ram_base_addr + 32, 0xc835_5f16);
    writeInsn(fixture.ram, boot.ram_base_addr + 36, 0xc8df_fc20);
    writeInsn(fixture.ram, boot.ram_base_addr + 40, 0xc89f_fca4);
    try cpu.runFor(&fixture.mem, 11);
    try std.testing.expectEqual(@as(u64, 0x1111_2222_3333_4444), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[12]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[21]);
    try std.testing.expectEqual(@as(u64, 0x9999_aaaa_bbbb_cccc), try fixture.mem.readInt(u64, data + 32, .read));
    try std.testing.expectEqual(@as(u64, 0xdddd_eeee_ffff_0001), try fixture.mem.readInt(u64, data + 40, .read));
    try std.testing.expectEqual(@as(u64, 0x1234), cpu.regs[15]);
    try std.testing.expectEqual(@as(u64, 0x5678), cpu.regs[16]);
    try std.testing.expectEqual(@as(u64, 0xabcd), try fixture.mem.readInt(u64, data + 64, .read));
    try std.testing.expectEqual(@as(u64, 0xef01), try fixture.mem.readInt(u64, data + 72, .read));
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), try fixture.mem.readInt(u64, data + 16, .read));
}

test "aarch64 store-exclusive in the monitored granule succeeds" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    const data = boot.ram_base_addr + 0x2000;
    writeInsn(fixture.ram, code, 0xc87f_0c22); // ldxp x2, x3, [x1]
    writeInsn(fixture.ram, code + 4, 0xc800_7c24); // stxr w0, x4, [x1]
    var cpu = Cpu.init(code, 0);
    defer cpu.deinit();
    cpu.regs[0] = 7;
    cpu.regs[1] = data;
    cpu.regs[4] = 0x1234;
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x1234), try fixture.mem.readInt(u64, data, .read));

    // Another address in the same 64-byte granule passes too; the next
    // granule does not.
    for ([_]struct { offset: u64, status: u64 }{ .{ .offset = 0x38, .status = 0 }, .{ .offset = 0x40, .status = 1 } }) |case| {
        writeInsn(fixture.ram, code + 8, 0xc85f_7c22); // ldxr x2, [x1]
        writeInsn(fixture.ram, code + 12, 0xc800_7ca4); // stxr w0, x4, [x5]
        cpu.pc = code + 8;
        cpu.regs[5] = data + case.offset;
        try cpu.runFor(&fixture.mem, 2);
        try std.testing.expectEqual(case.status, cpu.regs[0]);
    }
}

test "aarch64 exclusive store fails after clrex" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x580;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    cpu.regs[2] = 0x1234;
    try fixture.mem.writeInt(u64, data, 0xabcd);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xc85f_7c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd503_3f5f);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xc803_7c22);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u64, 1), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0xabcd), try fixture.mem.readInt(u64, data, .read));
}

test "aarch64 logical immediate and psci hvc" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[9] = 0x1234_5678_9abc_def3;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x927a_e53f);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_dec0), cpu.sp);

    cpu.regs[0] = 0;
    cpu.sp = 0xffff_0000;
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xb240_1fe0);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0xff), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0xffff_0000), cpu.sp);

    cpu.regs[0] = 0x8400_0000;
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd400_0002);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0x0001_0000), cpu.regs[0]);
}

test "aarch64 system daif immediate and dc zva" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.daif = 0;
    cpu.regs[0] = boot.ram_base_addr + 0x123;
    for (0..64) |index| fixture.ram[0x100 + index] = 0xaa;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd503_43df);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd503_43ff);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd50b_7420);
    try cpu.runFor(&fixture.mem, 3);
    try std.testing.expectEqual(@as(u64, 0), cpu.daif & 0xc0);
    try std.testing.expectEqualSlices(u8, &@as([64]u8, @splat(0)), fixture.ram[0x100..0x140]);
}

test "aarch64 icc pmr sysreg and timer irq entry" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var bus = try devices.DeviceBus.init(std.testing.allocator, &.{}, &.{});
    defer bus.deinit(std.testing.allocator);
    fixture.mem.devices = &bus;

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 0xe0;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd518_4600);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd538_4602);
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, 0xe0), cpu.icc_pmr_el1);
    try std.testing.expectEqual(@as(u64, 0xe0), cpu.regs[2]);

    cpu.pc = boot.ram_base_addr + 0x100;
    cpu.vbar_el1 = boot.ram_base_addr + 0x1000;
    cpu.daif = 0;
    cpu.cntv_ctl_el0 = 1;
    cpu.cntv_cval_el0 = 0;
    bus.gic.dist_ctlr = 1;
    bus.gic.cpu_ctlr = 1;
    bus.gic.enabled[0] = @as(u32, 1) << @intCast(gic_intid_virt_timer);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0x1000 + 0x280, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr + 0x100, cpu.elr_el1);
    try std.testing.expectEqual(@as(u64, 0x3c0), cpu.daif);
}

test "aarch64 wfi remains idle until gic wake event" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var bus = try devices.DeviceBus.init(std.testing.allocator, &.{}, &.{});
    defer bus.deinit(std.testing.allocator);
    fixture.mem.devices = &bus;

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd503_207f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd280_0540);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expect(cpu.wfi_wait);
    try std.testing.expectEqual(boot.ram_base_addr + 4, cpu.pc);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[0]);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expect(cpu.wfi_wait);
    try std.testing.expectEqual(boot.ram_base_addr + 4, cpu.pc);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[0]);

    bus.gic.dist_ctlr = 1;
    bus.gic.cpu_ctlr = 1;
    bus.gic.enabled[1] = @as(u32, 1) << 1;
    bus.setGicIrq(33, true);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expect(!cpu.wfi_wait);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[0]);
}

test "aarch64 address translate instruction updates par_el1" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd508_7800);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x204, 0xd538_7401);

    var cpu = Cpu.init(0x200, 0);
    cpu.regs[0] = 0x234;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, (1 << 11) | boot.ram_base_addr), cpu.regs[1]);
}

test "aarch64 eret returns to elr_el1" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.elr_el1 = boot.ram_base_addr + 0x100;
    cpu.spsr_el1 = 0;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd69f_03e0);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 0x100), cpu.pc);
    try std.testing.expectEqual(@as(u2, 0), cpu.current_el);
}

test "aarch64 svc from el0 vectors to lower-el sync slot" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    writeInsn(fixture.ram, boot.ram_base_addr, 0xd400_0001);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr + 4, cpu.elr_el1);
    try std.testing.expectEqual(@as(u64, esr_il | esr_ec_svc64 << 26), cpu.esr_el1);
    try std.testing.expectEqual(@as(u64, 0), cpu.spsr_el1 & 0xf);
    try std.testing.expectEqual(@as(u2, 1), cpu.current_el);
}

const El0Outcome = enum { executes, undefined, trap };
const El0Engine = enum { step, interpreter, threaded };

/// Runs `insn` once at EL0 (MMU off, Linux's EL0 controls in SCTLR_EL1
/// unless `sctlr` is given) on `engine` and reports what happened.
fn runAtEl0(fixture: anytype, insn: u32, engine: El0Engine, sctlr: u64) !struct { outcome: El0Outcome, cpu: Cpu } {
    const code = boot.ram_base_addr;
    writeInsn(fixture.ram, code, insn);
    var cpu = Cpu.init(code, 0);
    cpu.aot_enabled = false;
    cpu.threaded_enabled = engine == .threaded;
    cpu.current_el = 0;
    cpu.daif = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    cpu.sctlr_el1 = sctlr;
    cpu.cpacr_el1 = 3 << 20;
    cpu.regs[0] = boot.ram_base_addr + 0x2000;
    switch (engine) {
        .step => try cpu.step(&fixture.mem),
        .interpreter, .threaded => try cpu.runFor(&fixture.mem, 1),
    }
    defer cpu.deinit();
    if (cpu.current_el == 0) {
        try std.testing.expectEqual(code + 4, cpu.pc);
        return .{ .outcome = .executes, .cpu = cpu };
    }
    try std.testing.expectEqual(code, cpu.elr_el1);
    return switch (cpu.esr_el1 >> 26) {
        esr_ec_unknown => .{ .outcome = .undefined, .cpu = cpu },
        esr_ec_sys64 => .{ .outcome = .trap, .cpu = cpu },
        else => error.UnexpectedException,
    };
}

test "aarch64 shift immediates of xzr on every engine" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    const words = [_]u32{
        0xd340_ffe2, // lsr x2, xzr, #0
        0xd355_ffe2, // lsr x2, xzr, #21
        0x936e_ffe2, // asr x2, xzr, #46
        0xd37a_e7e2, // lsl x2, xzr, #6
    };
    for (words) |word| {
        for ([_]El0Engine{ .step, .interpreter, .threaded }) |engine| {
            writeInsn(fixture.ram, code, word);
            var cpu = Cpu.init(code, 0);
            defer cpu.deinit();
            cpu.aot_enabled = false;
            cpu.threaded_enabled = engine == .threaded;
            cpu.current_el = 0;
            cpu.sp_el0 = 0x1234_5678;
            cpu.regs[2] = 0xdead;
            switch (engine) {
                .step => try cpu.step(&fixture.mem),
                .interpreter, .threaded => try cpu.runFor(&fixture.mem, 1),
            }
            try std.testing.expectEqual(@as(u64, 0), cpu.regs[2]);
        }
    }
}

test "aarch64 alignment faults: sp base, exclusives, atomics, acquire/release" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    const data = boot.ram_base_addr + 0x2000;
    const cases = [_]struct { insn: u32, sp: u64 = data, x1: u64 = data, esr: ?u64 }{
        // SP not 16-byte aligned with SCTLR_EL1.SA0: SP alignment fault.
        .{ .insn = 0xf94003e0, .sp = data + 8, .esr = esr_ec_sp_alignment << 26 }, // ldr x0, [sp]
        .{ .insn = 0xa9007fff, .sp = data + 4, .esr = esr_ec_sp_alignment << 26 }, // stp xzr, xzr, [sp]
        .{ .insn = 0x3dc003e0, .sp = data + 1, .esr = esr_ec_sp_alignment << 26 }, // ldr q0, [sp]
        .{ .insn = 0xf98003e0, .sp = data + 8, .esr = null }, // prfm pldl1keep, [sp] (no check)
        .{ .insn = 0xf94003e0, .sp = data + 16, .esr = null }, // ldr x0, [sp], aligned
        .{ .insn = 0xf9400020, .x1 = data + 1, .esr = null }, // ldr x0, [x1], unaligned is fine
        // FEAT_LSE2 (ARMv8.4): exclusives, acquire/release, LSE atomics, CAS,
        // CASP and LRCPC/LRCPC2 succeed anywhere inside a 16-byte granule and
        // raise an alignment fault (DFSC 0x21) when crossing a 16-byte boundary.
        .{ .insn = 0xc85f7c20, .x1 = data + 4, .esr = null }, // ldxr x0, [x1], inside 16B
        .{ .insn = 0xc85f7c20, .x1 = data + 12, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // ldxr x0, [x1], crosses 16B
        .{ .insn = 0xc8027c20, .x1 = data + 12, .esr = (esr_ec_dabort_lower_el << 26) | (1 << 6) | 0x21 }, // stxr w2, x0, [x1], crosses 16B
        .{ .insn = 0xc87f0820, .x1 = data + 8, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // ldxp x0, x2, [x1], crosses 16B
        .{ .insn = 0x88dffc20, .x1 = data + 2, .esr = null }, // ldar w0, [x1], inside 16B
        .{ .insn = 0x88dffc20, .x1 = data + 14, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // ldar w0, [x1], crosses 16B
        .{ .insn = 0x889ffc20, .x1 = data + 2, .esr = null }, // stlr w0, [x1], inside 16B
        .{ .insn = 0x889ffc20, .x1 = data + 14, .esr = (esr_ec_dabort_lower_el << 26) | (1 << 6) | 0x21 }, // stlr w0, [x1], crosses 16B
        .{ .insn = 0xc85f7c20, .x1 = data + 8, .esr = null }, // ldxr x0, [x1], aligned
        // LSE atomics, CAS, CASP and LRCPC/LRCPC2.
        // Per Arm A64 (and verified on Graviton3), atomic RMW ops report WnR=0 on alignment faults.
        .{ .insn = 0xf8200020, .x1 = data + 4, .esr = null }, // ldadd x0, x0, [x1], inside 16B
        .{ .insn = 0xf8200020, .x1 = data + 12, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // ldadd x0, x0, [x1], crosses 16B
        .{ .insn = 0xf8a08020, .x1 = data + 12, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // swpa x0, x0, [x1], crosses 16B
        .{ .insn = 0xc8a07c20, .x1 = data + 12, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // cas x0, x0, [x1], crosses 16B
        .{ .insn = 0x48207c20, .x1 = data + 12, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // casp w0, w1, w0, w1, [x1], crosses 16B
        .{ .insn = 0xb8bfc020, .x1 = data + 2, .esr = null }, // ldapr w0, [x1], inside 16B
        .{ .insn = 0xb8bfc020, .x1 = data + 14, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // ldapr w0, [x1], crosses 16B
        .{ .insn = 0x99400020, .x1 = data + 2, .esr = null }, // ldapur w0, [x1], inside 16B
        .{ .insn = 0x99400020, .x1 = data + 14, .esr = (esr_ec_dabort_lower_el << 26) | 0x21 }, // ldapur w0, [x1], crosses 16B
        .{ .insn = 0x99000020, .x1 = data + 14, .esr = (esr_ec_dabort_lower_el << 26) | (1 << 6) | 0x21 }, // stlur w0, [x1], crosses 16B
        .{ .insn = 0xf8200020, .esr = null }, // ldadd x0, x0, [x1], aligned
        .{ .insn = 0x48207c20, .esr = null }, // casp, aligned
        // No LORegions.
        .{ .insn = 0xc8df7c20, .esr = esr_ec_unknown << 26 }, // ldlar x0, [x1]
    };
    for (cases) |case| {
        for ([_]El0Engine{ .step, .interpreter, .threaded }) |engine| {
            writeInsn(fixture.ram, code, case.insn);
            var cpu = Cpu.init(code, 0);
            defer cpu.deinit();
            cpu.aot_enabled = false;
            cpu.threaded_enabled = engine == .threaded;
            cpu.current_el = 0;
            cpu.daif = 0;
            cpu.vbar_el1 = boot.ram_base_addr + 0x800;
            cpu.sctlr_el1 = sctlr_sa | sctlr_sa0;
            cpu.cpacr_el1 = 3 << 20;
            cpu.sp_el0 = case.sp;
            cpu.regs[1] = case.x1;
            switch (engine) {
                .step => try cpu.step(&fixture.mem),
                .interpreter, .threaded => try cpu.runFor(&fixture.mem, 1),
            }
            if (case.esr) |esr| {
                if (cpu.current_el != 1 or cpu.esr_el1 != esr | esr_il or cpu.elr_el1 != code) {
                    std.debug.print("0x{x:0>8} ({t}): el {d}, esr 0x{x}, expected 0x{x}\n", .{ case.insn, engine, cpu.current_el, cpu.esr_el1, esr });
                    return error.TestUnexpectedResult;
                }
            } else if (cpu.current_el != 0 or cpu.pc != code + 4) {
                std.debug.print("0x{x:0>8} ({t}): trapped with esr 0x{x}\n", .{ case.insn, engine, cpu.esr_el1 });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "aarch64 register branches: tagged and misaligned targets" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    const target = code + 0x100;
    writeInsn(fixture.ram, target, 0xd503_201f); // nop
    for ([_]El0Engine{ .step, .interpreter, .threaded }) |engine| {
        for ([_]u32{ 0xd61f_0020, 0xd63f_0020, 0xd65f_0020 }) |insn| { // br x1, blr x1, ret x1
            writeInsn(fixture.ram, code, insn);
            // With TBI0 the top byte of a branch target is bit 55 extended.
            var cpu = Cpu.init(code, 0);
            defer cpu.deinit();
            cpu.aot_enabled = false;
            cpu.threaded_enabled = engine == .threaded;
            cpu.current_el = 0;
            cpu.tcr_el1 = 1 << 37;
            cpu.regs[1] = (@as(u64, 0x5a) << 56) | target;
            switch (engine) {
                .step => try cpu.step(&fixture.mem),
                .interpreter, .threaded => try cpu.runFor(&fixture.mem, 1),
            }
            try std.testing.expectEqual(target, cpu.pc);

            // A misaligned target faults when it is fetched (EC 0x22, FAR =
            // the target).
            var misaligned = Cpu.init(code, 0);
            defer misaligned.deinit();
            misaligned.aot_enabled = false;
            misaligned.threaded_enabled = engine == .threaded;
            misaligned.current_el = 0;
            misaligned.daif = 0;
            misaligned.vbar_el1 = boot.ram_base_addr + 0x800;
            misaligned.regs[1] = target + 2;
            switch (engine) {
                .step => {
                    try misaligned.step(&fixture.mem);
                    try misaligned.step(&fixture.mem);
                },
                .interpreter, .threaded => try misaligned.runFor(&fixture.mem, 2),
            }
            try std.testing.expectEqual(@as(u2, 1), misaligned.current_el);
            try std.testing.expectEqual(esr_il | esr_ec_pc_alignment << 26, misaligned.esr_el1);
            try std.testing.expectEqual(target + 2, misaligned.elr_el1);
            try std.testing.expectEqual(target + 2, misaligned.far_el1);
        }
    }
}

test "aarch64 branch to the empty-link pc does not follow an unset link" {
    // Block links mark an unset entry with pc 0xffff_ffff_ffff_ffff; a
    // guest branch to exactly that address once followed the unset block
    // pointer in the threaded engine.
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    writeInsn(fixture.ram, code, 0xd61f_0020); // br x1
    for ([_]El0Engine{ .step, .interpreter, .threaded }) |engine| {
        var cpu = Cpu.init(code, 0);
        defer cpu.deinit();
        cpu.aot_enabled = false;
        cpu.threaded_enabled = engine == .threaded;
        cpu.current_el = 0;
        cpu.daif = 0;
        cpu.vbar_el1 = boot.ram_base_addr + 0x800;
        cpu.regs[1] = std.math.maxInt(u64);
        switch (engine) {
            .step => {
                try cpu.step(&fixture.mem);
                try cpu.step(&fixture.mem);
            },
            .interpreter, .threaded => try cpu.runFor(&fixture.mem, 2),
        }
        try std.testing.expectEqual(esr_il | esr_ec_pc_alignment << 26, cpu.esr_el1);
        try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), cpu.elr_el1);
    }
}

test "aarch64 fpcr and fpsr keep only their implemented bits" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    writeInsn(fixture.ram, code, 0xd51b_4400); // msr fpcr, x0
    writeInsn(fixture.ram, code + 4, 0xd51b_4420); // msr fpsr, x0
    writeInsn(fixture.ram, code + 8, 0xd53b_4401); // mrs x1, fpcr
    writeInsn(fixture.ram, code + 12, 0xd53b_4422); // mrs x2, fpsr
    var cpu = Cpu.init(code, 0);
    defer cpu.deinit();
    cpu.cpacr_el1 = 3 << 20;
    cpu.regs[0] = std.math.maxInt(u64);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(@as(u64, 0x07c0_0000), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 0x0800_009f), cpu.regs[2]);
}

test "aarch64 ldr literal into simd&fp registers" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const code = boot.ram_base_addr;
    const literal = code + 0x100;
    try fixture.mem.writeInt(u64, literal, 0x1122_3344_5566_7788);
    try fixture.mem.writeInt(u64, literal + 8, 0x99aa_bbcc_ddee_ff00);
    // imm19 = 0x100 / 4 from the instruction at `code`.
    const cases = [_]struct { insn: u32, value: u128 }{
        .{ .insn = 0x1c00_0805, .value = 0x5566_7788 }, // ldr s5, #0x100
        .{ .insn = 0x5c00_0805, .value = 0x1122_3344_5566_7788 }, // ldr d5, #0x100
        .{ .insn = 0x9c00_0805, .value = 0x99aa_bbcc_ddee_ff00_1122_3344_5566_7788 }, // ldr q5, #0x100
    };
    for (cases) |case| {
        for ([_]El0Engine{ .step, .interpreter, .threaded }) |engine| {
            writeInsn(fixture.ram, code, case.insn);
            var cpu = Cpu.init(code, 0);
            defer cpu.deinit();
            cpu.aot_enabled = false;
            cpu.threaded_enabled = engine == .threaded;
            cpu.cpacr_el1 = 3 << 20;
            cpu.regs[5] = 0xdead;
            cpu.vregs[5] = std.math.maxInt(u128);
            switch (engine) {
                .step => try cpu.step(&fixture.mem),
                .interpreter, .threaded => try cpu.runFor(&fixture.mem, 1),
            }
            try std.testing.expectEqual(case.value, cpu.vregs[5]);
            try std.testing.expectEqual(@as(u64, 0xdead), cpu.regs[5]);
        }
    }
    // opc = 11 with V = 1 is unallocated (with V = 0 it is PRFM).
    writeInsn(fixture.ram, code, 0xdc00_0805);
    var cpu = Cpu.init(code, 0);
    defer cpu.deinit();
    cpu.cpacr_el1 = 3 << 20;
    try std.testing.expectError(error.UnsupportedInstruction, cpu.step(&fixture.mem));
}

test "aarch64 el0 cannot use el1 system state" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const linux_sctlr = sctlr_dze | sctlr_uct | sctlr_uci;
    const cases = [_]struct { insn: u32, outcome: El0Outcome }{
        // EL1 registers, read and written.
        .{ .insn = 0xd518_2000, .outcome = .undefined }, // msr ttbr0_el1, x0
        .{ .insn = 0xd518_1000, .outcome = .undefined }, // msr sctlr_el1, x0
        .{ .insn = 0xd518_c000, .outcome = .undefined }, // msr vbar_el1, x0
        .{ .insn = 0xd518_2040, .outcome = .undefined }, // msr tcr_el1, x0
        .{ .insn = 0xd518_a200, .outcome = .undefined }, // msr mair_el1, x0
        .{ .insn = 0xd518_4000, .outcome = .undefined }, // msr spsr_el1, x0
        .{ .insn = 0xd518_4020, .outcome = .undefined }, // msr elr_el1, x0
        .{ .insn = 0xd518_4100, .outcome = .undefined }, // msr sp_el0, x0
        .{ .insn = 0xd518_d080, .outcome = .undefined }, // msr tpidr_el1, x0
        .{ .insn = 0xd538_1000, .outcome = .undefined }, // mrs x0, sctlr_el1
        .{ .insn = 0xd538_2000, .outcome = .undefined }, // mrs x0, ttbr0_el1
        .{ .insn = 0xd538_c000, .outcome = .undefined }, // mrs x0, vbar_el1
        .{ .insn = 0xd538_4000, .outcome = .undefined }, // mrs x0, spsr_el1
        .{ .insn = 0xd538_d080, .outcome = .undefined }, // mrs x0, tpidr_el1 (decoded fast form)
        .{ .insn = 0xd538_4100, .outcome = .undefined }, // mrs x0, sp_el0 (decoded fast form)
        .{ .insn = 0xd538_4240, .outcome = .undefined }, // mrs x0, currentel
        .{ .insn = 0xd538_0000, .outcome = .undefined }, // mrs x0, midr_el1 (the kernel emulates)
        .{ .insn = 0xd51b_d060, .outcome = .undefined }, // msr tpidrro_el0, x0 (read-only at EL0)
        .{ .insn = 0xd51b_e000, .outcome = .undefined }, // msr cntfrq_el0, x0
        // Exception return, hypervisor and secure monitor calls.
        .{ .insn = 0xd69f_03e0, .outcome = .undefined }, // eret
        .{ .insn = 0xd400_0002, .outcome = .undefined }, // hvc #0
        .{ .insn = 0xd400_0003, .outcome = .undefined }, // smc #0
        // EL1 system instructions and PSTATE fields.
        .{ .insn = 0xd508_871f, .outcome = .undefined }, // tlbi vmalle1is
        .{ .insn = 0xd508_751f, .outcome = .undefined }, // ic iallu
        .{ .insn = 0xd508_7620, .outcome = .undefined }, // dc ivac, x0
        .{ .insn = 0xd508_7800, .outcome = .undefined }, // at s1e1r, x0
        .{ .insn = 0xd503_40bf, .outcome = .undefined }, // msr spsel, #0
        .{ .insn = 0xd52b_0000, .outcome = .undefined }, // sysl x0, #3, c0, c0, #0
        // Controls Linux leaves clear: SCTLR_EL1.UMA, CNTKCTL_EL1.EL0PCTEN/EL0[PV]TEN.
        .{ .insn = 0xd503_43df, .outcome = .trap }, // msr daifclr, #3
        .{ .insn = 0xd503_42df, .outcome = .trap }, // msr daifset, #2
        .{ .insn = 0xd53b_4220, .outcome = .trap }, // mrs x0, daif
        .{ .insn = 0xd51b_4220, .outcome = .trap }, // msr daif, x0
        .{ .insn = 0xd53b_e020, .outcome = .trap }, // mrs x0, cntpct_el0
        .{ .insn = 0xd53b_e220, .outcome = .trap }, // mrs x0, cntp_ctl_el0
        .{ .insn = 0xd51b_e300, .outcome = .trap }, // msr cntv_tval_el0, x0
        // What EL0 may use.
        .{ .insn = 0xd53b_d040, .outcome = .executes }, // mrs x0, tpidr_el0
        .{ .insn = 0xd51b_d040, .outcome = .executes }, // msr tpidr_el0, x0
        .{ .insn = 0xd53b_d060, .outcome = .executes }, // mrs x0, tpidrro_el0
        .{ .insn = 0xd53b_4200, .outcome = .executes }, // mrs x0, nzcv
        .{ .insn = 0xd51b_4200, .outcome = .executes }, // msr nzcv, x0
        .{ .insn = 0xd53b_4400, .outcome = .executes }, // mrs x0, fpcr
        .{ .insn = 0xd51b_4420, .outcome = .executes }, // msr fpsr, x0
        .{ .insn = 0xd53b_0020, .outcome = .executes }, // mrs x0, ctr_el0 (UCT)
        .{ .insn = 0xd53b_00e0, .outcome = .executes }, // mrs x0, dczid_el0
        .{ .insn = 0xd53b_e000, .outcome = .executes }, // mrs x0, cntfrq_el0
        .{ .insn = 0xd53b_e040, .outcome = .executes }, // mrs x0, cntvct_el0
        .{ .insn = 0xd50b_7420, .outcome = .executes }, // dc zva, x0 (DZE)
        .{ .insn = 0xd50b_7520, .outcome = .executes }, // ic ivau, x0 (UCI)
        .{ .insn = 0xd50b_7a20, .outcome = .executes }, // dc cvac, x0
        .{ .insn = 0xd50b_7b20, .outcome = .executes }, // dc cvau, x0
        .{ .insn = 0xd50b_7e20, .outcome = .executes }, // dc civac, x0
        .{ .insn = 0xd503_201f, .outcome = .executes }, // nop
        .{ .insn = 0xd503_3fdf, .outcome = .executes }, // isb
        .{ .insn = 0xd503_3bbf, .outcome = .executes }, // dmb ish
        .{ .insn = 0xd503_305f, .outcome = .executes }, // clrex
    };
    for (cases) |case| {
        for ([_]El0Engine{ .step, .interpreter, .threaded }) |engine| {
            const result = try runAtEl0(&fixture, case.insn, engine, linux_sctlr);
            if (result.outcome != case.outcome) {
                std.debug.print("0x{x:0>8} ({t}): {t}, expected {t}\n", .{ case.insn, engine, result.outcome, case.outcome });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "aarch64 el0 system access traps carry the access in esr" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    // With UCT, DZE and UCI clear, CTR_EL0 reads and EL0 cache maintenance
    // trap to EL1 (EC 0x18) with Op0/Op2/Op1/CRn/Rt/CRm/direction.
    const cases = [_]struct { insn: u32, iss: u64 }{
        .{ .insn = 0xd53b_0021, .iss = (3 << 20) | (1 << 17) | (3 << 14) | (0 << 10) | (1 << 5) | (0 << 1) | 1 }, // mrs x1, ctr_el0
        .{ .insn = 0xd50b_7422, .iss = (1 << 20) | (1 << 17) | (3 << 14) | (7 << 10) | (2 << 5) | (4 << 1) }, // dc zva, x2
        .{ .insn = 0xd50b_7523, .iss = (1 << 20) | (1 << 17) | (3 << 14) | (7 << 10) | (3 << 5) | (5 << 1) }, // ic ivau, x3
    };
    for (cases) |case| {
        const result = try runAtEl0(&fixture, case.insn, .step, 0);
        try std.testing.expectEqual(El0Outcome.trap, result.outcome);
        try std.testing.expectEqual(esr_il | (esr_ec_sys64 << 26) | case.iss, result.cpu.esr_el1);
    }
}

test "aarch64 undefined instruction from el0 vectors to lower-el sync slot" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    writeInsn(fixture.ram, boot.ram_base_addr, 0x0000_0000);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr, cpu.elr_el1);
    try std.testing.expectEqual(@as(u64, esr_il | esr_ec_unknown << 26), cpu.esr_el1);
    try std.testing.expectEqual(@as(u64, 0), cpu.spsr_el1 & 0xf);
    try std.testing.expectEqual(@as(u2, 1), cpu.current_el);
}

test "aarch64 brk from el0 vectors to lower-el sync slot" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    writeInsn(fixture.ram, boot.ram_base_addr, 0xd438_8e20);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr, cpu.elr_el1);
    try std.testing.expectEqual(@as(u64, esr_il | (esr_ec_brk64 << 26) | 0xc471), cpu.esr_el1);
    try std.testing.expectEqual(@as(u64, 0), cpu.spsr_el1 & 0xf);
    try std.testing.expectEqual(@as(u2, 1), cpu.current_el);
}

test "aarch64 synchronous data abort vectors to vbar" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = boot.ram_base_addr - 8;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    writeInsn(fixture.ram, boot.ram_base_addr, 0xf940_0001);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xa00, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr, cpu.elr_el1);
    try std.testing.expectEqual(boot.ram_base_addr - 8, cpu.far_el1);
    try std.testing.expectEqual(@as(u64, esr_il | esr_ec_dabort_current_el << 26 | 0x10), cpu.esr_el1);
}

test "aarch64 el0 write to readonly user page faults" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const desc = boot.ram_base_addr | pte_valid | pte_af | pte_ap_unprivileged | pte_ap_read_only;
    try fixture.mem.writeInt(u64, table, desc);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xf900_0001);

    var cpu = Cpu.init(0x200, 0);
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    cpu.regs[0] = 0x300;
    cpu.regs[1] = 0x1234;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(@as(u64, 0x300), cpu.far_el1);
    try std.testing.expectEqual(@as(u64, esr_il | esr_ec_dabort_lower_el << 26 | 0x4c), cpu.esr_el1);
}

test "aarch64 store to a code page invalidates its decoded blocks" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9100_0400); // l: add x0, x0, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x17ff_ffff); //    b l

    try cpu.runFor(&fixture.mem, 4); // block decoded and reused
    try std.testing.expectEqual(@as(u64, 2), cpu.regs[0]);

    // Rewrite the loop body like a JIT would: add x0, x0, #5.
    try cpu.store(&fixture.mem, u32, boot.ram_base_addr, 0x9100_1400);
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, 7), cpu.regs[0]);
}

test "aarch64 code write re-decodes only blocks on the written page" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    writeInsn(fixture.ram, boot.ram_base_addr + 0x0, 0x9100_0400); // l: add x0, x0, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x4, 0x9100_0421); //    add x1, x1, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x8, 0x1400_03fe); //    b m
    writeInsn(fixture.ram, boot.ram_base_addr + 0x1000, 0x9100_0442); // m: add x2, x2, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x1004, 0x17ff_fbff); //    b l

    try cpu.runFor(&fixture.mem, 10);
    try std.testing.expectEqual(@as(u64, 2), cpu.regs[1]);

    // Rewrite the second instruction only: the block's first word still
    // matches, so only the code-write record can catch the change.
    try cpu.store(&fixture.mem, u32, boot.ram_base_addr + 4, 0x9100_1421); // add x1, x1, #5
    const fills = cpu.decoded_fills;
    try cpu.runFor(&fixture.mem, 5);
    try std.testing.expectEqual(@as(u64, 7), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[2]);
    // The block on the other page was revalidated, not decoded again.
    try std.testing.expectEqual(fills + 1, cpu.decoded_fills);
}

test "aarch64 page caches do not leak EL1 permissions to EL0" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    // Kernel-only mapping: no AP[1] (unprivileged) bit.
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    try fixture.mem.writeInt(u64, boot.ram_base_addr + 0x300, 0x1234_5678);

    var cpu = Cpu.init(0x200, 0);
    defer cpu.deinit();
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;

    // EL1 fills the read and write caches for the page...
    try std.testing.expectEqual(@as(u64, 0x1234_5678), try cpu.load(&fixture.mem, u64, 0x300, .read));
    try cpu.store(&fixture.mem, u64, 0x308, 1);
    // ...and EL0 must still fault on it, without any cache flush in between.
    cpu.setCurrentEl(0);
    try std.testing.expectError(error.PermissionFault, cpu.load(&fixture.mem, u64, 0x300, .read));
    try std.testing.expectError(error.PermissionFault, cpu.store(&fixture.mem, u64, 0x308, 2));
    cpu.setCurrentEl(1);
    try std.testing.expectEqual(@as(u64, 1), try cpu.load(&fixture.mem, u64, 0x308, .read));
}

test "aarch64 fault inside a user block stops at the faulting instruction" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const desc = boot.ram_base_addr | pte_valid | pte_af | pte_ap_unprivileged | pte_ap_read_only;
    try fixture.mem.writeInt(u64, table, desc);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0x9100_0442); // add x2, x2, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x204, 0xf900_0001); // str x1, [x0]  (read-only page)
    writeInsn(fixture.ram, boot.ram_base_addr + 0x208, 0x9100_0442); // add x2, x2, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x20c, 0x1400_0000); // b .
    writeInsn(fixture.ram, boot.ram_base_addr + 0xc00, 0x1400_0000); // lower-EL sync vector: b .

    var cpu = Cpu.init(0x200, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    cpu.regs[0] = 0x300;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    // A budget of at least the block length lets the block run as threaded code.
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, 1), cpu.regs[2]);
    try std.testing.expectEqual(@as(u64, 0x204), cpu.elr_el1);
    try expectAotUsed(&cpu);
    try std.testing.expectEqual(@as(u64, 0x300), cpu.far_el1);
    try std.testing.expectEqual(@as(u64, esr_il | esr_ec_dabort_lower_el << 26 | 0x4c), cpu.esr_el1);
    try std.testing.expectEqual(@as(u2, 1), cpu.current_el);
    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    // add + faulting store, then the vector's `b .` twice.
    try std.testing.expectEqual(@as(u64, 4), cpu.insn_counter);
}

test "aarch64 fault inside a threaded or AOT block does not chain through stale links" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const desc = boot.ram_base_addr | pte_valid | pte_af | pte_ap_unprivileged | pte_ap_read_only;
    try fixture.mem.writeInt(u64, table, desc);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0x9100_0442); // add x2, x2, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x204, 0xf900_0001); // str x1, [x0]  (read-only page)
    writeInsn(fixture.ram, boot.ram_base_addr + 0x208, 0x9100_0442); // add x2, x2, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x20c, 0x1400_0000); // b .
    writeInsn(fixture.ram, boot.ram_base_addr + 0xc00, 0x1400_0000); // lower-EL sync vector: b .

    var cpu = Cpu.init(0x200, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    cpu.regs[0] = 0x300;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;

    // Whatever threaded_links held before the run (undefined after init, or
    // the links of a block from an earlier run) must not be chained from
    // after a fault. Poison it with a link to the exception vector whose
    // block looks valid there but runs `movz x5, #77`.
    const vector_pc = boot.ram_base_addr + 0xc00;
    var decoy: DecodedBlock = .{
        .tag = vector_pc,
        .validity = (cpu.block_generation << 2) | 1,
        .current_el = 1,
        .len = 1,
        .exec_kind = .general,
        .dispatch = .general,
    };
    decoy.insns[0] = Cpu.decodeInsnPayload(0xd280_09a5); // movz x5, #77
    if (threaded_dispatch) {
        decoy.handlers[0] = threaded_general_handler_table[@backingInt(decoy.insns[0].kind())];
        decoy.handlers[1] = &threadedBlockEnd;
    }
    var poison: BlockLinks = .{ .pc = .{ vector_pc, vector_pc }, .block = .{ &decoy, &decoy } };
    cpu.threaded_links = &poison;

    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, 0), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 1), cpu.regs[2]);
    try std.testing.expectEqual(@as(u64, 0x204), cpu.elr_el1);
    try std.testing.expectEqual(vector_pc, cpu.pc);
    try std.testing.expectEqual(@as(u64, 4), cpu.insn_counter);

    // The same with the AOT engine off: plain threaded code faulting.
    var plain = Cpu.init(0x200, 0);
    defer plain.deinit();
    plain.aot_enabled = false;
    plain.current_el = 0;
    plain.vbar_el1 = boot.ram_base_addr + 0x800;
    plain.regs[0] = 0x300;
    plain.ttbr0_el1 = table;
    plain.tcr_el1 = 0;
    plain.sctlr_el1 = sctlr_m;
    plain.threaded_links = &poison;
    try plain.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(@as(u64, 0), plain.regs[5]);
    try std.testing.expectEqual(vector_pc, plain.pc);
}

test "aarch64 fault on the second of two loads in a user block is precise" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x0, 0xf940_0041); // ldr x1, [x2]
    writeInsn(fixture.ram, boot.ram_base_addr + 0x4, 0xf940_0003); // ldr x3, [x0]  (unmapped: data abort)
    writeInsn(fixture.ram, boot.ram_base_addr + 0x8, 0x1400_0000); // b .
    writeInsn(fixture.ram, boot.ram_base_addr + 0xc00, 0x1400_0000); // lower-EL sync vector: b .
    try fixture.mem.writeInt(u64, boot.ram_base_addr + 0x300, 0xabcd);

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    cpu.regs[0] = boot.ram_base_addr - 8;
    cpu.regs[2] = boot.ram_base_addr + 0x300;
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, 0xabcd), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[3]);
    try expectAotUsed(&cpu);
    try std.testing.expectEqual(boot.ram_base_addr + 4, cpu.elr_el1);
    try std.testing.expectEqual(boot.ram_base_addr - 8, cpu.far_el1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(@as(u64, 4), cpu.insn_counter);
}

test "aarch64 AOT shift of XZR compiles and reads zero" {
    // In a region the source register is comptime-known: XZR must still
    // read as a u64 zero (isa-diff AOT streams, `asr x2, xzr, #3`).
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x0, 0x9343_ffe2); // asr x2, xzr, #3
    writeInsn(fixture.ram, boot.ram_base_addr + 0x4, 0x1400_0000); // b .

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    cpu.regs[2] = 0x1234;
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[2]);
    try expectAotUsed(&cpu);
}

test "aarch64 user compare and branch loop runs exactly" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x0, 0xf100_0484); // l: subs x4, x4, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x4, 0x54ff_ffe1); //    b.ne l
    writeInsn(fixture.ram, boot.ram_base_addr + 0x8, 0x1400_0000); //    b .

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    cpu.regs[4] = 5;
    try cpu.runFor(&fixture.mem, 11); // 5 iterations of 2, then one `b .`

    try std.testing.expectEqual(@as(u64, 0), cpu.regs[4]);
    try std.testing.expectEqual(boot.ram_base_addr + 8, cpu.pc);
    try std.testing.expectEqual(@as(u32, 0x6000_0000), cpu.nzcv); // Z and C set by the last subs
    try std.testing.expectEqual(@as(u64, 11), cpu.insn_counter);
    try expectAotUsed(&cpu);
}

test "aarch64 cpu restored from snapshot bytes continues like the original" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x0, 0xf100_0484); // l: subs x4, x4, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x4, 0x54ff_ffe1); //    b.ne l
    writeInsn(fixture.ram, boot.ram_base_addr + 0x8, 0x1400_0000); //    b .

    var original = Cpu.init(boot.ram_base_addr, 0);
    defer original.deinit();
    original.current_el = 0;
    original.regs[4] = 10;
    try original.runFor(&fixture.mem, 7);
    const saved = try std.testing.allocator.dupe(u8, std.mem.asBytes(&original));
    defer std.testing.allocator.free(saved);
    try original.runFor(&fixture.mem, 14);

    // Resume in another machine: fresh caches, RAM copied to a new place.
    var copy = try testMemory();
    defer std.testing.allocator.free(copy.low);
    defer std.testing.allocator.free(copy.ram);
    @memcpy(copy.ram, fixture.ram);
    // Anything still pointing into the old RAM would now run zeros.
    @memset(fixture.ram, 0);
    var restored = Cpu.init(0, 0);
    defer restored.deinit();
    const own_cache = restored.decoded_cache;
    try restored.restoreSnapshotBytes(saved);
    try std.testing.expectEqual(own_cache, restored.decoded_cache);
    try restored.runFor(&copy.mem, 14);

    try std.testing.expectEqual(original.pc, restored.pc);
    try std.testing.expectEqual(original.regs, restored.regs);
    try std.testing.expectEqual(original.nzcv, restored.nzcv);
    try std.testing.expectEqual(original.insn_counter, restored.insn_counter);
    try std.testing.expectEqual(@as(u64, 0), restored.regs[4]);
    try std.testing.expectError(error.SnapshotLayoutMismatch, restored.restoreSnapshotBytes(saved[1..]));
}

/// Tests whose code is listed in aot_blocks_difftest.zig also check that the
/// AOT region was used (when the build has threaded dispatch and AOT).
fn expectAotUsed(cpu: *const Cpu) !void {
    if (aot_blocks.len == 0) return;
    try std.testing.expect(cpu.aot_blocks_installed > 0);
}

test "aarch64 AOT region is not entered when the code around the block differs" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    // The first block matches a compiled region (movz x0, #1; b +2), but the
    // branch target holds different code than the region: movz x1, #5.
    writeInsn(fixture.ram, boot.ram_base_addr + 0x0, 0xd280_0020); // movz x0, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x4, 0x1400_0002); // b +8
    writeInsn(fixture.ram, boot.ram_base_addr + 0x8, 0xd280_0040); // movz x0, #2
    writeInsn(fixture.ram, boot.ram_base_addr + 0xc, 0xd280_00a1); // movz x1, #5 (region: #3)
    writeInsn(fixture.ram, boot.ram_base_addr + 0x10, 0x1400_0000); // b .

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    try cpu.runFor(&fixture.mem, 20);
    // The matching block runs its compiled code on its own (standalone), but
    // the region's jump to its own copy of the branch target must not happen.
    try std.testing.expectEqual(@as(u64, 1), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 5), cpu.regs[1]);
    try expectAotUsed(&cpu);
}

test "aarch64 fast SIMD executors match the per-lane reference" {
    var fast = Cpu.init(boot.ram_base_addr, 0);
    defer fast.deinit();
    var reference = Cpu.init(boot.ram_base_addr, 0);
    defer reference.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5eed_51d);
    const r = prng.random();
    for (0..30_000) |iteration| {
        for (&fast.vregs, &reference.vregs) |*f, *ref| {
            const value = r.int(u128);
            f.* = value;
            ref.* = value;
        }
        const rd: u32 = r.int(u5);
        const rn: u32 = r.int(u5);
        const rm: u32 = r.int(u5);
        const q: u32 = r.int(u1);
        const immh: u32 = r.int(u4);
        const immb: u32 = r.int(u3);
        const op = r.uintLessThan(u8, 10);
        const insn: u32 = switch (op) {
            0 => 0x2e00_0000 | q << 30 | rm << 16 | @as(u32, r.int(u4)) << 11 | rn << 5 | rd, // EXT
            1 => 0x2f00_5400 | q << 30 | immh << 19 | immb << 16 | rn << 5 | rd, // SLI
            9 => 0x2e20_0800 | q << 30 | @as(u32, r.int(u2)) << 22 | rn << 5 | rd, // REV32
            else => 0x0f00_0400 | q << 30 | immh << 19 | immb << 16 | rn << 5 | rd, // shift right family
        };
        const signed = op & 1 == 0;
        const rounding = op >= 6;
        const accumulate = op == 4 or op == 5 or op == 8;
        const fast_result = switch (op) {
            0 => fast.execVectorExtract(insn),
            1 => fast.execVectorShiftLeftInsertImmediate(insn),
            9 => fast.execVectorRev32(insn),
            else => fast.execVectorShiftRightImmediate(insn, signed, rounding, accumulate),
        };
        const reference_result = switch (op) {
            0 => reference.execVectorExtractReference(insn),
            1 => reference.execVectorShiftLeftInsertImmediateReference(insn),
            9 => reference.execVectorRev32Reference(insn),
            else => reference.execVectorShiftRightImmediateReference(insn, signed, rounding, accumulate),
        };
        if (std.meta.isError(fast_result) != std.meta.isError(reference_result) or !std.mem.eql(u128, &fast.vregs, &reference.vregs)) {
            std.debug.print("SIMD mismatch at iteration {d}: op {d} insn 0x{x:0>8}\n", .{ iteration, op, insn });
            return error.SimdMismatch;
        }
    }
}

test "aarch64 code decoded at EL1 is not reused at EL0" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    // Kernel-only mapping (no AP[1]): EL0 may not fetch from it.
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd280_0020); // movz x0, #1
    writeInsn(fixture.ram, boot.ram_base_addr + 0x204, 0x1400_0000); // b .
    writeInsn(fixture.ram, boot.ram_base_addr + 0xc00, 0x1400_0000); // lower-EL sync vector: b .

    var cpu = Cpu.init(0x200, 0);
    defer cpu.deinit();
    cpu.vbar_el1 = 0x800;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 2); // decoded and run at EL1
    try std.testing.expectEqual(@as(u64, 1), cpu.regs[0]);

    cpu.current_el = 0;
    cpu.pc = 0x200;
    cpu.regs[0] = 0;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0xc00), cpu.pc);
    try std.testing.expectEqual(@as(u64, esr_ec_iabort_lower_el), cpu.esr_el1 >> 26);
}

test "aarch64 stage1 ttbr0 block translation for fetch load and store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const va = boot.ram_base_addr + 0x200;
    try fixture.mem.writeInt(u64, table + 8, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, va, 0xf940_0001);
    try fixture.mem.writeInt(u64, boot.ram_base_addr + 0x208, 0xfeed_face_cafe_beef);

    var cpu = Cpu.init(va, 0);
    cpu.regs[0] = boot.ram_base_addr + 0x208;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 25;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0xfeed_face_cafe_beef), cpu.regs[1]);
}

test "aarch64 decoded blocks survive TLB flushes but not remapping" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const l1 = boot.ram_base_addr + 0x1000;
    const l2 = boot.ram_base_addr + 0x2000;
    const l3 = boot.ram_base_addr + 0x3000;
    const code_a: u64 = 0x5000;
    const code_b: u64 = 0x6000;
    try fixture.mem.writeInt(u64, l1, l2 | pte_valid | pte_table | pte_af);
    try fixture.mem.writeInt(u64, l2, l3 | pte_valid | pte_table | pte_af);
    try fixture.mem.writeInt(u64, l3, code_a | pte_valid | pte_table | pte_af);
    // Same first instruction, different code after it.
    try fixture.mem.writeInt(u32, code_a, 0xd503_201f); // nop
    try fixture.mem.writeInt(u32, code_a + 4, 0xd280_0020); // movz x0, #1
    try fixture.mem.writeInt(u32, code_a + 8, 0x1400_0000); // b .
    try fixture.mem.writeInt(u32, code_b, 0xd503_201f); // nop
    try fixture.mem.writeInt(u32, code_b + 4, 0xd280_0040); // movz x0, #2
    try fixture.mem.writeInt(u32, code_b + 8, 0x1400_0000); // b .

    var cpu = Cpu.init(0, 0);
    defer cpu.deinit();
    cpu.ttbr0_el1 = l1;
    cpu.tcr_el1 = 25;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 3);
    try std.testing.expectEqual(@as(u64, 1), cpu.regs[0]);

    // A flush with the same mapping reuses the decoded block.
    cpu.flushTlb();
    cpu.pc = 0;
    cpu.regs[0] = 0;
    try cpu.runFor(&fixture.mem, 3);
    try std.testing.expectEqual(@as(u64, 1), cpu.regs[0]);
    try std.testing.expect(cpu.decoded_revalidations > 0);

    // Remapping the page to other code must run the new code.
    try fixture.mem.writeInt(u64, l3, code_b | pte_valid | pte_table | pte_af);
    cpu.flushTlb();
    cpu.pc = 0;
    try cpu.runFor(&fixture.mem, 3);
    try std.testing.expectEqual(@as(u64, 2), cpu.regs[0]);
}

test "aarch64 stage1 unaligned access crossing pages translates both pages" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);

    const l1 = boot.ram_base_addr + 0x1000;
    const l2 = boot.ram_base_addr + 0x2000;
    const l3 = boot.ram_base_addr + 0x3000;
    const first_page_pa: u64 = 0x5000;
    const second_page_pa: u64 = 0x9000;
    const va = min_page_size - 4;

    try fixture.mem.writeInt(u64, l1, l2 | pte_valid | pte_table | pte_af);
    try fixture.mem.writeInt(u64, l2, l3 | pte_valid | pte_table | pte_af);
    try fixture.mem.writeInt(u64, l3, first_page_pa | pte_valid | pte_table | pte_af);
    try fixture.mem.writeInt(u64, l3 + 8, second_page_pa | pte_valid | pte_table | pte_af);
    try fixture.mem.writeInt(u32, first_page_pa + va, 0xa3a2_a1a0);
    try fixture.mem.writeInt(u32, first_page_pa + min_page_size, 0xdead_beef);
    try fixture.mem.writeInt(u32, second_page_pa, 0xb3b2_b1b0);

    var cpu = Cpu.init(0, 0);
    cpu.ttbr0_el1 = l1;
    cpu.tcr_el1 = 25;
    cpu.sctlr_el1 = sctlr_m;

    try std.testing.expectEqual(@as(u64, 0xb3b2_b1b0_a3a2_a1a0), try cpu.load(&fixture.mem, u64, va, .read));
    try cpu.store(&fixture.mem, u64, va, 0x8877_6655_4433_2211);
    try std.testing.expectEqual(@as(u32, 0x4433_2211), try fixture.mem.readInt(u32, first_page_pa + va, .read));
    try std.testing.expectEqual(@as(u32, 0x8877_6655), try fixture.mem.readInt(u32, second_page_pa, .read));
    try std.testing.expectEqual(@as(u32, 0xdead_beef), try fixture.mem.readInt(u32, first_page_pa + min_page_size, .read));
}

test "aarch64 stage1 ttbr0 level0 block translation" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd280_0540);

    var cpu = Cpu.init(0x200, 0);
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[0]);
}

test "aarch64 stage1 ttbr1 high-half block translation" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const high_base: u64 = 0xffff_ff80_0000_0000;
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd280_0540);

    var cpu = Cpu.init(high_base + 0x200, 0);
    cpu.ttbr1_el1 = table;
    cpu.tcr_el1 = 25 | (@as(u64, 25) << 16);
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[0]);
}

/// Runs one instruction with v1, v2 and v0 preset and returns v0. Each
/// call uses a fresh Cpu, so the decoded-block cache never serves a stale
/// instruction.
fn runFpInsn(insn: u32, v0: u128, v1: u128, v2: u128) !u128 {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    cpu.vregs[0] = v0;
    cpu.vregs[1] = v1;
    cpu.vregs[2] = v2;
    cpu.vregs[3] = v0;
    writeInsn(fixture.ram, boot.ram_base_addr, insn);
    try cpu.runFor(&fixture.mem, 1);
    return cpu.vregs[0];
}

fn lanes64(hi: u64, lo: u64) u128 {
    return (@as(u128, hi) << 64) | lo;
}

fn lanes32(l3: u32, l2: u32, l1: u32, l0: u32) u128 {
    return (@as(u128, l3) << 96) | (@as(u128, l2) << 64) | (@as(u128, l1) << 32) | l0;
}

// Expected values below were checked on AArch64 hardware (Apple M-series).

test "aarch64 fused multiply-add with an underflowing product is exact on every host" {
    const one: u64 = 0x3ff0_0000_0000_0000;
    const p700: u64 = 0x1430_0000_0000_0000; // 2^-700
    // fmla v0.2d: 1 + 2^-700*2^-700 = 1 (compiler_rt's fma gave NaN);
    // 2^-1074 + 2^-600*2^-474 = 2^-1073 (a subnormal product, exact).
    try std.testing.expectEqual(
        lanes64(0x2, one),
        try runFpInsn(0x4e62_cc20, lanes64(0x1, one), lanes64(0x1a70_0000_0000_0000, p700), lanes64(0x2250_0000_0000_0000, p700)),
    );
    // fmls v0.2d: 1 - 2^-1400 = 1.
    try std.testing.expectEqual(lanes64(one, one), try runFpInsn(0x4ee2_cc20, lanes64(one, one), lanes64(p700, p700), lanes64(p700, p700)));
    // fmla d0, d1, v2.d[0] (scalar by element), FMADD d0, d1, d2, d3.
    try std.testing.expectEqual(@as(u128, one), try runFpInsn(0x5fc2_1020, one, p700, p700));
    try std.testing.expectEqual(@as(u128, one), try runFpInsn(0x1f42_0c20, one, p700, p700));
    // FRECPS/FRSQRTS of a subnormal and a tiny operand (golden input 45).
    const sub: u64 = 0x000f_ffff_ffff_ffff;
    const tiny: u64 = 0x36a0_0000_0000_0000;
    const two: u64 = 0x4000_0000_0000_0000;
    const one_half: u64 = 0x3ff8_0000_0000_0000;
    try std.testing.expectEqual(lanes64(two, two), try runFpInsn(0x4e62_fc20, 0, lanes64(tiny, sub), lanes64(sub, tiny)));
    try std.testing.expectEqual(@as(u128, two), try runFpInsn(0x5e62_fc20, 0, sub, tiny));
    try std.testing.expectEqual(lanes64(one_half, one_half), try runFpInsn(0x4ee2_fc20, 0, lanes64(tiny, sub), lanes64(sub, tiny)));
    try std.testing.expectEqual(@as(u128, one_half), try runFpInsn(0x5ee2_fc20, 0, sub, tiny));
    // fmla v0.4s where rounding through f64 first (compiler_rt's fmaf) is
    // wrong: 1+2^-23 + (2^-24 - 2^-70) is just below the halfway point.
    try std.testing.expectEqual(
        lanes32(0x3f80_0001, 0, 0, 0x3f80_0001),
        try runFpInsn(0x4e22_cc20, lanes32(0x3f80_0001, 0, 0, 0x3f80_0001), lanes32(0x3980_0001, 0, 0, 0x3980_0001), lanes32(0x397f_fffe, 0, 0, 0x397f_fffe)),
    );
}

test "aarch64 software fma matches a fused multiply-add instruction" {
    // The exact cases hold everywhere; the random comparison needs a host
    // whose @mulAdd is an instruction.
    try std.testing.expectEqual(@as(f64, 1.0), softMulAdd(f64, 0x1p-700, 0x1p-700, 1.0));
    try std.testing.expectEqual(@as(u64, 2), laneFromFloat(f64, softMulAdd(f64, 0x1p-600, 0x1p-474, floatFromLane(f64, 1))));
    try std.testing.expectEqual(@as(u32, 0x3f80_0001), @as(u32, @bitCast(softMulAdd(f32, @bitCast(@as(u32, 0x3980_0001)), @bitCast(@as(u32, 0x397f_fffe)), @bitCast(@as(u32, 0x3f80_0001))))));
    try std.testing.expectEqual(@as(f64, 0.0), softMulAdd(f64, 3.0, -2.0, 6.0));
    try std.testing.expect(!std.math.signbit(softMulAdd(f64, 3.0, -2.0, 6.0)));
    try std.testing.expectEqual(std.math.inf(f64), softMulAdd(f64, 0x1p600, 0x1p600, -1.0));
    try std.testing.expectEqual(-std.math.inf(f64), softMulAdd(f64, 0x1p600, 0x1p600, -std.math.inf(f64)));
    if (!host_has_fma) return;

    var prng = std.Random.DefaultPrng.init(0x7417_a4f0);
    const random = prng.random();
    inline for (.{ f32, f64 }) |F| {
        const Bits = @Int(.unsigned, @bitSizeOf(F));
        const mantissa_bits = std.math.floatMantissaBits(F);
        const exp_max = (1 << std.math.floatExponentBits(F)) - 2;
        const bias = exp_max / 2;
        const Gen = struct {
            fn float(r: std.Random, biased: i32) F {
                const e: Bits = @intCast(std.math.clamp(biased, 0, exp_max));
                var frac = r.int(Bits) & ((@as(Bits, 1) << mantissa_bits) - 1);
                // Short significands make exact ties and cancellations likely.
                if (r.boolean()) frac &= ~((@as(Bits, 1) << @intCast(r.uintLessThan(u32, mantissa_bits))) - 1);
                const sign: Bits = if (r.boolean()) @as(Bits, 1) << (@bitSizeOf(F) - 1) else 0;
                return @bitCast(sign | (e << mantissa_bits) | frac);
            }
            fn exponent(r: std.Random) i32 {
                return switch (r.uintLessThan(u8, 4)) {
                    0 => r.intRangeAtMost(i32, 0, exp_max),
                    1 => r.intRangeAtMost(i32, 0, 4),
                    2 => r.intRangeAtMost(i32, exp_max - 4, exp_max),
                    else => r.intRangeAtMost(i32, bias - 8, bias + 8),
                };
            }
        };
        for (0..200_000) |_| {
            const ex = Gen.exponent(random);
            const ey = Gen.exponent(random);
            const x = Gen.float(random, ex);
            const y = Gen.float(random, ey);
            // The addend near the product's magnitude half of the time.
            const ez = if (random.boolean()) ex + ey - bias + random.intRangeAtMost(i32, -60, 60) else Gen.exponent(random);
            const z = Gen.float(random, ez);
            const want: Bits = @bitCast(@mulAdd(F, x, y, z));
            const got: Bits = @bitCast(softMulAdd(F, x, y, z));
            if (want != got) {
                std.debug.print("{s} fma(0x{x}, 0x{x}, 0x{x}) = 0x{x}, expected 0x{x}\n", .{ @typeName(F), @as(Bits, @bitCast(x)), @as(Bits, @bitCast(y)), @as(Bits, @bitCast(z)), got, want });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "aarch64 FRINT quietens a signalling NaN in every rounding variant" {
    const nans_in = lanes32(0xff81_2345, 0x7fc1_2345, 0xffa0_0000, 0x7f80_0001);
    const nans_out = lanes32(0xffc1_2345, 0x7fc1_2345, 0xffe0_0000, 0x7fc0_0001);
    // FRINTN/M/P/Z/A/X/I, vector single precision.
    for ([_]u32{ 0x4e21_8820, 0x4e21_9820, 0x4ea1_8820, 0x4ea1_9820, 0x6e21_8820, 0x6e21_9820, 0x6ea1_9820 }) |insn| {
        try std.testing.expectEqual(nans_out, try runFpInsn(insn, 0, nans_in, 0));
        // The double-precision vector form (sz = 1).
        try std.testing.expectEqual(
            lanes64(0xfffc_0000_0000_0000, 0x7ff8_0000_0000_0001),
            try runFpInsn(insn | 0x0040_0000, 0, lanes64(0xfff4_0000_0000_0000, 0x7ff0_0000_0000_0001), 0),
        );
    }
    // FRINTN/M/P/Z/A/X/I, scalar double and single precision.
    for ([_]u32{ 0x1e64_4020, 0x1e65_4020, 0x1e64_c020, 0x1e65_c020, 0x1e66_4020, 0x1e67_4020, 0x1e67_c020 }) |insn| {
        try std.testing.expectEqual(@as(u128, 0x7ff8_0000_0000_0001), try runFpInsn(insn, 0, 0x7ff0_0000_0000_0001, 0));
        try std.testing.expectEqual(@as(u128, 0xfffc_0000_0000_0000), try runFpInsn(insn, 0, 0xfff4_0000_0000_0000, 0));
        try std.testing.expectEqual(@as(u128, 0xffe0_0000), try runFpInsn(insn & ~@as(u32, 0x0040_0000), 0, 0xffa0_0000, 0));
    }
}

test "aarch64 precision conversions quieten a signalling NaN and keep its payload" {
    // fcvtl v0.4s, v1.4h
    try std.testing.expectEqual(lanes32(0x7fc1_2000, 0x7fc0_0000, 0xffe0_0000, 0x7fc0_2000), try runFpInsn(0x0e21_7820, 0, 0x7e09_7e00_fd00_7c01, 0));
    // fcvtl2 v0.4s, v1.8h reads the high half.
    try std.testing.expectEqual(lanes32(0, 0, 0xffe0_0000, 0x7fc0_2000), try runFpInsn(0x4e21_7820, 0, lanes64(0xfd00_7c01, 0), 0));
    // fcvtl v0.2d, v1.2s
    try std.testing.expectEqual(lanes64(0xfffc_0400_0000_0000, 0x7ff8_0000_2000_0000), try runFpInsn(0x0e61_7820, 0, 0xffa0_2000_7f80_0001, 0));
    // fcvtn v0.4h, v1.4s; fcvtn v0.2s, v1.2d
    try std.testing.expectEqual(@as(u128, 0xff01_7e00), try runFpInsn(0x0e21_6820, 0, lanes32(0, 0, 0xffa0_2000, 0x7f80_0001), 0));
    try std.testing.expectEqual(@as(u128, 0x7fc0_0001), try runFpInsn(0x0e61_6820, 0, 0x7ff0_0000_2000_0000, 0));
    // fcvt s0, h1; fcvt d0, h1; fcvt h0, s1; fcvt h0, d1; fcvt d0, s1; fcvt s0, d1
    try std.testing.expectEqual(@as(u128, 0x7fc0_2000), try runFpInsn(0x1ee2_4020, 0, 0x7c01, 0));
    try std.testing.expectEqual(@as(u128, 0xffe0_0000), try runFpInsn(0x1ee2_4020, 0, 0xfd00, 0));
    try std.testing.expectEqual(@as(u128, 0x7ff8_0400_0000_0000), try runFpInsn(0x1ee2_c020, 0, 0x7c01, 0));
    try std.testing.expectEqual(@as(u128, 0x7e00), try runFpInsn(0x1e23_c020, 0, 0x7f80_0001, 0));
    try std.testing.expectEqual(@as(u128, 0xff01), try runFpInsn(0x1e23_c020, 0, 0xffa0_2000, 0));
    try std.testing.expectEqual(@as(u128, 0x7e01), try runFpInsn(0x1e63_c020, 0, 0x7ff0_0400_0000_0000, 0));
    try std.testing.expectEqual(@as(u128, 0x7ff8_0000_2000_0000), try runFpInsn(0x1e22_c020, 0, 0x7f80_0001, 0));
    try std.testing.expectEqual(@as(u128, 0x7fc0_0001), try runFpInsn(0x1e62_4020, 0, 0x7ff0_0000_2000_0000, 0));
    // fcvtxn s0, d1
    try std.testing.expectEqual(@as(u128, 0x7fc0_0001), try runFpInsn(0x7e61_6820, 0, 0x7ff0_0000_2000_0000, 0));
}

test "aarch64 pre-decoded vector forms match the full decoder" {
    @setEvalBranchQuota(200_000);
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var prng: std.Random.DefaultPrng = .init(0x5eed_7ec7);
    const r = prng.random();
    const forms = [_]struct { mask: u32, value: u32 }{
        .{ .mask = 0xbf20_fc00, .value = 0x0e20_8400 },
        .{ .mask = 0xbf20_fc00, .value = 0x2e20_8400 },
        .{ .mask = 0xbf20_fc00, .value = 0x0e20_4400 },
        .{ .mask = 0xbf20_fc00, .value = 0x2e20_4400 },
        .{ .mask = 0xbf20_fc00, .value = 0x0e20_3400 },
        .{ .mask = 0xbf20_fc00, .value = 0x0e20_3c00 },
        .{ .mask = 0xbf20_fc00, .value = 0x2e20_3400 },
        .{ .mask = 0xbf20_fc00, .value = 0x2e20_3c00 },
        .{ .mask = 0xbf20_fc00, .value = 0x2e20_8c00 },
        .{ .mask = 0xbfe0_fc00, .value = 0x0e00_0c00 },
    };
    for (forms) |form| for (0..4000) |_| {
        const insn = form.value | (r.int(u32) & ~form.mask);
        const decoded = Cpu.decodeInsnPayload(insn);
        if (unallocated.isUnallocated(insn)) {
            // Reserved arrangements (.1d) stay generic, and are undefined.
            try std.testing.expect(decoded.kind() == .generic);
            var cpu = Cpu.init(boot.ram_base_addr, 0);
            defer cpu.deinit();
            try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, insn, boot.ram_base_addr));
            continue;
        }
        try std.testing.expect(decoded.kind() != .generic and decoded.kind() != .generic_inline and decoded.kind() != .fp_simd);
        var full = Cpu.init(boot.ram_base_addr, 0);
        defer full.deinit();
        full.cpacr_el1 = 3 << 20;
        for (&full.vregs) |*v| v.* = r.int(u128);
        for (full.regs[0..31]) |*x| x.* = r.int(u64);
        var fast = Cpu.init(boot.ram_base_addr, 0);
        defer fast.deinit();
        fast.cpacr_el1 = full.cpacr_el1;
        fast.vregs = full.vregs;
        fast.regs = full.regs;
        const full_result = full.execute(&fixture.mem, insn, boot.ram_base_addr);
        const fast_result = fast.executeDecoded(.full, &fixture.mem, decoded.kind(), decoded, boot.ram_base_addr);
        if (full_result) |_| {
            try fast_result;
        } else |err| try std.testing.expectError(err, fast_result);
        try std.testing.expectEqual(full.vregs, fast.vregs);
    };
}

test "aarch64 generic timer counter advances between run-loop hooks" {
    const io = std.testing.io;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    cpu.updateTimer(io);
    const first = cpu.genericTimerCounter();
    try io.sleep(.fromMilliseconds(2), .awake);
    // No updateTimer in between, as inside a run between hooks.
    const second = cpu.genericTimerCounter();
    // 2 ms at 62.5 MHz is 125000 ticks.
    try std.testing.expect(second - first >= 100_000);
}

test "aarch64 crc32 instructions match known check values" {
    @setEvalBranchQuota(200_000);
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    // CRC-32 and CRC-32C of "123456789", one CRC32B/CRC32CB per byte with
    // the usual ~0 pre- and post-conditioning.
    for ([_]struct { insn: u32, check: u32 }{
        .{ .insn = 0x1ac2_4020, .check = 0xcbf4_3926 }, // crc32b w0, w1, w2
        .{ .insn = 0x1ac2_5020, .check = 0xe306_9283 }, // crc32cb w0, w1, w2
    }) |case| {
        var crc: u32 = 0xffff_ffff;
        for ("123456789") |byte| {
            cpu.regs[1] = crc;
            cpu.regs[2] = byte;
            try cpu.execute(&fixture.mem, case.insn, boot.ram_base_addr);
            crc = @truncate(cpu.regs[0]);
        }
        try std.testing.expectEqual(case.check, ~crc);
    }
}

test "aarch64 lse atomic swap and add" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x700;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 0x1234_5678;
    cpu.regs[1] = data;
    try fixture.mem.writeInt(u64, data, 0xdead_beef);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xb860_8020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd280_00a0);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xf8a0_0020);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u64, 0x1234_5678), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x1234_567d), try fixture.mem.readInt(u64, data, .read));
}

test "aarch64 LSE atomics compute the architectural results" {
    @setEvalBranchQuota(200_000);
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    defer cpu.deinit();
    const addr = boot.ram_base_addr + 0x1000;
    cpu.regs[2] = addr;
    const Case = struct { insn: u32, mem: u64, rs: u64, mem_after: u64, rt_after: u64 };
    for ([_]Case{
        // ldaddal x1, x3, [x2]
        .{ .insn = 0xf8e1_0043, .mem = 40, .rs = 2, .mem_after = 42, .rt_after = 40 },
        // ldclr w1, w3, [x2]: mem & ~w1
        .{ .insn = 0xb821_1043, .mem = 0xff, .rs = 0x0f, .mem_after = 0xf0, .rt_after = 0xff },
        // ldeorh w1, w3, [x2]
        .{ .insn = 0x7821_2043, .mem = 0xffff_00f0, .rs = 0x0ff0, .mem_after = 0xffff_0f00, .rt_after = 0x00f0 },
        // ldsetb w1, w3, [x2]
        .{ .insn = 0x3821_3043, .mem = 0x1201, .rs = 0x80, .mem_after = 0x1281, .rt_after = 0x01 },
        // ldsmax w1, w3, [x2]: -1 vs 5 -> 5
        .{ .insn = 0xb821_4043, .mem = 0xffff_ffff, .rs = 5, .mem_after = 5, .rt_after = 0xffff_ffff },
        // ldsminb w1, w3, [x2]: 0x80 (-128) vs 3 -> 0x80
        .{ .insn = 0x3821_5043, .mem = 0x80, .rs = 3, .mem_after = 0x80, .rt_after = 0x80 },
        // ldumax x1, x3, [x2]
        .{ .insn = 0xf821_6043, .mem = 7, .rs = 0xffff_ffff_ffff_fff0, .mem_after = 0xffff_ffff_ffff_fff0, .rt_after = 7 },
        // lduminh w1, w3, [x2]
        .{ .insn = 0x7821_7043, .mem = 0x9000, .rs = 0x8000, .mem_after = 0x8000, .rt_after = 0x9000 },
        // swpb w1, w3, [x2]
        .{ .insn = 0x3821_8043, .mem = 0x5566, .rs = 0x77, .mem_after = 0x5577, .rt_after = 0x66 },
    }) |case| {
        std.mem.writeInt(u64, fixture.ram[0x1000..][0..8], case.mem, .little);
        cpu.regs[1] = case.rs;
        try cpu.execute(&fixture.mem, case.insn, boot.ram_base_addr);
        try std.testing.expectEqual(case.mem_after, std.mem.readInt(u64, fixture.ram[0x1000..][0..8], .little));
        try std.testing.expectEqual(case.rt_after, cpu.regs[3]);
    }

    // casal x1, x3, [x2]: equal -> stores x3; x1 gets the old value.
    std.mem.writeInt(u64, fixture.ram[0x1000..][0..8], 10, .little);
    cpu.regs[1] = 10;
    cpu.regs[3] = 99;
    try cpu.execute(&fixture.mem, 0xc8e1_fc43, boot.ram_base_addr);
    try std.testing.expectEqual(@as(u64, 99), std.mem.readInt(u64, fixture.ram[0x1000..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 10), cpu.regs[1]);
    // casb w1, w3, [x2]: different -> no store, w1 gets the old byte.
    cpu.regs[1] = 1;
    cpu.regs[3] = 7;
    try cpu.execute(&fixture.mem, 0x08a1_7c43, boot.ram_base_addr);
    try std.testing.expectEqual(@as(u64, 99), std.mem.readInt(u64, fixture.ram[0x1000..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 99), cpu.regs[1]);
    // casp x4, x5, x6, x7, [x2]: pair equal -> stores x6:x7.
    std.mem.writeInt(u64, fixture.ram[0x1000..][0..8], 1, .little);
    std.mem.writeInt(u64, fixture.ram[0x1008..][0..8], 2, .little);
    cpu.regs[4] = 1;
    cpu.regs[5] = 2;
    cpu.regs[6] = 3;
    cpu.regs[7] = 4;
    try cpu.execute(&fixture.mem, 0x4824_7c46, boot.ram_base_addr);
    try std.testing.expectEqual(@as(u64, 3), std.mem.readInt(u64, fixture.ram[0x1000..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 4), std.mem.readInt(u64, fixture.ram[0x1008..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 1), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 2), cpu.regs[5]);
}

test "software crypto matches the host's crypto instructions" {
    if (!host_crypto.aes or !host_crypto.sha2) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(0x5eed_c0de);
    const r = prng.random();
    for (0..2000) |_| {
        const d = r.int(u128);
        const n = r.int(u128);
        const m = r.int(u128);
        try std.testing.expectEqual(host_crypto.op2("aese %[d].16b, %[n].16b", d, n), aesSubBytes(aesShiftRows(d ^ n, false), &aes_sbox));
        try std.testing.expectEqual(host_crypto.op2("aesd %[d].16b, %[n].16b", d, n), aesSubBytes(aesShiftRows(d ^ n, true), &aes_inv_sbox));
        try std.testing.expectEqual(host_crypto.op2("aesmc %[d].16b, %[n].16b", d, n), aesMixColumns(n, false));
        try std.testing.expectEqual(host_crypto.op2("aesimc %[d].16b, %[n].16b", d, n), aesMixColumns(n, true));
        try std.testing.expectEqual(host_crypto.op3("pmull %[d].1q, %[n].1d, %[m].1d", 0, n, m), carrylessMultiply64(@truncate(n), @truncate(m)));
        try std.testing.expectEqual(host_crypto.op3("sha1c %[d:q], %[n:s], %[m].4s", d, n, m), sha1Hash(d, @truncate(n), m, 0));
        try std.testing.expectEqual(host_crypto.op3("sha1p %[d:q], %[n:s], %[m].4s", d, n, m), sha1Hash(d, @truncate(n), m, 1));
        try std.testing.expectEqual(host_crypto.op3("sha1m %[d:q], %[n:s], %[m].4s", d, n, m), sha1Hash(d, @truncate(n), m, 2));
        try std.testing.expectEqual(host_crypto.op2("sha1su1 %[d].4s, %[n].4s", d, n), sha1ScheduleUpdate1(d, n));
        try std.testing.expectEqual(host_crypto.op3("sha256h %[d:q], %[n:q], %[m].4s", d, n, m), sha256Hash(d, n, m, true));
        try std.testing.expectEqual(host_crypto.op3("sha256h2 %[d:q], %[n:q], %[m].4s", d, n, m), sha256Hash(n, d, m, false));
        try std.testing.expectEqual(host_crypto.op2("sha256su0 %[d].4s, %[n].4s", d, n), sha256ScheduleUpdate0(d, n));
        try std.testing.expectEqual(host_crypto.op3("sha256su1 %[d].4s, %[n].4s, %[m].4s", d, n, m), sha256ScheduleUpdate1(d, n, m));
        if (host_crypto.sha512()) {
            try std.testing.expectEqual(host_crypto.op3("sha512h %[d:q], %[n:q], %[m].2d", d, n, m), sha512Hash(d, n, m));
            try std.testing.expectEqual(host_crypto.op3("sha512h2 %[d:q], %[n:q], %[m].2d", d, n, m), sha512Hash2(d, n, m));
            try std.testing.expectEqual(host_crypto.op2("sha512su0 %[d].2d, %[n].2d", d, n), sha512ScheduleUpdate0(d, n));
            try std.testing.expectEqual(host_crypto.op3("sha512su1 %[d].2d, %[n].2d, %[m].2d", d, n, m), sha512ScheduleUpdate1(d, n, m));
        }
    }
}

test "aarch64 ARMv8.1-v8.5 ISA extensions match between reference and fast engines" {
    @setEvalBranchQuota(200_000);
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);

    const code = boot.ram_base_addr;
    const data = boot.ram_base_addr + 0x1000;

    // 1. ID registers advertise all newly supported features.
    {
        var cpu = Cpu.init(code, 0);
        defer cpu.deinit();
        try std.testing.expectEqual(@as(u64, 1), (cpu.readSysReg(sys_id_aa64pfr0_el1) >> 48) & 0xf); // DIT
        const isar0 = cpu.readSysReg(sys_id_aa64isar0_el1);
        try std.testing.expectEqual(@as(u64, 1), (isar0 >> 28) & 0xf); // RDM
        try std.testing.expectEqual(@as(u64, 1), (isar0 >> 44) & 0xf); // DP
        try std.testing.expectEqual(@as(u64, 2), (isar0 >> 52) & 0xf); // TS (FlagM2)
        const isar1 = cpu.readSysReg(sys_id_aa64isar1_el1);
        try std.testing.expectEqual(@as(u64, 2), isar1 & 0xf); // DPB2
        try std.testing.expectEqual(@as(u64, 1), (isar1 >> 16) & 0xf); // FCMA
        try std.testing.expectEqual(@as(u64, 2), (isar1 >> 20) & 0xf); // LRCPC2
        try std.testing.expectEqual(@as(u64, 1), (isar1 >> 32) & 0xf); // FRINTTS
        try std.testing.expectEqual(@as(u64, 1), (isar1 >> 36) & 0xf); // SB
        try std.testing.expectEqual(@as(u64, 1), (cpu.readSysReg(sys_id_aa64mmfr2_el1) >> 32) & 0xf); // LSE2 (AT)
    }

    // 2. Run a full sequence of ARMv8.1-v8.5 instructions on both reference and
    //    fast engines and verify exact state parity + architectural results.
    const program = [_]u32{
        0x6e82_8420, // sqrdmlah v0.4s, v1.4s, v2.4s
        0x2e42_8c23, // sqrdmlsh v3.4h, v1.4h, v2.4h
        0x7e42_8424, // sqrdmlah h4, h1, h2
        0x7fa2_f025, // sqrdmlsh s5, s1, v2.s[1]
        0x4e82_9426, // sdot v6.4s, v1.16b, v2.16b
        0x2f82_e827, // udot v7.2s, v1.8b, v2.4b[2]
        0x6e82_e428, // fcadd v8.4s, v1.4s, v2.4s, #90
        0x6ec2_f429, // fcadd v9.2d, v1.2d, v2.2d, #270
        0x6e82_cc2a, // fcmla v10.4s, v1.4s, v2.4s, #90
        0x6f82_782b, // fcmla v11.4s, v1.4s, v2.s[1], #270
        0xce82_1c2c, // xar v12.2d, v1.2d, v2.2d, #7
        0x1e28_402d, // frint32z s13, s1
        0x1e68_c02e, // frint32x d14, d1
        0x4e61_f82f, // frint64z v15.2d, v1.2d
        0x9900_2041, // stlur w1, [x2, #2] (unaligned inside 16B granule!)
        0xf8bf_c043, // ldapr x3, [x2]
        0xd95f_e044, // ldapur x4, [x2, #-2] (x2=data+4 -> data+2, inside 16B)
        0xd50b_7c42, // dc cvap, x2
        0xd50b_7d42, // dc cvadp, x2
        0xd503_30ff, // sb
        0xd503_415f, // msr dit, #1
        0xd53b_42a5, // mrs x5, dit
        0xd51b_42a6, // msr dit, x6 (clears dit)
        0xd53b_42a7, // mrs x7, dit
        0xd500_401f, // cfinv
        0xba1f_042f, // rmif x1, #62, #0xf
        0x3a00_082d, // setf8 w1
        0xd500_405f, // axflag
        0xd500_403f, // xaflag
        0x3a00_482d, // setf16 w1
    };
    for (program, 0..) |insn, i| writeInsn(fixture.ram, code + i * 4, insn);

    var prng = std.Random.DefaultPrng.init(0x8400_8500);
    const rng = prng.random();
    var init_vregs: [32]u128 = @splat(0);
    for (&init_vregs) |*v| v.* = rng.int(u128);
    // Put well-formed floats into v1, v2, v10, v11 for FCMA / FRINTTS.
    const f32_a = [4]f32{ 1.5, -2.25, 3.75, -0.5 };
    const f32_b = [4]f32{ -0.25, 4.0, 2.5, -1.75 };
    init_vregs[1] = @bitCast(f32_a);
    init_vregs[2] = @bitCast(f32_b);
    init_vregs[10] = @bitCast([4]f32{ 0.5, 1.0, -1.5, 2.0 });
    init_vregs[11] = @bitCast([4]f32{ -2.0, 0.25, 3.0, -0.75 });

    const RunResult = struct {
        regs: [31]u64,
        vregs: [32]u128,
        nzcv: u32,
        dit: bool,
        mem_word: u64,
    };
    var results: [2]RunResult = undefined;
    for ([_]bool{ false, true }, 0..) |use_fast, mode_idx| {
        std.mem.writeInt(u64, fixture.ram[0x1000..][0..8], 0x1122_3344_5566_7788, .little);
        std.mem.writeInt(u64, fixture.ram[0x1008..][0..8], 0x99aa_bbcc_ddee_ff00, .little);
        var cpu = Cpu.init(code, 0);
        defer cpu.deinit();
        cpu.cpacr_el1 = 3 << 20;
        cpu.threaded_enabled = use_fast;
        cpu.aot_enabled = false;
        cpu.fast_enabled = use_fast and fast_engine.enabled;
        cpu.vregs = init_vregs;
        cpu.regs[1] = 0xdead_beef_8000_0180;
        cpu.regs[2] = data + 4; // offset 4 in 16B granule -> +2 = 6, -2 = 2 (both within [0..16))
        cpu.regs[6] = 0;
        cpu.nzcv = flag_c | flag_v;
        try cpu.runFor(&fixture.mem, program.len);
        results[mode_idx] = .{
            .regs = cpu.regs,
            .vregs = cpu.vregs,
            .nzcv = cpu.nzcv,
            .dit = cpu.dit,
            .mem_word = std.mem.readInt(u64, fixture.ram[0x1000..][0..8], .little),
        };
    }
    try std.testing.expectEqual(results[0].regs, results[1].regs);
    try std.testing.expectEqual(results[0].vregs, results[1].vregs);
    try std.testing.expectEqual(results[0].nzcv, results[1].nzcv);
    try std.testing.expectEqual(results[0].dit, results[1].dit);
    try std.testing.expectEqual(results[0].mem_word, results[1].mem_word);
    // Sanity check DIT readbacks & FCADD/LDAPUR results.
    try std.testing.expectEqual(@as(u64, pstate_dit_bit), results[0].regs[5]);
    try std.testing.expectEqual(@as(u64, 0), results[0].regs[7]);
    try std.testing.expect(!results[0].dit);

    // 3. FEAT_LSE2 alignment fault when crossing 16-byte boundary, and
    //    FEAT_FCMA f16 UNDEF when FEAT_FP16 is absent.
    {
        var cpu = Cpu.init(code, 0);
        defer cpu.deinit();
        cpu.cpacr_el1 = 3 << 20;
        cpu.regs[2] = data + 14; // 4-byte access at +14 crosses 16-byte boundary!
        try std.testing.expectError(error.AlignmentFault, cpu.execute(&fixture.mem, 0xb8bf_c043, code)); // ldapr w3, [x2]
        try std.testing.expectError(error.AlignmentFault, cpu.execute(&fixture.mem, 0x9940_0043, code)); // ldapur w3, [x2]
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0x6e42_e420, code)); // fcadd v0.8h (no FP16)
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0x6e42_c420, code)); // fcmla v0.8h (no FP16)
        // Strict decode checks caught by Graviton3: LDAPR Rs!=31, CFINV/XAFLAG/AXFLAG/SB CRm!=0.
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0xf8a0_c043, code)); // ldapr Rs=0
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0xd500_4c1f, code)); // cfinv CRm!=0
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0xd500_4e3f, code)); // xaflag CRm!=0
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0xd500_4b5f, code)); // axflag CRm!=0
        try std.testing.expectError(error.UnsupportedInstruction, cpu.execute(&fixture.mem, 0xd503_31ff, code)); // sb CRm!=0
        // FJCVTZS +subnormal with FPCR.FZ=1 must clear Z (per Arm A64 FPToFixedJS).
        const jscvt_sub = javascriptToInt32(0x0000_0000_0000_0001, true);
        try std.testing.expectEqual(@as(u32, 0), jscvt_sub.value);
        try std.testing.expect(!jscvt_sub.exact);
    }
}

test "aarch64 FastEngine V2f cold-op bypasses match reference and decode fast" {
    @setEvalBranchQuota(200_000);
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);

    const code = boot.ram_base_addr;
    const data = boot.ram_base_addr + 0x1000;

    const program = [_]u32{
        // FCCMP / FCCMPE (condition false + condition true)
        0x1e22_0425, // fccmp s1, s2, #0x5, eq
        0x1e22_1425, // fccmp s1, s2, #0x5, ne
        0x1e62_543a, // fccmpe d1, d2, #0xa, pl
        // Scalar FCVT{N,P,M,A}U
        0x1e21_0023, // fcvtnu w3, s1
        0x9e29_0024, // fcvtpu x4, s1
        0x1e71_0025, // fcvtmu w5, d1
        0x9e65_0026, // fcvtau x6, d1
        // Scalar FRINTI / FRINTX
        0x1e27_c023, // frinti s3, s1
        0x1e67_4024, // frintx d4, d1
        // Scalar FCVT half-precision
        0x1e23_c025, // fcvt h5, s1
        0x1ee2_40a6, // fcvt s6, h5
        0x1e63_c027, // fcvt h7, d1
        0x1ee2_c0e8, // fcvt d8, h7
        // Scalar AdvSIMD SCVTF / UCVTF / FCVTZS / FCVTZU / FABD / FADDP
        0x5e21_d829, // scvtf s9, s1
        0x7e61_d82a, // ucvtf d10, d1
        0x5ea1_b82b, // fcvtzs s11, s1
        0x7ee1_b82c, // fcvtzu d12, d1
        0x7ea2_d42d, // fabd s13, s1, s2
        0x7ee2_d42e, // fabd d14, d1, d2
        0x7e30_d82f, // faddp s15, v1.2s
        0x7e70_d830, // faddp d16, v1.2d
        // Vector FABD / FCVT{N,P,M,A}U / FRINTI / FRINTX
        0x6ea2_d431, // fabd v17.4s, v1.4s, v2.4s
        0x6e21_a832, // fcvtnu v18.4s, v1.4s
        0x6ee1_a833, // fcvtpu v19.2d, v1.2d
        0x2e21_b834, // fcvtmu v20.2s, v1.2s
        0x6e21_c835, // fcvtau v21.4s, v1.4s
        0x6ea1_9836, // frinti v22.4s, v1.4s
        0x6e61_9837, // frintx v23.2d, v1.2d
        // Vector FCVTL / FCVTL2 / FCVTN / FCVTN2
        0x0e21_6838, // fcvtn v24.4h, v1.4s
        0x4e21_6858, // fcvtn2 v24.8h, v2.4s
        0x0e21_7b19, // fcvtl v25.4s, v24.4h
        0x4e21_7b1a, // fcvtl2 v26.4s, v24.8h
        0x0e61_683b, // fcvtn v27.2s, v1.2d
        0x4e61_685b, // fcvtn2 v27.4s, v2.2d
        0x0e61_7b7c, // fcvtl v28.2d, v27.2s
        0x4e61_7b7d, // fcvtl2 v29.2d, v27.4s
        // Vector FMAXV / FMINV / FMAXNMV / FMINNMV
        0x6e30_f831, // fmaxv s17, v1.4s
        0x6eb0_f832, // fminv s18, v1.4s
        0x6e30_c833, // fmaxnmv s19, v1.4s
        0x6eb0_c834, // fminnmv s20, v1.4s
        // Vector FMOV immediate
        0x0f03_f715, // fmov v21.2s, #1.5
        0x4f04_f456, // fmov v22.4s, #-2.25
        0x6f00_f5d7, // fmov v23.2d, #3.75
        // LSE CASP (32 & 64: run twice each to hit both match and mismatch!)
        0x0868_fe8a, // caspal w8, w9, w10, w11, [x20]
        0x0868_fe8a, // caspal w8, w9, w10, w11, [x20] (mismatch after swap)
        0x486c_feae, // caspal x12, x13, x14, x15, [x21]
        0x486c_feae, // caspal x12, x13, x14, x15, [x21] (mismatch after swap)
        // LD1R (off, post-imm, post-reg)
        0x4d40_c2c3, // ld1r {v3.16b}, [x22]
        0x4ddf_cac4, // ld1r {v4.4s}, [x22], #4
        0x4dd9_cec5, // ld1r {v5.2d}, [x22], x25
        // LD1 / ST1 single-element lane (B, H, S, D x off, post-imm, post-reg)
        0x4d40_0ee6, // ld1 {v6.b}[11], [x23]
        0x4ddf_4ae6, // ld1 {v6.h}[5], [x23], #2
        0x4dd9_92e6, // ld1 {v6.s}[3], [x23], x25
        0x4d00_8706, // st1 {v6.d}[1], [x24]
        0x4d9f_8306, // st1 {v6.s}[2], [x24], #4
        0x0d99_1f06, // st1 {v6.b}[7], [x24], x25
        // LD3 / ST3 & LD4 / ST4 multiple structures
        0x4c40_4b47, // ld3 {v7.4s, v8.4s, v9.4s}, [x26]
        0x4c9f_4b67, // st3 {v7.4s, v8.4s, v9.4s}, [x27], #48
        0x0cd9_034a, // ld4 {v10.8b, v11.8b, v12.8b, v13.8b}, [x26], x25
        0x0c00_036a, // st4 {v10.8b, v11.8b, v12.8b, v13.8b}, [x27]
    };

    // Every single V2f instruction must decode to a non-cold FastOp.
    for (program) |insn| {
        try std.testing.expect(fast_engine.debugDecodeOp(insn) != .cold);
    }
    for (program, 0..) |insn, i| writeInsn(fixture.ram, code + i * 4, insn);

    var prng = std.Random.DefaultPrng.init(0x2f2f_2f2f);
    const rng = prng.random();
    var init_vregs: [32]u128 = @splat(0);
    for (&init_vregs) |*v| v.* = rng.int(u128);
    init_vregs[1] = @bitCast([4]f32{ 1.75, -2.625, 4.125, -0.875 });
    init_vregs[2] = @bitCast([4]f32{ 3.5, 1.25, -5.75, 2.5 });

    var init_mem: [0x100]u8 = undefined;
    for (&init_mem, 0..) |*b, idx| b.* = @truncate(idx *% 37 +% 11);
    // Expected values for CASP32 at +0x00 and CASP64 at +0x10
    std.mem.writeInt(u32, init_mem[0x00..0x04], 0x1111_2222, .little);
    std.mem.writeInt(u32, init_mem[0x04..0x08], 0x3333_4444, .little);
    std.mem.writeInt(u64, init_mem[0x10..0x18], 0xaaaa_bbbb_cccc_dddd, .little);
    std.mem.writeInt(u64, init_mem[0x18..0x20], 0x1234_5678_9abc_def0, .little);

    const RunResult = struct {
        regs: [31]u64,
        vregs: [32]u128,
        nzcv: u32,
        mem_snap: [0x100]u8,
    };
    var results: [2]RunResult = undefined;
    for ([_]bool{ false, true }, 0..) |use_fast, mode_idx| {
        @memcpy(fixture.ram[0x1000..0x1100], &init_mem);
        var cpu = Cpu.init(code, 0);
        defer cpu.deinit();
        cpu.cpacr_el1 = 3 << 20;
        cpu.threaded_enabled = use_fast;
        cpu.aot_enabled = false;
        cpu.fast_enabled = use_fast and fast_engine.enabled;
        cpu.vregs = init_vregs;
        cpu.nzcv = flag_c;
        cpu.regs[8] = 0x1111_2222;
        cpu.regs[9] = 0x3333_4444;
        cpu.regs[10] = 0x5555_6666;
        cpu.regs[11] = 0x7777_8888;
        cpu.regs[12] = 0xaaaa_bbbb_cccc_dddd;
        cpu.regs[13] = 0x1234_5678_9abc_def0;
        cpu.regs[14] = 0xfedc_ba98_7654_3210;
        cpu.regs[15] = 0x0102_0304_0506_0708;
        cpu.regs[20] = data + 0x00; // CASP32
        cpu.regs[21] = data + 0x10; // CASP64
        cpu.regs[22] = data + 0x20; // LD1R
        cpu.regs[23] = data + 0x30; // LD1 lane
        cpu.regs[24] = data + 0x40; // ST1 lane
        cpu.regs[25] = 8; // post-reg stride
        cpu.regs[26] = data + 0x60; // LD3 / LD4 src
        cpu.regs[27] = data + 0xa0; // ST3 / ST4 dst
        try cpu.runFor(&fixture.mem, program.len);
        results[mode_idx] = .{
            .regs = cpu.regs,
            .vregs = cpu.vregs,
            .nzcv = cpu.nzcv,
            .mem_snap = fixture.ram[0x1000..0x1100].*,
        };
    }
    try std.testing.expectEqual(results[0].regs, results[1].regs);
    try std.testing.expectEqual(results[0].vregs, results[1].vregs);
    try std.testing.expectEqual(results[0].nzcv, results[1].nzcv);
    try std.testing.expectEqualSlices(u8, &results[0].mem_snap, &results[1].mem_snap);
}
