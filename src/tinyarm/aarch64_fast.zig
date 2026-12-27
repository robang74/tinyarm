//! Native AArch64-on-AArch64 fast execution engine for TinyARM.
//!
//! Uses a page-indexed 32-byte IR decoded on demand per 4 KiB physical page
//! into a shared read-only page pool, a 4-bank 8192-entry SoftTLB with
//! single-addend HVA translation and O(1) generation invalidation, a 16-entry
//! Return Address Stack, a 16384-entry cross-page exec cache with decoupled
//! exec generation, live hardware NZCV flags, and native ARM64 passthrough
//! for scalar ALU/FP, AdvSIMD NEON, Crypto (AES/SHA/PMULL/SHA3), CRC32, and
//! LSE atomics — all without JIT or W+X memory.
//!
//! Only active on `aarch64` hosts when `-Darm64-fast=true` (the default on
//! aarch64). Other targets (wasm32, x86_64) compile a tiny stub and keep
//! using TinyARM's portable Zig engines.
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const aot_options = @import("aot_options");
const aarch64_cpu = @import("aarch64_cpu.zig");
const memory = @import("memory.zig");
const smp = @import("smp.zig");

pub const enabled = builtin.target.cpu.arch == .aarch64 and cpu_profile_options.arm64_fast_enabled;

pub const FastOp = enum(u16) {
    cold = 0,
    page_end,
    budget_stop,
    nop,
    mov_imm,
    adr,
    mov_reg64,
    mov_reg32,
    movk32,
    movk64,

    // Integer ALU 32-bit
    add_i32,
    sub_i32,
    adds_i32,
    subs_i32,
    and_i32,
    orr_i32,
    eor_i32,
    ands_i32,
    add_r32,
    add_lsl32,
    add_lsr32,
    add_asr32,
    sub_r32,
    sub_lsl32,
    sub_lsr32,
    sub_asr32,
    adds_r32,
    adds_lsl32,
    adds_lsr32,
    adds_asr32,
    subs_r32,
    subs_lsl32,
    subs_lsr32,
    subs_asr32,
    and_r32,
    and_lsl32,
    and_lsr32,
    and_asr32,
    and_ror32,
    bic_r32,
    bic_lsl32,
    bic_lsr32,
    bic_asr32,
    bic_ror32,
    orr_r32,
    orr_lsl32,
    orr_lsr32,
    orr_asr32,
    orr_ror32,
    orn_r32,
    orn_lsl32,
    orn_lsr32,
    orn_asr32,
    orn_ror32,
    eor_r32,
    eor_lsl32,
    eor_lsr32,
    eor_asr32,
    eor_ror32,
    eon_r32,
    eon_lsl32,
    eon_lsr32,
    eon_asr32,
    eon_ror32,
    ands_r32,
    ands_lsl32,
    ands_lsr32,
    ands_asr32,
    ands_ror32,
    bics_r32,
    bics_lsl32,
    bics_lsr32,
    bics_asr32,
    bics_ror32,
    adc_r32,
    adcs_r32,
    sbc_r32,
    sbcs_r32,
    lsl_r32,
    lsr_r32,
    asr_r32,
    ror_r32,
    udiv_r32,
    sdiv_r32,

    // Integer ALU 64-bit
    add_i64,
    sub_i64,
    adds_i64,
    subs_i64,
    and_i64,
    orr_i64,
    eor_i64,
    ands_i64,
    add_r64,
    add_lsl64,
    add_lsr64,
    add_asr64,
    sub_r64,
    sub_lsl64,
    sub_lsr64,
    sub_asr64,
    adds_r64,
    adds_lsl64,
    adds_lsr64,
    adds_asr64,
    subs_r64,
    subs_lsl64,
    subs_lsr64,
    subs_asr64,
    and_r64,
    and_lsl64,
    and_lsr64,
    and_asr64,
    and_ror64,
    bic_r64,
    bic_lsl64,
    bic_lsr64,
    bic_asr64,
    bic_ror64,
    orr_r64,
    orr_lsl64,
    orr_lsr64,
    orr_asr64,
    orr_ror64,
    orn_r64,
    orn_lsl64,
    orn_lsr64,
    orn_asr64,
    orn_ror64,
    eor_r64,
    eor_lsl64,
    eor_lsr64,
    eor_asr64,
    eor_ror64,
    eon_r64,
    eon_lsl64,
    eon_lsr64,
    eon_asr64,
    eon_ror64,
    ands_r64,
    ands_lsl64,
    ands_lsr64,
    ands_asr64,
    ands_ror64,
    bics_r64,
    bics_lsl64,
    bics_lsr64,
    bics_asr64,
    bics_ror64,
    adc_r64,
    adcs_r64,
    sbc_r64,
    sbcs_r64,
    lsl_r64,
    lsr_r64,
    asr_r64,
    ror_r64,
    udiv_r64,
    sdiv_r64,

    // Extended add/sub
    add_ext32,
    adds_ext32,
    sub_ext32,
    subs_ext32,
    add_ext64,
    adds_ext64,
    sub_ext64,
    subs_ext64,

    // Shifts, bitfields, extract
    lsl_i32,
    lsl_i64,
    lsr_i32,
    lsr_i64,
    asr_i32,
    asr_i64,
    ubfx32,
    ubfx64,
    sbfx32,
    sbfx64,
    ubfiz32,
    ubfiz64,
    sbfiz32,
    sbfiz64,
    bfxil32,
    bfxil64,
    bfi32,
    bfi64,
    extr32,
    extr64,

    // Unary & Multiply
    rbit32,
    rbit64,
    rev16w,
    rev16x,
    rev32w,
    rev32x,
    rev64,
    clz32,
    clz64,
    cls32,
    cls64,
    madd32,
    msub32,
    madd64,
    msub64,
    smaddl,
    smsubl,
    umaddl,
    umsubl,
    smulh,
    umulh,

    // CRC32
    crc32b,
    crc32h,
    crc32w,
    crc32x,
    crc32cb,
    crc32ch,
    crc32cw,
    crc32cx,

    // Conditional select & compare (16 conds each)
    csel32_eq,
    csel32_ne,
    csel32_hs,
    csel32_lo,
    csel32_mi,
    csel32_pl,
    csel32_vs,
    csel32_vc,
    csel32_hi,
    csel32_ls,
    csel32_ge,
    csel32_lt,
    csel32_gt,
    csel32_le,
    csel32_al,
    csel32_nv,
    csinc32_eq,
    csinc32_ne,
    csinc32_hs,
    csinc32_lo,
    csinc32_mi,
    csinc32_pl,
    csinc32_vs,
    csinc32_vc,
    csinc32_hi,
    csinc32_ls,
    csinc32_ge,
    csinc32_lt,
    csinc32_gt,
    csinc32_le,
    csinc32_al,
    csinc32_nv,
    csinv32_eq,
    csinv32_ne,
    csinv32_hs,
    csinv32_lo,
    csinv32_mi,
    csinv32_pl,
    csinv32_vs,
    csinv32_vc,
    csinv32_hi,
    csinv32_ls,
    csinv32_ge,
    csinv32_lt,
    csinv32_gt,
    csinv32_le,
    csinv32_al,
    csinv32_nv,
    csneg32_eq,
    csneg32_ne,
    csneg32_hs,
    csneg32_lo,
    csneg32_mi,
    csneg32_pl,
    csneg32_vs,
    csneg32_vc,
    csneg32_hi,
    csneg32_ls,
    csneg32_ge,
    csneg32_lt,
    csneg32_gt,
    csneg32_le,
    csneg32_al,
    csneg32_nv,
    csel64_eq,
    csel64_ne,
    csel64_hs,
    csel64_lo,
    csel64_mi,
    csel64_pl,
    csel64_vs,
    csel64_vc,
    csel64_hi,
    csel64_ls,
    csel64_ge,
    csel64_lt,
    csel64_gt,
    csel64_le,
    csel64_al,
    csel64_nv,
    csinc64_eq,
    csinc64_ne,
    csinc64_hs,
    csinc64_lo,
    csinc64_mi,
    csinc64_pl,
    csinc64_vs,
    csinc64_vc,
    csinc64_hi,
    csinc64_ls,
    csinc64_ge,
    csinc64_lt,
    csinc64_gt,
    csinc64_le,
    csinc64_al,
    csinc64_nv,
    csinv64_eq,
    csinv64_ne,
    csinv64_hs,
    csinv64_lo,
    csinv64_mi,
    csinv64_pl,
    csinv64_vs,
    csinv64_vc,
    csinv64_hi,
    csinv64_ls,
    csinv64_ge,
    csinv64_lt,
    csinv64_gt,
    csinv64_le,
    csinv64_al,
    csinv64_nv,
    csneg64_eq,
    csneg64_ne,
    csneg64_hs,
    csneg64_lo,
    csneg64_mi,
    csneg64_pl,
    csneg64_vs,
    csneg64_vc,
    csneg64_hi,
    csneg64_ls,
    csneg64_ge,
    csneg64_lt,
    csneg64_gt,
    csneg64_le,
    csneg64_al,
    csneg64_nv,
    ccmp_eq,
    ccmp_ne,
    ccmp_hs,
    ccmp_lo,
    ccmp_mi,
    ccmp_pl,
    ccmp_vs,
    ccmp_vc,
    ccmp_hi,
    ccmp_ls,
    ccmp_ge,
    ccmp_lt,
    ccmp_gt,
    ccmp_le,
    ccmp_al,
    ccmp_nv,

    // Branches & Fused branches
    b,
    bl,
    br,
    blr,
    ret,
    cbz32,
    cbz64,
    cbnz32,
    cbnz64,
    tbz,
    tbnz,
    b_eq,
    b_ne,
    b_hs,
    b_lo,
    b_mi,
    b_pl,
    b_vs,
    b_vc,
    b_hi,
    b_ls,
    b_ge,
    b_lt,
    b_gt,
    b_le,
    b_al,
    b_nv,
    f_subsi32_eq,
    f_subsi32_ne,
    f_subsi32_hs,
    f_subsi32_lo,
    f_subsi32_mi,
    f_subsi32_pl,
    f_subsi32_vs,
    f_subsi32_vc,
    f_subsi32_hi,
    f_subsi32_ls,
    f_subsi32_ge,
    f_subsi32_lt,
    f_subsi32_gt,
    f_subsi32_le,
    f_subsi32_al,
    f_subsi32_nv,
    f_subsi64_eq,
    f_subsi64_ne,
    f_subsi64_hs,
    f_subsi64_lo,
    f_subsi64_mi,
    f_subsi64_pl,
    f_subsi64_vs,
    f_subsi64_vc,
    f_subsi64_hi,
    f_subsi64_ls,
    f_subsi64_ge,
    f_subsi64_lt,
    f_subsi64_gt,
    f_subsi64_le,
    f_subsi64_al,
    f_subsi64_nv,
    f_subsr32_eq,
    f_subsr32_ne,
    f_subsr32_hs,
    f_subsr32_lo,
    f_subsr32_mi,
    f_subsr32_pl,
    f_subsr32_vs,
    f_subsr32_vc,
    f_subsr32_hi,
    f_subsr32_ls,
    f_subsr32_ge,
    f_subsr32_lt,
    f_subsr32_gt,
    f_subsr32_le,
    f_subsr32_al,
    f_subsr32_nv,
    f_subsr64_eq,
    f_subsr64_ne,
    f_subsr64_hs,
    f_subsr64_lo,
    f_subsr64_mi,
    f_subsr64_pl,
    f_subsr64_vs,
    f_subsr64_vc,
    f_subsr64_hi,
    f_subsr64_ls,
    f_subsr64_ge,
    f_subsr64_lt,
    f_subsr64_gt,
    f_subsr64_le,
    f_subsr64_al,
    f_subsr64_nv,
    f_andsi32_eq,
    f_andsi32_ne,
    f_andsi32_hs,
    f_andsi32_lo,
    f_andsi32_mi,
    f_andsi32_pl,
    f_andsi32_vs,
    f_andsi32_vc,
    f_andsi32_hi,
    f_andsi32_ls,
    f_andsi32_ge,
    f_andsi32_lt,
    f_andsi32_gt,
    f_andsi32_le,
    f_andsi32_al,
    f_andsi32_nv,
    f_andsi64_eq,
    f_andsi64_ne,
    f_andsi64_hs,
    f_andsi64_lo,
    f_andsi64_mi,
    f_andsi64_pl,
    f_andsi64_vs,
    f_andsi64_vc,
    f_andsi64_hi,
    f_andsi64_ls,
    f_andsi64_ge,
    f_andsi64_lt,
    f_andsi64_gt,
    f_andsi64_le,
    f_andsi64_al,
    f_andsi64_nv,
    adrp_add,
    adrp_ldr32,
    adrp_ldr64,

    // Integer memory (6 forms each: off, pre, post, uxtw, xreg, sxtw)
    str8_off,
    str8_pre,
    str8_post,
    str8_uxtw,
    str8_xreg,
    str8_sxtw,
    str16_off,
    str16_pre,
    str16_post,
    str16_uxtw,
    str16_xreg,
    str16_sxtw,
    str32_off,
    str32_pre,
    str32_post,
    str32_uxtw,
    str32_xreg,
    str32_sxtw,
    str64_off,
    str64_pre,
    str64_post,
    str64_uxtw,
    str64_xreg,
    str64_sxtw,
    ldr8_off,
    ldr8_pre,
    ldr8_post,
    ldr8_uxtw,
    ldr8_xreg,
    ldr8_sxtw,
    ldr16_off,
    ldr16_pre,
    ldr16_post,
    ldr16_uxtw,
    ldr16_xreg,
    ldr16_sxtw,
    ldr32_off,
    ldr32_pre,
    ldr32_post,
    ldr32_uxtw,
    ldr32_xreg,
    ldr32_sxtw,
    ldr64_off,
    ldr64_pre,
    ldr64_post,
    ldr64_uxtw,
    ldr64_xreg,
    ldr64_sxtw,
    ldrsb64_off,
    ldrsb64_pre,
    ldrsb64_post,
    ldrsb64_uxtw,
    ldrsb64_xreg,
    ldrsb64_sxtw,
    ldrsh64_off,
    ldrsh64_pre,
    ldrsh64_post,
    ldrsh64_uxtw,
    ldrsh64_xreg,
    ldrsh64_sxtw,
    ldrsw64_off,
    ldrsw64_pre,
    ldrsw64_post,
    ldrsw64_uxtw,
    ldrsw64_xreg,
    ldrsw64_sxtw,
    ldrsb32_off,
    ldrsb32_pre,
    ldrsb32_post,
    ldrsb32_uxtw,
    ldrsb32_xreg,
    ldrsb32_sxtw,
    ldrsh32_off,
    ldrsh32_pre,
    ldrsh32_post,
    ldrsh32_uxtw,
    ldrsh32_xreg,
    ldrsh32_sxtw,

    // Integer pair memory (3 forms each)
    stp32_off,
    stp32_pre,
    stp32_post,
    stp64_off,
    stp64_pre,
    stp64_post,
    ldp32_off,
    ldp32_pre,
    ldp32_post,
    ldp64_off,
    ldp64_pre,
    ldp64_post,
    ldpsw64_off,
    ldpsw64_pre,
    ldpsw64_post,

    // Literal loads
    ldr32_lit,
    ldr64_lit,
    ldrsw_lit,

    // Ordered, Exclusive, Barriers
    ldar8,
    ldar16,
    ldar32,
    ldar64,
    stlr8,
    stlr16,
    stlr32,
    stlr64,
    ldxr8,
    ldxr16,
    ldxr32,
    ldxr64,
    ldaxr8,
    ldaxr16,
    ldaxr32,
    ldaxr64,
    stxr8,
    stxr16,
    stxr32,
    stxr64,
    stlxr8,
    stlxr16,
    stlxr32,
    stlxr64,
    clrex,
    barrier_dmb,

    // LSE atomics (4 sizes each)
    ldadd8,
    ldadd16,
    ldadd32,
    ldadd64,
    ldclr8,
    ldclr16,
    ldclr32,
    ldclr64,
    ldeor8,
    ldeor16,
    ldeor32,
    ldeor64,
    ldset8,
    ldset16,
    ldset32,
    ldset64,
    ldsmax8,
    ldsmax16,
    ldsmax32,
    ldsmax64,
    ldsmin8,
    ldsmin16,
    ldsmin32,
    ldsmin64,
    ldumax8,
    ldumax16,
    ldumax32,
    ldumax64,
    ldumin8,
    ldumin16,
    ldumin32,
    ldumin64,
    swp8,
    swp16,
    swp32,
    swp64,
    cas8,
    cas16,
    cas32,
    cas64,

    // System regs & DC ZVA
    mrs_tpidr_el0,
    msr_tpidr_el0,
    mrs_tpidrro_el0,
    mrs_tpidr_el1,
    mrs_sp_el0,
    mrs_nzcv,
    msr_nzcv,
    mrs_fpcr,
    mrs_fpsr,
    mrs_dczid,
    dc_zva,

    // FP/SIMD memory
    vstr8_off,
    vstr8_pre,
    vstr8_post,
    vstr8_uxtw,
    vstr8_xreg,
    vstr8_sxtw,
    vstr16_off,
    vstr16_pre,
    vstr16_post,
    vstr16_uxtw,
    vstr16_xreg,
    vstr16_sxtw,
    vstr32_off,
    vstr32_pre,
    vstr32_post,
    vstr32_uxtw,
    vstr32_xreg,
    vstr32_sxtw,
    vstr64_off,
    vstr64_pre,
    vstr64_post,
    vstr64_uxtw,
    vstr64_xreg,
    vstr64_sxtw,
    vstr128_off,
    vstr128_pre,
    vstr128_post,
    vstr128_uxtw,
    vstr128_xreg,
    vstr128_sxtw,
    vldr8_off,
    vldr8_pre,
    vldr8_post,
    vldr8_uxtw,
    vldr8_xreg,
    vldr8_sxtw,
    vldr16_off,
    vldr16_pre,
    vldr16_post,
    vldr16_uxtw,
    vldr16_xreg,
    vldr16_sxtw,
    vldr32_off,
    vldr32_pre,
    vldr32_post,
    vldr32_uxtw,
    vldr32_xreg,
    vldr32_sxtw,
    vldr64_off,
    vldr64_pre,
    vldr64_post,
    vldr64_uxtw,
    vldr64_xreg,
    vldr64_sxtw,
    vldr128_off,
    vldr128_pre,
    vldr128_post,
    vldr128_uxtw,
    vldr128_xreg,
    vldr128_sxtw,
    vstp32_off,
    vstp32_pre,
    vstp32_post,
    vstp64_off,
    vstp64_pre,
    vstp64_post,
    vstp128_off,
    vstp128_pre,
    vstp128_post,
    vldp32_off,
    vldp32_pre,
    vldp32_post,
    vldp64_off,
    vldp64_pre,
    vldp64_post,
    vldp128_off,
    vldp128_pre,
    vldp128_post,
    vldr32_lit,
    vldr64_lit,
    vldr128_lit,
    vst1_1_8b_off,
    vst1_1_8b_post,
    vst1_1_8b_postr,
    vst1_1_16b_off,
    vst1_1_16b_post,
    vst1_1_16b_postr,
    vst1_2_8b_off,
    vst1_2_8b_post,
    vst1_2_8b_postr,
    vst1_2_16b_off,
    vst1_2_16b_post,
    vst1_2_16b_postr,
    vst1_3_8b_off,
    vst1_3_8b_post,
    vst1_3_8b_postr,
    vst1_3_16b_off,
    vst1_3_16b_post,
    vst1_3_16b_postr,
    vst1_4_8b_off,
    vst1_4_8b_post,
    vst1_4_8b_postr,
    vst1_4_16b_off,
    vst1_4_16b_post,
    vst1_4_16b_postr,
    vld1_1_8b_off,
    vld1_1_8b_post,
    vld1_1_8b_postr,
    vld1_1_16b_off,
    vld1_1_16b_post,
    vld1_1_16b_postr,
    vld1_2_8b_off,
    vld1_2_8b_post,
    vld1_2_8b_postr,
    vld1_2_16b_off,
    vld1_2_16b_post,
    vld1_2_16b_postr,
    vld1_3_8b_off,
    vld1_3_8b_post,
    vld1_3_8b_postr,
    vld1_3_16b_off,
    vld1_3_16b_post,
    vld1_3_16b_postr,
    vld1_4_8b_off,
    vld1_4_8b_post,
    vld1_4_8b_postr,
    vld1_4_16b_off,
    vld1_4_16b_post,
    vld1_4_16b_postr,

    // Scalar FP
    fadd_s,
    fadd_d,
    fsub_s,
    fsub_d,
    fmul_s,
    fmul_d,
    fdiv_s,
    fdiv_d,
    fnmul_s,
    fnmul_d,
    fmax_s,
    fmax_d,
    fmin_s,
    fmin_d,
    fmaxnm_s,
    fmaxnm_d,
    fminnm_s,
    fminnm_d,
    fmadd_s,
    fmadd_d,
    fmsub_s,
    fmsub_d,
    fnmadd_s,
    fnmadd_d,
    fnmsub_s,
    fnmsub_d,
    fmov_s,
    fmov_d,
    fabs_s,
    fabs_d,
    fneg_s,
    fneg_d,
    fsqrt_s,
    fsqrt_d,
    frintn_s,
    frintn_d,
    frintp_s,
    frintp_d,
    frintm_s,
    frintm_d,
    frintz_s,
    frintz_d,
    frinta_s,
    frinta_d,
    fcvt_ds,
    fcvt_sd,
    fcmp_s,
    fcmp_d,
    fcmpz_s,
    fcmpz_d,
    fmov_imm_s,
    fmov_imm_d,
    fmov_ws,
    fmov_sw,
    fmov_xd,
    fmov_dx,
    fmov_xd1,
    fmov_d1x,
    scvtf_sw,
    scvtf_sx,
    scvtf_dw,
    scvtf_dx,
    ucvtf_sw,
    ucvtf_sx,
    ucvtf_dw,
    ucvtf_dx,
    fcvtzs_ws,
    fcvtzs_xs,
    fcvtzs_wd,
    fcvtzs_xd,
    fcvtzu_ws,
    fcvtzu_xs,
    fcvtzu_wd,
    fcvtzu_xd,
    fcvtas_ws,
    fcvtas_xs,
    fcvtas_wd,
    fcvtas_xd,
    fcvtms_ws,
    fcvtms_xs,
    fcvtms_wd,
    fcvtms_xd,
    fcvtps_ws,
    fcvtps_xs,
    fcvtps_wd,
    fcvtps_xd,
    fcvtns_ws,
    fcvtns_xs,
    fcvtns_wd,
    fcvtns_xd,
    fjcvtzs,
    fcsel_s_eq,
    fcsel_s_ne,
    fcsel_s_hs,
    fcsel_s_lo,
    fcsel_s_mi,
    fcsel_s_pl,
    fcsel_s_vs,
    fcsel_s_vc,
    fcsel_s_hi,
    fcsel_s_ls,
    fcsel_s_ge,
    fcsel_s_lt,
    fcsel_s_gt,
    fcsel_s_le,
    fcsel_s_al,
    fcsel_s_nv,
    fcsel_d_eq,
    fcsel_d_ne,
    fcsel_d_hs,
    fcsel_d_lo,
    fcsel_d_mi,
    fcsel_d_pl,
    fcsel_d_vs,
    fcsel_d_vc,
    fcsel_d_hi,
    fcsel_d_ls,
    fcsel_d_ge,
    fcsel_d_lt,
    fcsel_d_gt,
    fcsel_d_le,
    fcsel_d_al,
    fcsel_d_nv,

    // AdvSIMD NEON
    vand_8b,
    vand_16b,
    vbic_8b,
    vbic_16b,
    vorr_8b,
    vorr_16b,
    vorn_8b,
    vorn_16b,
    veor_8b,
    veor_16b,
    vbsl_8b,
    vbsl_16b,
    vbit_8b,
    vbit_16b,
    vbif_8b,
    vbif_16b,
    vnot_8b,
    vnot_16b,
    vcnt_8b,
    vcnt_16b,
    vrbit_8b,
    vrbit_16b,
    vrev16_8b,
    vrev16_16b,
    vext_8b,
    vext_16b,
    vmovi_8b,
    vmovi_16b,
    vorri_8b,
    vorri_16b,
    vandi_8b,
    vandi_16b,
    vtbl1_8b,
    vtbl1_16b,
    vtbl2_8b,
    vtbl2_16b,
    vtbl3_8b,
    vtbl3_16b,
    vtbl4_8b,
    vtbl4_16b,
    vtbx1_8b,
    vtbx1_16b,
    vtbx2_8b,
    vtbx2_16b,
    vtbx3_8b,
    vtbx3_16b,
    vtbx4_8b,
    vtbx4_16b,
    vrev32_8b,
    vrev32_16b,
    vrev32_4h,
    vrev32_8h,
    vaddv_8b,
    vaddv_16b,
    vaddv_4h,
    vaddv_8h,
    vaddv_4s,
    vsaddlv_8b,
    vsaddlv_16b,
    vsaddlv_4h,
    vsaddlv_8h,
    vsaddlv_4s,
    vuaddlv_8b,
    vuaddlv_16b,
    vuaddlv_4h,
    vuaddlv_8h,
    vuaddlv_4s,
    vsmaxv_8b,
    vsmaxv_16b,
    vsmaxv_4h,
    vsmaxv_8h,
    vsmaxv_4s,
    vumaxv_8b,
    vumaxv_16b,
    vumaxv_4h,
    vumaxv_8h,
    vumaxv_4s,
    vsminv_8b,
    vsminv_16b,
    vsminv_4h,
    vsminv_8h,
    vsminv_4s,
    vuminv_8b,
    vuminv_16b,
    vuminv_4h,
    vuminv_8h,
    vuminv_4s,
    vsmax_8b,
    vsmax_16b,
    vsmax_4h,
    vsmax_8h,
    vsmax_2s,
    vsmax_4s,
    vumax_8b,
    vumax_16b,
    vumax_4h,
    vumax_8h,
    vumax_2s,
    vumax_4s,
    vsmin_8b,
    vsmin_16b,
    vsmin_4h,
    vsmin_8h,
    vsmin_2s,
    vsmin_4s,
    vumin_8b,
    vumin_16b,
    vumin_4h,
    vumin_8h,
    vumin_2s,
    vumin_4s,
    vmul_8b,
    vmul_16b,
    vmul_4h,
    vmul_8h,
    vmul_2s,
    vmul_4s,
    vmla_8b,
    vmla_16b,
    vmla_4h,
    vmla_8h,
    vmla_2s,
    vmla_4s,
    vmls_8b,
    vmls_16b,
    vmls_4h,
    vmls_8h,
    vmls_2s,
    vmls_4s,
    vrev64_8b,
    vrev64_16b,
    vrev64_4h,
    vrev64_8h,
    vrev64_2s,
    vrev64_4s,
    vclz_8b,
    vclz_16b,
    vclz_4h,
    vclz_8h,
    vclz_2s,
    vclz_4s,
    vcls_8b,
    vcls_16b,
    vcls_4h,
    vcls_8h,
    vcls_2s,
    vcls_4s,
    vxtn_8b,
    vxtn_16b,
    vxtn_4h,
    vxtn_8h,
    vxtn_2s,
    vxtn_4s,
    vshrn_8b,
    vshrn_16b,
    vshrn_4h,
    vshrn_8h,
    vshrn_2s,
    vshrn_4s,
    vsshll_8b,
    vsshll_16b,
    vsshll_4h,
    vsshll_8h,
    vsshll_2s,
    vsshll_4s,
    vushll_8b,
    vushll_16b,
    vushll_4h,
    vushll_8h,
    vushll_2s,
    vushll_4s,
    vadd_8b,
    vadd_16b,
    vadd_4h,
    vadd_8h,
    vadd_2s,
    vadd_4s,
    vadd_2d,
    vsub_8b,
    vsub_16b,
    vsub_4h,
    vsub_8h,
    vsub_2s,
    vsub_4s,
    vsub_2d,
    vcmgt_8b,
    vcmgt_16b,
    vcmgt_4h,
    vcmgt_8h,
    vcmgt_2s,
    vcmgt_4s,
    vcmgt_2d,
    vcmhi_8b,
    vcmhi_16b,
    vcmhi_4h,
    vcmhi_8h,
    vcmhi_2s,
    vcmhi_4s,
    vcmhi_2d,
    vcmge_8b,
    vcmge_16b,
    vcmge_4h,
    vcmge_8h,
    vcmge_2s,
    vcmge_4s,
    vcmge_2d,
    vcmhs_8b,
    vcmhs_16b,
    vcmhs_4h,
    vcmhs_8h,
    vcmhs_2s,
    vcmhs_4s,
    vcmhs_2d,
    vcmtst_8b,
    vcmtst_16b,
    vcmtst_4h,
    vcmtst_8h,
    vcmtst_2s,
    vcmtst_4s,
    vcmtst_2d,
    vcmeq_8b,
    vcmeq_16b,
    vcmeq_4h,
    vcmeq_8h,
    vcmeq_2s,
    vcmeq_4s,
    vcmeq_2d,
    vsshl_8b,
    vsshl_16b,
    vsshl_4h,
    vsshl_8h,
    vsshl_2s,
    vsshl_4s,
    vsshl_2d,
    vushl_8b,
    vushl_16b,
    vushl_4h,
    vushl_8h,
    vushl_2s,
    vushl_4s,
    vushl_2d,
    vaddp_8b,
    vaddp_16b,
    vaddp_4h,
    vaddp_8h,
    vaddp_2s,
    vaddp_4s,
    vaddp_2d,
    vcmgt0_8b,
    vcmgt0_16b,
    vcmgt0_4h,
    vcmgt0_8h,
    vcmgt0_2s,
    vcmgt0_4s,
    vcmgt0_2d,
    vcmge0_8b,
    vcmge0_16b,
    vcmge0_4h,
    vcmge0_8h,
    vcmge0_2s,
    vcmge0_4s,
    vcmge0_2d,
    vcmeq0_8b,
    vcmeq0_16b,
    vcmeq0_4h,
    vcmeq0_8h,
    vcmeq0_2s,
    vcmeq0_4s,
    vcmeq0_2d,
    vcmle0_8b,
    vcmle0_16b,
    vcmle0_4h,
    vcmle0_8h,
    vcmle0_2s,
    vcmle0_4s,
    vcmle0_2d,
    vcmlt0_8b,
    vcmlt0_16b,
    vcmlt0_4h,
    vcmlt0_8h,
    vcmlt0_2s,
    vcmlt0_4s,
    vcmlt0_2d,
    vabs_8b,
    vabs_16b,
    vabs_4h,
    vabs_8h,
    vabs_2s,
    vabs_4s,
    vabs_2d,
    vneg_8b,
    vneg_16b,
    vneg_4h,
    vneg_8h,
    vneg_2s,
    vneg_4s,
    vneg_2d,
    vuzp1_8b,
    vuzp1_16b,
    vuzp1_4h,
    vuzp1_8h,
    vuzp1_2s,
    vuzp1_4s,
    vuzp1_2d,
    vtrn1_8b,
    vtrn1_16b,
    vtrn1_4h,
    vtrn1_8h,
    vtrn1_2s,
    vtrn1_4s,
    vtrn1_2d,
    vzip1_8b,
    vzip1_16b,
    vzip1_4h,
    vzip1_8h,
    vzip1_2s,
    vzip1_4s,
    vzip1_2d,
    vuzp2_8b,
    vuzp2_16b,
    vuzp2_4h,
    vuzp2_8h,
    vuzp2_2s,
    vuzp2_4s,
    vuzp2_2d,
    vtrn2_8b,
    vtrn2_16b,
    vtrn2_4h,
    vtrn2_8h,
    vtrn2_2s,
    vtrn2_4s,
    vtrn2_2d,
    vzip2_8b,
    vzip2_16b,
    vzip2_4h,
    vzip2_8h,
    vzip2_2s,
    vzip2_4s,
    vzip2_2d,
    vdupe_8b,
    vdupe_16b,
    vdupe_4h,
    vdupe_8h,
    vdupe_2s,
    vdupe_4s,
    vdupe_2d,
    vdupg_8b,
    vdupg_16b,
    vdupg_4h,
    vdupg_8h,
    vdupg_2s,
    vdupg_4s,
    vdupg_2d,
    vshlu_8b,
    vshlu_16b,
    vshlu_4h,
    vshlu_8h,
    vshlu_2s,
    vshlu_4s,
    vshlu_2d,
    vshls_8b,
    vshls_16b,
    vshls_4h,
    vshls_8h,
    vshls_2s,
    vshls_4s,
    vshls_2d,
    vsrau_8b,
    vsrau_16b,
    vsrau_4h,
    vsrau_8h,
    vsrau_2s,
    vsrau_4s,
    vsrau_2d,
    vsras_8b,
    vsras_16b,
    vsras_4h,
    vsras_8h,
    vsras_2s,
    vsras_4s,
    vsras_2d,
    vinsg_b,
    vinsg_h,
    vinsg_s,
    vinsg_d,
    vinse_b,
    vinse_h,
    vinse_s,
    vinse_d,
    vdups_b,
    vdups_h,
    vdups_s,
    vdups_d,
    vumov_b,
    vumov_h,
    vumov_s,
    vumov_d,
    vsmov_bw,
    vsmov_bx,
    vsmov_hw,
    vsmov_hx,
    vsmov_sx,

    // Vector FP (2s, 4s, 2d)
    vfadd_2s,
    vfadd_4s,
    vfadd_2d,
    vfsub_2s,
    vfsub_4s,
    vfsub_2d,
    vfmul_2s,
    vfmul_4s,
    vfmul_2d,
    vfdiv_2s,
    vfdiv_4s,
    vfdiv_2d,
    vfmla_2s,
    vfmla_4s,
    vfmla_2d,
    vfmls_2s,
    vfmls_4s,
    vfmls_2d,
    vfmax_2s,
    vfmax_4s,
    vfmax_2d,
    vfmin_2s,
    vfmin_4s,
    vfmin_2d,
    vfabs_2s,
    vfabs_4s,
    vfabs_2d,
    vfneg_2s,
    vfneg_4s,
    vfneg_2d,
    vfsqrt_2s,
    vfsqrt_4s,
    vfsqrt_2d,

    // Crypto
    aese,
    aesd,
    aesmc,
    aesimc,
    pmull_8b,
    pmull2_16b,
    pmull_1q,
    pmull2_1q,
    sha1c,
    sha1p,
    sha1m,
    sha1su0,
    sha1h,
    sha1su1,
    sha256h,
    sha256h2,
    sha256su0,
    sha256su1,
    sha512h,
    sha512h2,
    sha512su0,
    sha512su1,
    eor3,
    bcax,
    rax1,

    // V2: Unprivileged LDTR/STTR
    sttr8,
    sttr16,
    sttr32,
    sttr64,
    ldtr8,
    ldtr16,
    ldtr32,
    ldtr64,
    ldtrsb64,
    ldtrsh64,
    ldtrsw64,
    ldtrsb32,
    ldtrsh32,

    // V2: Fast system, cache, barrier, timer
    dc_cvac,
    ic_ivau,
    barrier_isb,
    msr_daifset,
    msr_daifclr,
    mrs_daif,
    msr_daif,
    msr_sp_el0,
    msr_tpidr_el1,
    mrs_cntvct,
    mrs_cntpct,

    // V2: Saturating & scalar AdvSIMD
    vsqadd_8b,
    vsqadd_16b,
    vsqadd_4h,
    vsqadd_8h,
    vsqadd_2s,
    vsqadd_4s,
    vsqadd_2d,
    vuqadd_8b,
    vuqadd_16b,
    vuqadd_4h,
    vuqadd_8h,
    vuqadd_2s,
    vuqadd_4s,
    vuqadd_2d,
    vsqsub_8b,
    vsqsub_16b,
    vsqsub_4h,
    vsqsub_8h,
    vsqsub_2s,
    vsqsub_4s,
    vsqsub_2d,
    vuqsub_8b,
    vuqsub_16b,
    vuqsub_4h,
    vuqsub_8h,
    vuqsub_2s,
    vuqsub_4s,
    vuqsub_2d,
    ssqadd_b,
    ssqadd_h,
    ssqadd_s,
    ssqadd_d,
    suqadd_b,
    suqadd_h,
    suqadd_s,
    suqadd_d,
    ssqsub_b,
    ssqsub_h,
    ssqsub_s,
    ssqsub_d,
    suqsub_b,
    suqsub_h,
    suqsub_s,
    suqsub_d,
    sadd_d,
    ssub_d,

    // V2: Widening, pairwise-long, multiply-long, narrowing
    vsaddl_8b,
    vsaddl_16b,
    vsaddl_4h,
    vsaddl_8h,
    vsaddl_2s,
    vsaddl_4s,
    vuaddl_8b,
    vuaddl_16b,
    vuaddl_4h,
    vuaddl_8h,
    vuaddl_2s,
    vuaddl_4s,
    vssubl_8b,
    vssubl_16b,
    vssubl_4h,
    vssubl_8h,
    vssubl_2s,
    vssubl_4s,
    vusubl_8b,
    vusubl_16b,
    vusubl_4h,
    vusubl_8h,
    vusubl_2s,
    vusubl_4s,
    vsaddw_8b,
    vsaddw_16b,
    vsaddw_4h,
    vsaddw_8h,
    vsaddw_2s,
    vsaddw_4s,
    vuaddw_8b,
    vuaddw_16b,
    vuaddw_4h,
    vuaddw_8h,
    vuaddw_2s,
    vuaddw_4s,
    vssubw_8b,
    vssubw_16b,
    vssubw_4h,
    vssubw_8h,
    vssubw_2s,
    vssubw_4s,
    vusubw_8b,
    vusubw_16b,
    vusubw_4h,
    vusubw_8h,
    vusubw_2s,
    vusubw_4s,
    vsmull_8b,
    vsmull_16b,
    vsmull_4h,
    vsmull_8h,
    vsmull_2s,
    vsmull_4s,
    vumull_8b,
    vumull_16b,
    vumull_4h,
    vumull_8h,
    vumull_2s,
    vumull_4s,
    vsmlal_8b,
    vsmlal_16b,
    vsmlal_4h,
    vsmlal_8h,
    vsmlal_2s,
    vsmlal_4s,
    vumlal_8b,
    vumlal_16b,
    vumlal_4h,
    vumlal_8h,
    vumlal_2s,
    vumlal_4s,
    vsmlsl_8b,
    vsmlsl_16b,
    vsmlsl_4h,
    vsmlsl_8h,
    vsmlsl_2s,
    vsmlsl_4s,
    vumlsl_8b,
    vumlsl_16b,
    vumlsl_4h,
    vumlsl_8h,
    vumlsl_2s,
    vumlsl_4s,
    vsaddlp_8b,
    vsaddlp_16b,
    vsaddlp_4h,
    vsaddlp_8h,
    vsaddlp_2s,
    vsaddlp_4s,
    vuaddlp_8b,
    vuaddlp_16b,
    vuaddlp_4h,
    vuaddlp_8h,
    vuaddlp_2s,
    vuaddlp_4s,
    vsadalp_8b,
    vsadalp_16b,
    vsadalp_4h,
    vsadalp_8h,
    vsadalp_2s,
    vsadalp_4s,
    vuadalp_8b,
    vuadalp_16b,
    vuadalp_4h,
    vuadalp_8h,
    vuadalp_2s,
    vuadalp_4s,
    vpmul_8b,
    vpmul_16b,
    vshll_8b,
    vshll_16b,
    vshll_4h,
    vshll_8h,
    vshll_2s,
    vshll_4s,
    vsqxtn_8b,
    vsqxtn_16b,
    vsqxtn_4h,
    vsqxtn_8h,
    vsqxtn_2s,
    vsqxtn_4s,
    vuqxtn_8b,
    vuqxtn_16b,
    vuqxtn_4h,
    vuqxtn_8h,
    vuqxtn_2s,
    vuqxtn_4s,
    vsqxtun_8b,
    vsqxtun_16b,
    vsqxtun_4h,
    vsqxtun_8h,
    vsqxtun_2s,
    vsqxtun_4s,
    vmovi_2d,

    // V2: Vector FP extras
    vfmaxnm_2s,
    vfmaxnm_4s,
    vfmaxnm_2d,
    vfminnm_2s,
    vfminnm_4s,
    vfminnm_2d,
    vfaddp_2s,
    vfaddp_4s,
    vfaddp_2d,
    vfcmeq_2s,
    vfcmeq_4s,
    vfcmeq_2d,
    vfcmgt_2s,
    vfcmgt_4s,
    vfcmgt_2d,
    vfcmge_2s,
    vfcmge_4s,
    vfcmge_2d,
    vfcmeq0_2s,
    vfcmeq0_4s,
    vfcmeq0_2d,
    vfcmgt0_2s,
    vfcmgt0_4s,
    vfcmgt0_2d,
    vfcmge0_2s,
    vfcmge0_4s,
    vfcmge0_2d,
    vfcmle0_2s,
    vfcmle0_4s,
    vfcmle0_2d,
    vfcmlt0_2s,
    vfcmlt0_4s,
    vfcmlt0_2d,
    vscvtf_2s,
    vscvtf_4s,
    vscvtf_2d,
    vucvtf_2s,
    vucvtf_4s,
    vucvtf_2d,
    vfcvtzs_2s,
    vfcvtzs_4s,
    vfcvtzs_2d,
    vfcvtzu_2s,
    vfcvtzu_4s,
    vfcvtzu_2d,
    vfcvtns_2s,
    vfcvtns_4s,
    vfcvtns_2d,
    vfcvtms_2s,
    vfcvtms_4s,
    vfcvtms_2d,
    vfcvtps_2s,
    vfcvtps_4s,
    vfcvtps_2d,
    vfcvtas_2s,
    vfcvtas_4s,
    vfcvtas_2d,
    vfrintn_2s,
    vfrintn_4s,
    vfrintn_2d,
    vfrintm_2s,
    vfrintm_4s,
    vfrintm_2d,
    vfrintp_2s,
    vfrintp_4s,
    vfrintp_2d,
    vfrintz_2s,
    vfrintz_4s,
    vfrintz_2d,
    vfrinta_2s,
    vfrinta_4s,
    vfrinta_2d,

    // V2: AdvSIMD LD1R (8 arrangements x 3 modes)
    vld1r_8b_off,
    vld1r_8b_post,
    vld1r_8b_postr,
    vld1r_16b_off,
    vld1r_16b_post,
    vld1r_16b_postr,
    vld1r_4h_off,
    vld1r_4h_post,
    vld1r_4h_postr,
    vld1r_8h_off,
    vld1r_8h_post,
    vld1r_8h_postr,
    vld1r_2s_off,
    vld1r_2s_post,
    vld1r_2s_postr,
    vld1r_4s_off,
    vld1r_4s_post,
    vld1r_4s_postr,
    vld1r_1d_off,
    vld1r_1d_post,
    vld1r_1d_postr,
    vld1r_2d_off,
    vld1r_2d_post,
    vld1r_2d_postr,

    // V2b: CTR_EL0, DSB, MOVI.D, pairwise min/max
    mrs_ctr_el0,
    barrier_dsb,
    vmovi_d,
    vsmaxp_8b,
    vsmaxp_16b,
    vsmaxp_4h,
    vsmaxp_8h,
    vsmaxp_2s,
    vsmaxp_4s,
    vumaxp_8b,
    vumaxp_16b,
    vumaxp_4h,
    vumaxp_8h,
    vumaxp_2s,
    vumaxp_4s,
    vsminp_8b,
    vsminp_16b,
    vsminp_4h,
    vsminp_8h,
    vsminp_2s,
    vsminp_4s,
    vuminp_8b,
    vuminp_16b,
    vuminp_4h,
    vuminp_8h,
    vuminp_2s,
    vuminp_4s,

    // V2c: Kernel exception-entry/exit sysregs
    mrs_elr_el1,
    msr_elr_el1,
    mrs_spsr_el1,
    msr_spsr_el1,
    mrs_esr_el1,
    mrs_far_el1,
    msr_tpidrro_el0,

    // V2d: Compiler / OpenBLAS / Julia hot ops
    mrs_cntfrq_el0,
    wfe,
    saddp_d,
    vfmla_e_2s,
    vfmla_e_4s,
    vfmla_e_2d,
    vfmls_e_2s,
    vfmls_e_4s,
    vfmls_e_2d,
    vfmul_e_2s,
    vfmul_e_4s,
    vfmul_e_2d,
    vld2_8b_off,
    vld2_8b_post,
    vld2_8b_postr,
    vld2_16b_off,
    vld2_16b_post,
    vld2_16b_postr,
    vld2_4h_off,
    vld2_4h_post,
    vld2_4h_postr,
    vld2_8h_off,
    vld2_8h_post,
    vld2_8h_postr,
    vld2_2s_off,
    vld2_2s_post,
    vld2_2s_postr,
    vld2_4s_off,
    vld2_4s_post,
    vld2_4s_postr,
    vld2_2d_off,
    vld2_2d_post,
    vld2_2d_postr,
    vst2_8b_off,
    vst2_8b_post,
    vst2_8b_postr,
    vst2_16b_off,
    vst2_16b_post,
    vst2_16b_postr,
    vst2_4h_off,
    vst2_4h_post,
    vst2_4h_postr,
    vst2_8h_off,
    vst2_8h_post,
    vst2_8h_postr,
    vst2_2s_off,
    vst2_2s_post,
    vst2_2s_postr,
    vst2_4s_off,
    vst2_4s_post,
    vst2_4s_postr,
    vst2_2d_off,
    vst2_2d_post,
    vst2_2d_postr,

    // V2e: ARMv8.1-v8.5 ISA passthrough (LRCPC, LRCPC2, FlagM/FlagM2, SHA3 XAR, RDM, DotProd, FCMA)
    ldapr8,
    ldapr16,
    ldapr32,
    ldapr64,
    ldapur8,
    ldapur16,
    ldapur32,
    ldapur64,
    ldapursb32,
    ldapursb64,
    ldapursh32,
    ldapursh64,
    ldapursw64,
    stlur8,
    stlur16,
    stlur32,
    stlur64,
    cfinv,
    rmif,
    setf8,
    setf16,
    axflag,
    xaflag,
    xar,
    vsqrdmlah_4h,
    vsqrdmlah_8h,
    vsqrdmlah_2s,
    vsqrdmlah_4s,
    vsqrdmlsh_4h,
    vsqrdmlsh_8h,
    vsqrdmlsh_2s,
    vsqrdmlsh_4s,
    ssqrdmlah_h,
    ssqrdmlah_s,
    ssqrdmlsh_h,
    ssqrdmlsh_s,
    vsqrdmlah_e_4h,
    vsqrdmlah_e_8h,
    vsqrdmlah_e_2s,
    vsqrdmlah_e_4s,
    vsqrdmlsh_e_4h,
    vsqrdmlsh_e_8h,
    vsqrdmlsh_e_2s,
    vsqrdmlsh_e_4s,
    ssqrdmlah_e_h,
    ssqrdmlah_e_s,
    ssqrdmlsh_e_h,
    ssqrdmlsh_e_s,
    vsdot_2s,
    vsdot_4s,
    vudot_2s,
    vudot_4s,
    vsdot_e_2s,
    vsdot_e_4s,
    vudot_e_2s,
    vudot_e_4s,
    vfcadd90_2s,
    vfcadd90_4s,
    vfcadd90_2d,
    vfcadd270_2s,
    vfcadd270_4s,
    vfcadd270_2d,
    vfcmla0_2s,
    vfcmla0_4s,
    vfcmla0_2d,
    vfcmla90_2s,
    vfcmla90_4s,
    vfcmla90_2d,
    vfcmla180_2s,
    vfcmla180_4s,
    vfcmla180_2d,
    vfcmla270_2s,
    vfcmla270_4s,
    vfcmla270_2d,
    vfcmla_e0_4s,
    vfcmla_e90_4s,
    vfcmla_e180_4s,
    vfcmla_e270_4s,

    // V2f: High-impact real-world cold-op bypasses
    fccmp_s_eq,
    fccmp_s_ne,
    fccmp_s_hs,
    fccmp_s_lo,
    fccmp_s_mi,
    fccmp_s_pl,
    fccmp_s_vs,
    fccmp_s_vc,
    fccmp_s_hi,
    fccmp_s_ls,
    fccmp_s_ge,
    fccmp_s_lt,
    fccmp_s_gt,
    fccmp_s_le,
    fccmp_s_al,
    fccmp_s_nv,
    fccmp_d_eq,
    fccmp_d_ne,
    fccmp_d_hs,
    fccmp_d_lo,
    fccmp_d_mi,
    fccmp_d_pl,
    fccmp_d_vs,
    fccmp_d_vc,
    fccmp_d_hi,
    fccmp_d_ls,
    fccmp_d_ge,
    fccmp_d_lt,
    fccmp_d_gt,
    fccmp_d_le,
    fccmp_d_al,
    fccmp_d_nv,
    fcvtnu_ws,
    fcvtnu_xs,
    fcvtnu_wd,
    fcvtnu_xd,
    fcvtpu_ws,
    fcvtpu_xs,
    fcvtpu_wd,
    fcvtpu_xd,
    fcvtmu_ws,
    fcvtmu_xs,
    fcvtmu_wd,
    fcvtmu_xd,
    fcvtau_ws,
    fcvtau_xs,
    fcvtau_wd,
    fcvtau_xd,
    frinti_s,
    frinti_d,
    frintx_s,
    frintx_d,
    fcvt_sh,
    fcvt_dh,
    fcvt_hs,
    fcvt_hd,
    sscvtf_s,
    sscvtf_d,
    sucvtf_s,
    sucvtf_d,
    sfcvtzs_s,
    sfcvtzs_d,
    sfcvtzu_s,
    sfcvtzu_d,
    sfabd_s,
    sfabd_d,
    sfaddp_s,
    sfaddp_d,
    vfabd_2s,
    vfabd_4s,
    vfabd_2d,
    vfcvtnu_2s,
    vfcvtnu_4s,
    vfcvtnu_2d,
    vfcvtmu_2s,
    vfcvtmu_4s,
    vfcvtmu_2d,
    vfcvtpu_2s,
    vfcvtpu_4s,
    vfcvtpu_2d,
    vfcvtau_2s,
    vfcvtau_4s,
    vfcvtau_2d,
    vfrinti_2s,
    vfrinti_4s,
    vfrinti_2d,
    vfrintx_2s,
    vfrintx_4s,
    vfrintx_2d,
    vfcvtl_4s,
    vfcvtl2_4s,
    vfcvtl_2d,
    vfcvtl2_2d,
    vfcvtn_4h,
    vfcvtn2_8h,
    vfcvtn_2s,
    vfcvtn2_4s,
    vfmaxv_4s,
    vfminv_4s,
    vfmaxnmv_4s,
    vfminnmv_4s,
    casp32,
    casp64,
    vld1l_b_off,
    vld1l_b_pre,
    vld1l_b_post,
    vld1l_h_off,
    vld1l_h_pre,
    vld1l_h_post,
    vld1l_s_off,
    vld1l_s_pre,
    vld1l_s_post,
    vld1l_d_off,
    vld1l_d_pre,
    vld1l_d_post,
    vst1l_b_off,
    vst1l_b_pre,
    vst1l_b_post,
    vst1l_h_off,
    vst1l_h_pre,
    vst1l_h_post,
    vst1l_s_off,
    vst1l_s_pre,
    vst1l_s_post,
    vst1l_d_off,
    vst1l_d_pre,
    vst1l_d_post,
    vld3_8b_off,
    vld3_8b_post,
    vld3_8b_postr,
    vld3_16b_off,
    vld3_16b_post,
    vld3_16b_postr,
    vld3_4h_off,
    vld3_4h_post,
    vld3_4h_postr,
    vld3_8h_off,
    vld3_8h_post,
    vld3_8h_postr,
    vld3_2s_off,
    vld3_2s_post,
    vld3_2s_postr,
    vld3_4s_off,
    vld3_4s_post,
    vld3_4s_postr,
    vld3_2d_off,
    vld3_2d_post,
    vld3_2d_postr,
    vst3_8b_off,
    vst3_8b_post,
    vst3_8b_postr,
    vst3_16b_off,
    vst3_16b_post,
    vst3_16b_postr,
    vst3_4h_off,
    vst3_4h_post,
    vst3_4h_postr,
    vst3_8h_off,
    vst3_8h_post,
    vst3_8h_postr,
    vst3_2s_off,
    vst3_2s_post,
    vst3_2s_postr,
    vst3_4s_off,
    vst3_4s_post,
    vst3_4s_postr,
    vst3_2d_off,
    vst3_2d_post,
    vst3_2d_postr,
    vld4_8b_off,
    vld4_8b_post,
    vld4_8b_postr,
    vld4_16b_off,
    vld4_16b_post,
    vld4_16b_postr,
    vld4_4h_off,
    vld4_4h_post,
    vld4_4h_postr,
    vld4_8h_off,
    vld4_8h_post,
    vld4_8h_postr,
    vld4_2s_off,
    vld4_2s_post,
    vld4_2s_postr,
    vld4_4s_off,
    vld4_4s_post,
    vld4_4s_postr,
    vld4_2d_off,
    vld4_2d_post,
    vld4_2d_postr,
    vst4_8b_off,
    vst4_8b_post,
    vst4_8b_postr,
    vst4_16b_off,
    vst4_16b_post,
    vst4_16b_postr,
    vst4_4h_off,
    vst4_4h_post,
    vst4_4h_postr,
    vst4_8h_off,
    vst4_8h_post,
    vst4_8h_postr,
    vst4_2s_off,
    vst4_2s_post,
    vst4_2s_postr,
    vst4_4s_off,
    vst4_4s_post,
    vst4_4s_postr,
    vst4_2d_off,
    vst4_2d_post,
    vst4_2d_postr,

    // V2g: Geekbench 6 hot NEON/FP/DSP/Shift-Insert/System bypasses
    msr_dit,
    vfrecpe_2s,
    vfrecpe_4s,
    vfrecpe_2d,
    vfrsqrte_2s,
    vfrsqrte_4s,
    vfrsqrte_2d,
    vfrecps_2s,
    vfrecps_4s,
    vfrecps_2d,
    vfrsqrts_2s,
    vfrsqrts_4s,
    vfrsqrts_2d,
    sfrecpe_s,
    sfrecpe_d,
    sfrsqrte_s,
    sfrsqrte_d,
    sfrecps_s,
    sfrecps_d,
    sfrsqrts_s,
    sfrsqrts_d,
    sfrecpx_s,
    sfrecpx_d,
    sfmla_e_s,
    sfmla_e_d,
    sfmls_e_s,
    sfmls_e_d,
    sfmul_e_s,
    sfmul_e_d,
    vsri_8b,
    vsri_16b,
    vsri_4h,
    vsri_8h,
    vsri_2s,
    vsri_4s,
    vsri_2d,
    vsli_8b,
    vsli_16b,
    vsli_4h,
    vsli_8h,
    vsli_2s,
    vsli_4s,
    vsli_2d,
    vsrshl_8b,
    vsrshl_16b,
    vsrshl_4h,
    vsrshl_8h,
    vsrshl_2s,
    vsrshl_4s,
    vsrshl_2d,
    vurshl_8b,
    vurshl_16b,
    vurshl_4h,
    vurshl_8h,
    vurshl_2s,
    vurshl_4s,
    vurshl_2d,
    vsqshl_8b,
    vsqshl_16b,
    vsqshl_4h,
    vsqshl_8h,
    vsqshl_2s,
    vsqshl_4s,
    vsqshl_2d,
    vuqshl_8b,
    vuqshl_16b,
    vuqshl_4h,
    vuqshl_8h,
    vuqshl_2s,
    vuqshl_4s,
    vuqshl_2d,
    vsqrshl_8b,
    vsqrshl_16b,
    vsqrshl_4h,
    vsqrshl_8h,
    vsqrshl_2s,
    vsqrshl_4s,
    vsqrshl_2d,
    vuqrshl_8b,
    vuqrshl_16b,
    vuqrshl_4h,
    vuqrshl_8h,
    vuqrshl_2s,
    vuqrshl_4s,
    vuqrshl_2d,
    vsrshl_imm_8b,
    vsrshl_imm_16b,
    vsrshl_imm_4h,
    vsrshl_imm_8h,
    vsrshl_imm_2s,
    vsrshl_imm_4s,
    vsrshl_imm_2d,
    vurshl_imm_8b,
    vurshl_imm_16b,
    vurshl_imm_4h,
    vurshl_imm_8h,
    vurshl_imm_2s,
    vurshl_imm_4s,
    vurshl_imm_2d,
    vsrsra_8b,
    vsrsra_16b,
    vsrsra_4h,
    vsrsra_8h,
    vsrsra_2s,
    vsrsra_4s,
    vsrsra_2d,
    vursra_8b,
    vursra_16b,
    vursra_4h,
    vursra_8h,
    vursra_2s,
    vursra_4s,
    vursra_2d,
    vrshrn_8b,
    vrshrn_16b,
    vrshrn_4h,
    vrshrn_8h,
    vrshrn_2s,
    vrshrn_4s,
    vsqshrn_8b,
    vsqshrn_16b,
    vsqshrn_4h,
    vsqshrn_8h,
    vsqshrn_2s,
    vsqshrn_4s,
    vuqshrn_8b,
    vuqshrn_16b,
    vuqshrn_4h,
    vuqshrn_8h,
    vuqshrn_2s,
    vuqshrn_4s,
    vsqrshrn_8b,
    vsqrshrn_16b,
    vsqrshrn_4h,
    vsqrshrn_8h,
    vsqrshrn_2s,
    vsqrshrn_4s,
    vuqrshrn_8b,
    vuqrshrn_16b,
    vuqrshrn_4h,
    vuqrshrn_8h,
    vuqrshrn_2s,
    vuqrshrn_4s,
    vsqshrun_8b,
    vsqshrun_16b,
    vsqshrun_4h,
    vsqshrun_8h,
    vsqshrun_2s,
    vsqshrun_4s,
    vsqrshrun_8b,
    vsqrshrun_16b,
    vsqrshrun_4h,
    vsqrshrun_8h,
    vsqrshrun_2s,
    vsqrshrun_4s,
    vshadd_8b,
    vshadd_16b,
    vshadd_4h,
    vshadd_8h,
    vshadd_2s,
    vshadd_4s,
    vuhadd_8b,
    vuhadd_16b,
    vuhadd_4h,
    vuhadd_8h,
    vuhadd_2s,
    vuhadd_4s,
    vsrhadd_8b,
    vsrhadd_16b,
    vsrhadd_4h,
    vsrhadd_8h,
    vsrhadd_2s,
    vsrhadd_4s,
    vurhadd_8b,
    vurhadd_16b,
    vurhadd_4h,
    vurhadd_8h,
    vurhadd_2s,
    vurhadd_4s,
    vshsub_8b,
    vshsub_16b,
    vshsub_4h,
    vshsub_8h,
    vshsub_2s,
    vshsub_4s,
    vuhsub_8b,
    vuhsub_16b,
    vuhsub_4h,
    vuhsub_8h,
    vuhsub_2s,
    vuhsub_4s,
    vsabd_8b,
    vsabd_16b,
    vsabd_4h,
    vsabd_8h,
    vsabd_2s,
    vsabd_4s,
    vuabd_8b,
    vuabd_16b,
    vuabd_4h,
    vuabd_8h,
    vuabd_2s,
    vuabd_4s,
    vsaba_8b,
    vsaba_16b,
    vsaba_4h,
    vsaba_8h,
    vsaba_2s,
    vsaba_4s,
    vuaba_8b,
    vuaba_16b,
    vuaba_4h,
    vuaba_8h,
    vuaba_2s,
    vuaba_4s,
    vsabdl_8b,
    vsabdl_16b,
    vsabdl_4h,
    vsabdl_8h,
    vsabdl_2s,
    vsabdl_4s,
    vuabdl_8b,
    vuabdl_16b,
    vuabdl_4h,
    vuabdl_8h,
    vuabdl_2s,
    vuabdl_4s,
    vsabal_8b,
    vsabal_16b,
    vsabal_4h,
    vsabal_8h,
    vsabal_2s,
    vsabal_4s,
    vuabal_8b,
    vuabal_16b,
    vuabal_4h,
    vuabal_8h,
    vuabal_2s,
    vuabal_4s,
    vaddhn_8b,
    vaddhn_16b,
    vaddhn_4h,
    vaddhn_8h,
    vaddhn_2s,
    vaddhn_4s,
    vraddhn_8b,
    vraddhn_16b,
    vraddhn_4h,
    vraddhn_8h,
    vraddhn_2s,
    vraddhn_4s,
    vsubhn_8b,
    vsubhn_16b,
    vsubhn_4h,
    vsubhn_8h,
    vsubhn_2s,
    vsubhn_4s,
    vrsubhn_8b,
    vrsubhn_16b,
    vrsubhn_4h,
    vrsubhn_8h,
    vrsubhn_2s,
    vrsubhn_4s,
    vsqdmulh_4h,
    vsqdmulh_8h,
    vsqdmulh_2s,
    vsqdmulh_4s,
    vsqrdmulh_4h,
    vsqrdmulh_8h,
    vsqrdmulh_2s,
    vsqrdmulh_4s,
    vmul_e_4h,
    vmul_e_8h,
    vmul_e_2s,
    vmul_e_4s,
    vmla_e_4h,
    vmla_e_8h,
    vmla_e_2s,
    vmla_e_4s,
    vmls_e_4h,
    vmls_e_8h,
    vmls_e_2s,
    vmls_e_4s,
    vsqdmulh_e_4h,
    vsqdmulh_e_8h,
    vsqdmulh_e_2s,
    vsqdmulh_e_4s,
    vsqrdmulh_e_4h,
    vsqrdmulh_e_8h,
    vsqrdmulh_e_2s,
    vsqrdmulh_e_4s,
    vsmull_e_4h,
    vsmull_e_8h,
    vsmull_e_2s,
    vsmull_e_4s,
    vumull_e_4h,
    vumull_e_8h,
    vumull_e_2s,
    vumull_e_4s,
    vsmlal_e_4h,
    vsmlal_e_8h,
    vsmlal_e_2s,
    vsmlal_e_4s,
    vumlal_e_4h,
    vumlal_e_8h,
    vumlal_e_2s,
    vumlal_e_4s,
    vsmlsl_e_4h,
    vsmlsl_e_8h,
    vsmlsl_e_2s,
    vsmlsl_e_4s,
    vumlsl_e_4h,
    vumlsl_e_8h,
    vumlsl_e_2s,
    vumlsl_e_4s,

    // V2h: 4x cloned non-SP/hot handlers & Geekbench 6 superinstructions
    ldr64_nosp_c0,
    ldr64_nosp_c1,
    ldr64_nosp_c2,
    ldr64_nosp_c3,
    ldr32_nosp_c0,
    ldr32_nosp_c1,
    ldr32_nosp_c2,
    ldr32_nosp_c3,
    ldr8_nosp_c0,
    ldr8_nosp_c1,
    ldr8_nosp_c2,
    ldr8_nosp_c3,
    str64_nosp_c0,
    str64_nosp_c1,
    str64_nosp_c2,
    str64_nosp_c3,
    str32_nosp_c0,
    str32_nosp_c1,
    str32_nosp_c2,
    str32_nosp_c3,
    str8_nosp_c0,
    str8_nosp_c1,
    str8_nosp_c2,
    str8_nosp_c3,
    ldp64_nosp_c0,
    ldp64_nosp_c1,
    ldp64_nosp_c2,
    ldp64_nosp_c3,
    stp64_nosp_c0,
    stp64_nosp_c1,
    stp64_nosp_c2,
    stp64_nosp_c3,
    vldr128_nosp_c0,
    vldr128_nosp_c1,
    vldr128_nosp_c2,
    vldr128_nosp_c3,
    vstr128_nosp_c0,
    vstr128_nosp_c1,
    vstr128_nosp_c2,
    vstr128_nosp_c3,
    add_i64_c0,
    add_i64_c1,
    add_i64_c2,
    add_i64_c3,
    add_r64_c0,
    add_r64_c1,
    add_r64_c2,
    add_r64_c3,
    sub_i64_c0,
    sub_i64_c1,
    sub_i64_c2,
    sub_i64_c3,
    add_i32_c0,
    add_i32_c1,
    add_i32_c2,
    add_i32_c3,
    mov_reg64_c0,
    mov_reg64_c1,
    mov_reg64_c2,
    mov_reg64_c3,
    mov_reg32_c0,
    mov_reg32_c1,
    mov_reg32_c2,
    mov_reg32_c3,
    mov_imm_c0,
    mov_imm_c1,
    mov_imm_c2,
    mov_imm_c3,
    vfmla_4s_c0,
    vfmla_4s_c1,
    vfmla_4s_c2,
    vfmla_4s_c3,
    vfmul_4s_c0,
    vfmul_4s_c1,
    vfmul_4s_c2,
    vfmul_4s_c3,
    mov_imm_2,
    mov64_mov64,
    mov32_mov32,
    mov64_bl,
    mov_imm_bl,
    mov64_b,
    ldr64_ldr64_same,
    str64_str64_same,
    ldr32_ldr32_same,
    str32_str32_same,
    ldp64_ldp64_same,
    stp64_stp64_same,
    vldr128_vldr128_same,
    vstr128_vstr128_same,
    ldr64_cbz64,
    ldr64_cbnz64,
    ldr32_cbz32,
    ldr32_cbnz32,
    ldr64_add_i64,
    ldr64_add_r64,
    ldr64_mov64,
    add_i64_ldr64,
    add_i64_str64,
    add_i64_add_i64,
    add_r64_add_r64,
    add_i64_mov64,
    mov64_add_i64,
    lsr_i64_and_i64,
    ldp64_post_ret,
    aese_aesmc,
    aesd_aesimc,
    vfmla4s_vfmla4s,
    vfmul4s_vfmul4s,
    vfmul4s_vfadd4s,

    // V2i: Batch 3 — xreg/uxtw/sp clones, ALU clones, branch/CMP clones, 2-op & 3-op fusions
    ldr64_xreg_nosp_c0,
    ldr64_xreg_nosp_c1,
    ldr64_xreg_nosp_c2,
    ldr64_xreg_nosp_c3,
    str64_xreg_nosp_c0,
    str64_xreg_nosp_c1,
    str64_xreg_nosp_c2,
    str64_xreg_nosp_c3,
    ldr32_xreg_nosp_c0,
    ldr32_xreg_nosp_c1,
    ldr32_xreg_nosp_c2,
    ldr32_xreg_nosp_c3,
    str32_xreg_nosp_c0,
    str32_xreg_nosp_c1,
    str32_xreg_nosp_c2,
    str32_xreg_nosp_c3,
    ldr16_xreg_nosp_c0,
    ldr16_xreg_nosp_c1,
    ldr16_xreg_nosp_c2,
    ldr16_xreg_nosp_c3,
    str16_xreg_nosp_c0,
    str16_xreg_nosp_c1,
    str16_xreg_nosp_c2,
    str16_xreg_nosp_c3,
    ldr8_xreg_nosp_c0,
    ldr8_xreg_nosp_c1,
    ldr8_xreg_nosp_c2,
    ldr8_xreg_nosp_c3,
    str8_xreg_nosp_c0,
    str8_xreg_nosp_c1,
    str8_xreg_nosp_c2,
    str8_xreg_nosp_c3,
    ldr64_uxtw_nosp_c0,
    ldr64_uxtw_nosp_c1,
    ldr64_uxtw_nosp_c2,
    ldr64_uxtw_nosp_c3,
    ldr32_uxtw_nosp_c0,
    ldr32_uxtw_nosp_c1,
    ldr32_uxtw_nosp_c2,
    ldr32_uxtw_nosp_c3,
    str32_uxtw_nosp_c0,
    str32_uxtw_nosp_c1,
    str32_uxtw_nosp_c2,
    str32_uxtw_nosp_c3,
    ldr8_uxtw_nosp_c0,
    ldr8_uxtw_nosp_c1,
    ldr8_uxtw_nosp_c2,
    ldr8_uxtw_nosp_c3,
    ldr64_sp_c0,
    ldr64_sp_c1,
    ldr64_sp_c2,
    ldr64_sp_c3,
    str64_sp_c0,
    str64_sp_c1,
    str64_sp_c2,
    str64_sp_c3,
    ldp64_sp_c0,
    ldp64_sp_c1,
    ldp64_sp_c2,
    ldp64_sp_c3,
    stp64_sp_c0,
    stp64_sp_c1,
    stp64_sp_c2,
    stp64_sp_c3,

    sub_i32_c0,
    sub_i32_c1,
    sub_i32_c2,
    sub_i32_c3,
    add_r32_c0,
    add_r32_c1,
    add_r32_c2,
    add_r32_c3,
    sub_r32_c0,
    sub_r32_c1,
    sub_r32_c2,
    sub_r32_c3,
    sub_r64_c0,
    sub_r64_c1,
    sub_r64_c2,
    sub_r64_c3,
    and_i32_c0,
    and_i32_c1,
    and_i32_c2,
    and_i32_c3,
    and_i64_c0,
    and_i64_c1,
    and_i64_c2,
    and_i64_c3,
    and_r32_c0,
    and_r32_c1,
    and_r32_c2,
    and_r32_c3,
    and_r64_c0,
    and_r64_c1,
    and_r64_c2,
    and_r64_c3,
    orr_r32_c0,
    orr_r32_c1,
    orr_r32_c2,
    orr_r32_c3,
    orr_r64_c0,
    orr_r64_c1,
    orr_r64_c2,
    orr_r64_c3,
    eor_r32_c0,
    eor_r32_c1,
    eor_r32_c2,
    eor_r32_c3,
    eor_r64_c0,
    eor_r64_c1,
    eor_r64_c2,
    eor_r64_c3,
    add_lsl64_c0,
    add_lsl64_c1,
    add_lsl64_c2,
    add_lsl64_c3,
    add_lsl32_c0,
    add_lsl32_c1,
    add_lsl32_c2,
    add_lsl32_c3,
    lsl_i64_c0,
    lsl_i64_c1,
    lsl_i64_c2,
    lsl_i64_c3,
    lsr_i64_c0,
    lsr_i64_c1,
    lsr_i64_c2,
    lsr_i64_c3,
    lsl_i32_c0,
    lsl_i32_c1,
    lsl_i32_c2,
    lsl_i32_c3,
    lsr_i32_c0,
    lsr_i32_c1,
    lsr_i32_c2,
    lsr_i32_c3,

    cbz64_c0,
    cbz64_c1,
    cbz64_c2,
    cbz64_c3,
    cbnz64_c0,
    cbnz64_c1,
    cbnz64_c2,
    cbnz64_c3,
    cbz32_c0,
    cbz32_c1,
    cbz32_c2,
    cbz32_c3,
    cbnz32_c0,
    cbnz32_c1,
    cbnz32_c2,
    cbnz32_c3,
    b_clone_c0,
    b_clone_c1,
    b_clone_c2,
    b_clone_c3,

    f_cmpi64_eq_c0,
    f_cmpi64_eq_c1,
    f_cmpi64_eq_c2,
    f_cmpi64_eq_c3,
    f_cmpi64_ne_c0,
    f_cmpi64_ne_c1,
    f_cmpi64_ne_c2,
    f_cmpi64_ne_c3,
    f_cmpi64_hs_c0,
    f_cmpi64_hs_c1,
    f_cmpi64_hs_c2,
    f_cmpi64_hs_c3,
    f_cmpi64_lo_c0,
    f_cmpi64_lo_c1,
    f_cmpi64_lo_c2,
    f_cmpi64_lo_c3,
    f_cmpi64_hi_c0,
    f_cmpi64_hi_c1,
    f_cmpi64_hi_c2,
    f_cmpi64_hi_c3,
    f_cmpi64_ls_c0,
    f_cmpi64_ls_c1,
    f_cmpi64_ls_c2,
    f_cmpi64_ls_c3,
    f_cmpi64_ge_c0,
    f_cmpi64_ge_c1,
    f_cmpi64_ge_c2,
    f_cmpi64_ge_c3,
    f_cmpi64_lt_c0,
    f_cmpi64_lt_c1,
    f_cmpi64_lt_c2,
    f_cmpi64_lt_c3,

    f_cmpi32_eq_c0,
    f_cmpi32_eq_c1,
    f_cmpi32_eq_c2,
    f_cmpi32_eq_c3,
    f_cmpi32_ne_c0,
    f_cmpi32_ne_c1,
    f_cmpi32_ne_c2,
    f_cmpi32_ne_c3,
    f_cmpi32_hs_c0,
    f_cmpi32_hs_c1,
    f_cmpi32_hs_c2,
    f_cmpi32_hs_c3,
    f_cmpi32_lo_c0,
    f_cmpi32_lo_c1,
    f_cmpi32_lo_c2,
    f_cmpi32_lo_c3,
    f_cmpi32_hi_c0,
    f_cmpi32_hi_c1,
    f_cmpi32_hi_c2,
    f_cmpi32_hi_c3,
    f_cmpi32_ls_c0,
    f_cmpi32_ls_c1,
    f_cmpi32_ls_c2,
    f_cmpi32_ls_c3,
    f_cmpi32_ge_c0,
    f_cmpi32_ge_c1,
    f_cmpi32_ge_c2,
    f_cmpi32_ge_c3,
    f_cmpi32_lt_c0,
    f_cmpi32_lt_c1,
    f_cmpi32_lt_c2,
    f_cmpi32_lt_c3,

    f_cmpr64_eq_c0,
    f_cmpr64_eq_c1,
    f_cmpr64_eq_c2,
    f_cmpr64_eq_c3,
    f_cmpr64_ne_c0,
    f_cmpr64_ne_c1,
    f_cmpr64_ne_c2,
    f_cmpr64_ne_c3,
    f_cmpr64_hs_c0,
    f_cmpr64_hs_c1,
    f_cmpr64_hs_c2,
    f_cmpr64_hs_c3,
    f_cmpr64_lo_c0,
    f_cmpr64_lo_c1,
    f_cmpr64_lo_c2,
    f_cmpr64_lo_c3,
    f_cmpr64_hi_c0,
    f_cmpr64_hi_c1,
    f_cmpr64_hi_c2,
    f_cmpr64_hi_c3,
    f_cmpr64_ls_c0,
    f_cmpr64_ls_c1,
    f_cmpr64_ls_c2,
    f_cmpr64_ls_c3,
    f_cmpr64_ge_c0,
    f_cmpr64_ge_c1,
    f_cmpr64_ge_c2,
    f_cmpr64_ge_c3,
    f_cmpr64_lt_c0,
    f_cmpr64_lt_c1,
    f_cmpr64_lt_c2,
    f_cmpr64_lt_c3,

    f_cmpr32_eq_c0,
    f_cmpr32_eq_c1,
    f_cmpr32_eq_c2,
    f_cmpr32_eq_c3,
    f_cmpr32_ne_c0,
    f_cmpr32_ne_c1,
    f_cmpr32_ne_c2,
    f_cmpr32_ne_c3,
    f_cmpr32_hs_c0,
    f_cmpr32_hs_c1,
    f_cmpr32_hs_c2,
    f_cmpr32_hs_c3,
    f_cmpr32_lo_c0,
    f_cmpr32_lo_c1,
    f_cmpr32_lo_c2,
    f_cmpr32_lo_c3,
    f_cmpr32_hi_c0,
    f_cmpr32_hi_c1,
    f_cmpr32_hi_c2,
    f_cmpr32_hi_c3,
    f_cmpr32_ls_c0,
    f_cmpr32_ls_c1,
    f_cmpr32_ls_c2,
    f_cmpr32_ls_c3,
    f_cmpr32_ge_c0,
    f_cmpr32_ge_c1,
    f_cmpr32_ge_c2,
    f_cmpr32_ge_c3,
    f_cmpr32_lt_c0,
    f_cmpr32_lt_c1,
    f_cmpr32_lt_c2,
    f_cmpr32_lt_c3,

    b_eq_clone_c0,
    b_eq_clone_c1,
    b_eq_clone_c2,
    b_eq_clone_c3,
    b_ne_clone_c0,
    b_ne_clone_c1,
    b_ne_clone_c2,
    b_ne_clone_c3,
    b_hs_clone_c0,
    b_hs_clone_c1,
    b_hs_clone_c2,
    b_hs_clone_c3,
    b_lo_clone_c0,
    b_lo_clone_c1,
    b_lo_clone_c2,
    b_lo_clone_c3,
    b_hi_clone_c0,
    b_hi_clone_c1,
    b_hi_clone_c2,
    b_hi_clone_c3,
    b_ls_clone_c0,
    b_ls_clone_c1,
    b_ls_clone_c2,
    b_ls_clone_c3,
    b_ge_clone_c0,
    b_ge_clone_c1,
    b_ge_clone_c2,
    b_ge_clone_c3,
    b_lt_clone_c0,
    b_lt_clone_c1,
    b_lt_clone_c2,
    b_lt_clone_c3,

    add_i64_cmpr64_bne,
    add_i64_cmpr64_blo,
    add_i32_cmpr32_bne,
    add_i32_cmpr32_blo,
    add_i64_cmpi64_bne,
    add_i64_cmpi64_blo,
    add_i32_cmpi32_bne,
    add_i32_cmpi32_blo,
    ldr64_cmpi64_beq,
    ldr64_cmpi64_bne,
    ldr32_cmpi32_beq,
    ldr32_cmpi32_bne,
    ldr8_cmpi32_beq,
    ldr8_cmpi32_bne,
    adrp_add_ldr64,
    adrp_add_ldr32,

    f_cmpi64_csel_eq,
    f_cmpi64_csel_ne,
    f_cmpi64_csel_lo,
    f_cmpi64_csel_hs,
    f_cmpi64_csel_lt,
    f_cmpi64_csel_ge,
    f_cmpi32_csel_eq,
    f_cmpi32_csel_ne,
    f_cmpi32_csel_lo,
    f_cmpi32_csel_hs,
    f_cmpi32_csel_lt,
    f_cmpi32_csel_ge,
    f_cmpr64_csel_eq,
    f_cmpr64_csel_ne,
    f_cmpr64_csel_lo,
    f_cmpr64_csel_hs,
    f_cmpr64_csel_lt,
    f_cmpr64_csel_ge,
    f_cmpr32_csel_eq,
    f_cmpr32_csel_ne,
    f_cmpr32_csel_lo,
    f_cmpr32_csel_hs,
    f_cmpr32_csel_lt,
    f_cmpr32_csel_ge,
    f_addsi64_eq,
    f_addsi64_ne,
    f_addsi32_eq,
    f_addsi32_ne,
    f_andsr64_eq,
    f_andsr64_ne,
    f_andsr32_eq,
    f_andsr32_ne,
    f_fcmp_s_eq,
    f_fcmp_s_ne,
    f_fcmp_s_mi,
    f_fcmp_s_pl,
    f_fcmp_s_gt,
    f_fcmp_s_ge,
    f_fcmp_s_lt,
    f_fcmp_s_le,
    f_fcmp_d_eq,
    f_fcmp_d_ne,
    f_fcmp_d_mi,
    f_fcmp_d_pl,
    f_fcmp_d_gt,
    f_fcmp_d_ge,
    f_fcmp_d_lt,
    f_fcmp_d_le,
    ldr64_str64,
    ldr32_str32,
    ldr8_str8,
    ldr32_add_i32,
    sub_i64_cbz64,
    sub_i64_cbnz64,
    sub_i32_cbz32,
    sub_i32_cbnz32,
    vldr128_vfmla4s,
    vldr128_vfmul4s,
    vsdot4s_vsdot4s,
    stp64_stp64_sp,
    ldp64_ldp64_sp,

    // V2j: AdvSIMD LD/ST 2..4 single-element lane, scalar fixed-point FCVTZS/FCVTZU,
    //      page-bounded native memcpy/memset loops, & zero-branch unrolled NEON/Mem superinstructions
    vld2l_b,
    vld2l_h,
    vld2l_s,
    vld2l_d,
    vst2l_b,
    vst2l_h,
    vst2l_s,
    vst2l_d,
    vld3l_b,
    vld3l_h,
    vld3l_s,
    vld3l_d,
    vst3l_b,
    vst3l_h,
    vst3l_s,
    vst3l_d,
    vld4l_b,
    vld4l_h,
    vld4l_s,
    vld4l_d,
    vst4l_b,
    vst4l_h,
    vst4l_s,
    vst4l_d,
    fcvtzs_fix_ws,
    fcvtzs_fix_xs,
    fcvtzs_fix_wd,
    fcvtzs_fix_xd,
    fcvtzu_fix_ws,
    fcvtzu_fix_xs,
    fcvtzu_fix_wd,
    fcvtzu_fix_xd,
    loop_memcpy_q16,
    loop_memset_stp16,
    loop_glibc_memcpy64,
    loop_glibc_memset_zva64,
    loop_glibc_memset_q64,
    loop_glibc_strlen32,
    loop_glibc_memcmp64,
    vsdot4s_x4,
    vfmla4s_x4,
    vfmul_e_4s_x4,
    vldr128_nosp_x4,
    vushll0_ll,
    vushll0_lh,
    vushll0_hl,
    vushll0_hh,
    vumull4s_ll,
    vumull4s_lh,
    vumull4s_hl,
    vumull4s_hh,
    vumlal4s_ll,
    vumlal4s_lh,
    vumlal4s_hl,
    vumlal4s_hh,
    ldr8_nosp_x4,
    dc_cvau,

    count,
};

pub const reg_zr: u8 = 31;
pub const reg_sink: u8 = 32;
pub const reg_sp: u8 = 33;
pub const v_slot: u8 = 17;

pub const ir_flag_inpage: u8 = 1 << 0;
pub const ir_flag_wide: u8 = 1 << 1;
pub const ir_flag_sub: u8 = 1 << 2;
pub const ir_flag_imm: u8 = 1 << 3;
pub const ir_flag_fused: u8 = 1 << 5;

pub const flag_el1: u64 = 1 << 0;
pub const flag_fp_trap: u64 = 1 << 1;
pub const flag_sp_align: u64 = 1 << 2;
pub const flag_fp_special: u64 = 1 << 3;
pub const flag_smp: u64 = 1 << 4;
pub const flag_exact: u64 = 1 << 5;

pub const tlb_entries: usize = 1 << 16; // 65536 (256 MB data span)
pub const tlb_mask: usize = tlb_entries - 1;
pub const exec_entries: usize = 1 << 14; // 16384 (64 MB code span)
pub const exec_mask: usize = exec_entries - 1;
pub const page_insns: usize = 1024;
pub const max_pages: usize = 8192;
pub const page_buckets: usize = 16384;

pub const FastInsn = extern struct {
    imm: u64 = 0,
    offset: u16 = 0,
    aux: u8 = 0,
    flags: u8 = 0,
    rd: u8 = 0,
    rn: u8 = 0,
    rm: u8 = 0,
    ra: u8 = 0,
};

pub const FastTlbEntry = extern struct {
    tag: u64 = 0,
    addend: usize = 0,
};

pub const FastExecEntry = extern struct {
    tag: u64 = 0,
    insns: ?[*]FastInsn = null,
};

pub const FastRasEntry = extern struct {
    pc: u64 = 1,
    ir: ?[*]FastInsn = null,
    insns: ?[*]FastInsn = null,
    va_gen: u64 = 0,
};

pub const FastState = extern struct {
    x: [34]u64 = @splat(0),
    v: [32]u128 align(16) = @splat(0),

    pc: u64 = 0,
    nzcv: u32 = 0,
    el: u8 = 0,
    dit: u8 = 0,
    _pad_state: [2]u8 = @splat(0),

    budget: i32 = 0,
    /// What an exception takes from the budget: as much as several branches, for it takes
    /// longer, but only one in the short bursts of the JIT.
    exception_cost: i32 = 16,
    cpu_ptr: ?*aarch64_cpu.Cpu = null,
    mem_ptr: ?*memory.MachineMemory = null,

    tlb_r: ?[*]FastTlbEntry = null,
    tlb_w: ?[*]FastTlbEntry = null,
    exec_cache: ?[*]FastExecEntry = null,
    cur_va: u64 = 0,
    cur_insns: ?[*]FastInsn = null,
    tlb_gen: u64 = 1,
    flags: u64 = 0,
    ras_sp: u32 = 0,
    fpcr: u32 = 0,
    fpsr: u32 = 0,
    daif: u32 = 0,

    tpidr_el0: u64 = 0,
    tpidrro_el0: u64 = 0,
    tpidr_el1: u64 = 0,
    sp_el0: u64 = 0,
    sctlr_el1: u64 = 0,
    excl_hva: u64 = 0,
    excl_val: u64 = 0,
    excl_valid: u8 = 0,
    excl_size: u8 = 0,
    _pad0: [6]u8 = @splat(0),

    run_start: u64 = 0,
    retired: u64 = 0,
    stop_ptr: ?*const u8 = null,
    tlb_req_ptr: ?*const u64 = null,
    tlb_done: u64 = 0,
    irq_sig_ptr: ?*const u32 = null,
    icc_pmr: u64 = 0,
    exact_rem: u64 = 0,

    ras: [16]FastRasEntry = @splat(.{}),

    elr_el1: u64 = 0,
    spsr_el1: u64 = 0,
    esr_el1: u64 = 0,
    far_el1: u64 = 0,
    excl_va: u64 = 0,
    exec_gen: u64 = 1,
    /// Cpu.smp_ic_last_page.
    ic_page_ptr: ?*const u64 = null,
};

comptime {
    if (enabled) {
        std.debug.assert(@sizeOf(FastInsn) == 16);
        std.debug.assert(@offsetOf(FastInsn, "imm") == 0);
        std.debug.assert(@offsetOf(FastInsn, "offset") == 8);
        std.debug.assert(@offsetOf(FastInsn, "aux") == 10);
        std.debug.assert(@offsetOf(FastInsn, "flags") == 11);
        std.debug.assert(@offsetOf(FastInsn, "rd") == 12);
        std.debug.assert(@offsetOf(FastInsn, "rn") == 13);
        std.debug.assert(@offsetOf(FastInsn, "rm") == 14);
        std.debug.assert(@offsetOf(FastInsn, "ra") == 15);

        std.debug.assert(@offsetOf(FastState, "x") == 0);
        std.debug.assert(@offsetOf(FastState, "v") == 272);
        std.debug.assert(@offsetOf(FastState, "pc") == 784);
        std.debug.assert(@offsetOf(FastState, "nzcv") == 792);
        std.debug.assert(@offsetOf(FastState, "el") == 796);
        std.debug.assert(@offsetOf(FastState, "budget") == 800);
        std.debug.assert(@offsetOf(FastState, "cpu_ptr") == 808);
        std.debug.assert(@offsetOf(FastState, "mem_ptr") == 816);
        std.debug.assert(@offsetOf(FastState, "tlb_r") == 824);
        std.debug.assert(@offsetOf(FastState, "tlb_w") == 832);
        std.debug.assert(@offsetOf(FastState, "exec_cache") == 840);
        std.debug.assert(@offsetOf(FastState, "cur_va") == 848);
        std.debug.assert(@offsetOf(FastState, "cur_insns") == 856);
        std.debug.assert(@offsetOf(FastState, "tlb_gen") == 864);
        std.debug.assert(@offsetOf(FastState, "flags") == 872);
        std.debug.assert(@offsetOf(FastState, "ras_sp") == 880);
        std.debug.assert(@offsetOf(FastState, "fpcr") == 884);
        std.debug.assert(@offsetOf(FastState, "fpsr") == 888);
        std.debug.assert(@offsetOf(FastState, "daif") == 892);
        std.debug.assert(@offsetOf(FastState, "tpidr_el0") == 896);
        std.debug.assert(@offsetOf(FastState, "tpidrro_el0") == 904);
        std.debug.assert(@offsetOf(FastState, "tpidr_el1") == 912);
        std.debug.assert(@offsetOf(FastState, "sp_el0") == 920);
        std.debug.assert(@offsetOf(FastState, "sctlr_el1") == 928);
        std.debug.assert(@offsetOf(FastState, "excl_hva") == 936);
        std.debug.assert(@offsetOf(FastState, "excl_val") == 944);
        std.debug.assert(@offsetOf(FastState, "excl_valid") == 952);
        std.debug.assert(@offsetOf(FastState, "excl_size") == 953);
        std.debug.assert(@offsetOf(FastState, "run_start") == 960);
        std.debug.assert(@offsetOf(FastState, "retired") == 968);
        std.debug.assert(@offsetOf(FastState, "exact_rem") == 1016);
        std.debug.assert(@offsetOf(FastState, "ras") == 1024);
        std.debug.assert(@offsetOf(FastState, "elr_el1") == 1536);
        std.debug.assert(@offsetOf(FastState, "spsr_el1") == 1544);
        std.debug.assert(@offsetOf(FastState, "esr_el1") == 1552);
        std.debug.assert(@offsetOf(FastState, "far_el1") == 1560);
        std.debug.assert(@offsetOf(FastState, "excl_va") == 1568);
        std.debug.assert(@offsetOf(FastState, "exec_gen") == 1576);
        std.debug.assert(@offsetOf(FastState, "ic_page_ptr") == 1584);
        std.debug.assert(@sizeOf(FastState) == 1600);
        std.debug.assert(@sizeOf(FastTlbEntry) == 16);
        std.debug.assert(@sizeOf(FastExecEntry) == 16);
        std.debug.assert(@sizeOf(FastRasEntry) == 32);
        std.debug.assert(2 * tlb_entries * @sizeOf(FastTlbEntry) == (1 << (16 - 7)) << 12);
    }
}

const FastPageState = enum(u8) {
    free = 0,
    stale,
    decoding,
    published,
};

const FastPage = struct {
    pa_page: u64 = 0,
    page_write_epoch: u64 = 0,
    next: u16 = no_page,
    state: FastPageState = .free,
    accessed: bool = false,
    insns: [page_insns + 1]FastInsn = undefined,
    words: [page_insns]u32 = undefined,
};

const no_page: u16 = 0xffff;

/// Shared read-only pool of predecoded 4 KiB physical code pages.
/// On SMP machines one pool is shared across all cores (in `smp.Shared`),
/// avoiding N-way duplication and decoding each shared library page once.
/// Pages are immutable while published and only recycled after a quiescent
/// barrier ensures no core is executing assembly instructions.
const CoreFastSlot = struct {
    in_fast: std.atomic.Value(u32) = .init(0),
    _pad: [124]u8 = undefined,
};

pub const SharedFastPagePool = struct {
    allocator: std.mem.Allocator,
    cpu_count: u32 = 1,
    reclaim_requested: std.atomic.Value(u32) align(128) = .init(0),
    pool_epoch: std.atomic.Value(u32) = .init(1),
    lock: std.atomic.Value(u32) align(128) = .init(0),
    core_in_fast: [smp.max_cpus]CoreFastSlot align(128) = @splat(.{}),
    pages: [max_pages]?*FastPage = @splat(null),
    buckets: [page_buckets]u16 = @splat(no_page),
    allocated: u16 = 0,
    free_head: u16 = no_page,
    clock_hand: u16 = 0,

    pub fn create(allocator: std.mem.Allocator, cpu_count: u32) !*SharedFastPagePool {
        const self = try allocator.create(SharedFastPagePool);
        self.* = .{
            .allocator = allocator,
            .cpu_count = @max(1, @min(cpu_count, smp.max_cpus)),
        };
        return self;
    }

    pub fn destroy(self: *SharedFastPagePool) void {
        for (&self.pages) |*slot| {
            if (slot.*) |pg| {
                self.allocator.destroy(pg);
                slot.* = null;
            }
        }
        self.allocator.destroy(self);
    }

    inline fn acquireLock(self: *SharedFastPagePool) void {
        while (self.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    inline fn releaseLock(self: *SharedFastPagePool) void {
        self.lock.store(0, .release);
    }

    inline fn paBucket(pa_page: u64) usize {
        return @intCast(((pa_page >> 12) *% 0x9e37_79b9_7f4a_7c15) >> (64 - 14));
    }

    /// Resets the pool (caller must ensure no core is executing assembly,
    /// e.g. single-core resetCaches or snapshot restore).
    pub fn reset(self: *SharedFastPagePool) void {
        self.acquireLock();
        defer self.releaseLock();
        @memset(&self.buckets, no_page);
        self.free_head = no_page;
        var i: u16 = 0;
        while (i < self.allocated) : (i += 1) {
            if (self.pages[i]) |pg| {
                pg.state = .free;
                pg.accessed = false;
                pg.next = self.free_head;
                self.free_head = i;
            }
        }
        self.clock_hand = 0;
        _ = self.pool_epoch.fetchAdd(1, .seq_cst);
    }

    /// Unlinks any cached FastPage for `pa_page` without overwriting its
    /// memory (reclaimed safely at the next quiescent barrier).
    pub fn invalidateCodePage(self: *SharedFastPagePool, pa_page: u64) void {
        self.acquireLock();
        defer self.releaseLock();
        const bucket = paBucket(pa_page);
        var link = &self.buckets[bucket];
        while (link.* != no_page) {
            const idx = link.*;
            const pg = self.pages[idx].?;
            if (pg.pa_page == pa_page) {
                link.* = pg.next;
                pg.state = .stale;
                pg.next = no_page;
            } else {
                link = &pg.next;
            }
        }
    }

    /// Quiescent Clock (second-chance) reclamation. Caller holds `self.lock`
    /// and its own `core_in_fast` must already be 0.
    fn reclaimLocked(self: *SharedFastPagePool) void {
        if (self.cpu_count > 1) {
            self.reclaim_requested.store(1, .seq_cst);
            var waited: usize = 0;
            while (true) : (waited += 1) {
                var any_active = false;
                for (0..self.cpu_count) |c| {
                    if (self.core_in_fast[c].in_fast.load(.seq_cst) != 0) {
                        any_active = true;
                        break;
                    }
                }
                if (!any_active) break;
                if (comptime !builtin.single_threaded) {
                    if ((waited & 255) == 255) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
                } else {
                    std.atomic.spinLoopHint();
                }
            }
        }

        // First collect any already-unlinked stale pages (never touch .free or .decoding!).
        var freed: usize = 0;
        var i: u16 = 0;
        while (i < self.allocated) : (i += 1) {
            const pg = self.pages[i] orelse continue;
            if (pg.state == .stale) {
                pg.state = .free;
                pg.accessed = false;
                pg.next = self.free_head;
                self.free_head = i;
                freed += 1;
            }
        }

        // Clock sweep published pages until at least max_pages / 4 slots are free.
        const target_free: usize = max_pages / 4;
        var steps: usize = 0;
        const max_steps: usize = @as(usize, self.allocated) * 2 + 1;
        while (freed < target_free and steps < max_steps and self.allocated > 0) : (steps += 1) {
            const idx = self.clock_hand;
            self.clock_hand = @intCast((@as(usize, idx) + 1) % self.allocated);
            const pg = self.pages[idx] orelse continue;
            if (pg.state != .published) continue;
            if (pg.accessed) {
                pg.accessed = false;
                continue;
            }
            // Unlink from hash bucket and return to free list.
            const b = paBucket(pg.pa_page);
            var link = &self.buckets[b];
            while (link.* != no_page) {
                if (link.* == idx) {
                    link.* = pg.next;
                    break;
                }
                link = &self.pages[link.*].?.next;
            }
            pg.state = .free;
            pg.next = self.free_head;
            self.free_head = idx;
            freed += 1;
        }

        _ = self.pool_epoch.fetchAdd(1, .seq_cst);
        if (self.cpu_count > 1) {
            self.reclaim_requested.store(0, .seq_cst);
        }
    }

    fn getOrDecode(
        self: *SharedFastPagePool,
        pa_page: u64,
        page_ptr: [*]const u8,
        cur_write_epoch: u64,
        cw_slot_ptr: ?*u64,
        track_cpu: ?*const aarch64_cpu.Cpu,
        hit_out: ?*bool,
    ) !?*FastPage {
        const bucket = paBucket(pa_page);

        self.acquireLock();
        var link = &self.buckets[bucket];
        while (link.* != no_page) {
            const idx = link.*;
            const pg = self.pages[idx].?;
            if (pg.pa_page == pa_page) {
                if (pg.page_write_epoch == cur_write_epoch) {
                    pg.accessed = true;
                    self.releaseLock();
                    if (hit_out) |h| h.* = true;
                    return pg;
                }
                // Stale page: unlink without overwriting memory until reclaim.
                link.* = pg.next;
                pg.state = .stale;
                pg.next = no_page;
                continue;
            }
            link = &pg.next;
        }

        // Claim a free slot (reclaiming via quiescent Clock sweep if full).
        if (self.free_head == no_page and self.allocated >= max_pages) {
            self.reclaimLocked();
        }
        const slot_idx: u16 = if (self.free_head != no_page) blk: {
            const idx = self.free_head;
            self.free_head = self.pages[idx].?.next;
            break :blk idx;
        } else blk: {
            const idx = self.allocated;
            self.allocated += 1;
            break :blk idx;
        };
        const pg = self.pages[slot_idx] orelse blk: {
            const p = self.allocator.create(FastPage) catch |err| {
                self.releaseLock();
                return err;
            };
            p.* = .{};
            self.pages[slot_idx] = p;
            break :blk p;
        };
        pg.state = .decoding; // Pinned against reclaimLocked() while decoding outside the lock.
        pg.next = no_page;
        self.releaseLock();

        // Decode outside the lock so other cores keep hitting the cache in parallel.
        decodePage(pg, page_ptr);

        // On SMP, ensure decode reads complete before validating that no store
        // or IC IVAU invalidated this page while we were decoding outside the lock.
        if (cw_slot_ptr != null) smp.fenceFull();

        self.acquireLock();
        if (cw_slot_ptr) |slot| {
            const post_write_epoch = @atomicLoad(u64, slot, .seq_cst);
            const still_tracked = if (track_cpu) |c| c.isTrackedCodePage(pa_page) else true;
            if (post_write_epoch != cur_write_epoch or !still_tracked) {
                // Concurrent code write/invalidation raced with decodePage:
                // discard this potentially torn page and tell caller to retry.
                pg.state = .free;
                pg.next = self.free_head;
                self.free_head = slot_idx;
                self.releaseLock();
                return null;
            }
        }
        // Check if another core decoded and published the same page concurrently.
        var cur = self.buckets[bucket];
        while (cur != no_page) {
            const existing = self.pages[cur].?;
            if (existing.pa_page == pa_page and existing.page_write_epoch == cur_write_epoch) {
                existing.accessed = true;
                pg.state = .free;
                pg.next = self.free_head;
                self.free_head = slot_idx;
                self.releaseLock();
                if (hit_out) |h| h.* = true;
                return existing;
            }
            cur = existing.next;
        }

        pg.pa_page = pa_page;
        pg.page_write_epoch = cur_write_epoch;
        pg.state = .published;
        pg.accessed = true;
        pg.next = self.buckets[bucket];
        self.buckets[bucket] = slot_idx;
        self.releaseLock();
        if (hit_out) |h| h.* = false;
        return pg;
    }
};

pub const FastEngine = struct {
    state: FastState = .{},
    // 4 TLB banks: [0]=EL0_R, [1]=EL0_W, [2]=EL1_R, [3]=EL1_W
    tlb: [4][tlb_entries]FastTlbEntry = @splat(@splat(.{})),
    // 2 Exec cache banks: [0]=EL0, [1]=EL1
    exec_cache: [2][exec_entries]FastExecEntry = @splat(@splat(.{})),
    // Shared (SMP) or privately owned (UP) read-only decoded page pool
    pool: *SharedFastPagePool,
    owns_pool: bool = true,
    seen_pool_epoch: u32 = 1,
    seen_decoded_epoch: u64 = 0,
    seen_cache_epoch: u64 = 0,
    allocator: std.mem.Allocator = undefined,

    // Exact-mode private scratch page (lazily allocated only when exact == true)
    exact_scratch: ?*FastPage = null,

    // Hooks / error propagation for the active runChunk call
    active_hooks: ?aarch64_cpu.Cpu.StepHooks = null,
    active_err: ?anyerror = null,
    run_start_insn: u64 = 0,
    poll_count: u32 = 0,
    max_polls: u32 = 0,
    burst_budget: i32 = 16384,
    // Since the last poll: each took state.exception_cost from the budget
    exceptions: i32 = 0,

    // Optional profiling (enabled with -Dfast-stats=true; zero cost when false)
    stat_resolves: u64 = 0,
    stat_page_hits: u64 = 0,
    stat_page_decodes: u64 = 0,
    stat_polls: u64 = 0,
    stat_poll_exits: u64 = 0,
    stat_cold_total: u64 = 0,
    stat_cold_tlb: u64 = 0,
    stat_cold_slow_other: u64 = 0,
    stat_cold_words: [4096]struct { word: u32 = 0, count: u64 = 0 } = @splat(.{}),
    stat_other_words: [4096]struct { word: u32 = 0, count: u64 = 0 } = @splat(.{}),

    const enable_cold_stats = cpu_profile_options.fast_stats_enabled;

    const ColdKind = enum { tlb_fast, slow_op, slow_other };

    fn recordColdWord(table: anytype, word: u32) void {
        var slot: usize = @intCast((word *% 0x9e37_79b1) >> 20);
        for (0..32) |_| {
            if (table[slot].count == 0 or table[slot].word == word) {
                table[slot].word = word;
                table[slot].count += 1;
                return;
            }
            slot = (slot + 1) & 4095;
        }
    }

    fn recordColdStat(self: *FastEngine, word: u32, kind: ColdKind) void {
        if (comptime !enable_cold_stats) return;
        self.stat_cold_total += 1;
        switch (kind) {
            .tlb_fast => self.stat_cold_tlb += 1,
            .slow_op => recordColdWord(&self.stat_cold_words, word),
            .slow_other => {
                self.stat_cold_slow_other += 1;
                recordColdWord(&self.stat_other_words, word);
            },
        }
    }

    fn dumpTopWords(label: []const u8, table: anytype) void {
        var top: [30]struct { word: u32 = 0, count: u64 = 0 } = @splat(.{});
        for (table) |e| {
            if (e.count == 0) continue;
            var pos: usize = top.len;
            while (pos > 0 and e.count > top[pos - 1].count) : (pos -= 1) {}
            if (pos < top.len) {
                var k = top.len - 1;
                while (k > pos) : (k -= 1) top[k] = top[k - 1];
                top[pos] = .{ .word = e.word, .count = e.count };
            }
        }
        for (top) |e| {
            if (e.count == 0) break;
            std.debug.print("  {s} 0x{x:0>8} count={d}\n", .{ label, e.word, e.count });
        }
    }

    pub fn dumpColdStats(self: *const FastEngine) void {
        if (comptime !enable_cold_stats) return;
        if (self.stat_cold_total == 0 and self.stat_resolves == 0) return;
        const slow_op = self.stat_cold_total - self.stat_cold_tlb - self.stat_cold_slow_other;
        std.debug.print("FAST_STATS resolves={d} page_hits={d} decodes={d} polls={d} poll_exits={d} cold_total={d} cold_tlb_fast={d} cold_slow_op={d} cold_slow_other={d}\n", .{
            self.stat_resolves, self.stat_page_hits,  self.stat_page_decodes,
            self.stat_polls,    self.stat_poll_exits, self.stat_cold_total,
            self.stat_cold_tlb, slow_op,              self.stat_cold_slow_other,
        });
        dumpTopWords("COLD_OP", &self.stat_cold_words);
        dumpTopWords("COLD_OTHER", &self.stat_other_words);
    }

    pub fn create(allocator: std.mem.Allocator) !*FastEngine {
        return createWithPool(allocator, null);
    }

    pub fn createWithPool(allocator: std.mem.Allocator, shared_pool: ?*SharedFastPagePool) !*FastEngine {
        const pool = shared_pool orelse try SharedFastPagePool.create(allocator, 1);
        errdefer if (shared_pool == null) pool.destroy();
        const self = try allocator.create(FastEngine);
        self.* = .{
            .allocator = allocator,
            .pool = pool,
            .owns_pool = shared_pool == null,
            .seen_pool_epoch = pool.pool_epoch.load(.acquire),
        };
        if (comptime enabled) {
            std.debug.assert(tinyarm_fast_offsets[@backingInt(FastOp.count)] == 0xdead);
        }
        return self;
    }

    pub fn attachSharedPool(self: *FastEngine, shared_pool: *SharedFastPagePool) void {
        if (self.pool == shared_pool) return;
        if (self.owns_pool) self.pool.destroy();
        self.pool = shared_pool;
        self.owns_pool = false;
        self.seen_pool_epoch = shared_pool.pool_epoch.load(.acquire);
        self.bumpExecGen();
    }

    pub fn detachSharedPool(self: *FastEngine) void {
        if (self.owns_pool) return;
        const owned = SharedFastPagePool.create(self.allocator, 1) catch @panic("failed to allocate FastEngine private page pool");
        self.pool = owned;
        self.owns_pool = true;
        self.seen_pool_epoch = owned.pool_epoch.load(.acquire);
        self.bumpExecGen();
    }

    pub fn destroy(self: *FastEngine) void {
        self.dumpColdStats();
        if (self.exact_scratch) |sc| {
            self.allocator.destroy(sc);
            self.exact_scratch = null;
        }
        if (self.owns_pool) {
            self.pool.destroy();
        }
        self.allocator.destroy(self);
    }

    pub fn resetCaches(self: *FastEngine) void {
        for (&self.tlb) |*bank| @memset(bank, .{});
        for (&self.exec_cache) |*bank| @memset(bank, .{});
        if (self.owns_pool) self.pool.reset();
        self.seen_pool_epoch = self.pool.pool_epoch.load(.acquire);
        self.state.tlb_gen = 1;
        self.state.exec_gen = 1;
        self.clearRas();
    }

    pub fn flushTlb(self: *FastEngine) void {
        self.bumpTlbGen();
    }

    pub fn flushTlbUserPage(self: *FastEngine, va: u64) void {
        const tlb_idx: usize = @intCast((va >> 12) & tlb_mask);
        for (&self.tlb) |*bank| bank[tlb_idx].tag = 0;
        const ec_idx: usize = @intCast((va >> 12) & exec_mask);
        self.exec_cache[0][ec_idx].tag = 0;
        self.exec_cache[1][ec_idx].tag = 0;
        self.clearRas();
    }

    pub fn invalidateCodePage(self: *FastEngine, pa_page: u64) void {
        self.pool.invalidateCodePage(pa_page);
        self.bumpExecGen();
    }

    pub fn invalidateAllCode(self: *FastEngine) void {
        if (self.owns_pool) self.pool.reset();
        self.bumpExecGen();
    }

    /// Invalidates ONLY this core's exec_cache + RAS (never flushes data TLBs!).
    pub inline fn bumpExecGen(self: *FastEngine) void {
        self.state.exec_gen += 1;
        if (self.state.exec_gen >= 4096) {
            for (&self.exec_cache) |*bank| @memset(bank, .{});
            self.state.exec_gen = 1;
        }
        self.clearRas();
    }

    /// Invalidates data TLBs AND exec_cache + RAS (for real TLB flushes).
    inline fn bumpTlbGen(self: *FastEngine) void {
        self.state.tlb_gen += 1;
        if (self.state.tlb_gen >= 4096) {
            for (&self.tlb) |*bank| @memset(bank, .{});
            self.state.tlb_gen = 1;
        }
        self.bumpExecGen();
    }

    inline fn leaveAssembly(self: *FastEngine, cpu: *const aarch64_cpu.Cpu) void {
        if (self.pool.cpu_count > 1) {
            self.pool.core_in_fast[cpu.cpu_index].in_fast.store(0, .release);
        }
    }

    /// Pins this core in assembly execution so `SharedFastPagePool` cannot
    /// recycle any published `FastPage` until `leaveAssembly` is called.
    /// Returns true if a quiescent reclaim occurred since `seen_pool_epoch`.
    inline fn enterAssembly(self: *FastEngine, cpu: *const aarch64_cpu.Cpu) bool {
        if (self.pool.cpu_count > 1) {
            const idx = cpu.cpu_index;
            while (true) {
                while (self.pool.reclaim_requested.load(.acquire) != 0) {
                    std.atomic.spinLoopHint();
                }
                self.pool.core_in_fast[idx].in_fast.store(1, .seq_cst);
                if (self.pool.reclaim_requested.load(.seq_cst) == 0) break;
                self.pool.core_in_fast[idx].in_fast.store(0, .release);
            }
        }
        const pe = self.pool.pool_epoch.load(.acquire);
        if (pe != self.seen_pool_epoch) {
            self.bumpExecGen();
            self.seen_pool_epoch = pe;
            return true;
        }
        return false;
    }

    inline fn clearRas(self: *FastEngine) void {
        self.state.ras_sp = 0;
        for (&self.state.ras) |*e| e.pc = 1;
    }

    /// Runs the native ARM64 assembly engine for up to `max_steps` (or until an
    /// interrupt, WFI, power_down, or device hook needs attention).
    /// Returns the number of retired instructions (exact when `exact`).
    pub fn run(
        self: *FastEngine,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        max_steps: u64,
        exact: bool,
        hooks: ?aarch64_cpu.Cpu.StepHooks,
    ) !u64 {
        if (comptime !enabled) return 0;

        self.run_start_insn = cpu.insn_counter;
        self.syncFromCpu(cpu, mem, exact, max_steps, hooks);
        self.active_err = null;
        self.active_hooks = hooks;
        self.poll_count = 0;
        self.exceptions = 0;
        self.burst_budget = 16384;
        self.state.exception_cost = 16;
        // Normal mode: poll every ~2048 backedges/cross-page jumps.
        // Exit back to runForWithHooks after a few polls (or immediately on IRQ/WFI/stop).
        // When AOT blocks are active in hybrid mode, yield slightly sooner so execution
        // re-enters AOT regions promptly once leaving unprofiled/JIT/SIMD code.
        const hybrid_aot = (cpu.aot_enabled and @import("aot_blocks").regions.len > 0) or aarch64_cpu.aot_profile_enabled;
        self.max_polls = if (hybrid_aot) 8 else if (hooks != null) 32 else 256;

        tinyarm_fast_run(&self.state);
        self.leaveAssembly(cpu);
        self.syncToCpu(cpu);
        cpu.insn_counter = self.run_start_insn +% self.state.retired;

        if (self.active_err) |err| return err;
        return self.state.retired;
    }

    /// Short Tier-1 burst for `Arm64Jit` cold/startup code: runs at full
    /// non-exact FastEngine speed for `branch_budget` taken branches/backedges
    /// (1 poll), then returns cleanly so Tier-2 JIT can sample PC hotness.
    pub fn runBurst(
        self: *FastEngine,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        branch_budget: i32,
    ) !u64 {
        if (comptime !enabled) return 0;

        self.run_start_insn = cpu.insn_counter;
        self.syncFromCpu(cpu, mem, false, 65536, null);
        self.burst_budget = branch_budget;
        self.state.budget = branch_budget;
        self.state.exception_cost = 1;
        self.active_err = null;
        self.active_hooks = null;
        self.poll_count = 0;
        self.exceptions = 0;
        self.max_polls = 1;

        tinyarm_fast_run(&self.state);
        self.leaveAssembly(cpu);
        self.syncToCpu(cpu);
        cpu.insn_counter = self.run_start_insn +% self.state.retired;

        if (self.active_err) |err| return err;
        return self.state.retired;
    }

    fn syncFromCpu(
        self: *FastEngine,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        exact: bool,
        max_steps: u64,
        hooks: ?aarch64_cpu.Cpu.StepHooks,
    ) void {
        _ = hooks;
        const s = &self.state;
        // Sync epochs if Cpu invalidated caches while outside fast engine.
        if (cpu.cache_epoch != self.seen_cache_epoch) {
            self.bumpTlbGen();
            self.seen_cache_epoch = cpu.cache_epoch;
        }
        if (cpu.decoded_epoch != self.seen_decoded_epoch) {
            self.bumpExecGen();
            self.seen_decoded_epoch = cpu.decoded_epoch;
        }

        @memcpy(s.x[0..31], &cpu.regs);
        s.x[reg_zr] = 0;
        s.x[reg_sp] = if (cpu.current_el == 0) cpu.sp_el0 else cpu.sp;
        @memcpy(&s.v, &cpu.vregs);

        s.pc = cpu.pc;
        s.nzcv = cpu.nzcv;
        s.el = cpu.current_el;
        s.dit = @intFromBool(cpu.dit);
        s.cpu_ptr = cpu;
        s.ic_page_ptr = &cpu.smp_ic_last_page;
        s.mem_ptr = mem;

        const el_idx: usize = if (cpu.current_el != 0) 1 else 0;
        s.tlb_r = &self.tlb[el_idx * 2];
        s.tlb_w = &self.tlb[el_idx * 2 + 1];
        s.exec_cache = &self.exec_cache[el_idx];

        s.tpidr_el0 = cpu.tpidr_el0;
        s.tpidrro_el0 = cpu.tpidrro_el0;
        s.tpidr_el1 = cpu.tpidr_el1;
        s.sp_el0 = cpu.sp_el0;
        s.sctlr_el1 = cpu.sctlr_el1;
        s.elr_el1 = cpu.elr_el1;
        s.spsr_el1 = cpu.spsr_el1;
        s.esr_el1 = cpu.esr_el1;
        s.far_el1 = cpu.far_el1;
        s.fpcr = @truncate(cpu.fpcr);
        s.fpsr = @truncate(cpu.fpsr);
        s.daif = @truncate(cpu.daif);
        s.icc_pmr = cpu.icc_pmr_el1;
        if (cpu.smpShared()) |shared| {
            s.tlb_req_ptr = &shared.decoded_epoch.raw;
            s.tlb_done = cpu.decoded_epoch;
            s.irq_sig_ptr = &shared.gic.signal[cpu.cpu_index].val.raw;
        } else {
            s.tlb_req_ptr = null;
            s.tlb_done = cpu.decoded_epoch;
            s.irq_sig_ptr = null;
        }

        // Exclusive monitor: mirror full state from Cpu.
        syncExclFromCpu(s, cpu, mem);

        s.flags = computeFlags(cpu, exact);
        s.budget = if (exact) 1 else 16384;
        s.retired = 0;
        s.exact_rem = max_steps;
    }

    fn syncExclFromCpu(s: *FastState, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) void {
        if (cpu.exclusive_valid) {
            s.excl_valid = 1;
            s.excl_va = cpu.exclusive_addr;
            s.excl_size = cpu.exclusive_size;
            s.excl_val = cpu.exclusive_value;
            if (cpu.translateAddress(mem, cpu.exclusive_addr, .read)) |pa| {
                if (mem.physicalPagePtr(pa)) |ptr| {
                    s.excl_hva = @intFromPtr(ptr) + (pa & 0xfff);
                } else s.excl_hva = 0;
            } else |_| {
                s.excl_hva = 0;
            }
        } else {
            s.excl_valid = 0;
            s.excl_hva = 0;
            s.excl_va = 0;
        }
    }

    fn syncToCpu(self: *FastEngine, cpu: *aarch64_cpu.Cpu) void {
        const s = &self.state;
        @memcpy(&cpu.regs, s.x[0..31]);
        if (cpu.current_el == 0) {
            cpu.sp_el0 = s.x[reg_sp];
        } else {
            cpu.sp = s.x[reg_sp];
            cpu.sp_el0 = s.sp_el0;
        }
        @memcpy(&cpu.vregs, &s.v);
        cpu.pc = s.pc;
        cpu.nzcv = s.nzcv;
        cpu.dit = s.dit != 0;
        cpu.daif = s.daif;
        cpu.tpidr_el0 = s.tpidr_el0;
        cpu.tpidrro_el0 = s.tpidrro_el0;
        cpu.tpidr_el1 = s.tpidr_el1;
        cpu.elr_el1 = s.elr_el1;
        cpu.spsr_el1 = s.spsr_el1;
        if (s.excl_valid != 0) {
            cpu.exclusive_valid = true;
            cpu.exclusive_addr = s.excl_va;
            cpu.exclusive_size = s.excl_size;
            cpu.exclusive_value = s.excl_val;
        } else {
            cpu.exclusive_valid = false;
        }
    }

    fn refreshAfterSlow(self: *FastEngine, cpu: *aarch64_cpu.Cpu, exact: bool) void {
        const s = &self.state;
        if (cpu.cache_epoch != self.seen_cache_epoch) {
            self.bumpTlbGen();
            self.seen_cache_epoch = cpu.cache_epoch;
        }
        if (cpu.decoded_epoch != self.seen_decoded_epoch) {
            self.bumpExecGen();
            self.seen_decoded_epoch = cpu.decoded_epoch;
        }
        const prev_el = s.el;
        @memcpy(s.x[0..31], &cpu.regs);
        s.x[reg_zr] = 0;
        s.x[reg_sp] = if (cpu.current_el == 0) cpu.sp_el0 else cpu.sp;
        @memcpy(&s.v, &cpu.vregs);
        s.pc = cpu.pc;
        s.nzcv = cpu.nzcv;
        s.el = cpu.current_el;
        s.dit = @intFromBool(cpu.dit);
        if (prev_el != s.el) self.clearRas();

        const el_idx: usize = if (cpu.current_el != 0) 1 else 0;
        s.tlb_r = &self.tlb[el_idx * 2];
        s.tlb_w = &self.tlb[el_idx * 2 + 1];
        s.exec_cache = &self.exec_cache[el_idx];

        s.tpidr_el0 = cpu.tpidr_el0;
        s.tpidrro_el0 = cpu.tpidrro_el0;
        s.tpidr_el1 = cpu.tpidr_el1;
        s.sp_el0 = cpu.sp_el0;
        s.sctlr_el1 = cpu.sctlr_el1;
        s.elr_el1 = cpu.elr_el1;
        s.spsr_el1 = cpu.spsr_el1;
        s.esr_el1 = cpu.esr_el1;
        s.far_el1 = cpu.far_el1;
        s.fpcr = @truncate(cpu.fpcr);
        s.fpsr = @truncate(cpu.fpsr);
        s.daif = @truncate(cpu.daif);
        s.icc_pmr = cpu.icc_pmr_el1;
        s.tlb_done = cpu.decoded_epoch;
        syncExclFromCpu(s, cpu, s.mem_ptr.?);
        s.flags = computeFlags(cpu, exact);
    }

    fn computeFlags(cpu: *const aarch64_cpu.Cpu, exact: bool) u64 {
        var f: u64 = 0;
        if (cpu.current_el != 0) f |= flag_el1;
        if (cpu.current_el == 0 and ((cpu.cpacr_el1 >> 20) & 3) != 3) f |= flag_fp_trap;
        const sa_bit: u64 = if (cpu.current_el == 0) (1 << 4) else (1 << 3);
        if ((cpu.sctlr_el1 & sa_bit) != 0) f |= flag_sp_align;
        // Hardware FPCR mirrors AHP/DN/FZ/RMode (0x07c0_0000) natively on Apple Silicon!
        // Only bail to slow Zig FP if non-mirrored FPCR trap/control bits are set.
        if ((cpu.fpcr & 0x0000_9f00) != 0) f |= flag_fp_special;
        if (cpu.smp != null) f |= flag_smp;
        if (exact) f |= flag_exact;
        return f;
    }

    fn findOrDecodePage(self: *FastEngine, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) !?*FastPage {
        const va_page = pc & ~@as(u64, 0xfff);
        const paddr = cpu.translateAddress(mem, pc, .execute) catch |err| {
            cpu.debug_fault_addr = pc;
            cpu.debug_fault_access = .execute;
            return err;
        };
        const pa_page = paddr & ~@as(u64, 0xfff);
        const page_ptr = mem.physicalPagePtr(pa_page) orelse {
            cpu.debug_fault_addr = pc;
            cpu.debug_fault_access = .execute;
            return error.UnmappedAddress;
        };

        // Drop any cached write TLB entry for this VA in case it was previously written.
        // Entries of other addresses for this page stay: what the guest writes there it
        // must tell with an IC, as on hardware (Cpu.invalidateDecodedAt).
        const slot_idx: usize = @intCast((va_page >> 12) & tlb_mask);
        self.tlb[1][slot_idx].tag = 0;
        self.tlb[3][slot_idx].tag = 0;

        const is_smp = cpu.smpShared() != null;
        const cw_slot: usize = @intCast((pa_page >> 12) & (cpu.code_write_epoch.len - 1));
        const cw_ptr: *u64 = &cpu.code_write_epoch[cw_slot];

        // Another core that changes the page all the time must not keep this one here:
        // after some tries it looks at its requests (fastResolve). Not after each: the
        // other's DSB waits for this core, and so leaves the page alone meanwhile.
        for (0..8) |_| {
            // Track code page BEFORE reading code_write_epoch and decoding so
            // any concurrent store / IC IVAU either happens before decode or
            // clears the tracking bit and bumps code_write_epoch.
            const tracked = cpu.trackDecodedCodePage(pa_page);
            const cur_write_epoch = if (is_smp)
                @atomicLoad(u64, cw_ptr, .seq_cst)
            else
                cw_ptr.*;

            var was_hit = false;
            const pg = try self.pool.getOrDecode(
                pa_page,
                page_ptr,
                cur_write_epoch,
                if (is_smp) cw_ptr else null,
                if (is_smp and tracked) cpu else null,
                if (comptime enable_cold_stats) &was_hit else null,
            ) orelse continue;
            if (comptime enable_cold_stats) {
                if (was_hit) self.stat_page_hits += 1 else self.stat_page_decodes += 1;
            }
            return pg;
        }
        return null;
    }

    fn fillTlbForAccess(self: *FastEngine, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, va: u64, is_write: bool) void {
        // Don't cache if SCTLR_EL1.A (strict alignment check) is enabled.
        if ((cpu.sctlr_el1 & (1 << 1)) != 0) return;
        const access: memory.Access = if (is_write) .write else .read;
        const paddr = cpu.translateAddress(mem, va, access) catch return;
        const pa_page = paddr & ~@as(u64, 0xfff);
        const page_ptr = mem.physicalPagePtr(pa_page) orelse return;
        // Write-protect code pages in TLB_W so self-modifying stores always go through slow path!
        if (is_write and cpu.isTrackedCodePage(pa_page)) return;

        const va_page = va & ~@as(u64, 0xfff);
        const el_idx: usize = if (cpu.current_el != 0) 1 else 0;
        const bank_idx = el_idx * 2 + @as(usize, @intFromBool(is_write));
        const slot: usize = @intCast((va_page >> 12) & tlb_mask);
        self.tlb[bank_idx][slot] = .{
            .tag = va_page | self.state.tlb_gen,
            .addend = @intFromPtr(page_ptr) -% @as(usize, @truncate(va_page)),
        };
    }

    fn applyExactPatch(self: *FastEngine, pg: *const FastPage, start_idx: usize) ?[*]FastInsn {
        const s = &self.state;
        if (s.retired >= s.exact_rem) return null;
        const rem = s.exact_rem - s.retired;
        if (rem <= 2) {
            // Execute single remaining instruction directly via Zig to avoid fused-pair/triple overshoot.
            const cpu = s.cpu_ptr.?;
            const mem = s.mem_ptr.?;
            self.leaveAssembly(cpu);
            self.syncToCpu(cpu);
            cpu.stepInstructionHot(mem) catch |err| {
                self.active_err = err;
                return null;
            };
            s.retired += 1;
            self.refreshAfterSlow(cpu, true);
            return null;
        }
        const scratch = self.exact_scratch orelse blk: {
            const p = self.allocator.create(FastPage) catch |err| {
                self.active_err = err;
                return null;
            };
            self.exact_scratch = p;
            break :blk p;
        };
        var stop_idx = start_idx + @min(rem, page_insns - start_idx);
        // Never stop in the middle of a fused pair or triple!
        while (stop_idx > start_idx and stop_idx <= page_insns and (pg.insns[stop_idx - 1].flags & ir_flag_fused) != 0) {
            stop_idx -= 1;
        }
        if (stop_idx == start_idx) {
            // Starting at a fused pair/triple with rem >= 3: let it execute at least 1 op (guaranteed <= rem)
            const cpu = s.cpu_ptr.?;
            const mem = s.mem_ptr.?;
            self.leaveAssembly(cpu);
            self.syncToCpu(cpu);
            cpu.stepInstructionHot(mem) catch |err| {
                self.active_err = err;
                return null;
            };
            s.retired += 1;
            self.refreshAfterSlow(cpu, true);
            return null;
        }
        // Copy only the active page into private scratch and fix in-page branch pointers.
        scratch.insns = pg.insns;
        scratch.words = pg.words;
        const src_base = @intFromPtr(&pg.insns[0]);
        const dst_base = @intFromPtr(&scratch.insns[0]);
        for (scratch.insns[0..page_insns]) |*ir| {
            if ((ir.flags & ir_flag_inpage) != 0) {
                ir.imm = (ir.imm -% src_base) +% dst_base;
            }
        }
        if (stop_idx < page_insns) {
            scratch.insns[stop_idx].offset = opOffset(.budget_stop);
        }
        s.cur_insns = &scratch.insns;
        return @ptrCast(&scratch.insns[start_idx]);
    }
};

// ============================================================================
// Extern Assembly Bridge
// ============================================================================

extern fn tinyarm_fast_run(state: *FastState) void;
extern const tinyarm_fast_offsets: [std.enums.values(FastOp).len + 1]u16;

inline fn opOffset(op: FastOp) u16 {
    if (comptime !enabled) return 0;
    return tinyarm_fast_offsets[@backingInt(op)];
}

comptime {
    if (enabled and aot_options.shard < 0) {
        @export(&fastResolve, .{ .name = "tinyarm_fast_resolve" });
        @export(&fastCold, .{ .name = "tinyarm_fast_cold" });
        @export(&fastPoll, .{ .name = "tinyarm_fast_poll" });
        @export(&fastCntvct, .{ .name = "tinyarm_fast_cntvct" });
        @export(&fastTlbRefill, .{ .name = "tinyarm_fast_tlb_refill" });
    }
}

fn fastTlbRefill(state: *FastState, va: u64, is_write: u32) callconv(.c) u32 {
    const engine: *FastEngine = @fieldParentPtr("state", state);
    const cpu = state.cpu_ptr.?;
    const mem = state.mem_ptr.?;
    if ((cpu.sctlr_el1 & (1 << 1)) != 0) return 1;
    const va_page = va & ~@as(u64, 0xfff);
    const el_idx: usize = if (state.el != 0) 1 else 0;
    const bank_idx = el_idx * 2 + @as(usize, @intCast(is_write & 1));
    const slot: usize = @intCast((va_page >> 12) & tlb_mask);
    const want_tag = va_page | state.tlb_gen;
    // If page 0 is already valid in SoftTLB, this miss must be a page-straddle -> Lcold (execCrossPageMemFast)!
    if (engine.tlb[bank_idx][slot].tag == want_tag) return 1;
    const paddr = cpu.translateAddress(mem, va, if (is_write != 0) .write else .read) catch return 1;
    const pa_page = paddr & ~@as(u64, 0xfff);
    const page_ptr = mem.physicalPagePtr(pa_page) orelse return 1;
    if (is_write != 0 and cpu.isTrackedCodePage(pa_page)) return 1;
    engine.tlb[bank_idx][slot] = .{
        .tag = want_tag,
        .addend = @intFromPtr(page_ptr) -% @as(usize, @truncate(va_page)),
    };
    engine.recordColdStat(0, .tlb_fast);
    if (engine.pool.reclaim_requested.load(.acquire) != 0) return 1;
    return 0;
}

fn fastCntvct(state: *FastState) callconv(.c) u64 {
    const engine: *FastEngine = @fieldParentPtr("state", state);
    const cpu = state.cpu_ptr.?;
    cpu.insn_counter = engine.run_start_insn +% state.retired;
    return cpu.genericTimerCounter();
}

fn fastResolve(state: *FastState) callconv(.c) ?[*]FastInsn {
    const engine: *FastEngine = @fieldParentPtr("state", state);
    const cpu = state.cpu_ptr.?;
    const mem = state.mem_ptr.?;
    const exact = (state.flags & flag_exact) != 0;

    engine.leaveAssembly(cpu);

    // Goes round when the fetch takes an exception, and when another core changed
    // the code or the pages meanwhile.
    while (true) {
        if (exact and state.retired >= state.exact_rem) return null;
        if (cpu.power_down or cpu.wfi_wait or cpu.irq_window) return null;
        if ((state.flags & (flag_fp_trap | flag_fp_special)) != 0) return null;
        if (comptime FastEngine.enable_cold_stats) engine.stat_resolves += 1;

        if (!exact) {
            // Every exception comes through here, and a guest can take nothing else
            // for ever, as one does whose vectors cannot be fetched. So they count, as
            // the branches do.
            state.budget -= state.exception_cost;
            engine.exceptions += 1;
            // Quick async/budget check on resolve
            if (state.budget <= 0 or engine.pool.reclaim_requested.load(.acquire) != 0) {
                if (fastPoll(state) == 0) return null;
            }
        }

        const pc = state.pc;
        if ((pc & 3) != 0) {
            cpu.debug_fault_addr = pc;
            cpu.debug_fault_access = .execute;
            if (takeFetchException(engine, cpu, mem, error.PcAlignmentFault)) continue;
            return null;
        }

        const va_page = pc & ~@as(u64, 0xfff);
        if (cpu.smpShared()) |shared| {
            if (shared.decoded_epoch.load(.seq_cst) != cpu.decoded_epoch) {
                cpu.smpSyncDecodedEpoch();
            }
        }
        const pe_before = engine.pool.pool_epoch.load(.acquire);
        const pg = engine.findOrDecodePage(cpu, mem, pc) catch |err| {
            if (takeFetchException(engine, cpu, mem, err)) continue;
            return null;
        } orelse continue;

        if (engine.enterAssembly(cpu) or engine.pool.pool_epoch.load(.acquire) != pe_before) {
            engine.leaveAssembly(cpu);
            continue;
        }
        if (cpu.smpShared()) |shared| {
            if (shared.decoded_epoch.load(.seq_cst) != cpu.decoded_epoch) {
                engine.leaveAssembly(cpu);
                continue;
            }
        }

        // Populate exec_cache for this EL (tagged with exec_gen, decoupled from tlb_gen)
        const el_idx: usize = if (cpu.current_el != 0) 1 else 0;
        const ec_slot: usize = @intCast((va_page >> 12) & exec_mask);
        engine.exec_cache[el_idx][ec_slot] = .{
            .tag = va_page | state.exec_gen,
            .insns = &pg.insns,
        };

        state.cur_va = va_page;
        state.cur_insns = &pg.insns;
        const insn_idx: usize = @intCast((pc & 0xfff) >> 2);
        if (exact) return engine.applyExactPatch(pg, insn_idx);
        return @ptrCast(&pg.insns[insn_idx]);
    }
}

/// False: the guest cannot take it, and the machine ends with `err`.
fn takeFetchException(engine: *FastEngine, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, err: anyerror) bool {
    const state = &engine.state;
    engine.syncToCpu(cpu);
    if (!cpu.tryTakeSyncException(mem, state.pc, err)) {
        engine.active_err = err;
        return false;
    }
    state.retired += 1;
    engine.refreshAfterSlow(cpu, (state.flags & flag_exact) != 0);
    return true;
}

fn fastCold(state: *FastState, ir: *FastInsn) callconv(.c) ?[*]FastInsn {
    @setEvalBranchQuota(10000);
    const engine: *FastEngine = @fieldParentPtr("state", state);
    const cpu = state.cpu_ptr.?;
    const mem = state.mem_ptr.?;
    const exact = (state.flags & flag_exact) != 0;

    // On SMP, never execute a potentially stale decoded IR word if another core
    // invalidated code since we last synced decoded_epoch: re-resolve the page
    // first so we execute the fresh instruction from RAM!
    if (cpu.smpShared()) |shared| {
        if (shared.decoded_epoch.load(.acquire) != cpu.decoded_epoch) {
            return fastResolve(state);
        }
    }

    const base_insns: *const [page_insns + 1]FastInsn = @ptrCast(state.cur_insns.?);
    const pg: *const FastPage = @fieldParentPtr("insns", base_insns);
    const idx = (@intFromPtr(ir) - @intFromPtr(state.cur_insns.?)) >> 4;
    const insn = pg.words[idx];

    // ZERO-COPY FAST PATHS (stay pinned in assembly: zero atomic stores unless reclaim_requested!):
    if (!exact and ir.offset != opOffset(.cold)) {
        // 1. IC IVAU. On SMP: unconditionally invalidate the first IC IVAU to each
        //    4 KiB page since the last DSB; deduplicate subsequent cache lines
        //    in the same 4 KiB page (`pa_page == cpu.smp_ic_last_page`).
        //    On one core: invalidate a page with decoded code. The assembly
        //    does the next cache lines of the page.
        //    Must unpin (`leaveAssembly`) before calling `invalidateDecodedAt`, which
        //    acquires `pool.lock` (avoids AB-BA deadlock with `reclaimLocked`).
        if ((insn & 0xffff_ffe0) == 0xd50b_7520) {
            if (state.el != 0 or (state.sctlr_el1 & (1 << 26)) != 0) {
                const rt: u5 = @intCast(insn & 31);
                const va = state.x[rt];
                if (cpu.translateAddress(mem, va, .read)) |paddr| {
                    const prev_dec = cpu.decoded_epoch;
                    const pa_page = paddr & ~@as(u64, 0xfff);
                    const is_smp = cpu.smpShared() != null;
                    if (if (is_smp) pa_page != cpu.smp_ic_last_page else cpu.mayHaveDecodedCode(pa_page)) {
                        engine.leaveAssembly(cpu);
                        cpu.invalidateDecodedAt(mem, paddr);
                        state.retired += 1;
                        state.pc = state.pc +% 4;
                        if (cpu.decoded_epoch != engine.seen_decoded_epoch) {
                            engine.bumpExecGen();
                            engine.seen_decoded_epoch = cpu.decoded_epoch;
                            state.tlb_done = cpu.decoded_epoch;
                        }
                        return fastResolve(state);
                    }
                    if (!is_smp) cpu.invalidateDecodedAt(mem, paddr);
                    state.retired += 1;
                    const next_pc = state.pc +% 4;
                    state.pc = next_pc;
                    if (cpu.decoded_epoch == prev_dec and (next_pc & ~@as(u64, 0xfff)) == state.cur_va and engine.pool.reclaim_requested.load(.acquire) == 0) {
                        return state.cur_insns.? + ((next_pc & 0xfff) >> 2);
                    }
                    return fastResolve(state);
                } else |_| {}
            }
        }
        // 2. RAM Load/Store TLB miss: fill SoftTLB directly and retry the SAME assembly handler!
        if ((cpu.sctlr_el1 & (1 << 1)) == 0) {
            if (classifyMemMissFast(insn, state)) |hint| {
                const va = hint.addr;
                const page_ok = (va & 0xfff) + hint.bytes <= 4096;
                const align_ok = (!hint.need_align or (va & (hint.bytes - 1)) == 0) and
                    (!hint.need_align16 or (va & 15) + hint.bytes <= 16);
                if (page_ok and align_ok) {
                    const saved_el = cpu.current_el;
                    if (hint.is_unpriv) cpu.current_el = 0;
                    const tr = cpu.translateAddress(mem, va, if (hint.is_write) .write else .read);
                    cpu.current_el = saved_el;
                    if (tr) |paddr| {
                        const pa_page = paddr & ~@as(u64, 0xfff);
                        if (mem.physicalPagePtr(pa_page)) |page_ptr| {
                            if (!(hint.is_write and cpu.isTrackedCodePage(pa_page))) {
                                const va_page = va & ~@as(u64, 0xfff);
                                const el_idx: usize = if (!hint.is_unpriv and state.el != 0) 1 else 0;
                                const bank_idx = el_idx * 2 + @as(usize, @intFromBool(hint.is_write));
                                const slot: usize = @intCast((va_page >> 12) & tlb_mask);
                                const want_tag = va_page | state.tlb_gen;
                                // Only retry in asm if this actually filled a missing TLB entry!
                                // If SoftTLB already had want_tag, we came to Lcold for another reason
                                // (e.g. FP_TRAP, FP_SPECIAL, SP_ALIGN) and retrying would loop forever!
                                if (engine.tlb[bank_idx][slot].tag != want_tag) {
                                    engine.tlb[bank_idx][slot] = .{
                                        .tag = want_tag,
                                        .addend = @intFromPtr(page_ptr) -% @as(usize, @truncate(va_page)),
                                    };
                                    engine.recordColdStat(insn, .tlb_fast);
                                    if (engine.pool.reclaim_requested.load(.acquire) == 0) return @ptrCast(ir);
                                    return fastResolve(state);
                                }
                            }
                        }
                    } else |_| {}
                } else if (!page_ok and align_ok and !hint.is_unpriv and !hint.need_align and !hint.need_align16) {
                    // 3. Zero-copy cross-page RAM Load/Store: stay pinned in assembly with zero register copy!
                    if (execCrossPageMemFast(engine, cpu, mem, state, insn, hint)) {
                        engine.recordColdStat(insn, .tlb_fast);
                        state.retired += 1;
                        const next_pc = state.pc +% 4;
                        state.pc = next_pc;
                        if ((next_pc & ~@as(u64, 0xfff)) == state.cur_va and engine.pool.reclaim_requested.load(.acquire) == 0) {
                            return state.cur_insns.? + ((next_pc & 0xfff) >> 2);
                        }
                        return fastResolve(state);
                    }
                }
            }
        }
    }

    // Slow path: unpin from assembly before executing arbitrary Zig instruction / MMIO.
    engine.leaveAssembly(cpu);

    // Sync full register state to Cpu and execute this single instruction via TinyARM's exact Zig executor!
    engine.syncToCpu(cpu);
    const pc_before = cpu.pc;
    const prev_el = cpu.current_el;
    const prev_decoded = cpu.decoded_epoch;
    const prev_cache_epoch = cpu.cache_epoch;
    const prev_tlbi_pages = cpu.tlbi_pages;
    const prev_exec_gen = state.exec_gen;

    const mem_hint = classifyMemMissFast(insn, state);
    engine.recordColdStat(insn, if (ir.offset == opOffset(.cold)) .slow_op else .slow_other);

    cpu.pc = pc_before +% 4;
    cpu.execute(mem, insn, pc_before) catch |err| {
        if (err == error.UnsupportedInstruction) {
            if (cpu.smpShared()) |shared| {
                // Belt-and-suspenders: if another core invalidated code while
                // we were entering fastCold, re-resolve rather than raising SIGILL.
                if (shared.decoded_epoch.load(.seq_cst) != cpu.decoded_epoch) {
                    cpu.pc = pc_before;
                    state.pc = pc_before;
                    return fastResolve(state);
                }
            }
        }
        cpu.debug_insn = insn;
        if (cpu.tryTakeSyncException(mem, pc_before, err)) {
            state.retired += 1;
            engine.refreshAfterSlow(cpu, exact);
            if (exact and state.retired >= state.exact_rem) return null;
            return fastResolve(state);
        }
        engine.active_err = err;
        return null;
    };
    state.retired += 1;

    // Fill SoftTLB if this was a RAM load/store miss!
    if (mem_hint) |hint| {
        if (!hint.is_unpriv) engine.fillTlbForAccess(cpu, mem, hint.addr, hint.is_write);
    }

    engine.refreshAfterSlow(cpu, exact);

    if (cpu.power_down or cpu.wfi_wait or cpu.irq_window) return null;
    if ((state.flags & (flag_fp_trap | flag_fp_special)) != 0) return null;
    if (exact and state.retired >= state.exact_rem) return null;

    // Fast resume on the same page ONLY if PC advanced sequentially and
    // EL, translations (TLB/TTBR/TLBI), and decoded code epochs are all unchanged!
    const smp_dec_ok = if (cpu.smpShared()) |shared| shared.decoded_epoch.load(.acquire) == cpu.decoded_epoch else true;
    if (!exact and smp_dec_ok and cpu.pc == pc_before +% 4 and cpu.current_el == prev_el and
        cpu.decoded_epoch == prev_decoded and cpu.cache_epoch == prev_cache_epoch and
        cpu.tlbi_pages == prev_tlbi_pages and state.exec_gen == prev_exec_gen)
    {
        const cur_va = state.cur_va;
        if ((cpu.pc & ~@as(u64, 0xfff)) == cur_va) {
            if (!engine.enterAssembly(cpu)) {
                const insns = state.cur_insns.?;
                return insns + ((cpu.pc & 0xfff) >> 2);
            }
            engine.leaveAssembly(cpu);
        }
    }
    return fastResolve(state);
}

fn fastPoll(state: *FastState) callconv(.c) u64 {
    const engine: *FastEngine = @fieldParentPtr("state", state);
    const cpu = state.cpu_ptr.?;
    const mem = state.mem_ptr.?;

    const was_wfe = state.budget <= -512;
    // Approximate retired instruction count for normal mode (~8 insns per backedge/cross-page,
    // and per exception, whatever that takes from the budget)
    const extra = engine.exceptions * (state.exception_cost - 1);
    engine.exceptions = 0;
    state.retired +%= if (was_wfe) 1024 else @as(u64, @intCast(@max(engine.burst_budget - extra, 1))) * 8;
    cpu.insn_counter = engine.run_start_insn +% state.retired;
    state.budget = engine.burst_budget;

    // Yield immediately if another core requested shared page-pool reclamation.
    if (engine.pool.reclaim_requested.load(.acquire) != 0) return 0;

    // Yield host core on sustained SMP WFE spinlocks (matches Cpu.waitHint cadence).
    if (was_wfe) {
        if (comptime !builtin.single_threaded) {
            std.Thread.yield() catch {};
        }
    }

    // Check SMP requests (TLB shootdowns, code epoch, stop, pause)
    if (cpu.smpShared()) |shared| {
        if (shared.stop.load(.monotonic) or shared.pause_requested.load(.monotonic)) return 0;
        const per = &shared.per_cpu[cpu.cpu_index];
        if (per.tlb_request.load(.acquire) > cpu.smp_tlb_done) {
            cpu.smpServiceTlb();
            return 0;
        }
        if (shared.decoded_epoch.load(.acquire) != cpu.decoded_epoch) {
            cpu.smpSyncDecodedEpoch();
            return 0;
        }
        // Check GICv3 / timer IRQ
        cpu.smpRefreshTimers(shared);
        if (shared.gic.signal[cpu.cpu_index].val.load(.acquire) < cpu.icc_pmr_el1 and (state.daif & 0x80) == 0) {
            return 0;
        }
    } else if (mem.devices) |bus| {
        cpu.refreshTimerInterrupts(bus);
        if (cpu.vbar_el1 != 0 and bus.hasPendingGicIrq() and (state.daif & 0x80) == 0 and cpu.icc_pmr_el1 > 0xa0) {
            return 0;
        }
    }

    if (comptime FastEngine.enable_cold_stats) engine.stat_polls += 1;
    engine.poll_count += 1;
    if (engine.poll_count >= engine.max_polls) {
        if (comptime FastEngine.enable_cold_stats) engine.stat_poll_exits += 1;
        return 0;
    }
    return 1; // Resume assembly loop immediately!
}

const MemHint = struct {
    addr: u64,
    bytes: u64 = 1,
    is_write: bool,
    is_unpriv: bool = false,
    need_align: bool = false,
    need_align16: bool = false,
};

fn execCrossPageMemFast(
    engine: *FastEngine,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    state: *FastState,
    insn: u32,
    hint: MemHint,
) bool {
    const bytes: usize = @intCast(hint.bytes);
    if (bytes < 2 or bytes > 32) return false;
    const va = hint.addr;
    const off0: usize = @intCast(va & 0xfff);
    const n0: usize = 4096 - off0;
    if (n0 >= bytes) return false;
    const n1: usize = bytes - n0;

    const va_page0 = va & ~@as(u64, 0xfff);
    const va_page1 = va_page0 +% 4096;
    const pa0 = cpu.translateAddress(mem, va_page0, if (hint.is_write) .write else .read) catch return false;
    const pa1 = cpu.translateAddress(mem, va_page1, if (hint.is_write) .write else .read) catch return false;
    const pa_page0 = pa0 & ~@as(u64, 0xfff);
    const pa_page1 = pa1 & ~@as(u64, 0xfff);
    const p0 = mem.physicalPagePtr(pa_page0) orelse return false;
    const p1 = mem.physicalPagePtr(pa_page1) orelse return false;
    if (hint.is_write and (cpu.isTrackedCodePage(pa_page0) or cpu.isTrackedCodePage(pa_page1))) return false;

    const rd: u5 = @intCast(insn & 31);
    const rn: u5 = @intCast((insn >> 5) & 31);
    const rn_slot = mapRnSp(rn);

    // 1. Single-register Load/Store (unsigned imm, unscaled/pre/post, reg offset)
    const is_uimm = (insn & 0x3b00_0000) == 0x3900_0000;
    const is_imm9 = (insn & 0x3b20_0000) == 0x3800_0000;
    const is_regoff = (insn & 0x3b20_0c00) == 0x3820_0800;
    if (is_uimm or is_imm9 or is_regoff) {
        const mode: u32 = if (is_imm9) (insn >> 10) & 3 else 0;
        if (is_imm9 and mode == 2) return false; // unprivileged
        const v_bit = (insn >> 26) & 1;
        const size: u3 = @intCast((insn >> 30) & 3);
        const opc = (insn >> 22) & 3;
        if (v_bit == 0 and size == 3 and opc == 2) return false; // PRFM
        if (v_bit == 1 and size != 0 and (opc & 2) != 0) return false;
        const has_wb = is_imm9 and (mode == 1 or mode == 3);
        if (!hint.is_write and has_wb and v_bit == 0 and rd == rn and rn != 31) return false;
        const wb_addr = if (has_wb) state.x[rn_slot] +% sext(u64, (insn >> 12) & 0x1ff, 9) else 0;

        var buf: [32]u8 = @splat(0);
        if (hint.is_write) {
            if (v_bit == 1) {
                std.mem.writeInt(u128, buf[0..16], state.v[rd], .little);
            } else {
                std.mem.writeInt(u64, buf[0..8], state.x[rd], .little);
            }
            @memcpy(p0[off0..4096], buf[0..n0]);
            @memcpy(p1[0..n1], buf[n0..bytes]);
        } else {
            @memcpy(buf[0..n0], p0[off0..4096]);
            @memcpy(buf[n0..bytes], p1[0..n1]);
            if (v_bit == 1) {
                state.v[rd] = std.mem.readInt(u128, buf[0..16], .little);
            } else {
                var val = std.mem.readInt(u64, buf[0..8], .little);
                if (opc == 2) {
                    val = switch (bytes) {
                        1 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(val)))))),
                        2 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(val)))))),
                        4 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(val)))))),
                        else => val,
                    };
                } else if (opc == 3) {
                    val = switch (bytes) {
                        1 => @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(val))))))),
                        2 => @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(val))))))),
                        else => val,
                    };
                }
                state.x[mapRdZr(rd)] = val;
            }
        }
        if (has_wb) state.x[rn_slot] = wb_addr;
    } else if ((insn & 0x3a00_0000) == 0x2800_0000) {
        // 2. Load/Store Pair (offset, non-temporal, pre, post)
        const v_bit = (insn >> 26) & 1;
        const opc = (insn >> 30) & 3;
        const mode = (insn >> 23) & 3;
        const load = ((insn >> 22) & 1) != 0;
        if (v_bit == 1 and opc > 2) return false;
        if (v_bit == 0 and (opc == 3 or (opc == 1 and (!load or mode == 0)))) return false;
        const rt2: u5 = @intCast((insn >> 10) & 31);
        const has_wb = (mode == 1 or mode == 3);
        if (load and rd == rt2) return false;
        if (load and v_bit == 0 and has_wb and (rd == rn or rt2 == rn) and rn != 31) return false;
        const scale: u3 = if (v_bit == 1) @intCast(2 + opc) else if (opc == 2) 3 else 2;
        const elem: usize = @as(usize, 1) << scale;
        if (elem * 2 != bytes) return false;
        const imm7 = sext(u64, (insn >> 15) & 0x7f, 7) << scale;
        const wb_addr = if (has_wb) state.x[rn_slot] +% imm7 else 0;

        var buf: [32]u8 = @splat(0);
        if (!load) {
            if (v_bit == 1) {
                var t0: [16]u8 = undefined;
                var t1: [16]u8 = undefined;
                std.mem.writeInt(u128, &t0, state.v[rd], .little);
                std.mem.writeInt(u128, &t1, state.v[rt2], .little);
                @memcpy(buf[0..elem], t0[0..elem]);
                @memcpy(buf[elem..bytes], t1[0..elem]);
            } else {
                var t0: [8]u8 = undefined;
                var t1: [8]u8 = undefined;
                std.mem.writeInt(u64, &t0, state.x[rd], .little);
                std.mem.writeInt(u64, &t1, state.x[rt2], .little);
                @memcpy(buf[0..elem], t0[0..elem]);
                @memcpy(buf[elem..bytes], t1[0..elem]);
            }
            @memcpy(p0[off0..4096], buf[0..n0]);
            @memcpy(p1[0..n1], buf[n0..bytes]);
        } else {
            @memcpy(buf[0..n0], p0[off0..4096]);
            @memcpy(buf[n0..bytes], p1[0..n1]);
            if (v_bit == 1) {
                var t0: [16]u8 = @splat(0);
                var t1: [16]u8 = @splat(0);
                @memcpy(t0[0..elem], buf[0..elem]);
                @memcpy(t1[0..elem], buf[elem..bytes]);
                state.v[rd] = std.mem.readInt(u128, &t0, .little);
                state.v[rt2] = std.mem.readInt(u128, &t1, .little);
            } else {
                var t0: [8]u8 = @splat(0);
                var t1: [8]u8 = @splat(0);
                @memcpy(t0[0..elem], buf[0..elem]);
                @memcpy(t1[0..elem], buf[elem..bytes]);
                var v0 = std.mem.readInt(u64, &t0, .little);
                var v1 = std.mem.readInt(u64, &t1, .little);
                if (opc == 1) {
                    v0 = @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v0))))));
                    v1 = @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v1))))));
                }
                state.x[mapRdZr(rd)] = v0;
                state.x[mapRdZr(rt2)] = v1;
            }
        }
        if (has_wb) state.x[rn_slot] = wb_addr;
    } else {
        return false;
    }

    // Populate SoftTLB for both pages so subsequent accesses hit inline!
    const el_idx: usize = if (state.el != 0) 1 else 0;
    const bank_idx = el_idx * 2 + @as(usize, @intFromBool(hint.is_write));
    const slot0: usize = @intCast((va_page0 >> 12) & tlb_mask);
    const slot1: usize = @intCast((va_page1 >> 12) & tlb_mask);
    engine.tlb[bank_idx][slot0] = .{
        .tag = va_page0 | state.tlb_gen,
        .addend = @intFromPtr(p0) -% @as(usize, @truncate(va_page0)),
    };
    engine.tlb[bank_idx][slot1] = .{
        .tag = va_page1 | state.tlb_gen,
        .addend = @intFromPtr(p1) -% @as(usize, @truncate(va_page1)),
    };
    return true;
}

fn classifyMemMissFast(word: u32, state: *const FastState) ?MemHint {
    const op0 = (word >> 25) & 0xf;
    if ((op0 & 0b0101) != 0b0100) {
        // DC ZVA (SYS #3, c7, c4, #1, Xt)
        if ((word & 0xffff_ffe0) == 0xd50b_7420) {
            if (state.el == 0 and (state.sctlr_el1 & (1 << 14)) == 0) return null;
            const rt: u5 = @intCast(word & 31);
            return .{ .addr = state.x[rt] & ~@as(u64, 63), .bytes = 64, .is_write = true };
        }
        // DC CVAC/CVAP/CVADP/CIVAC (crm = 10, 12, 13, 14)
        if ((word & 0xffff_f0e0) == 0xd50b_7020) {
            const crm = (word >> 8) & 15;
            if (crm == 10 or crm == 12 or crm == 13 or crm == 14) {
                if (state.el == 0 and (state.sctlr_el1 & (1 << 26)) == 0) return null;
                const rt: u5 = @intCast(word & 31);
                return .{ .addr = state.x[rt], .bytes = 1, .is_write = false };
            }
        }
        return null;
    }
    const rn: u5 = @intCast((word >> 5) & 31);
    const base = if (rn == 31) state.x[reg_sp] else state.x[rn];
    if (rn == 31 and (state.flags & flag_sp_align) != 0 and (base & 15) != 0) return null;

    // Load/Store Register (unsigned immediate)
    if ((word & 0x3b00_0000) == 0x3900_0000) {
        const size: u3 = @intCast((word >> 30) & 3);
        const v_bit = (word >> 26) & 1;
        if (v_bit == 1 and (state.flags & flag_fp_trap) != 0) return null;
        const opc = (word >> 22) & 3;
        const scale: u3 = if (v_bit == 1 and size == 0 and (opc & 2) != 0) 4 else size;
        const imm12: u64 = (word >> 10) & 0xfff;
        const is_write = (opc & 1) == 0 and !(v_bit == 0 and opc == 2);
        return .{ .addr = base +% (imm12 << scale), .bytes = @as(u64, 1) << scale, .is_write = is_write };
    }
    // Load/Store Register (unscaled / pre / post / LDTR / STTR)
    if ((word & 0x3b20_0000) == 0x3800_0000) {
        const mode = (word >> 10) & 3;
        const v_bit = (word >> 26) & 1;
        if (v_bit == 1 and (mode == 2 or (state.flags & flag_fp_trap) != 0)) return null;
        const size: u3 = @intCast((word >> 30) & 3);
        const opc = (word >> 22) & 3;
        const scale: u3 = if (v_bit == 1 and size == 0 and (opc & 2) != 0) 4 else size;
        const imm9 = sext(u64, (word >> 12) & 0x1ff, 9);
        const addr = if (mode == 1) base else base +% imm9;
        const is_write = (opc & 1) == 0 and !(v_bit == 0 and opc == 2);
        return .{ .addr = addr, .bytes = @as(u64, 1) << scale, .is_write = is_write, .is_unpriv = mode == 2 };
    }
    // Load/Store Register (register offset)
    if ((word & 0x3b20_0c00) == 0x3820_0800) {
        const size: u3 = @intCast((word >> 30) & 3);
        const v_bit = (word >> 26) & 1;
        if (v_bit == 1 and (state.flags & flag_fp_trap) != 0) return null;
        const opc = (word >> 22) & 3;
        const scale: u3 = if (v_bit == 1 and size == 0 and (opc & 2) != 0) 4 else size;
        const rm: u5 = @intCast((word >> 16) & 31);
        const option = (word >> 13) & 7;
        const s_bit = (word >> 12) & 1;
        const raw_rm = state.x[rm];
        const ext_rm: u64 = switch (option) {
            2 => @as(u32, @truncate(raw_rm)),
            6 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw_rm)))))),
            3, 7 => raw_rm,
            else => return null,
        };
        const off = ext_rm << (if (s_bit != 0) scale else 0);
        const is_write = (opc & 1) == 0 and !(v_bit == 0 and opc == 2);
        return .{ .addr = base +% off, .bytes = @as(u64, 1) << scale, .is_write = is_write };
    }
    // Load/Store Pair
    if ((word & 0x3a00_0000) == 0x2800_0000) {
        const v_bit = (word >> 26) & 1;
        if (v_bit == 1 and (state.flags & flag_fp_trap) != 0) return null;
        const opc = (word >> 30) & 3;
        const scale: u3 = if (v_bit == 1) @intCast(2 + opc) else if ((opc & 2) != 0) 3 else 2;
        const mode = (word >> 23) & 3;
        const imm7 = sext(u64, (word >> 15) & 0x7f, 7) << scale;
        const addr = if (mode == 1) base else base +% imm7;
        const is_load = ((word >> 22) & 1) != 0;
        return .{ .addr = addr, .bytes = @as(u64, 2) << scale, .is_write = !is_load };
    }
    // Load literal (PC-relative)
    if ((word & 0x3b00_0000) == 0x1800_0000) {
        const v_bit = (word >> 26) & 1;
        if (v_bit == 1 and (state.flags & flag_fp_trap) != 0) return null;
        const opc = (word >> 30) & 3;
        const bytes: u64 = if (v_bit == 1) (@as(u64, 4) << @intCast(opc)) else if (opc == 1) 8 else 4;
        const imm19 = sext(u64, (word >> 5) & 0x7ffff, 19) << 2;
        return .{ .addr = state.pc +% imm19, .bytes = bytes, .is_write = false };
    }
    // Load/Store exclusive / ordered / CAS
    if ((word & 0x3f00_0000) == 0x0800_0000) {
        const size: u3 = @intCast((word >> 30) & 3);
        const o2 = (word >> 23) & 1;
        const l = (word >> 22) & 1;
        const o1 = (word >> 21) & 1;
        const is_casp = o2 == 0 and o1 == 1 and size < 2;
        if (is_casp) {
            return .{ .addr = base, .bytes = if (size == 1) 16 else 8, .is_write = true, .need_align = true };
        }
        const is_cas = o2 == 1 and o1 == 1;
        return .{ .addr = base, .bytes = @as(u64, 1) << size, .is_write = (l == 0) or is_cas, .need_align = true };
    }
    // FEAT_LRCPC: LDAPR{B,H} (Rs must be 31)
    if ((word & 0x3fff_fc00) == 0x38bf_c000) {
        const size: u3 = @intCast((word >> 30) & 3);
        return .{ .addr = base, .bytes = @as(u64, 1) << size, .is_write = false, .need_align16 = true };
    }
    // FEAT_LRCPC2: LDAPUR* / STLUR*
    if ((word & 0x3f20_0c00) == 0x1900_0000) {
        const size: u3 = @intCast((word >> 30) & 3);
        const opc = (word >> 22) & 3;
        const imm9: i64 = @as(i9, @bitCast(@as(u9, @truncate(word >> 12))));
        return .{ .addr = base +% @as(u64, @bitCast(imm9)), .bytes = @as(u64, 1) << size, .is_write = opc == 0, .need_align16 = true };
    }
    // LSE atomics (LDADD/SWP/etc.)
    if ((word & 0x3b20_0c00) == 0x3820_0000) {
        const size: u3 = @intCast((word >> 30) & 3);
        return .{ .addr = base, .bytes = @as(u64, 1) << size, .is_write = true, .need_align = true };
    }
    // AdvSIMD LD1/ST1/LD2/ST2/LD3/ST3/LD4/ST4 multiple
    if ((word & 0xbf20_0000) == 0x0c00_0000) {
        if ((state.flags & flag_fp_trap) != 0) return null;
        const q = (word >> 30) & 1;
        const is_load = ((word >> 22) & 1) != 0;
        const opcode = (word >> 12) & 15;
        const count: u64 = switch (opcode) {
            7 => 1,
            8, 10 => 2,
            4, 6 => 3,
            0, 2 => 4,
            else => return null,
        };
        return .{ .addr = base, .bytes = count * (if (q != 0) @as(u64, 16) else 8), .is_write = !is_load };
    }
    // AdvSIMD LD1R
    if ((word & 0xbfff_f000) == 0x0d40_c000 or (word & 0xbfe0_f000) == 0x0dc0_c000) {
        if ((state.flags & flag_fp_trap) != 0) return null;
        const size: u3 = @intCast((word >> 10) & 3);
        return .{ .addr = base, .bytes = @as(u64, 1) << size, .is_write = false };
    }
    // AdvSIMD LD1/ST1 single-element lane
    if ((word & 0xbf20_0000) == 0x0d00_0000) {
        if ((state.flags & flag_fp_trap) != 0) return null;
        const is_load = ((word >> 22) & 1) != 0;
        const opc3 = (word >> 13) & 7;
        const sz2 = (word >> 10) & 3;
        const bytes: u64 = switch (opc3) {
            0 => 1,
            2 => 2,
            4 => if (sz2 == 0) 4 else if (sz2 == 1) 8 else return null,
            else => return null,
        };
        return .{ .addr = base, .bytes = bytes, .is_write = !is_load };
    }
    return null;
}

// ============================================================================
// Page Predecoder & Fusion Pass
// ============================================================================

inline fn sext(comptime T: type, val: u64, bits: u6) T {
    const shift: u6 = @intCast(64 - @as(u7, bits));
    const signed: i64 = @as(i64, @bitCast(val << shift)) >> shift;
    return @bitCast(signed);
}

inline fn mapRdZr(rd: u32) u8 {
    return if (rd == 31) reg_sink else @intCast(rd);
}

inline fn mapRnSp(rn: u32) u8 {
    return if (rn == 31) reg_sp else @intCast(rn);
}

inline fn mapRdSp(rd: u32) u8 {
    return if (rd == 31) reg_sp else @intCast(rd);
}

fn decodeBitmask(n: u32, imms: u32, immr: u32, wide: bool) ?u64 {
    const combined = (n << 6) | ((~imms) & 0x3f);
    if (combined == 0) return null;
    const len: u32 = 31 - @clz(combined);
    if (len < 1 or (!wide and len >= 6)) return null;
    const levels = (@as(u32, 1) << @intCast(len)) - 1;
    const s = imms & levels;
    const r = immr & levels;
    if (s == levels) return null;
    const esize: u32 = @as(u32, 1) << @intCast(len);
    var welem: u64 = if (s == 63) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(s + 1)) - 1;
    const emask: u64 = if (esize == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(esize)) - 1;
    if (r != 0) {
        welem = ((welem >> @intCast(r)) | (welem << @intCast(esize - r))) & emask;
    }
    var wmask = welem;
    var sh: u32 = esize;
    const limit: u32 = if (wide) 64 else 32;
    while (sh < limit) : (sh <<= 1) {
        wmask |= wmask << @intCast(sh);
    }
    if (!wide) wmask &= 0xffff_ffff;
    return wmask;
}

fn decodeFpImm(imm8: u32, comptime is_double: bool) u64 {
    const sign: u64 = (imm8 >> 7) & 1;
    const b: u64 = (imm8 >> 6) & 1;
    const not_b: u64 = b ^ 1;
    const exp_lo: u64 = (imm8 >> 4) & 3;
    const frac: u64 = imm8 & 0xf;
    if (is_double) {
        const exp: u64 = (not_b << 10) | ((if (b != 0) @as(u64, 0xff) else 0) << 2) | exp_lo;
        return (sign << 63) | (exp << 52) | (frac << 48);
    } else {
        const exp: u64 = (not_b << 7) | ((if (b != 0) @as(u64, 0x1f) else 0) << 2) | exp_lo;
        return (sign << 31) | (exp << 23) | (frac << 19);
    }
}

fn hotCond8(cond: usize) ?usize {
    return switch (cond) {
        0 => 0, // eq
        1 => 1, // ne
        2 => 2, // hs
        3 => 3, // lo
        8 => 4, // hi
        9 => 5, // ls
        10 => 6, // ge
        11 => 7, // lt
        else => null,
    };
}

fn cselCond6(cond: usize) ?usize {
    return switch (cond) {
        0 => 0, // eq
        1 => 1, // ne
        3 => 2, // lo
        2 => 3, // hs
        11 => 4, // lt
        10 => 5, // ge
        else => null,
    };
}

fn fcmpCond8(cond: usize) ?usize {
    return switch (cond) {
        0 => 0, // eq
        1 => 1, // ne
        4 => 2, // mi
        5 => 3, // pl
        12 => 4, // gt
        10 => 5, // ge
        11 => 6, // lt
        13 => 7, // le
        else => null,
    };
}

fn decodePage(pg: *FastPage, page_bytes: [*]const u8) void {
    var targets: [page_insns / 32]u32 = @splat(0);
    var ops: [page_insns]FastOp = @splat(.cold);
    var has_nop = false;

    for (0..page_insns) |i| {
        const word = std.mem.readInt(u32, page_bytes[i * 4 ..][0..4], .little);
        pg.insns[i] = .{};
        pg.words[i] = word;
        const op = decodeInsn(word, pg, i, &targets);
        ops[i] = op;
        if (op == .nop) has_nop = true;
        pg.insns[i].offset = opOffset(op);
    }
    pg.insns[page_insns] = .{ .offset = opOffset(.page_end) };

    // Fusion pass (only fuse pair (i, i+1) / triple (i, i+1, i+2) if interior slots are NOT branch targets!)
    const b_base = @backingInt(FastOp.b_eq);
    const csel32_base = @backingInt(FastOp.csel32_eq);
    const csel64_base = @backingInt(FastOp.csel64_eq);
    var i: usize = 0;
    while (i + 1 < page_insns) : (i += 1) {
        if ((targets[(i + 1) >> 5] & (@as(u32, 1) << @intCast((i + 1) & 31))) != 0) continue;
        const op_a = ops[i];
        const op_b = ops[i + 1];
        const a = &pg.insns[i];
        const b = &pg.insns[i + 1];

        // V2j/V2k: Page-bounded native musl/glibc memcpy, memset, strlen, memcmp loops
        // Glibc memcmp 64B NEON loop (20 insns)
        if (i + 19 < page_insns and op_a == .vldr128_off and op_b == .vldr128_off and
            a.rn != reg_sp and b.rn != reg_sp and a.rn != b.rn and a.imm == 16 and b.imm == 16 and
            noInteriorTargets(&targets, i, 20))
        {
            const s = pg.insns[i .. i + 20];
            const o = ops[i .. i + 20];
            const p0 = s[0].rn;
            const p1 = s[1].rn;
            const rc = s[2].rd;
            const v0 = s[0].rd;
            const v1 = s[1].rd;
            const v2 = s[3].rd;
            const v3 = s[4].rd;
            const v4 = s[10].rd;
            const v5 = s[11].rd;
            const rt = s[17].rd;
            if (o[2] == .subs_i64 and s[2].rd == s[2].rn and rc < 31 and rc != p0 and rc != p1 and s[2].imm == 64 and
                o[3] == .vldr128_off and s[3].rn == p0 and s[3].imm == 32 and
                o[4] == .vldr128_off and s[4].rn == p1 and s[4].imm == 32 and
                o[5] == .veor_16b and s[5].rd == v0 and s[5].rn == v0 and s[5].rm == v1 and
                o[6] == .veor_16b and s[6].rd == v1 and s[6].rn == v2 and s[6].rm == v3 and
                o[7] == .vldr128_off and s[7].rn == p0 and s[7].rd == v2 and s[7].imm == 48 and
                o[8] == .vldr128_off and s[8].rn == p1 and s[8].rd == v3 and s[8].imm == 48 and
                o[9] == .vumaxp_16b and s[9].rd == v0 and s[9].rn == v0 and s[9].rm == v1 and
                o[10] == .vldr128_pre and s[10].rn == p0 and s[10].imm == 64 and
                o[11] == .vldr128_pre and s[11].rn == p1 and s[11].imm == 64 and
                o[12] == .veor_16b and s[12].rd == v1 and s[12].rn == v2 and s[12].rm == v3 and
                o[13] == .veor_16b and s[13].rd == v2 and s[13].rn == v4 and s[13].rm == v5 and
                o[14] == .vumaxp_16b and s[14].rd == v1 and s[14].rn == v1 and s[14].rm == v2 and
                o[15] == .vumaxp_16b and s[15].rd == v0 and s[15].rn == v0 and s[15].rm == v1 and
                o[16] == .vumaxp_16b and s[16].rd == v0 and s[16].rn == v0 and s[16].rm == v0 and
                o[17] == .fmov_xd and s[17].rn == v0 and rt < 31 and rt != p0 and rt != p1 and rt != rc and
                o[18] == .ccmp_hi and s[18].rn == rt and s[18].imm == 0 and s[18].ra == 0 and
                (s[18].flags & (ir_flag_wide | ir_flag_sub | ir_flag_imm)) == (ir_flag_wide | ir_flag_sub | ir_flag_imm) and
                o[19] == .b_eq and (s[19].flags & ir_flag_inpage) != 0 and s[19].imm == @intFromPtr(a) and
                v0 != v1 and v0 != v2 and v0 != v3 and v0 != v4 and v0 != v5 and
                v1 != v2 and v1 != v3 and v1 != v4 and v1 != v5 and
                v2 != v3 and v2 != v4 and v2 != v5 and v3 != v4 and v3 != v5 and v4 != v5)
            {
                a.offset = opOffset(.loop_glibc_memcmp64);
                for (0..19) |m| pg.insns[i + m].flags |= ir_flag_fused;
                i += 19;
                continue;
            }
        }
        // Glibc memcpy/memmove forward 64B pipelined loop (8 insns)
        if (i + 7 < page_insns and op_a == .vstp128_off and op_b == .vldp128_off and
            a.rn != reg_sp and b.rn != reg_sp and a.rn != b.rn and a.imm == 16 and b.imm == 80 and
            a.rd == b.rd and a.rm == b.rm and a.rd != a.rm and
            noInteriorTargets(&targets, i, 8))
        {
            const s = pg.insns[i .. i + 8];
            const o = ops[i .. i + 8];
            const rd_r = s[0].rn;
            const rs_r = s[1].rn;
            const rc_r = s[6].rd;
            if (o[2] == .vstp128_off and s[2].rn == rd_r and s[2].imm == 48 and s[2].rd != s[2].rm and
                s[2].rd != s[0].rd and s[2].rd != s[0].rm and s[2].rm != s[0].rd and s[2].rm != s[0].rm and
                o[3] == .vldp128_off and s[3].rn == rs_r and s[3].imm == 112 and s[3].rd == s[2].rd and s[3].rm == s[2].rm and
                o[4] == .add_i64 and s[4].rd == rs_r and s[4].rn == rs_r and s[4].imm == 64 and
                o[5] == .add_i64 and s[5].rd == rd_r and s[5].rn == rd_r and s[5].imm == 64 and
                o[6] == .subs_i64 and s[6].rd == s[6].rn and rc_r < 31 and rc_r != rs_r and rc_r != rd_r and s[6].imm == 64 and
                o[7] == .b_hi and (s[7].flags & ir_flag_inpage) != 0 and s[7].imm == @intFromPtr(a))
            {
                a.offset = opOffset(.loop_glibc_memcpy64);
                for (0..7) |m| pg.insns[i + m].flags |= ir_flag_fused;
                i += 7;
                continue;
            }
        }
        // Glibc strlen 32B NEON scan loop (6 insns)
        if (i + 5 < page_insns and op_a == .vldp128_pre and op_b == .vuminp_16b and
            a.rn != reg_sp and a.imm == 32 and a.rd != a.rm and
            b.rn == a.rd and b.rm == a.rm and b.rd != a.rd and b.rd != a.rm and
            noInteriorTargets(&targets, i, 6))
        {
            const s = pg.insns[i .. i + 6];
            const o = ops[i .. i + 6];
            const v0 = s[1].rd;
            const rt = s[4].rd;
            if (o[2] == .vuminp_16b and s[2].rd == v0 and s[2].rn == v0 and s[2].rm == v0 and
                o[3] == .vcmeq0_8b and s[3].rd == v0 and s[3].rn == v0 and
                o[4] == .fmov_xd and s[4].rn == v0 and rt < 31 and rt != s[0].rn and
                o[5] == .cbz64 and s[5].rd == rt and (s[5].flags & ir_flag_inpage) != 0 and s[5].imm == @intFromPtr(a))
            {
                a.offset = opOffset(.loop_glibc_strlen32);
                for (0..5) |m| pg.insns[i + m].flags |= ir_flag_fused;
                i += 5;
                continue;
            }
        }
        // Glibc memset 64B non-zero fill loop (5 insns)
        if (i + 4 < page_insns and op_a == .vstp128_off and op_b == .vstp128_off and
            a.rn != reg_sp and a.imm == 32 and a.rd == a.rm and
            b.rn == a.rn and b.imm == 64 and b.rd == a.rd and b.rm == a.rd and
            noInteriorTargets(&targets, i, 5))
        {
            const s = pg.insns[i .. i + 5];
            const o = ops[i .. i + 5];
            const rd_r = s[0].rn;
            const rc_r = s[3].rd;
            if (o[2] == .add_i64 and s[2].rd == rd_r and s[2].rn == rd_r and s[2].imm == 64 and
                o[3] == .subs_i64 and s[3].rd == s[3].rn and rc_r < 31 and rc_r != rd_r and s[3].imm == 64 and
                o[4] == .b_hi and (s[4].flags & ir_flag_inpage) != 0 and s[4].imm == @intFromPtr(a))
            {
                a.offset = opOffset(.loop_glibc_memset_q64);
                for (0..4) |m| pg.insns[i + m].flags |= ir_flag_fused;
                i += 4;
                continue;
            }
        }
        // V2j: Page-bounded native memcpy/memset post-inc loops & 4-op zero-branch superinstructions
        if (i + 3 < page_insns and
            (targets[(i + 2) >> 5] & (@as(u32, 1) << @intCast((i + 2) & 31))) == 0 and
            (targets[(i + 3) >> 5] & (@as(u32, 1) << @intCast((i + 3) & 31))) == 0)
        {
            const op_c = ops[i + 2];
            const op_d = ops[i + 3];
            const c = &pg.insns[i + 2];
            const d = &pg.insns[i + 3];
            if (op_a == .add_i64 and a.rd == a.rn and a.rd < 31 and a.imm == 64 and
                op_b == .dc_zva and b.rd == a.rd and
                op_c == .subs_i64 and c.rd == c.rn and c.rd < 31 and c.rd != a.rd and c.imm == 64 and
                op_d == .b_hi and (d.flags & ir_flag_inpage) != 0 and d.imm == @intFromPtr(a))
            {
                a.offset = opOffset(.loop_glibc_memset_zva64);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            } else if (op_a == .vldr128_post and a.rn != reg_sp and a.imm == 16 and
                op_b == .subs_i64 and b.rd == b.rn and b.rd < 31 and b.imm == 1 and b.rd != a.rn and
                op_c == .vstr128_post and c.rn != reg_sp and c.imm == 16 and c.rd == a.rd and c.rn != a.rn and c.rn != b.rd and
                op_d == .b_ne and (d.flags & ir_flag_inpage) != 0 and d.imm == @intFromPtr(a))
            {
                a.offset = opOffset(.loop_memcpy_q16);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            } else if (op_a == .vsdot_4s and op_b == .vsdot_4s and op_c == .vsdot_4s and op_d == .vsdot_4s) {
                a.offset = opOffset(.vsdot4s_x4);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            } else if (op_a == .vfmla_4s and op_b == .vfmla_4s and op_c == .vfmla_4s and op_d == .vfmla_4s) {
                a.offset = opOffset(.vfmla4s_x4);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            } else if (op_a == .vfmul_e_4s and op_b == .vfmul_e_4s and op_c == .vfmul_e_4s and op_d == .vfmul_e_4s) {
                a.offset = opOffset(.vfmul_e_4s_x4);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            } else if (op_a == .vldr128_off and op_b == .vldr128_off and op_c == .vldr128_off and op_d == .vldr128_off and
                a.rn != reg_sp and b.rn != reg_sp and c.rn != reg_sp and d.rn != reg_sp)
            {
                a.offset = opOffset(.vldr128_nosp_x4);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            } else if (op_a == .ldr8_off and op_b == .ldr8_off and op_c == .ldr8_off and op_d == .ldr8_off and
                a.rn != reg_sp and b.rn != reg_sp and c.rn != reg_sp and d.rn != reg_sp and
                a.rd != b.rn and a.rd != c.rn and a.rd != d.rn and b.rd != c.rn and b.rd != d.rn and c.rd != d.rn)
            {
                a.offset = opOffset(.ldr8_nosp_x4);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                c.flags |= ir_flag_fused;
                i += 3;
                continue;
            }
        }
        if (i + 2 < page_insns and
            (targets[(i + 2) >> 5] & (@as(u32, 1) << @intCast((i + 2) & 31))) == 0 and
            op_a == .subs_i64 and a.rd == a.rn and a.rd < 31 and a.imm == 1 and
            op_b == .stp64_post and b.rn != reg_sp and b.imm == 16 and b.rn != a.rd and b.rd != a.rd and b.rm != a.rd)
        {
            const op_c = ops[i + 2];
            const c = &pg.insns[i + 2];
            if (op_c == .b_ne and (c.flags & ir_flag_inpage) != 0 and c.imm == @intFromPtr(a)) {
                a.offset = opOffset(.loop_memset_stp16);
                a.flags |= ir_flag_fused;
                b.flags |= ir_flag_fused;
                i += 2;
                continue;
            }
        }
        // V2j: Zero-branch paired widening NEON (ushll#0, umull, umlal lo/hi pairs)
        if ((op_a == .vushll_8b or op_a == .vushll_16b) and a.ra == 0 and (op_b == .vushll_8b or op_b == .vushll_16b) and b.ra == 0) {
            const idx2: usize = (if (op_a == .vushll_16b) @as(usize, 2) else 0) + (if (op_b == .vushll_16b) @as(usize, 1) else 0);
            a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.vushll0_ll) + idx2)));
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if ((op_a == .vumull_4h or op_a == .vumull_8h) and (op_b == .vumull_4h or op_b == .vumull_8h)) {
            const idx2: usize = (if (op_a == .vumull_8h) @as(usize, 2) else 0) + (if (op_b == .vumull_8h) @as(usize, 1) else 0);
            a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.vumull4s_ll) + idx2)));
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if ((op_a == .vumlal_4h or op_a == .vumlal_8h) and (op_b == .vumlal_4h or op_b == .vumlal_8h)) {
            const idx2: usize = (if (op_a == .vumlal_8h) @as(usize, 2) else 0) + (if (op_b == .vumlal_8h) @as(usize, 1) else 0);
            a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.vumlal4s_ll) + idx2)));
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        }

        // V2i: 3-op superinstructions (check i+2 is also NOT a branch target)
        if (i + 2 < page_insns and (targets[(i + 2) >> 5] & (@as(u32, 1) << @intCast((i + 2) & 31))) == 0) {
            const op_c = ops[i + 2];
            const c = &pg.insns[i + 2];
            // 3-op loop counter tail: ADD Rd, Rn, #imm; CMP Rd, Rm/#imm; B.NE / B.LO target
            if (op_a == .add_i64 and a.rd < 31 and (op_c == .b_ne or op_c == .b_lo)) {
                if (op_b == .subs_r64 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_ne) .add_i64_cmpr64_bne else .add_i64_cmpr64_blo);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                } else if (op_b == .subs_i64 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_ne) .add_i64_cmpi64_bne else .add_i64_cmpi64_blo);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                }
            } else if (op_a == .add_i32 and a.rd < 31 and (op_c == .b_ne or op_c == .b_lo)) {
                if (op_b == .subs_r32 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_ne) .add_i32_cmpr32_bne else .add_i32_cmpr32_blo);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                } else if (op_b == .subs_i32 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_ne) .add_i32_cmpi32_bne else .add_i32_cmpi32_blo);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                }
            }
            // 3-op load + cmp imm + branch: LDR Rd, [Rn, #off]; CMP Rd, #imm; B.EQ/NE target
            if (a.rn != reg_sp and a.rd < 31 and (op_c == .b_eq or op_c == .b_ne)) {
                if (op_a == .ldr64_off and op_b == .subs_i64 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_eq) .ldr64_cmpi64_beq else .ldr64_cmpi64_bne);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                } else if (op_a == .ldr32_off and op_b == .subs_i32 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_eq) .ldr32_cmpi32_beq else .ldr32_cmpi32_bne);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                } else if (op_a == .ldr8_off and op_b == .subs_i32 and b.rd == reg_sink and b.rn == a.rd) {
                    a.offset = opOffset(if (op_c == .b_eq) .ldr8_cmpi32_beq else .ldr8_cmpi32_bne);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                }
            }
            // 3-op global load: ADRP Rd, pg; ADD Rd, Rd, #lo; LDR Rt, [Rd, #off]
            if (op_a == .adr and (pg.words[i] & 0x8000_0000) != 0 and a.rd < 31 and op_b == .add_i64 and b.rn == a.rd and b.rd == a.rd and c.rn == a.rd) {
                if (op_c == .ldr64_off) {
                    a.offset = opOffset(.adrp_add_ldr64);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                } else if (op_c == .ldr32_off) {
                    a.offset = opOffset(.adrp_add_ldr32);
                    a.flags |= ir_flag_fused;
                    b.flags |= ir_flag_fused;
                    i += 2;
                    continue;
                }
            }
        }

        // Fuse SUBS imm / SUBS reg / ANDS imm / ADDS imm / ANDS reg / FCMP + B.cond
        const b_idx = @backingInt(op_b);
        if (b_idx >= b_base and b_idx < b_base + 16) {
            const cond = b_idx - b_base;
            const clone_idx: usize = (i ^ (i >> 2)) & 3;
            if (op_a == .subs_i32) {
                if (a.rd == reg_sink) {
                    if (hotCond8(cond)) |hc| {
                        a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpi32_eq_c0) + hc * 4 + clone_idx)));
                        a.flags |= ir_flag_fused;
                        i += 1;
                        continue;
                    }
                }
                a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_subsi32_eq) + cond)));
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .subs_i64) {
                if (a.rd == reg_sink) {
                    if (hotCond8(cond)) |hc| {
                        a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpi64_eq_c0) + hc * 4 + clone_idx)));
                        a.flags |= ir_flag_fused;
                        i += 1;
                        continue;
                    }
                }
                a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_subsi64_eq) + cond)));
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .subs_r32 or op_a == .subs_lsl32 or op_a == .subs_lsr32 or op_a == .subs_asr32) {
                const st: u8 = switch (op_a) {
                    .subs_r32 => 0,
                    .subs_lsl32 => if (a.ra != 0) 1 else 0,
                    .subs_lsr32 => 2,
                    .subs_asr32 => 3,
                    else => unreachable,
                };
                if (st == 0 and a.rd == reg_sink) {
                    if (hotCond8(cond)) |hc| {
                        a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpr32_eq_c0) + hc * 4 + clone_idx)));
                        a.flags |= ir_flag_fused;
                        i += 1;
                        continue;
                    }
                }
                a.aux = st;
                a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_subsr32_eq) + cond)));
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .subs_r64 or op_a == .subs_lsl64 or op_a == .subs_lsr64 or op_a == .subs_asr64) {
                const st: u8 = switch (op_a) {
                    .subs_r64 => 0,
                    .subs_lsl64 => if (a.ra != 0) 1 else 0,
                    .subs_lsr64 => 2,
                    .subs_asr64 => 3,
                    else => unreachable,
                };
                if (st == 0 and a.rd == reg_sink) {
                    if (hotCond8(cond)) |hc| {
                        a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpr64_eq_c0) + hc * 4 + clone_idx)));
                        a.flags |= ir_flag_fused;
                        i += 1;
                        continue;
                    }
                }
                a.aux = st;
                a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_subsr64_eq) + cond)));
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .ands_i32) {
                a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_andsi32_eq) + cond)));
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .ands_i64) {
                a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_andsi64_eq) + cond)));
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .adds_i64 and (cond == 0 or cond == 1)) {
                a.offset = opOffset(if (cond == 0) .f_addsi64_eq else .f_addsi64_ne);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .adds_i32 and (cond == 0 or cond == 1)) {
                a.offset = opOffset(if (cond == 0) .f_addsi32_eq else .f_addsi32_ne);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .ands_r64 and (cond == 0 or cond == 1)) {
                a.offset = opOffset(if (cond == 0) .f_andsr64_eq else .f_andsr64_ne);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .ands_r32 and (cond == 0 or cond == 1)) {
                a.offset = opOffset(if (cond == 0) .f_andsr32_eq else .f_andsr32_ne);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .fcmp_s) {
                if (fcmpCond8(cond)) |fc| {
                    a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_fcmp_s_eq) + fc)));
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                }
            } else if (op_a == .fcmp_d) {
                if (fcmpCond8(cond)) |fc| {
                    a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_fcmp_d_eq) + fc)));
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                }
            }
        }

        // V2i: Fuse CMP (SUBS to sink) + CSEL
        if (b_idx >= csel64_base and b_idx < csel64_base + 16 and a.rd == reg_sink) {
            if (cselCond6(b_idx - csel64_base)) |cc6| {
                if (op_a == .subs_i64) {
                    a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpi64_csel_eq) + cc6)));
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .subs_r64) {
                    a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpr64_csel_eq) + cc6)));
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                }
            }
        } else if (b_idx >= csel32_base and b_idx < csel32_base + 16 and a.rd == reg_sink) {
            if (cselCond6(b_idx - csel32_base)) |cc6| {
                if (op_a == .subs_i32) {
                    a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpi32_csel_eq) + cc6)));
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .subs_r32) {
                    a.offset = opOffset(@fromBackingInt(@intCast(@backingInt(FastOp.f_cmpr32_csel_eq) + cc6)));
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                }
            }
        }

        // Fuse ADRP + ADD imm64 / ADRP + LDR32 / ADRP + LDR64 (b.imm sits at IR_IMM2 = +16!)
        if (op_a == .adr and (pg.words[i] & 0x8000_0000) != 0 and a.rd < 31 and a.rd == b.rn) {
            if (op_b == .add_i64) {
                a.rm = b.rd;
                a.offset = opOffset(.adrp_add);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .ldr64_off) {
                a.rm = b.rd;
                a.offset = opOffset(.adrp_ldr64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .ldr32_off) {
                a.rm = b.rd;
                a.offset = opOffset(.adrp_ldr32);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            }
        }

        // V2h: High-impact Geekbench 6 macro-op superinstructions
        // 1. Fold MOVZ + MOVK into single immediate write (NEXT 2)
        if (op_a == .mov_imm and (op_b == .movk64 or op_b == .movk32) and a.rd == b.rd and a.rd < 31) {
            const shift: u6 = @intCast(b.aux & 63);
            var folded = (a.imm & ~(@as(u64, 0xffff) << shift)) | b.imm;
            if (op_b == .movk32) folded &= 0xffff_ffff;
            a.imm = folded;
            a.offset = opOffset(.mov_imm_2);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        }
        // 2. MOV + MOV / BL / B / ADD_I64
        if (op_a == .mov_reg64) {
            if (op_b == .mov_reg64) {
                a.offset = opOffset(.mov64_mov64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .bl) {
                a.offset = opOffset(.mov64_bl);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .b) {
                a.offset = opOffset(.mov64_b);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .add_i64) {
                a.offset = opOffset(.mov64_add_i64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            }
        } else if (op_a == .mov_reg32 and op_b == .mov_reg32) {
            a.offset = opOffset(.mov32_mov32);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .mov_imm and op_b == .bl) {
            a.offset = opOffset(.mov_imm_bl);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        }
        // 3. Same-base paired memory (1 TLB check for 2 loads/stores, non-SP)
        if (a.rn != reg_sp and a.rn == b.rn and b.imm >= a.imm) {
            const delta_u64 = b.imm - a.imm;
            if (delta_u64 <= 240) {
                const delta: u8 = @intCast(delta_u64);
                if (op_a == .ldr64_off and op_b == .ldr64_off and a.rd != a.rn) {
                    a.ra = delta;
                    a.aux = delta + 7;
                    a.offset = opOffset(.ldr64_ldr64_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .str64_off and op_b == .str64_off) {
                    a.ra = delta;
                    a.aux = delta + 7;
                    a.offset = opOffset(.str64_str64_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .ldr32_off and op_b == .ldr32_off and a.rd != a.rn) {
                    a.ra = delta;
                    a.aux = delta + 3;
                    a.offset = opOffset(.ldr32_ldr32_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .str32_off and op_b == .str32_off) {
                    a.ra = delta;
                    a.aux = delta + 3;
                    a.offset = opOffset(.str32_str32_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .ldp64_off and op_b == .ldp64_off and a.rd != a.rn and a.rm != a.rn) {
                    a.ra = delta;
                    a.aux = delta + 15;
                    a.offset = opOffset(.ldp64_ldp64_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .stp64_off and op_b == .stp64_off) {
                    a.ra = delta;
                    a.aux = delta + 15;
                    a.offset = opOffset(.stp64_stp64_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .vldr128_off and op_b == .vldr128_off) {
                    a.ra = delta;
                    a.aux = delta + 15;
                    a.offset = opOffset(.vldr128_vldr128_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                } else if (op_a == .vstr128_off and op_b == .vstr128_off) {
                    a.ra = delta;
                    a.aux = delta + 15;
                    a.offset = opOffset(.vstr128_vstr128_same);
                    a.flags |= ir_flag_fused;
                    i += 1;
                    continue;
                }
            }
        }
        // 4. Load + CBZ/CBNZ / ADD / MOV (non-SP)
        if (op_a == .ldr64_off and a.rn != reg_sp) {
            if (op_b == .cbz64 and a.rd == b.rd and a.rd < 31) {
                a.offset = opOffset(.ldr64_cbz64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .cbnz64 and a.rd == b.rd and a.rd < 31) {
                a.offset = opOffset(.ldr64_cbnz64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .add_i64 and a.rd == b.rn and a.rd < 31) {
                a.offset = opOffset(.ldr64_add_i64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .add_r64) {
                a.offset = opOffset(.ldr64_add_r64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .mov_reg64) {
                a.offset = opOffset(.ldr64_mov64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            }
        } else if (op_a == .ldr32_off and a.rn != reg_sp) {
            if (op_b == .cbz32 and a.rd == b.rd and a.rd < 31) {
                a.offset = opOffset(.ldr32_cbz32);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .cbnz32 and a.rd == b.rd and a.rd < 31) {
                a.offset = opOffset(.ldr32_cbnz32);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            }
        }
        // 5. ADD_I64 + LDR/STR/ADD/MOV, ADD_R64 + ADD_R64, LSR + AND
        if (op_a == .add_i64) {
            if (op_b == .ldr64_off and a.rd == b.rn and a.rd < 31) {
                a.offset = opOffset(.add_i64_ldr64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .str64_off and a.rd == b.rn and a.rd < 31) {
                a.offset = opOffset(.add_i64_str64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .add_i64) {
                a.offset = opOffset(.add_i64_add_i64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_b == .mov_reg64) {
                a.offset = opOffset(.add_i64_mov64);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            }
        } else if (op_a == .add_r64 and op_b == .add_r64) {
            a.offset = opOffset(.add_r64_add_r64);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .lsr_i64 and op_b == .and_i64 and a.rd == b.rn and a.rd < 31) {
            a.offset = opOffset(.lsr_i64_and_i64);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        }
        // 6. Function epilogue: LDP x29, x30, [sp], #imm + RET
        if (op_a == .ldp64_post and op_b == .ret and a.rm == 30 and b.rn == 30 and a.rd != 30) {
            a.offset = opOffset(.ldp64_post_ret);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        }
        // 7. Hardware AES & NEON FP 4S chains
        if (op_a == .aese and op_b == .aesmc and a.rd == b.rn and a.rd == b.rd) {
            a.offset = opOffset(.aese_aesmc);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .aesd and op_b == .aesimc and a.rd == b.rn and a.rd == b.rd) {
            a.offset = opOffset(.aesd_aesimc);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .vfmla_4s and op_b == .vfmla_4s) {
            a.offset = opOffset(.vfmla4s_vfmla4s);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .vfmul_4s and op_b == .vfmul_4s) {
            a.offset = opOffset(.vfmul4s_vfmul4s);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .vfmul_4s and op_b == .vfadd_4s) {
            a.offset = opOffset(.vfmul4s_vfadd4s);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        }
        // V2i: Additional 2-op superinstructions (LDR+STR copy, LDR32+ADD, SUB+CBZ, NEON, SP LDP/STP)
        if (op_a == .ldr64_off and op_b == .str64_off and a.rn != reg_sp and b.rn != reg_sp and a.rd == b.rd and a.rd < 31 and a.rd != b.rn) {
            a.offset = opOffset(.ldr64_str64);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .ldr32_off and op_b == .str32_off and a.rn != reg_sp and b.rn != reg_sp and a.rd == b.rd and a.rd < 31 and a.rd != b.rn) {
            a.offset = opOffset(.ldr32_str32);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .ldr8_off and op_b == .str8_off and a.rn != reg_sp and b.rn != reg_sp and a.rd == b.rd and a.rd < 31 and a.rd != b.rn) {
            a.offset = opOffset(.ldr8_str8);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .ldr32_off and op_b == .add_i32 and a.rn != reg_sp and a.rd == b.rn and a.rd < 31) {
            a.offset = opOffset(.ldr32_add_i32);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .sub_i64 and a.rd < 31 and (op_b == .cbz64 or op_b == .cbnz64) and a.rd == b.rd) {
            a.offset = opOffset(if (op_b == .cbz64) .sub_i64_cbz64 else .sub_i64_cbnz64);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .sub_i32 and a.rd < 31 and (op_b == .cbz32 or op_b == .cbnz32) and a.rd == b.rd) {
            a.offset = opOffset(if (op_b == .cbz32) .sub_i32_cbz32 else .sub_i32_cbnz32);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .vldr128_off and a.rn != reg_sp and (op_b == .vfmla_4s or op_b == .vfmul_4s)) {
            a.offset = opOffset(if (op_b == .vfmla_4s) .vldr128_vfmla4s else .vldr128_vfmul4s);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (op_a == .vsdot_4s and op_b == .vsdot_4s) {
            a.offset = opOffset(.vsdot4s_vsdot4s);
            a.flags |= ir_flag_fused;
            i += 1;
            continue;
        } else if (a.rn == reg_sp and b.rn == reg_sp and b.imm >= a.imm and (b.imm - a.imm) <= 240) {
            const delta: u8 = @intCast(b.imm - a.imm);
            if (op_a == .stp64_off and op_b == .stp64_off) {
                a.ra = delta;
                a.aux = delta + 15;
                a.offset = opOffset(.stp64_stp64_sp);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            } else if (op_a == .ldp64_off and op_b == .ldp64_off) {
                a.ra = delta;
                a.aux = delta + 15;
                a.offset = opOffset(.ldp64_ldp64_sp);
                a.flags |= ir_flag_fused;
                i += 1;
                continue;
            }
        }
    }

    // Route unfused hot ops to 4x cloned non-SP / pipelined handlers (4x ITTAGE capacity)
    for (0..page_insns) |j| {
        const ir = &pg.insns[j];
        if ((ir.flags & ir_flag_fused) != 0) continue;
        const c: usize = (j ^ (j >> 2)) & 3;
        const cloned: ?FastOp = switch (ops[j]) {
            .ldr64_off => @fromBackingInt(@intCast((if (ir.rn != reg_sp) @backingInt(FastOp.ldr64_nosp_c0) else @backingInt(FastOp.ldr64_sp_c0)) + c)),
            .ldr32_off => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr32_nosp_c0) + c)) else null,
            .ldr8_off => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr8_nosp_c0) + c)) else null,
            .str64_off => @fromBackingInt(@intCast((if (ir.rn != reg_sp) @backingInt(FastOp.str64_nosp_c0) else @backingInt(FastOp.str64_sp_c0)) + c)),
            .str32_off => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str32_nosp_c0) + c)) else null,
            .str8_off => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str8_nosp_c0) + c)) else null,
            .ldp64_off => @fromBackingInt(@intCast((if (ir.rn != reg_sp) @backingInt(FastOp.ldp64_nosp_c0) else @backingInt(FastOp.ldp64_sp_c0)) + c)),
            .stp64_off => @fromBackingInt(@intCast((if (ir.rn != reg_sp) @backingInt(FastOp.stp64_nosp_c0) else @backingInt(FastOp.stp64_sp_c0)) + c)),
            .vldr128_off => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.vldr128_nosp_c0) + c)) else null,
            .vstr128_off => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.vstr128_nosp_c0) + c)) else null,
            .ldr64_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr64_xreg_nosp_c0) + c)) else null,
            .str64_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str64_xreg_nosp_c0) + c)) else null,
            .ldr32_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr32_xreg_nosp_c0) + c)) else null,
            .str32_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str32_xreg_nosp_c0) + c)) else null,
            .ldr16_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr16_xreg_nosp_c0) + c)) else null,
            .str16_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str16_xreg_nosp_c0) + c)) else null,
            .ldr8_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr8_xreg_nosp_c0) + c)) else null,
            .str8_xreg => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str8_xreg_nosp_c0) + c)) else null,
            .ldr64_uxtw => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr64_uxtw_nosp_c0) + c)) else null,
            .ldr32_uxtw => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr32_uxtw_nosp_c0) + c)) else null,
            .str32_uxtw => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.str32_uxtw_nosp_c0) + c)) else null,
            .ldr8_uxtw => if (ir.rn != reg_sp) @fromBackingInt(@intCast(@backingInt(FastOp.ldr8_uxtw_nosp_c0) + c)) else null,
            .add_i64 => @fromBackingInt(@intCast(@backingInt(FastOp.add_i64_c0) + c)),
            .add_r64 => @fromBackingInt(@intCast(@backingInt(FastOp.add_r64_c0) + c)),
            .sub_i64 => @fromBackingInt(@intCast(@backingInt(FastOp.sub_i64_c0) + c)),
            .add_i32 => @fromBackingInt(@intCast(@backingInt(FastOp.add_i32_c0) + c)),
            .sub_i32 => @fromBackingInt(@intCast(@backingInt(FastOp.sub_i32_c0) + c)),
            .add_r32 => @fromBackingInt(@intCast(@backingInt(FastOp.add_r32_c0) + c)),
            .sub_r32 => @fromBackingInt(@intCast(@backingInt(FastOp.sub_r32_c0) + c)),
            .sub_r64 => @fromBackingInt(@intCast(@backingInt(FastOp.sub_r64_c0) + c)),
            .and_i32 => @fromBackingInt(@intCast(@backingInt(FastOp.and_i32_c0) + c)),
            .and_i64 => @fromBackingInt(@intCast(@backingInt(FastOp.and_i64_c0) + c)),
            .and_r32 => @fromBackingInt(@intCast(@backingInt(FastOp.and_r32_c0) + c)),
            .and_r64 => @fromBackingInt(@intCast(@backingInt(FastOp.and_r64_c0) + c)),
            .orr_r32 => @fromBackingInt(@intCast(@backingInt(FastOp.orr_r32_c0) + c)),
            .orr_r64 => @fromBackingInt(@intCast(@backingInt(FastOp.orr_r64_c0) + c)),
            .eor_r32 => @fromBackingInt(@intCast(@backingInt(FastOp.eor_r32_c0) + c)),
            .eor_r64 => @fromBackingInt(@intCast(@backingInt(FastOp.eor_r64_c0) + c)),
            .add_lsl64 => @fromBackingInt(@intCast(@backingInt(FastOp.add_lsl64_c0) + c)),
            .add_lsl32 => @fromBackingInt(@intCast(@backingInt(FastOp.add_lsl32_c0) + c)),
            .lsl_i64 => @fromBackingInt(@intCast(@backingInt(FastOp.lsl_i64_c0) + c)),
            .lsr_i64 => @fromBackingInt(@intCast(@backingInt(FastOp.lsr_i64_c0) + c)),
            .lsl_i32 => @fromBackingInt(@intCast(@backingInt(FastOp.lsl_i32_c0) + c)),
            .lsr_i32 => @fromBackingInt(@intCast(@backingInt(FastOp.lsr_i32_c0) + c)),
            .mov_reg64 => @fromBackingInt(@intCast(@backingInt(FastOp.mov_reg64_c0) + c)),
            .mov_reg32 => @fromBackingInt(@intCast(@backingInt(FastOp.mov_reg32_c0) + c)),
            .mov_imm => @fromBackingInt(@intCast(@backingInt(FastOp.mov_imm_c0) + c)),
            .vfmla_4s => @fromBackingInt(@intCast(@backingInt(FastOp.vfmla_4s_c0) + c)),
            .vfmul_4s => @fromBackingInt(@intCast(@backingInt(FastOp.vfmul_4s_c0) + c)),
            .cbz64 => @fromBackingInt(@intCast(@backingInt(FastOp.cbz64_c0) + c)),
            .cbnz64 => @fromBackingInt(@intCast(@backingInt(FastOp.cbnz64_c0) + c)),
            .cbz32 => @fromBackingInt(@intCast(@backingInt(FastOp.cbz32_c0) + c)),
            .cbnz32 => @fromBackingInt(@intCast(@backingInt(FastOp.cbnz32_c0) + c)),
            .b => @fromBackingInt(@intCast(@backingInt(FastOp.b_clone_c0) + c)),
            .b_eq => @fromBackingInt(@intCast(@backingInt(FastOp.b_eq_clone_c0) + c)),
            .b_ne => @fromBackingInt(@intCast(@backingInt(FastOp.b_ne_clone_c0) + c)),
            .b_hs => @fromBackingInt(@intCast(@backingInt(FastOp.b_hs_clone_c0) + c)),
            .b_lo => @fromBackingInt(@intCast(@backingInt(FastOp.b_lo_clone_c0) + c)),
            .b_hi => @fromBackingInt(@intCast(@backingInt(FastOp.b_hi_clone_c0) + c)),
            .b_ls => @fromBackingInt(@intCast(@backingInt(FastOp.b_ls_clone_c0) + c)),
            .b_ge => @fromBackingInt(@intCast(@backingInt(FastOp.b_ge_clone_c0) + c)),
            .b_lt => @fromBackingInt(@intCast(@backingInt(FastOp.b_lt_clone_c0) + c)),
            else => null,
        };
        if (cloned) |op| ir.offset = opOffset(op);
    }

    // Skip NOPs at in-page branch targets (only scan if page contained any NOP)
    if (has_nop) {
        const nop_off = opOffset(.nop);
        for (0..page_insns) |j| {
            const ir = &pg.insns[j];
            if ((ir.flags & ir_flag_inpage) != 0) {
                var target: [*]FastInsn = @ptrFromInt(ir.imm);
                const end_ptr: [*]FastInsn = @ptrCast(&pg.insns[page_insns]);
                while (target != end_ptr and target[0].offset == nop_off) {
                    target += 1;
                }
                ir.imm = @intFromPtr(target);
            }
        }
    }
}

inline fn noInteriorTargets(targets: *const [page_insns / 32]u32, start: usize, len: usize) bool {
    for (1..len) |m| {
        const k = start + m;
        if ((targets[k >> 5] & (@as(u32, 1) << @intCast(k & 31))) != 0) return false;
    }
    return true;
}

inline fn setBranchTarget(ir: *FastInsn, pg: *FastPage, idx: usize, rel_bytes: i64, targets: *[page_insns / 32]u32) void {
    const dest_bytes = @as(i64, @intCast(idx * 4)) + rel_bytes;
    if (dest_bytes >= 0 and dest_bytes < page_insns * 4) {
        const dest_idx: usize = @intCast(@divExact(dest_bytes, 4));
        targets[dest_idx >> 5] |= @as(u32, 1) << @intCast(dest_idx & 31);
        ir.imm = @intFromPtr(&pg.insns[dest_idx]);
        ir.flags |= ir_flag_inpage;
    } else {
        ir.imm = @bitCast(dest_bytes);
    }
}

pub fn debugDecodeOp(word: u32) FastOp {
    var pg: FastPage = undefined;
    var targets: [page_insns / 32]u32 = @splat(0);
    return decodeInsn(word, &pg, 0, &targets);
}

fn decodeInsn(word: u32, pg: *FastPage, idx: usize, targets: *[page_insns / 32]u32) FastOp {
    const ir = &pg.insns[idx];
    const op0 = (word >> 25) & 0xf;
    const sf = (word >> 31) & 1;
    const rd = word & 31;
    const rn = (word >> 5) & 31;
    const rm = (word >> 16) & 31;
    const ra = (word >> 10) & 31;

    switch (op0) {
        // Data Processing — Immediate (100x)
        0b1000, 0b1001 => {
            const op0_dp = (word >> 23) & 7;
            switch (op0_dp) {
                // PC-rel addressing (ADR / ADRP)
                0b000, 0b001 => {
                    const imm21 = (((word >> 5) & 0x7ffff) << 2) | ((word >> 29) & 3);
                    const simm: i64 = sext(i64, imm21, 21);
                    ir.rd = mapRdZr(rd);
                    ir.imm = if (sf != 0) @bitCast(simm << 12) else @bitCast(@as(i64, @intCast(idx * 4)) + simm);
                    return .adr;
                },
                // Add/Subtract (immediate)
                0b010, 0b011 => {
                    const sh = (word >> 22) & 3;
                    if (sh >= 2) return .cold;
                    const is_sub = ((word >> 30) & 1) != 0;
                    const setflags = ((word >> 29) & 1) != 0;
                    const imm12: u64 = (word >> 10) & 0xfff;
                    ir.imm = if (sh == 1) (imm12 << 12) else imm12;
                    ir.rn = mapRnSp(rn);
                    ir.rd = if (setflags) mapRdZr(rd) else mapRdSp(rd);
                    return switch ((sf << 2) | (@as(u32, @intFromBool(is_sub)) << 1) | @as(u32, @intFromBool(setflags))) {
                        0b000 => .add_i32,
                        0b001 => .adds_i32,
                        0b010 => .sub_i32,
                        0b011 => .subs_i32,
                        0b100 => .add_i64,
                        0b101 => .adds_i64,
                        0b110 => .sub_i64,
                        0b111 => .subs_i64,
                        else => unreachable,
                    };
                },
                // Logical (immediate)
                0b100 => {
                    const n = (word >> 22) & 1;
                    if (sf == 0 and n != 0) return .cold;
                    const immr = (word >> 16) & 0x3f;
                    const imms = (word >> 10) & 0x3f;
                    const mask = decodeBitmask(n, imms, immr, sf != 0) orelse return .cold;
                    const opc = (word >> 29) & 3;
                    ir.imm = mask;
                    ir.rn = @intCast(rn);
                    ir.rd = if (opc == 3) mapRdZr(rd) else mapRdSp(rd);
                    return switch ((sf << 2) | opc) {
                        0b000 => .and_i32,
                        0b001 => .orr_i32,
                        0b010 => .eor_i32,
                        0b011 => .ands_i32,
                        0b100 => .and_i64,
                        0b101 => .orr_i64,
                        0b110 => .eor_i64,
                        0b111 => .ands_i64,
                        else => unreachable,
                    };
                },
                // Move wide (immediate)
                0b101 => {
                    const opc = (word >> 29) & 3;
                    const hw = (word >> 21) & 3;
                    if (sf == 0 and hw >= 2) return .cold;
                    const imm16: u64 = (word >> 5) & 0xffff;
                    const shift: u6 = @intCast(hw * 16);
                    ir.rd = mapRdZr(rd);
                    switch (opc) {
                        0 => { // MOVN
                            const v = ~(imm16 << shift);
                            ir.imm = if (sf != 0) v else (v & 0xffff_ffff);
                            return .mov_imm;
                        },
                        2 => { // MOVZ
                            ir.imm = imm16 << shift;
                            return .mov_imm;
                        },
                        3 => { // MOVK
                            ir.imm = imm16 << shift;
                            ir.aux = shift;
                            return if (sf != 0) .movk64 else .movk32;
                        },
                        else => return .cold,
                    }
                },
                // Bitfield (SBFM / BFM / UBFM)
                0b110 => {
                    const opc = (word >> 29) & 3;
                    const n = (word >> 22) & 1;
                    const immr = (word >> 16) & 0x3f;
                    const imms = (word >> 10) & 0x3f;
                    if (opc > 2 or n != sf or (sf == 0 and (immr >= 32 or imms >= 32))) return .cold;
                    const bits: u32 = if (sf != 0) 64 else 32;
                    ir.rd = mapRdZr(rd);
                    ir.rn = @intCast(rn);
                    if (opc == 2) { // UBFM
                        if (imms == bits - 1) {
                            ir.aux = @intCast(immr);
                            return if (sf != 0) .lsr_i64 else .lsr_i32;
                        }
                        if (imms + 1 == immr) {
                            ir.aux = @intCast(bits - immr);
                            return if (sf != 0) .lsl_i64 else .lsl_i32;
                        }
                    } else if (opc == 0 and imms == bits - 1) { // ASR
                        ir.aux = @intCast(immr);
                        return if (sf != 0) .asr_i64 else .asr_i32;
                    }
                    const wrap = imms < immr;
                    ir.rm = @intCast(bits - 1 - imms); // lsh
                    ir.ra = @intCast(if (wrap) bits - immr else bits - 1 - imms + immr); // pos or rsh
                    return switch (opc) {
                        0 => if (wrap) (if (sf != 0) .sbfiz64 else .sbfiz32) else (if (sf != 0) .sbfx64 else .sbfx32),
                        1 => if (wrap) (if (sf != 0) .bfi64 else .bfi32) else (if (sf != 0) .bfxil64 else .bfxil32),
                        2 => if (wrap) (if (sf != 0) .ubfiz64 else .ubfiz32) else (if (sf != 0) .ubfx64 else .ubfx32),
                        else => unreachable,
                    };
                },
                // Extract (EXTR / ROR): bit 22 is N (must equal sf!)
                0b111 => {
                    if ((word & 0x7fa0_0000) != 0x1380_0000) return .cold;
                    const n = (word >> 22) & 1;
                    const imms = (word >> 10) & 0x3f;
                    if (n != sf or (sf == 0 and imms >= 32)) return .cold;
                    ir.rd = mapRdZr(rd);
                    ir.rn = @intCast(rn);
                    ir.rm = @intCast(rm);
                    ir.aux = @intCast(imms);
                    return if (sf != 0) .extr64 else .extr32;
                },
                else => unreachable,
            }
        },

        // Branches, Exception Generating, and System Instructions (101x)
        0b1010, 0b1011 => {
            // Unconditional branch immediate: B / BL
            if ((word & 0x7c00_0000) == 0x1400_0000) {
                const is_bl = (word >> 31) != 0;
                const rel = sext(i64, word & 0x03ff_ffff, 26) * 4;
                setBranchTarget(ir, pg, idx, rel, targets);
                if (is_bl and idx + 1 < page_insns) {
                    targets[(idx + 1) >> 5] |= @as(u32, 1) << @intCast((idx + 1) & 31);
                }
                return if (is_bl) .bl else .b;
            }
            // Compare and branch immediate: CBZ / CBNZ
            if ((word & 0x7e00_0000) == 0x3400_0000) {
                const is_nz = ((word >> 24) & 1) != 0;
                const rel = sext(i64, (word >> 5) & 0x7ffff, 19) * 4;
                ir.rd = @intCast(rd);
                setBranchTarget(ir, pg, idx, rel, targets);
                return if (is_nz) (if (sf != 0) .cbnz64 else .cbnz32) else (if (sf != 0) .cbz64 else .cbz32);
            }
            // Test and branch immediate: TBZ / TBNZ
            if ((word & 0x7e00_0000) == 0x3600_0000) {
                const is_nz = ((word >> 24) & 1) != 0;
                const bit = ((word >> 31) << 5) | ((word >> 19) & 31);
                const rel = sext(i64, (word >> 5) & 0x3fff, 14) * 4;
                ir.rd = @intCast(rd);
                ir.aux = @intCast(bit);
                setBranchTarget(ir, pg, idx, rel, targets);
                return if (is_nz) .tbnz else .tbz;
            }
            // Conditional branch immediate: B.cond
            if ((word & 0xff00_0010) == 0x5400_0000) {
                const cond = word & 15;
                const rel = sext(i64, (word >> 5) & 0x7ffff, 19) * 4;
                setBranchTarget(ir, pg, idx, rel, targets);
                return @fromBackingInt(@intCast(@backingInt(FastOp.b_eq) + cond));
            }
            // Unconditional branch register: BR / BLR / RET (bits 24:23 must be 00, excluding ERET/DRPS)
            if ((word & 0xff9f_fc1f) == 0xd61f_0000) {
                const opc = (word >> 21) & 3;
                ir.rn = @intCast(rn);
                if (opc == 0) return .br;
                if (opc == 1) {
                    if (idx + 1 < page_insns) targets[(idx + 1) >> 5] |= @as(u32, 1) << @intCast((idx + 1) & 31);
                    return .blr;
                }
                if (opc == 2) return .ret;
                return .cold;
            }
            // Hints (NOP, YIELD, SEV, SEVL, BTI, PACIASP/AUTIASP-as-NOP etc.)
            if ((word & 0xffff_f01f) == 0xd503_201f) {
                const crm_op2 = (word >> 5) & 0x7f;
                if (crm_op2 == 2) return .wfe;
                // Exclude WFI (3), and leave safe NOP hints fast!
                if (crm_op2 != 3) return .nop;
                return .cold;
            }
            // Barriers (CLREX = op2 2, DSB = op2 4, DMB = op2 5, ISB = op2 6, SB = op2 7 & CRm = 0)
            if ((word & 0xffff_f01f) == 0xd503_301f) {
                const op2 = (word >> 5) & 7;
                if (op2 == 2) return .clrex;
                if (op2 == 4) return .barrier_dsb;
                if (op2 == 5) return .barrier_dmb;
                if (op2 == 6) return .barrier_isb;
                if (op2 == 7 and ((word >> 8) & 15) == 0) return .nop; // FEAT_SB
                return .cold;
            }
            // FEAT_FlagM / FEAT_FlagM2: CFINV, XAFLAG, AXFLAG (exact CRm = 0 encodings)
            if (word == 0xd500_401f) return .cfinv;
            if (word == 0xd500_403f) return .xaflag;
            if (word == 0xd500_405f) return .axflag;
            // FEAT_DIT: MSR DIT, #imm (0xd503_405f | (crm << 8))
            if ((word & 0xffff_f0ff) == 0xd503_405f) {
                ir.ra = @intCast((word >> 8) & 1);
                return .msr_dit;
            }
            // MSR DAIFSet / DAIFClr (immediate): 0xd503_40df / 0xd503_40ff
            if ((word & 0xffff_f0df) == 0xd503_40df) {
                ir.ra = @intCast((word >> 8) & 15);
                return if (((word >> 5) & 1) != 0) .msr_daifclr else .msr_daifset;
            }
            // DC ZVA: SYS #3, c7, c4, #1, Xt -> 0xd50b_7420 | Rt
            if ((word & 0xffff_ffe0) == 0xd50b_7420) {
                ir.rd = @intCast(rd);
                return .dc_zva;
            }
            // DC CVAC/CVAP/CVADP/CIVAC (crm = 10, 12, 13, 14), DC CVAU (crm = 11, IDC=1 NOP), & IC IVAU (crm = 5)
            if ((word & 0xffff_f0e0) == 0xd50b_7020) {
                const crm = (word >> 8) & 15;
                if (crm == 10 or crm == 12 or crm == 13 or crm == 14) {
                    ir.rd = @intCast(rd);
                    return .dc_cvac;
                }
                if (crm == 11) {
                    return .dc_cvau;
                }
                if (crm == 5) {
                    ir.rd = @intCast(rd);
                    return .ic_ivau;
                }
            }
            // MRS / MSR (register)
            if ((word & 0xffd0_0000) == 0xd510_0000) {
                const is_read = ((word >> 21) & 1) != 0;
                const sysreg: u16 = @intCast((word >> 5) & 0xffff);
                if (is_read) {
                    ir.rd = mapRdZr(rd);
                    return switch (sysreg) {
                        0xde82 => .mrs_tpidr_el0,
                        0xde83 => .mrs_tpidrro_el0,
                        0xc684 => .mrs_tpidr_el1,
                        0xc200 => .mrs_spsr_el1,
                        0xc201 => .mrs_elr_el1,
                        0xc208 => .mrs_sp_el0,
                        0xc290 => .mrs_esr_el1,
                        0xc300 => .mrs_far_el1,
                        0xda10 => .mrs_nzcv,
                        0xda11 => .mrs_daif,
                        0xda20 => .mrs_fpcr,
                        0xda21 => .mrs_fpsr,
                        0xd801 => .mrs_ctr_el0,
                        0xd807 => .mrs_dczid,
                        0xdf00 => .mrs_cntfrq_el0,
                        0xdf01 => .mrs_cntpct,
                        0xdf02 => .mrs_cntvct,
                        else => .cold,
                    };
                } else {
                    ir.rd = @intCast(rd);
                    return switch (sysreg) {
                        0xde82 => .msr_tpidr_el0,
                        0xde83 => .msr_tpidrro_el0,
                        0xc200 => .msr_spsr_el1,
                        0xc201 => .msr_elr_el1,
                        0xda10 => .msr_nzcv,
                        0xda11 => .msr_daif,
                        0xc208 => .msr_sp_el0,
                        0xc684 => .msr_tpidr_el1,
                        else => .cold,
                    };
                }
            }
            return .cold;
        },

        // Data Processing — Register (x101)
        0b0101, 0b1101 => {
            const op1 = (word >> 28) & 1;
            const op2 = (word >> 21) & 0xf;
            // Logical (shifted register)
            if (op1 == 0 and (op2 & 0b1000) == 0) {
                const opc = (word >> 29) & 3;
                const shift = (word >> 22) & 3;
                const inv = ((word >> 21) & 1) != 0;
                const imm6 = (word >> 10) & 0x3f;
                if (sf == 0 and imm6 >= 32) return .cold;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                ir.ra = @intCast(imm6);
                if (!inv and imm6 == 0 and opc == 1 and rn == 31) {
                    return if (sf != 0) .mov_reg64 else .mov_reg32;
                }
                const sh_idx: usize = if (imm6 == 0) 0 else 1 + shift;
                const op_idx: usize = opc * 2 + @intFromBool(inv);
                const base = if (sf != 0) @backingInt(FastOp.and_r64) else @backingInt(FastOp.and_r32);
                return @fromBackingInt(@intCast(base + op_idx * 5 + sh_idx));
            }
            // Add/Subtract (shifted register)
            if (op1 == 0 and (op2 & 0b1001) == 0b1000) {
                const is_sub = ((word >> 30) & 1) != 0;
                const setflags = ((word >> 29) & 1) != 0;
                const shift = (word >> 22) & 3;
                const imm6 = (word >> 10) & 0x3f;
                if (shift == 3 or (sf == 0 and imm6 >= 32)) return .cold;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                ir.ra = @intCast(imm6);
                const sh_idx: usize = if (imm6 == 0) 0 else 1 + shift;
                const op_idx: usize = @as(usize, @intFromBool(setflags)) * 2 + @intFromBool(is_sub);
                const base = if (sf != 0) @backingInt(FastOp.add_r64) else @backingInt(FastOp.add_r32);
                return @fromBackingInt(@intCast(base + op_idx * 4 + sh_idx));
            }
            // Add/Subtract (extended register): opt (bits 23:22) must be 00
            if (op1 == 0 and op2 == 0b1001) {
                const is_sub = ((word >> 30) & 1) != 0;
                const setflags = ((word >> 29) & 1) != 0;
                const opt = (word >> 13) & 7;
                const imm3 = (word >> 10) & 7;
                if (imm3 > 4) return .cold;
                const bytes_log: u32 = opt & 3;
                ir.rn = mapRnSp(rn);
                ir.rd = if (setflags) mapRdZr(rd) else mapRdSp(rd);
                ir.rm = @intCast(rm);
                ir.ra = @intCast(64 - (@as(u32, 8) << @intCast(bytes_log)));
                ir.aux = @intCast(((opt & 4) << 5) | imm3);
                const idx_ext: usize = @as(usize, sf) * 4 + @as(usize, @intFromBool(is_sub)) * 2 + @intFromBool(setflags);
                return @fromBackingInt(@intCast(@backingInt(FastOp.add_ext32) + idx_ext));
            }
            // FEAT_FlagM: RMIF, SETF8, SETF16
            if ((word & 0xffe0_7c10) == 0xba00_0400) {
                ir.rn = @intCast(rn);
                ir.ra = @intCast((word >> 15) & 0x3f); // lsb
                ir.rm = @intCast(word & 0xf); // mask
                return .rmif;
            }
            if ((word & 0xffff_bc1f) == 0x3a00_080d) {
                ir.rn = @intCast(rn);
                return if (((word >> 14) & 1) != 0) .setf16 else .setf8;
            }
            // Add/Subtract (with carry)
            if (op1 == 1 and op2 == 0b0000 and (word & 0x0000_fc00) == 0) {
                const is_sub = ((word >> 30) & 1) != 0;
                const setflags = ((word >> 29) & 1) != 0;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                const base = if (sf != 0) @backingInt(FastOp.adc_r64) else @backingInt(FastOp.adc_r32);
                return @fromBackingInt(@intCast(base + @as(usize, @intFromBool(is_sub)) * 2 + @intFromBool(setflags)));
            }
            // Conditional compare (register & immediate)
            if (op1 == 1 and op2 == 0b0010 and ((word >> 10) & 1) == 0 and ((word >> 4) & 1) == 0 and ((word >> 29) & 1) == 1) {
                const is_sub = ((word >> 30) & 1) != 0;
                const is_imm = ((word >> 11) & 1) != 0;
                const cond = (word >> 12) & 15;
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                ir.imm = rm;
                ir.ra = @intCast(word & 15);
                ir.flags = (if (sf != 0) ir_flag_wide else 0) |
                    (if (is_sub) ir_flag_sub else 0) |
                    (if (is_imm) ir_flag_imm else 0);
                return @fromBackingInt(@intCast(@backingInt(FastOp.ccmp_eq) + cond));
            }
            // Conditional select (CSEL/CSINC/CSINV/CSNEG)
            if (op1 == 1 and op2 == 0b0100 and ((word >> 29) & 1) == 0 and ((word >> 11) & 1) == 0) {
                const kind = (((word >> 30) & 1) << 1) | ((word >> 10) & 1);
                const cond = (word >> 12) & 15;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                const base = if (sf != 0) @backingInt(FastOp.csel64_eq) else @backingInt(FastOp.csel32_eq);
                return @fromBackingInt(@intCast(base + kind * 16 + cond));
            }
            // Data-processing (2 source): UDIV, SDIV, LSLV, LSRV, ASRV, RORV, CRC32*
            if (op1 == 1 and op2 == 0b0110 and ((word >> 30) & 1) == 0 and ((word >> 29) & 1) == 0) {
                const opcode = (word >> 10) & 0x3f;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                return switch (opcode) {
                    2 => if (sf != 0) .udiv_r64 else .udiv_r32,
                    3 => if (sf != 0) .sdiv_r64 else .sdiv_r32,
                    8 => if (sf != 0) .lsl_r64 else .lsl_r32,
                    9 => if (sf != 0) .lsr_r64 else .lsr_r32,
                    10 => if (sf != 0) .asr_r64 else .asr_r32,
                    11 => if (sf != 0) .ror_r64 else .ror_r32,
                    0x10 => if (sf == 0) .crc32b else .cold,
                    0x11 => if (sf == 0) .crc32h else .cold,
                    0x12 => if (sf == 0) .crc32w else .cold,
                    0x13 => if (sf != 0) .crc32x else .cold,
                    0x14 => if (sf == 0) .crc32cb else .cold,
                    0x15 => if (sf == 0) .crc32ch else .cold,
                    0x16 => if (sf == 0) .crc32cw else .cold,
                    0x17 => if (sf != 0) .crc32cx else .cold,
                    else => .cold,
                };
            }
            // Data-processing (1 source): RBIT, REV16, REV32, REV, CLZ, CLS
            if (op1 == 1 and op2 == 0b0110 and ((word >> 30) & 1) == 1 and ((word >> 29) & 1) == 0 and rm == 0) {
                const opcode = (word >> 10) & 0x3f;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                return switch (opcode) {
                    0 => if (sf != 0) .rbit64 else .rbit32,
                    1 => if (sf != 0) .rev16x else .rev16w,
                    2 => if (sf != 0) .rev32x else .rev32w,
                    3 => if (sf != 0) .rev64 else .cold,
                    4 => if (sf != 0) .clz64 else .clz32,
                    5 => if (sf != 0) .cls64 else .cls32,
                    else => .cold,
                };
            }
            // Data-processing (3 source): MADD/MSUB/SMADDL/SMSUBL/UMADDL/UMSUBL/SMULH/UMULH
            if (op1 == 1 and (op2 & 0b1000) != 0 and ((word >> 29) & 3) == 0) {
                const op31 = (word >> 21) & 7;
                const o0 = (word >> 15) & 1;
                ir.rd = mapRdZr(rd);
                ir.rn = @intCast(rn);
                ir.rm = @intCast(rm);
                ir.ra = @intCast(ra);
                if (op31 == 0) {
                    return if (sf != 0) (if (o0 != 0) .msub64 else .madd64) else (if (o0 != 0) .msub32 else .madd32);
                }
                if (sf != 0) {
                    if (op31 == 1) return if (o0 != 0) .smsubl else .smaddl;
                    if (op31 == 5) return if (o0 != 0) .umsubl else .umaddl;
                    if (op31 == 2 and o0 == 0) return .smulh;
                    if (op31 == 6 and o0 == 0) return .umulh;
                }
                return .cold;
            }
            return .cold;
        },

        // Loads and Stores (x1x0)
        0b0100, 0b0110, 0b1100, 0b1110 => return decodeLoadStore(word, ir, idx),

        // Data Processing — Scalar Floating-Point & AdvSIMD (x111)
        0b0111, 0b1111 => return decodeFpSimd(word, ir),

        else => return .cold,
    }
}

fn decodeLoadStore(word: u32, ir: *FastInsn, idx: usize) FastOp {
    const rd = word & 31;
    const rn = (word >> 5) & 31;
    const rm = (word >> 16) & 31;

    // 1. Load/Store Register (unsigned immediate): [x9xxxxxx]
    if ((word & 0x3b00_0000) == 0x3900_0000) {
        const size = (word >> 30) & 3;
        const v_bit = ((word >> 26) & 1) != 0;
        const opc = (word >> 22) & 3;
        const imm12: u64 = (word >> 10) & 0xfff;
        if (v_bit) {
            const sz_idx: u3 = if (size == 0 and (opc & 2) != 0) 4 else @intCast(size);
            if (size != 0 and (opc & 2) != 0) return .cold;
            const load = (opc & 1) != 0;
            ir.rd = v_slot + @as(u8, @intCast(rd));
            ir.rn = mapRnSp(rn);
            ir.imm = imm12 << sz_idx;
            const base = if (load) @backingInt(FastOp.vldr8_off) else @backingInt(FastOp.vstr8_off);
            return @fromBackingInt(@intCast(base + @as(usize, sz_idx) * 6));
        } else {
            if (size == 3 and opc == 2) return .nop; // PRFM (unsigned immediate)
            const op = integerMemBase(size, opc) orelse return .cold;
            const load = opc != 0;
            ir.rd = if (load) mapRdZr(rd) else @intCast(rd);
            ir.rn = mapRnSp(rn);
            ir.imm = imm12 << @intCast(size);
            return op;
        }
    }

    // 2. Load/Store Register (unscaled, post-index, pre-index, unprivileged LDTR/STTR)
    if ((word & 0x3b20_0000) == 0x3800_0000) {
        const mode_bits = (word >> 10) & 3;
        const size = (word >> 30) & 3;
        const v_bit = ((word >> 26) & 1) != 0;
        const opc = (word >> 22) & 3;
        ir.imm = sext(u64, (word >> 12) & 0x1ff, 9);
        ir.rn = mapRnSp(rn);
        if (mode_bits == 2) {
            if (v_bit or (size == 3 and opc == 2)) return .cold;
            const load = opc != 0;
            ir.rd = if (load) mapRdZr(rd) else @intCast(rd);
            return switch (opc) {
                0 => @fromBackingInt(@intCast(@backingInt(FastOp.sttr8) + size)),
                1 => @fromBackingInt(@intCast(@backingInt(FastOp.ldtr8) + size)),
                2 => @fromBackingInt(@intCast(@backingInt(FastOp.ldtrsb64) + size)),
                3 => if (size <= 1) @fromBackingInt(@intCast(@backingInt(FastOp.ldtrsb32) + size)) else .cold,
                else => unreachable,
            };
        }
        const mode_off: usize = switch (mode_bits) {
            0 => 0, // unscaled offset
            3 => 1, // pre-index
            1 => 2, // post-index
            else => unreachable,
        };
        if (v_bit) {
            const sz_idx: u3 = if (size == 0 and (opc & 2) != 0) 4 else @intCast(size);
            if (size != 0 and (opc & 2) != 0) return .cold;
            const load = (opc & 1) != 0;
            ir.rd = v_slot + @as(u8, @intCast(rd));
            const base = if (load) @backingInt(FastOp.vldr8_off) else @backingInt(FastOp.vstr8_off);
            return @fromBackingInt(@intCast(base + @as(usize, sz_idx) * 6 + mode_off));
        } else {
            if (size == 3 and opc == 2) return if (mode_bits == 0) .nop else .cold; // PRFUM
            const op = integerMemBase(size, opc) orelse return .cold;
            const load = opc != 0;
            // CONSTRAINED UNPREDICTABLE writeback with Rt == Rn: match reference order via cold path.
            if (load and mode_bits != 0 and rd == rn and rn != 31) return .cold;
            ir.rd = if (load) mapRdZr(rd) else @intCast(rd);
            return @fromBackingInt(@intCast(@backingInt(op) + mode_off));
        }
    }

    // 3. Load/Store Register (register offset)
    if ((word & 0x3b20_0c00) == 0x3820_0800) {
        const opt = (word >> 13) & 7;
        const mode_off: usize = switch (opt) {
            2 => 3, // uxtw
            3, 7 => 4, // lsl/sxtx (xreg)
            6 => 5, // sxtw
            else => return .cold,
        };
        const size = (word >> 30) & 3;
        const v_bit = ((word >> 26) & 1) != 0;
        const opc = (word >> 22) & 3;
        const s_bit = (word >> 12) & 1;
        ir.rn = mapRnSp(rn);
        ir.rm = @intCast(rm);
        if (v_bit) {
            const sz_idx: u3 = if (size == 0 and (opc & 2) != 0) 4 else @intCast(size);
            if (size != 0 and (opc & 2) != 0) return .cold;
            const load = (opc & 1) != 0;
            ir.rd = v_slot + @as(u8, @intCast(rd));
            ir.ra = if (s_bit != 0) @intCast(sz_idx) else 0;
            const base = if (load) @backingInt(FastOp.vldr8_off) else @backingInt(FastOp.vstr8_off);
            return @fromBackingInt(@intCast(base + @as(usize, sz_idx) * 6 + mode_off));
        } else {
            if (size == 3 and opc == 2) return .nop; // PRFM (register)
            const op = integerMemBase(size, opc) orelse return .cold;
            const load = opc != 0;
            ir.rd = if (load) mapRdZr(rd) else @intCast(rd);
            ir.ra = if (s_bit != 0) @intCast(size) else 0;
            return @fromBackingInt(@intCast(@backingInt(op) + mode_off));
        }
    }

    // 4. Load/Store Pair (offset, non-temporal, pre, post)
    if ((word & 0x3a00_0000) == 0x2800_0000) {
        const mode_bits = (word >> 23) & 3;
        const mode_off: usize = switch (mode_bits) {
            0, 2 => 0, // non-temporal / signed offset
            3 => 1, // pre-index
            1 => 2, // post-index
            else => unreachable,
        };
        const opc = (word >> 30) & 3;
        const v_bit = ((word >> 26) & 1) != 0;
        const load = ((word >> 22) & 1) != 0;
        const rt2 = (word >> 10) & 31;
        ir.rn = mapRnSp(rn);
        if (v_bit) {
            if (opc > 2) return .cold;
            const scale: u3 = @intCast(2 + opc);
            ir.imm = sext(u64, (word >> 15) & 0x7f, 7) << scale;
            ir.rd = v_slot + @as(u8, @intCast(rd));
            ir.rm = v_slot + @as(u8, @intCast(rt2));
            const base = if (load) @backingInt(FastOp.vldp32_off) else @backingInt(FastOp.vstp32_off);
            return @fromBackingInt(@intCast(base + opc * 3 + mode_off));
        } else {
            if (opc == 3 or (opc == 1 and (!load or mode_bits == 0))) return .cold;
            // CONSTRAINED UNPREDICTABLE writeback with Rt == Rn or Rt2 == Rn: match reference via cold path.
            if (load and (mode_bits == 1 or mode_bits == 3) and (rd == rn or rt2 == rn) and rn != 31) return .cold;
            const scale: u3 = if (opc == 2) 3 else 2;
            ir.imm = sext(u64, (word >> 15) & 0x7f, 7) << scale;
            ir.rd = if (load) mapRdZr(rd) else @intCast(rd);
            ir.rm = if (load) mapRdZr(rt2) else @intCast(rt2);
            const base: FastOp = switch (opc) {
                0 => if (load) .ldp32_off else .stp32_off,
                1 => .ldpsw64_off,
                2 => if (load) .ldp64_off else .stp64_off,
                else => unreachable,
            };
            return @fromBackingInt(@intCast(@backingInt(base) + mode_off));
        }
    }

    // 5. Load Register (literal)
    if ((word & 0x3b00_0000) == 0x1800_0000) {
        const opc = (word >> 30) & 3;
        const v_bit = ((word >> 26) & 1) != 0;
        const rel = sext(i64, (word >> 5) & 0x7ffff, 19) * 4;
        ir.imm = @bitCast(@as(i64, @intCast(idx * 4)) + rel);
        if (v_bit) {
            if (opc > 2) return .cold;
            ir.rd = v_slot + @as(u8, @intCast(rd));
            return @fromBackingInt(@intCast(@backingInt(FastOp.vldr32_lit) + opc));
        } else {
            if (opc == 3) return .nop; // PRFM literal
            ir.rd = mapRdZr(rd);
            return @fromBackingInt(@intCast(@backingInt(FastOp.ldr32_lit) + opc));
        }
    }

    // 6. Ordered (LDAR/STLR), Exclusive (LDXR/LDAXR/STXR/STLXR), CAS
    if ((word & 0x3f00_0000) == 0x0800_0000) {
        const size = (word >> 30) & 3;
        const o2 = (word >> 23) & 1;
        const l = (word >> 22) & 1;
        const o1 = (word >> 21) & 1;
        const o0 = (word >> 15) & 1;
        const rt2 = (word >> 10) & 31;
        ir.rn = mapRnSp(rn);
        // LDAR / STLR: o2=1, o1=0, o0=1, rm=31, rt2=31
        if (o2 == 1 and o1 == 0 and o0 == 1 and rm == 31 and rt2 == 31) {
            ir.rd = if (l != 0) mapRdZr(rd) else @intCast(rd);
            return @fromBackingInt(@intCast((if (l != 0) @backingInt(FastOp.ldar8) else @backingInt(FastOp.stlr8)) + size));
        }
        // LDXR / LDAXR / STXR / STLXR: o2=0, o1=0, rt2=31
        if (o2 == 0 and o1 == 0 and rt2 == 31) {
            if (l != 0) {
                ir.rd = mapRdZr(rd);
                return @fromBackingInt(@intCast((if (o0 != 0) @backingInt(FastOp.ldaxr8) else @backingInt(FastOp.ldxr8)) + size));
            } else {
                ir.rd = @intCast(rd);
                ir.rm = mapRdZr(rm); // status reg Rs
                return @fromBackingInt(@intCast((if (o0 != 0) @backingInt(FastOp.stlxr8) else @backingInt(FastOp.stxr8)) + size));
            }
        }
        // CAS: o2=1, o1=1, rt2=31 -> 0x08a0_7c00
        if (o2 == 1 and o1 == 1 and rt2 == 31) {
            ir.rd = mapRdZr(rm); // output old value to Rs
            ir.rm = @intCast(rm); // input expected Rs
            ir.ra = @intCast(rd); // input new Rt
            return @fromBackingInt(@intCast(@backingInt(FastOp.cas8) + size));
        }
        // CASP: o2=0, o1=1, size < 2, rt2=31, even Rs/Rt < 30
        if (o2 == 0 and o1 == 1 and size < 2 and rt2 == 31 and (rm & 1) == 0 and (rd & 1) == 0 and rm < 30 and rd < 30) {
            ir.rm = @intCast(rm);
            ir.ra = @intCast(rd);
            return if (size == 1) .casp64 else .casp32;
        }
        return .cold;
    }

    // 7a. FEAT_LRCPC: LDAPR{B,H} (Rs must be 31)
    if ((word & 0x3fff_fc00) == 0x38bf_c000) {
        const size = (word >> 30) & 3;
        ir.rn = mapRnSp(rn);
        ir.rd = mapRdZr(rd);
        return @fromBackingInt(@intCast(@backingInt(FastOp.ldapr8) + size));
    }

    // 7b. FEAT_LRCPC2: LDAPUR* / STLUR*
    if ((word & 0x3f20_0c00) == 0x1900_0000) {
        const size = (word >> 30) & 3;
        const opc = (word >> 22) & 3;
        if ((size == 3 and opc >= 2) or (size == 2 and opc == 3)) return .cold;
        ir.rn = mapRnSp(rn);
        ir.imm = sext(u64, (word >> 12) & 0x1ff, 9);
        if (opc == 0) {
            ir.rd = @intCast(rd);
            return @fromBackingInt(@intCast(@backingInt(FastOp.stlur8) + size));
        }
        ir.rd = mapRdZr(rd);
        if (opc == 1) return @fromBackingInt(@intCast(@backingInt(FastOp.ldapur8) + size));
        return switch ((size << 2) | opc) {
            (0 << 2) | 3 => .ldapursb32,
            (0 << 2) | 2 => .ldapursb64,
            (1 << 2) | 3 => .ldapursh32,
            (1 << 2) | 2 => .ldapursh64,
            (2 << 2) | 2 => .ldapursw64,
            else => .cold,
        };
    }

    // 7. LSE Atomics: LDADD/LDCLR/LDEOR/LDSET/LDSMAX/LDSMIN/LDUMAX/LDUMIN/SWP
    if ((word & 0x3b20_0c00) == 0x3820_0000) {
        const size = (word >> 30) & 3;
        const v_bit = (word >> 26) & 1;
        const o3 = (word >> 15) & 1;
        const opc = (word >> 12) & 7;
        if (v_bit != 0) return .cold;
        ir.rn = mapRnSp(rn);
        ir.rd = mapRdZr(rd);
        ir.rm = @intCast(rm);
        if (o3 == 0) {
            return @fromBackingInt(@intCast(@backingInt(FastOp.ldadd8) + opc * 4 + size));
        } else if (opc == 0) {
            return @fromBackingInt(@intCast(@backingInt(FastOp.swp8) + size));
        }
        return .cold;
    }

    // 8. AdvSIMD LD1/ST1 (1..4 contiguous regs) and LD2/ST2 (2 regs) multiple structures
    if ((word & 0xbf20_0000) == 0x0c00_0000) {
        const q = (word >> 30) & 1;
        const post = ((word >> 23) & 1) != 0;
        const load = ((word >> 22) & 1) != 0;
        const opcode = (word >> 12) & 15;
        if (!post and rm != 0) return .cold;
        if (opcode == 8 or opcode == 4 or opcode == 0) { // LD2/ST2 (8), LD3/ST3 (4), LD4/ST4 (0)
            const size = (word >> 10) & 3;
            const a7 = arr7(size, q) orelse return .cold;
            const nregs: u32 = if (opcode == 8) 2 else if (opcode == 4) 3 else 4;
            if (rd + nregs > 32) return .cold;
            ir.rd = v_slot + @as(u8, @intCast(rd));
            ir.rn = mapRnSp(rn);
            ir.rm = @intCast(rm);
            const mode: usize = if (!post) 0 else if (rm == 31) 1 else 2;
            const base = switch (nregs) {
                2 => if (load) @backingInt(FastOp.vld2_8b_off) else @backingInt(FastOp.vst2_8b_off),
                3 => if (load) @backingInt(FastOp.vld3_8b_off) else @backingInt(FastOp.vst3_8b_off),
                else => if (load) @backingInt(FastOp.vld4_8b_off) else @backingInt(FastOp.vst4_8b_off),
            };
            return @fromBackingInt(@intCast(base + a7 * 3 + mode));
        }
        const count: u32 = switch (opcode) {
            7 => 1,
            10 => 2,
            6 => 3,
            2 => 4,
            else => return .cold,
        };
        if (rd + count > 32) return .cold;
        ir.rd = v_slot + @as(u8, @intCast(rd));
        ir.rn = mapRnSp(rn);
        ir.rm = @intCast(rm);
        const mode: usize = if (!post) 0 else if (rm == 31) 1 else 2;
        const base = if (load) @backingInt(FastOp.vld1_1_8b_off) else @backingInt(FastOp.vst1_1_8b_off);
        return @fromBackingInt(@intCast(base + ((count - 1) * 2 + q) * 3 + mode));
    }

    // 9. AdvSIMD LD1R (replicate single element to all lanes: off, post-imm, post-reg)
    if ((word & 0xbfff_f000) == 0x0d40_c000 or (word & 0xbfe0_f000) == 0x0dc0_c000) {
        const q = (word >> 30) & 1;
        const post = ((word >> 23) & 1) != 0;
        const size = (word >> 10) & 3;
        const arr = (size << 1) | q; // 0..7: 8b,16b,4h,8h,2s,4s,1d,2d
        ir.rd = v_slot + @as(u8, @intCast(rd));
        ir.rn = mapRnSp(rn);
        ir.rm = @intCast(rm);
        const mode: usize = if (!post) 0 else if (rm == 31) 1 else 2;
        return @fromBackingInt(@intCast(@backingInt(FastOp.vld1r_8b_off) + arr * 3 + mode));
    }

    // 10. AdvSIMD LD1..4 / ST1..4 single-element lane (B/H/S/D x off/post-imm/post-reg)
    if ((word & 0xbf00_0000) == 0x0d00_0000) {
        const q = (word >> 30) & 1;
        const post = ((word >> 23) & 1) != 0;
        const load = ((word >> 22) & 1) != 0;
        if (!post and rm != 0) return .cold;
        const opc3 = (word >> 13) & 7;
        const s_bit = (word >> 12) & 1;
        const sz2 = (word >> 10) & 3;
        const selem: u32 = (((opc3 & 1) << 1) | ((word >> 21) & 1)) + 1;
        const scale_raw = opc3 >> 1;
        var esz: usize = 0;
        var byte_off: u16 = 0;
        if (scale_raw == 0) {
            esz = 0;
            byte_off = @intCast((q << 3) | (s_bit << 2) | sz2);
        } else if (scale_raw == 1 and (sz2 & 1) == 0) {
            esz = 1;
            byte_off = @intCast(((q << 2) | (s_bit << 1) | (sz2 >> 1)) * 2);
        } else if (scale_raw == 2 and (sz2 & 2) == 0) {
            if ((sz2 & 1) == 0) {
                esz = 2;
                byte_off = @intCast(((q << 1) | s_bit) * 4);
            } else if (s_bit == 0) {
                esz = 3;
                byte_off = @intCast(q * 8);
            } else {
                return .cold;
            }
        } else {
            return .cold;
        }
        if (rd + selem > 32) return .cold;
        ir.rd = v_slot + @as(u8, @intCast(rd));
        ir.rn = mapRnSp(rn);
        ir.rm = @intCast(rm);
        ir.aux = @intCast(byte_off);
        if (selem == 1) {
            const mode: usize = if (!post) 0 else if (rm == 31) 1 else 2;
            const base = if (load) @backingInt(FastOp.vld1l_b_off) else @backingInt(FastOp.vst1l_b_off);
            return @fromBackingInt(@intCast(base + esz * 3 + mode));
        }
        // Use bits 1 & 2 (never bit 0 = ir_flag_inpage!): 0=off, 2=post-imm, 6=post-reg
        ir.flags = if (!post) 0 else if (rm == 31) 2 else 6;
        const base = switch (selem) {
            2 => if (load) @backingInt(FastOp.vld2l_b) else @backingInt(FastOp.vst2l_b),
            3 => if (load) @backingInt(FastOp.vld3l_b) else @backingInt(FastOp.vst3l_b),
            else => if (load) @backingInt(FastOp.vld4l_b) else @backingInt(FastOp.vst4l_b),
        };
        return @fromBackingInt(@intCast(base + esz));
    }

    return .cold;
}

fn integerMemBase(size: u32, opc: u32) ?FastOp {
    return switch (opc) {
        0 => switch (size) { // STR
            0 => .str8_off,
            1 => .str16_off,
            2 => .str32_off,
            3 => .str64_off,
            else => null,
        },
        1 => switch (size) { // LDR unsigned
            0 => .ldr8_off,
            1 => .ldr16_off,
            2 => .ldr32_off,
            3 => .ldr64_off,
            else => null,
        },
        2 => switch (size) { // LDRS 64-bit (PRFM handled by callers)
            0 => .ldrsb64_off,
            1 => .ldrsh64_off,
            2 => .ldrsw64_off,
            else => null,
        },
        3 => switch (size) { // LDRS 32-bit
            0 => .ldrsb32_off,
            1 => .ldrsh32_off,
            else => null,
        },
        else => null,
    };
}

inline fn arr7(size: u32, q: u32) ?usize {
    const raw = (size << 1) | q;
    if (raw < 6) return raw;
    if (raw == 7) return 6; // 2d (size=3, q=1)
    return null;
}

fn decodeFpSimd(word: u32, ir: *FastInsn) FastOp {
    const rd = word & 31;
    const rn = (word >> 5) & 31;
    const rm = (word >> 16) & 31;
    const ra = (word >> 10) & 31;
    const q = (word >> 30) & 1;
    const u = (word >> 29) & 1;
    const size = (word >> 22) & 3;

    // Default V-register slots
    ir.rd = v_slot + @as(u8, @intCast(rd));
    ir.rn = v_slot + @as(u8, @intCast(rn));
    ir.rm = v_slot + @as(u8, @intCast(rm));
    ir.ra = v_slot + @as(u8, @intCast(ra));

    // ---- 1. Scalar Floating-Point (bit 28..25 = 1111 -> 0x1e.../0x9e.../0x1f...) ----
    if ((word & 0x5e00_0000) == 0x1e00_0000) {
        const sf = (word >> 31) & 1;
        const s_bit = (word >> 29) & 1;
        const ftype = (word >> 22) & 3;
        const bit21 = (word >> 21) & 1;
        if (s_bit != 0) return .cold;

        // Scalar FP 3-source (FMADD/FMSUB/FNMADD/FNMSUB): bit 24 = 1
        if ((word & 0x0100_0000) != 0) {
            if (sf == 0 and ftype <= 1) {
                const o1 = (word >> 21) & 1;
                const o0 = (word >> 15) & 1;
                const idx_fma = (o1 << 1) | o0;
                return @fromBackingInt(@intCast(@backingInt(FastOp.fmadd_s) + idx_fma * 2 + ftype));
            }
            return .cold;
        }

        if (bit21 == 1 and sf == 0 and ftype <= 1) {
            // Scalar FP 2-source: bit 11..10 = 10
            if ((word & 0x0000_0c00) == 0x0000_0800) {
                const opcode = (word >> 12) & 15;
                return switch (opcode) {
                    0 => if (ftype == 0) .fmul_s else .fmul_d,
                    1 => if (ftype == 0) .fdiv_s else .fdiv_d,
                    2 => if (ftype == 0) .fadd_s else .fadd_d,
                    3 => if (ftype == 0) .fsub_s else .fsub_d,
                    4 => if (ftype == 0) .fmax_s else .fmax_d,
                    5 => if (ftype == 0) .fmin_s else .fmin_d,
                    6 => if (ftype == 0) .fmaxnm_s else .fmaxnm_d,
                    7 => if (ftype == 0) .fminnm_s else .fminnm_d,
                    8 => if (ftype == 0) .fnmul_s else .fnmul_d,
                    else => .cold,
                };
            }
            // Scalar FP conditional compare (FCCMP / FCCMPE): bit 11..10 = 01
            if ((word & 0x0000_0c00) == 0x0000_0400) {
                const cond = (word >> 12) & 15;
                ir.ra = @intCast(word & 15);
                const base = if (ftype == 0) @backingInt(FastOp.fccmp_s_eq) else @backingInt(FastOp.fccmp_d_eq);
                return @fromBackingInt(@intCast(base + cond));
            }
            // Scalar FP conditional select (FCSEL): bit 11..10 = 11
            if ((word & 0x0000_0c00) == 0x0000_0c00) {
                const cond = (word >> 12) & 15;
                const base = if (ftype == 0) @backingInt(FastOp.fcsel_s_eq) else @backingInt(FastOp.fcsel_d_eq);
                return @fromBackingInt(@intCast(base + cond));
            }
            // Scalar FP compare (FCMP / FCMPE): bit 15..10 = 001000, bit 2..0 = 0
            if ((word & 0x0000_fc07) == 0x0000_2000) {
                const opc2 = (word >> 3) & 3;
                if ((opc2 & 1) != 0) {
                    return if (ftype == 0) .fcmpz_s else .fcmpz_d;
                }
                return if (ftype == 0) .fcmp_s else .fcmp_d;
            }
            // Scalar FP immediate (FMOV imm): bit 12..5 = 0x80 (bit 12..10 = 100, bit 9..5 = 0)
            if ((word & 0x0000_1fe0) == 0x0000_1000) {
                const imm8 = (word >> 13) & 0xff;
                ir.imm = if (ftype == 0) decodeFpImm(imm8, false) else decodeFpImm(imm8, true);
                return if (ftype == 0) .fmov_imm_s else .fmov_imm_d;
            }
            // Scalar FP 1-source: bit 20..10 = opcode << 5 | 0x10 (bits 14..10 = 10000)
            if ((word & 0x0000_7c00) == 0x0000_4000) {
                const opcode = (word >> 15) & 0x3f;
                return switch (opcode) {
                    0 => if (ftype == 0) .fmov_s else .fmov_d,
                    1 => if (ftype == 0) .fabs_s else .fabs_d,
                    2 => if (ftype == 0) .fneg_s else .fneg_d,
                    3 => if (ftype == 0) .fsqrt_s else .fsqrt_d,
                    4 => if (ftype == 1) .fcvt_sd else .cold, // FCVT S, D
                    5 => if (ftype == 0) .fcvt_ds else .cold, // FCVT D, S
                    7 => if (ftype == 0) .fcvt_hs else .fcvt_hd, // FCVT H, S/D
                    8 => if (ftype == 0) .frintn_s else .frintn_d,
                    9 => if (ftype == 0) .frintp_s else .frintp_d,
                    10 => if (ftype == 0) .frintm_s else .frintm_d,
                    11 => if (ftype == 0) .frintz_s else .frintz_d,
                    12 => if (ftype == 0) .frinta_s else .frinta_d,
                    14 => if (ftype == 0) .frintx_s else .frintx_d,
                    15 => if (ftype == 0) .frinti_s else .frinti_d,
                    else => .cold,
                };
            }
        }
        // FCVT S, H (0x1ee2_4000) and FCVT D, H (0x1ee2_c000): ftype == 3
        if (bit21 == 1 and sf == 0 and ftype == 3 and (word & 0x0000_7c00) == 0x0000_4000) {
            const opcode = (word >> 15) & 0x3f;
            if (opcode == 4) return .fcvt_sh;
            if (opcode == 5) return .fcvt_dh;
        }

        // Scalar Fixed-Point FCVTZS / FCVTZU (float -> int with #fbits): bit 21 = 0, rmode = 3, opcode = 0|1
        if (bit21 == 0 and ftype <= 1 and (word & 0x001e_0000) == 0x0018_0000) {
            const scale: u32 = (word >> 10) & 0x3f;
            if (sf == 0 and scale < 32) return .cold;
            const fbits: u32 = 64 - scale;
            const is_u = ((word >> 16) & 1) != 0;
            ir.rd = mapRdZr(rd);
            ir.imm = if (ftype == 0)
                @as(u64, (127 + fbits) << 23)
            else
                (@as(u64, 1023 + fbits) << 52);
            const base = if (is_u) @backingInt(FastOp.fcvtzu_fix_ws) else @backingInt(FastOp.fcvtzs_fix_ws);
            return @fromBackingInt(@intCast(base + ftype * 2 + sf));
        }

        // Conversion between FP and Integer + FMOV GPR<->FP + FJCVTZS: bit 21 = 1, bit 15..10 = 0
        if (bit21 == 1 and (word & 0x0000_fc00) == 0) {
            const rmode = (word >> 19) & 3;
            const opcode = (word >> 16) & 7;
            // FJCVTZS Wd, Dn: 0x1e7e_0000
            if (sf == 0 and ftype == 1 and rmode == 3 and opcode == 6) {
                ir.rd = mapRdZr(rd);
                return .fjcvtzs;
            }
            // FMOV GPR <-> FP
            if ((opcode & 6) == 6) {
                const to_v = (opcode & 1) != 0;
                if (to_v) {
                    ir.rn = @intCast(rn);
                    if (sf == 0 and ftype == 0 and rmode == 0) return .fmov_sw;
                    if (sf == 1 and ftype == 1 and rmode == 0) return .fmov_dx;
                    if (sf == 1 and ftype == 2 and rmode == 1) return .fmov_d1x;
                } else {
                    ir.rd = mapRdZr(rd);
                    if (sf == 0 and ftype == 0 and rmode == 0) return .fmov_ws;
                    if (sf == 1 and ftype == 1 and rmode == 0) return .fmov_xd;
                    if (sf == 1 and ftype == 2 and rmode == 1) return .fmov_xd1;
                }
                return .cold;
            }
            if (ftype <= 1) {
                // SCVTF / UCVTF (int -> fp): rmode == 0, opcode 2 or 3
                if (rmode == 0 and (opcode == 2 or opcode == 3)) {
                    ir.rn = @intCast(rn);
                    const base = if (opcode == 2) @backingInt(FastOp.scvtf_sw) else @backingInt(FastOp.ucvtf_sw);
                    return @fromBackingInt(@intCast(base + ftype * 2 + sf));
                }
                // FCVT* (fp -> int): opcode 0 (signed) or 1 (unsigned)
                if (opcode <= 1) {
                    ir.rd = mapRdZr(rd);
                    const slot = ftype * 2 + sf;
                    if (rmode == 3) {
                        const base = if (opcode == 0) @backingInt(FastOp.fcvtzs_ws) else @backingInt(FastOp.fcvtzu_ws);
                        return @fromBackingInt(@intCast(base + slot));
                    }
                    if (opcode == 0) {
                        return switch (rmode) {
                            0 => @fromBackingInt(@intCast(@backingInt(FastOp.fcvtns_ws) + slot)),
                            1 => @fromBackingInt(@intCast(@backingInt(FastOp.fcvtps_ws) + slot)),
                            2 => @fromBackingInt(@intCast(@backingInt(FastOp.fcvtms_ws) + slot)),
                            else => .cold,
                        };
                    }
                    return switch (rmode) {
                        0 => @fromBackingInt(@intCast(@backingInt(FastOp.fcvtnu_ws) + slot)),
                        1 => @fromBackingInt(@intCast(@backingInt(FastOp.fcvtpu_ws) + slot)),
                        2 => @fromBackingInt(@intCast(@backingInt(FastOp.fcvtmu_ws) + slot)),
                        else => .cold,
                    };
                }
                // FCVTAS / FCVTAU: rmode == 0, opcode == 4 or 5
                if (rmode == 0 and (opcode == 4 or opcode == 5)) {
                    ir.rd = mapRdZr(rd);
                    const base = if (opcode == 4) @backingInt(FastOp.fcvtas_ws) else @backingInt(FastOp.fcvtau_ws);
                    return @fromBackingInt(@intCast(base + ftype * 2 + sf));
                }
            }
        }
        return .cold;
    }

    // ---- 2. Crypto (AES, SHA1, SHA256, SHA512, SHA3) ----
    // AES (AESE/AESD/AESMC/AESIMC): 0x4e28_4800..7800
    if ((word & 0xffff_cc00) == 0x4e28_4800) {
        const opc = (word >> 12) & 3;
        return @fromBackingInt(@intCast(@backingInt(FastOp.aese) + opc));
    }
    // SHA1/SHA256 3-reg: 0x5e00_0000
    if ((word & 0xffe0_8c00) == 0x5e00_0000) {
        const opc = (word >> 12) & 7;
        return switch (opc) {
            0 => .sha1c,
            1 => .sha1p,
            2 => .sha1m,
            3 => .sha1su0,
            4 => .sha256h,
            5 => .sha256h2,
            6 => .sha256su1,
            else => .cold,
        };
    }
    // SHA1/SHA256 2-reg: 0x5e28_0800
    if ((word & 0xffff_8c00) == 0x5e28_0800) {
        const opc = (word >> 12) & 7;
        return switch (opc) {
            0 => .sha1h,
            1 => .sha1su1,
            2 => .sha256su0,
            else => .cold,
        };
    }
    // SHA512/SHA3: 0xce60_8000 (SHA512H/H2/SU1, RAX1), 0xcec0_8000 (SHA512SU0), 0xce00_0000 (EOR3/BCAX)
    if ((word & 0xffe0_f000) == 0xce60_8000) {
        const opc = (word >> 10) & 3;
        return switch (opc) {
            0 => .sha512h,
            1 => .sha512h2,
            2 => .sha512su1,
            3 => .rax1,
            else => unreachable,
        };
    }
    if ((word & 0xffff_fc00) == 0xcec0_8000) return .sha512su0;
    if ((word & 0xffc0_8000) == 0xce00_0000) {
        const op0_c = (word >> 21) & 3;
        if (op0_c == 0) return .eor3;
        if (op0_c == 1) return .bcax;
        return .cold;
    }
    // FEAT_SHA3: XAR Vd.2D, Vn.2D, Vm.2D, #imm6
    if ((word & 0xffe0_0000) == 0xce80_0000) {
        ir.ra = @intCast((word >> 10) & 0x3f);
        return .xar;
    }

    // FEAT_RDM: SQRDMLAH / SQRDMLSH (vector, scalar, by element)
    if ((word & 0xbf20_f400) == 0x2e00_8400) {
        if (size != 1 and size != 2) return .cold;
        const sub_op = ((word >> 11) & 1) != 0;
        const idx4 = ((size - 1) << 1) | q;
        const base: FastOp = if (sub_op) .vsqrdmlsh_4h else .vsqrdmlah_4h;
        return @fromBackingInt(@intCast(@backingInt(base) + idx4));
    }
    if ((word & 0xff20_f400) == 0x7e00_8400) {
        if (size != 1 and size != 2) return .cold;
        const sub_op = ((word >> 11) & 1) != 0;
        const base: FastOp = if (sub_op) .ssqrdmlsh_h else .ssqrdmlah_h;
        return @fromBackingInt(@intCast(@backingInt(base) + (size - 1)));
    }
    if ((word & 0xbf00_d400) == 0x2f00_d000) {
        if (size != 1 and size != 2) return .cold;
        const sub_op = ((word >> 13) & 1) != 0;
        const h_bit = (word >> 11) & 1;
        const l_bit = (word >> 21) & 1;
        const m_bit = (word >> 20) & 1;
        if (size == 1) {
            ir.rm = v_slot + @as(u8, @intCast((word >> 16) & 0xf));
            ir.aux = @intCast(((h_bit << 2) | (l_bit << 1) | m_bit) * 2);
        } else {
            ir.aux = @intCast(((h_bit << 1) | l_bit) * 4);
        }
        const idx4 = ((size - 1) << 1) | q;
        const base: FastOp = if (sub_op) .vsqrdmlsh_e_4h else .vsqrdmlah_e_4h;
        return @fromBackingInt(@intCast(@backingInt(base) + idx4));
    }
    if ((word & 0xff00_d400) == 0x7f00_d000) {
        if (size != 1 and size != 2) return .cold;
        const sub_op = ((word >> 13) & 1) != 0;
        const h_bit = (word >> 11) & 1;
        const l_bit = (word >> 21) & 1;
        const m_bit = (word >> 20) & 1;
        if (size == 1) {
            ir.rm = v_slot + @as(u8, @intCast((word >> 16) & 0xf));
            ir.aux = @intCast(((h_bit << 2) | (l_bit << 1) | m_bit) * 2);
        } else {
            ir.aux = @intCast(((h_bit << 1) | l_bit) * 4);
        }
        const base: FastOp = if (sub_op) .ssqrdmlsh_e_h else .ssqrdmlah_e_h;
        return @fromBackingInt(@intCast(@backingInt(base) + (size - 1)));
    }

    // FEAT_DotProd: SDOT / UDOT (vector & by element)
    if ((word & 0x9f20_fc00) == 0x0e00_9400) {
        if (size != 2) return .cold;
        const base: FastOp = if (u != 0) .vudot_2s else .vsdot_2s;
        return @fromBackingInt(@intCast(@backingInt(base) + q));
    }
    if ((word & 0x9f00_f400) == 0x0f00_e000) {
        if (size != 2) return .cold;
        const h_bit = (word >> 11) & 1;
        const l_bit = (word >> 21) & 1;
        ir.aux = @intCast(((h_bit << 1) | l_bit) * 4);
        const base: FastOp = if (u != 0) .vudot_e_2s else .vsdot_e_2s;
        return @fromBackingInt(@intCast(@backingInt(base) + q));
    }

    // FEAT_FCMA: FCADD, FCMLA (vector & by element; f32/f64)
    if ((word & 0xbf20_ec00) == 0x2e00_e400) {
        if (size < 2 or (size == 3 and q == 0)) return .cold;
        const fa: usize = if (size == 3) 2 else q;
        const rot = (word >> 12) & 1;
        const base: FastOp = if (rot != 0) .vfcadd270_2s else .vfcadd90_2s;
        return @fromBackingInt(@intCast(@backingInt(base) + fa));
    }
    if ((word & 0xbf20_e400) == 0x2e00_c400) {
        if (size < 2 or (size == 3 and q == 0)) return .cold;
        const fa: usize = if (size == 3) 2 else q;
        const rot = (word >> 11) & 3;
        const base: FastOp = switch (rot) {
            0 => .vfcmla0_2s,
            1 => .vfcmla90_2s,
            2 => .vfcmla180_2s,
            else => .vfcmla270_2s,
        };
        return @fromBackingInt(@intCast(@backingInt(base) + fa));
    }
    if ((word & 0xbfc0_9400) == 0x2f80_1000) {
        const l_bit = (word >> 21) & 1;
        if (q == 0 or l_bit != 0) return .cold;
        const h_bit = (word >> 11) & 1;
        ir.aux = @intCast(h_bit * 8);
        const rot = (word >> 13) & 3;
        return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmla_e0_4s) + rot));
    }

    // AdvSIMD Scalar Pairwise ADDP Dd, Vn.2D: 0x5ef1_b800
    if ((word & 0xffff_fc00) == 0x5ef1_b800) return .saddp_d;
    // AdvSIMD Scalar Pairwise FADDP Sd/Dd: 0x7e30_d800 / 0x7e70_d800
    if ((word & 0xffbf_fc00) == 0x7e30_d800) return if (((word >> 22) & 1) != 0) .sfaddp_d else .sfaddp_s;
    // AdvSIMD Scalar FP Two-reg Misc: SCVTF/UCVTF/FCVTZS/FCVTZU (S/D)
    if ((word & 0xdfbf_fc00) == 0x5e21_d800) {
        const is_d = ((word >> 22) & 1) != 0;
        return if (u != 0) (if (is_d) .sucvtf_d else .sucvtf_s) else (if (is_d) .sscvtf_d else .sscvtf_s);
    }
    if ((word & 0xdfbf_fc00) == 0x5ea1_b800) {
        const is_d = ((word >> 22) & 1) != 0;
        return if (u != 0) (if (is_d) .sfcvtzu_d else .sfcvtzu_s) else (if (is_d) .sfcvtzs_d else .sfcvtzs_s);
    }
    // AdvSIMD Scalar FABD (S/D): 0x7ea0_d400 / 0x7ee0_d400
    if ((word & 0xffa0_fc00) == 0x7ea0_d400) return if (((word >> 22) & 1) != 0) .sfabd_d else .sfabd_s;
    // AdvSIMD Scalar FRECPE / FRSQRTE / FRECPX / FRECPS / FRSQRTS
    if ((word & 0xffbf_fc00) == 0x5ea1_d800) return if (((word >> 22) & 1) != 0) .sfrecpe_d else .sfrecpe_s;
    if ((word & 0xffbf_fc00) == 0x7ea1_d800) return if (((word >> 22) & 1) != 0) .sfrsqrte_d else .sfrsqrte_s;
    if ((word & 0xffbf_fc00) == 0x5ea1_f800) return if (((word >> 22) & 1) != 0) .sfrecpx_d else .sfrecpx_s;
    if ((word & 0xffa0_fc00) == 0x5e20_fc00) return if (((word >> 22) & 1) != 0) .sfrecps_d else .sfrecps_s;
    if ((word & 0xffa0_fc00) == 0x5ea0_fc00) return if (((word >> 22) & 1) != 0) .sfrsqrts_d else .sfrsqrts_s;
    // AdvSIMD Scalar FP multiply / FMA by element (FMLA, FMLS, FMUL): (word & 0xff80_3400) == 0x5f80_1000
    if ((word & 0xff80_3400) == 0x5f80_1000) {
        const opc4 = (word >> 12) & 15;
        if (opc4 == 1 or opc4 == 5 or opc4 == 9) {
            const is_double = ((word >> 22) & 1) != 0;
            const l_bit = (word >> 21) & 1;
            if (is_double and l_bit != 0) return .cold;
            const h_bit = (word >> 11) & 1;
            const lane: u8 = if (is_double) @intCast(h_bit) else @intCast((h_bit << 1) | l_bit);
            ir.aux = if (is_double) lane * 8 else lane * 4;
            const base: FastOp = switch (opc4) {
                1 => .sfmla_e_s,
                5 => .sfmls_e_s,
                9 => .sfmul_e_s,
                else => unreachable,
            };
            return @fromBackingInt(@intCast(@backingInt(base) + @as(usize, @intFromBool(is_double))));
        }
    }
    // AdvSIMD Vector FMAXV/FMINV/FMAXNMV/FMINNMV (4S only: Q=1, sz=0)
    if ((word & 0xff7f_cc00) == 0x6e30_c800) {
        const is_min = ((word >> 23) & 1) != 0;
        const is_num = ((word >> 12) & 3) == 0;
        if (is_num) return if (is_min) .vfminnmv_4s else .vfmaxnmv_4s;
        if (((word >> 12) & 3) == 3) return if (is_min) .vfminv_4s else .vfmaxv_4s;
    }
    // AdvSIMD Vector FCVTL/FCVTL2 (0x0e21_7800) & FCVTN/FCVTN2 (0x0e21_6800)
    if ((word & 0xbfbf_ec00) == 0x0e21_6800) {
        const is_long = ((word >> 12) & 1) != 0;
        const is_d = ((word >> 22) & 1) != 0;
        const idx4 = (@as(usize, @intFromBool(is_d)) << 1) | q;
        const base: FastOp = if (is_long) .vfcvtl_4s else .vfcvtn_4h;
        return @fromBackingInt(@intCast(@backingInt(base) + idx4));
    }

    // AdvSIMD FP multiply / FMA by element (FMLA, FMLS, FMUL): (word & 0xbf80_3400) == 0x0f80_1000
    if ((word & 0xbf80_3400) == 0x0f80_1000) {
        const opc4 = (word >> 12) & 15;
        if (opc4 == 1 or opc4 == 5 or opc4 == 9) {
            const is_double = ((word >> 22) & 1) != 0;
            const l_bit = (word >> 21) & 1;
            if (is_double and (q == 0 or l_bit != 0)) return .cold;
            const h_bit = (word >> 11) & 1;
            const lane: u8 = if (is_double) @intCast(h_bit) else @intCast((h_bit << 1) | l_bit);
            ir.aux = if (is_double) lane * 8 else lane * 4;
            const fa: usize = if (is_double) 2 else q;
            const base: FastOp = switch (opc4) {
                1 => .vfmla_e_2s,
                5 => .vfmls_e_2s,
                9 => .vfmul_e_2s,
                else => unreachable,
            };
            return @fromBackingInt(@intCast(@backingInt(base) + fa));
        }
    }

    // AdvSIMD Integer multiply / MAC / SQDMULH / widening by element
    if ((word & 0x9f00_0400) == 0x0f00_0000 and (size == 1 or size == 2)) {
        const opc4 = (word >> 12) & 15;
        const idx4 = ((size - 1) << 1) | q;
        const base: ?FastOp = if (u == 0) switch (opc4) {
            2 => .vsmlal_e_4h,
            6 => .vsmlsl_e_4h,
            8 => .vmul_e_4h,
            10 => .vsmull_e_4h,
            12 => .vsqdmulh_e_4h,
            13 => .vsqrdmulh_e_4h,
            else => null,
        } else switch (opc4) {
            0 => .vmla_e_4h,
            2 => .vumlal_e_4h,
            4 => .vmls_e_4h,
            6 => .vumlsl_e_4h,
            10 => .vumull_e_4h,
            else => null,
        };
        if (base) |b| {
            const h_bit = (word >> 11) & 1;
            const l_bit = (word >> 21) & 1;
            const m_bit = (word >> 20) & 1;
            if (size == 1) {
                ir.rm = v_slot + @as(u8, @intCast((word >> 16) & 0xf));
                ir.aux = @intCast(((h_bit << 2) | (l_bit << 1) | m_bit) * 2);
            } else {
                ir.aux = @intCast(((h_bit << 1) | l_bit) * 4);
            }
            return @fromBackingInt(@intCast(@backingInt(b) + idx4));
        }
    }

    // ---- 3. AdvSIMD NEON ----
    // AdvSIMD three different (PMULL/SADDL/UADDL/SADDW/UADDW/SSUBL/USUBL/SSUBW/USUBW/SMULL/UMULL/SMLAL/UMLAL/SMLSL/UMLSL)
    if ((word & 0x9f20_0c00) == 0x0e20_0000) {
        const opc = (word >> 12) & 15;
        // PMULL / PMULL2: u=0, opc=14
        if (u == 0 and opc == 14) {
            if (size == 0) return if (q != 0) .pmull2_16b else .pmull_8b;
            if (size == 3) return if (q != 0) .pmull2_1q else .pmull_1q;
            return .cold;
        }
        if (size <= 2) {
            const arr6 = (size << 1) | q;
            const base: ?FastOp = if (u == 0) switch (opc) {
                0 => .vsaddl_8b,
                1 => .vsaddw_8b,
                2 => .vssubl_8b,
                3 => .vssubw_8b,
                4 => .vaddhn_8b,
                5 => .vsabal_8b,
                6 => .vsubhn_8b,
                7 => .vsabdl_8b,
                8 => .vsmlal_8b,
                10 => .vsmlsl_8b,
                12 => .vsmull_8b,
                else => null,
            } else switch (opc) {
                0 => .vuaddl_8b,
                1 => .vuaddw_8b,
                2 => .vusubl_8b,
                3 => .vusubw_8b,
                4 => .vraddhn_8b,
                5 => .vuabal_8b,
                6 => .vrsubhn_8b,
                7 => .vuabdl_8b,
                8 => .vumlal_8b,
                10 => .vumlsl_8b,
                12 => .vumull_8b,
                else => null,
            };
            if (base) |b| return @fromBackingInt(@intCast(@backingInt(b) + arr6));
        }
        return .cold;
    }

    // AdvSIMD Scalar three same (SQADD/UQADD/SQSUB/UQSUB/ADD/SUB): bit 30=1, bit 28..24=11110, bit 21=1, bit 10=1
    if ((word & 0xdf20_0400) == 0x5e20_0400) {
        const opc = (word >> 11) & 31;
        if (u == 0) {
            if (opc == 1) return @fromBackingInt(@intCast(@backingInt(FastOp.ssqadd_b) + size));
            if (opc == 5) return @fromBackingInt(@intCast(@backingInt(FastOp.ssqsub_b) + size));
            if (opc == 16 and size == 3) return .sadd_d;
        } else {
            if (opc == 1) return @fromBackingInt(@intCast(@backingInt(FastOp.suqadd_b) + size));
            if (opc == 5) return @fromBackingInt(@intCast(@backingInt(FastOp.suqsub_b) + size));
            if (opc == 16 and size == 3) return .ssub_d;
        }
        return .cold;
    }

    // AdvSIMD three same: bit 28..24 = 01110, bit 21 = 1, bit 10 = 1
    if ((word & 0x9f20_0400) == 0x0e20_0400) {
        const opc = (word >> 11) & 31;
        // Bitwise ops (opc == 3): AND/BIC/ORR/ORN/EOR/BSL/BIT/BIF
        if (opc == 3) {
            const bit_op = (u << 2) | size;
            return @fromBackingInt(@intCast(@backingInt(FastOp.vand_8b) + bit_op * 2 + q));
        }
        // Vector FP three-same
        const sz_bit = (size >> 1) & 1;
        const f_arr: ?usize = if ((size & 1) == 0) (if (q != 0) @as(usize, 1) else 0) else if (q != 0) @as(usize, 2) else null;
        if (f_arr) |fa| {
            if (u == 0 and sz_bit == 0 and opc == 0x18) return @fromBackingInt(@intCast(@backingInt(FastOp.vfmaxnm_2s) + fa));
            if (u == 0 and sz_bit == 1 and opc == 0x18) return @fromBackingInt(@intCast(@backingInt(FastOp.vfminnm_2s) + fa));
            if (u == 0 and sz_bit == 0 and opc == 0x19) return @fromBackingInt(@intCast(@backingInt(FastOp.vfmla_2s) + fa));
            if (u == 0 and sz_bit == 1 and opc == 0x19) return @fromBackingInt(@intCast(@backingInt(FastOp.vfmls_2s) + fa));
            if (u == 0 and sz_bit == 0 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfadd_2s) + fa));
            if (u == 0 and sz_bit == 1 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfsub_2s) + fa));
            if (u == 1 and sz_bit == 0 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfaddp_2s) + fa));
            if (u == 1 and sz_bit == 1 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfabd_2s) + fa));
            if (u == 1 and sz_bit == 0 and opc == 0x1b) return @fromBackingInt(@intCast(@backingInt(FastOp.vfmul_2s) + fa));
            if (u == 0 and sz_bit == 0 and opc == 0x1c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmeq_2s) + fa));
            if (u == 1 and sz_bit == 0 and opc == 0x1c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmge_2s) + fa));
            if (u == 1 and sz_bit == 1 and opc == 0x1c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmgt_2s) + fa));
            if (u == 0 and sz_bit == 0 and opc == 0x1e) return @fromBackingInt(@intCast(@backingInt(FastOp.vfmax_2s) + fa));
            if (u == 0 and sz_bit == 1 and opc == 0x1e) return @fromBackingInt(@intCast(@backingInt(FastOp.vfmin_2s) + fa));
            if (u == 1 and sz_bit == 0 and opc == 0x1f) return @fromBackingInt(@intCast(@backingInt(FastOp.vfdiv_2s) + fa));
            if (u == 0 and sz_bit == 0 and opc == 0x1f) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrecps_2s) + fa));
            if (u == 0 and sz_bit == 1 and opc == 0x1f) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrsqrts_2s) + fa));
        }
        // Integer three-same
        if (u == 1 and opc == 19 and size == 0) return @fromBackingInt(@intCast(@backingInt(FastOp.vpmul_8b) + q));
        if (opc == 22 and (size == 1 or size == 2)) {
            const idx4 = ((size - 1) << 1) | q;
            return @fromBackingInt(@intCast(@backingInt(if (u == 0) FastOp.vsqdmulh_4h else FastOp.vsqrdmulh_4h) + idx4));
        }
        if (arr7(size, q)) |a7| {
            if (u == 0) {
                const v7: ?FastOp = switch (opc) {
                    1 => .vsqadd_8b,
                    5 => .vsqsub_8b,
                    6 => .vcmgt_8b,
                    7 => .vcmge_8b,
                    8 => .vsshl_8b,
                    9 => .vsqshl_8b,
                    10 => .vsrshl_8b,
                    11 => .vsqrshl_8b,
                    16 => .vadd_8b,
                    17 => .vcmtst_8b,
                    23 => .vaddp_8b,
                    else => null,
                };
                if (v7) |base| return @fromBackingInt(@intCast(@backingInt(base) + a7));
                if (a7 < 6) {
                    const v6: ?FastOp = switch (opc) {
                        0 => .vshadd_8b,
                        2 => .vsrhadd_8b,
                        4 => .vshsub_8b,
                        12 => .vsmax_8b,
                        13 => .vsmin_8b,
                        14 => .vsabd_8b,
                        15 => .vsaba_8b,
                        18 => .vmla_8b,
                        19 => .vmul_8b,
                        20 => .vsmaxp_8b,
                        21 => .vsminp_8b,
                        else => null,
                    };
                    if (v6) |base| return @fromBackingInt(@intCast(@backingInt(base) + a7));
                }
            } else {
                const v7: ?FastOp = switch (opc) {
                    1 => .vuqadd_8b,
                    5 => .vuqsub_8b,
                    6 => .vcmhi_8b,
                    7 => .vcmhs_8b,
                    8 => .vushl_8b,
                    9 => .vuqshl_8b,
                    10 => .vurshl_8b,
                    11 => .vuqrshl_8b,
                    16 => .vsub_8b,
                    17 => .vcmeq_8b,
                    else => null,
                };
                if (v7) |base| return @fromBackingInt(@intCast(@backingInt(base) + a7));
                if (a7 < 6) {
                    const v6: ?FastOp = switch (opc) {
                        0 => .vuhadd_8b,
                        2 => .vurhadd_8b,
                        4 => .vuhsub_8b,
                        12 => .vumax_8b,
                        13 => .vumin_8b,
                        14 => .vuabd_8b,
                        15 => .vuaba_8b,
                        18 => .vmls_8b,
                        20 => .vumaxp_8b,
                        21 => .vuminp_8b,
                        else => null,
                    };
                    if (v6) |base| return @fromBackingInt(@intCast(@backingInt(base) + a7));
                }
            }
        }
        return .cold;
    }

    // AdvSIMD two-reg misc: bit 28..24 = 01110, bit 21..17 = 10000, bit 11..10 = 10
    if ((word & 0x9f3e_0c00) == 0x0e20_0800) {
        const opc = (word >> 12) & 31;
        const arr_raw = (size << 1) | q;
        // Vector FP two-reg misc (unary, rounding, converts, zero-compares)
        const sz_bit = (size >> 1) & 1;
        const f_arr: ?usize = if ((size & 1) == 0) (if (q != 0) @as(usize, 1) else 0) else if (q != 0) @as(usize, 2) else null;
        if (f_arr) |fa| {
            if (opc == 0x0f and sz_bit == 1) {
                return @fromBackingInt(@intCast((if (u != 0) @backingInt(FastOp.vfneg_2s) else @backingInt(FastOp.vfabs_2s)) + fa));
            }
            if (u == 1 and opc == 0x1f and sz_bit == 1) return @fromBackingInt(@intCast(@backingInt(FastOp.vfsqrt_2s) + fa));
            if (sz_bit == 1) {
                if (u == 0 and opc == 0x0c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmgt0_2s) + fa));
                if (u == 1 and opc == 0x0c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmge0_2s) + fa));
                if (u == 0 and opc == 0x0d) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmeq0_2s) + fa));
                if (u == 1 and opc == 0x0d) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmle0_2s) + fa));
                if (u == 0 and opc == 0x0e) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcmlt0_2s) + fa));
                if (u == 0 and opc == 0x18) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrintp_2s) + fa));
                if (u == 0 and opc == 0x19) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrintz_2s) + fa));
                if (u == 1 and opc == 0x19) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrinti_2s) + fa));
                if (u == 0 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtps_2s) + fa));
                if (u == 1 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtpu_2s) + fa));
                if (u == 0 and opc == 0x1b) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtzs_2s) + fa));
                if (u == 1 and opc == 0x1b) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtzu_2s) + fa));
                if (u == 0 and opc == 0x1d) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrecpe_2s) + fa));
                if (u == 1 and opc == 0x1d) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrsqrte_2s) + fa));
            } else {
                if (u == 0 and opc == 0x18) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrintn_2s) + fa));
                if (u == 1 and opc == 0x18) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrinta_2s) + fa));
                if (u == 0 and opc == 0x19) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrintm_2s) + fa));
                if (u == 1 and opc == 0x19) return @fromBackingInt(@intCast(@backingInt(FastOp.vfrintx_2s) + fa));
                if (u == 0 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtns_2s) + fa));
                if (u == 1 and opc == 0x1a) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtnu_2s) + fa));
                if (u == 0 and opc == 0x1b) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtms_2s) + fa));
                if (u == 1 and opc == 0x1b) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtmu_2s) + fa));
                if (u == 0 and opc == 0x1c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtas_2s) + fa));
                if (u == 1 and opc == 0x1c) return @fromBackingInt(@intCast(@backingInt(FastOp.vfcvtau_2s) + fa));
                if (u == 0 and opc == 0x1d) return @fromBackingInt(@intCast(@backingInt(FastOp.vscvtf_2s) + fa));
                if (u == 1 and opc == 0x1d) return @fromBackingInt(@intCast(@backingInt(FastOp.vucvtf_2s) + fa));
            }
        }
        if (u == 0) {
            if (opc == 1 and size == 0) return @fromBackingInt(@intCast(@backingInt(FastOp.vrev16_8b) + q));
            if (opc == 5 and size == 0) return @fromBackingInt(@intCast(@backingInt(FastOp.vcnt_8b) + q));
            if (arr_raw < 6) {
                const v6: ?FastOp = switch (opc) {
                    0 => .vrev64_8b,
                    2 => .vsaddlp_8b,
                    4 => .vcls_8b,
                    6 => .vsadalp_8b,
                    18 => .vxtn_8b,
                    20 => .vsqxtn_8b,
                    else => null,
                };
                if (v6) |base| return @fromBackingInt(@intCast(@backingInt(base) + arr_raw));
            }
            if (arr7(size, q)) |a7| {
                const v7: ?FastOp = switch (opc) {
                    8 => .vcmgt0_8b,
                    9 => .vcmeq0_8b,
                    10 => .vcmlt0_8b,
                    11 => .vabs_8b,
                    else => null,
                };
                if (v7) |base| return @fromBackingInt(@intCast(@backingInt(base) + a7));
            }
        } else {
            if (opc == 5 and size == 0) return @fromBackingInt(@intCast(@backingInt(FastOp.vnot_8b) + q));
            if (opc == 5 and size == 1) return @fromBackingInt(@intCast(@backingInt(FastOp.vrbit_8b) + q));
            if (opc == 0 and arr_raw < 4) return @fromBackingInt(@intCast(@backingInt(FastOp.vrev32_8b) + arr_raw));
            if (arr_raw < 6) {
                const v6: ?FastOp = switch (opc) {
                    2 => .vuaddlp_8b,
                    4 => .vclz_8b,
                    6 => .vuadalp_8b,
                    18 => .vsqxtun_8b,
                    19 => .vshll_8b,
                    20 => .vuqxtn_8b,
                    else => null,
                };
                if (v6) |base| return @fromBackingInt(@intCast(@backingInt(base) + arr_raw));
            }
            if (arr7(size, q)) |a7| {
                const v7: ?FastOp = switch (opc) {
                    8 => .vcmge0_8b,
                    9 => .vcmle0_8b,
                    11 => .vneg_8b,
                    else => null,
                };
                if (v7) |base| return @fromBackingInt(@intCast(@backingInt(base) + a7));
            }
        }
        return .cold;
    }

    // AdvSIMD across lanes: bit 28..24 = 01110, bit 21..17 = 11000, bit 11..10 = 10
    if ((word & 0x9f3e_0c00) == 0x0e30_0800) {
        const opc = (word >> 12) & 31;
        const arr = (size << 1) | q;
        const v5_idx: usize = if (arr == 5) 4 else if (arr < 4) arr else return .cold;
        const base: ?FastOp = if (u == 0) switch (opc) {
            3 => .vsaddlv_8b,
            10 => .vsmaxv_8b,
            26 => .vsminv_8b,
            27 => .vaddv_8b,
            else => null,
        } else switch (opc) {
            3 => .vuaddlv_8b,
            10 => .vumaxv_8b,
            26 => .vuminv_8b,
            else => null,
        };
        if (base) |b| return @fromBackingInt(@intCast(@backingInt(b) + v5_idx));
        return .cold;
    }

    // AdvSIMD permute (UZP1/TRN1/ZIP1/UZP2/TRN2/ZIP2): bit 28..24 = 01110, bit 21 = 0, bit 15 = 0, bit 11..10 = 10
    if ((word & 0xbf20_8c00) == 0x0e00_0800) {
        const opc = (word >> 12) & 7;
        const a7 = arr7(size, q) orelse return .cold;
        const base: ?FastOp = switch (opc) {
            1 => .vuzp1_8b,
            2 => .vtrn1_8b,
            3 => .vzip1_8b,
            5 => .vuzp2_8b,
            6 => .vtrn2_8b,
            7 => .vzip2_8b,
            else => null,
        };
        if (base) |b| return @fromBackingInt(@intCast(@backingInt(b) + a7));
        return .cold;
    }

    // AdvSIMD EXT: bit 28..24 = 11100 (0x2e00_0000), size == 0
    if ((word & 0xbf20_8400) == 0x2e00_0000 and size == 0) {
        const imm4 = (word >> 11) & 15;
        if (q == 0 and imm4 >= 8) return .cold;
        ir.ra = @intCast(imm4);
        return if (q != 0) .vext_16b else .vext_8b;
    }

    // AdvSIMD TBL / TBX: 0x0e00_0000, bit 21 = 0, bit 15 = 0, bit 11..10 = 00
    if ((word & 0xbf20_8c00) == 0x0e00_0000 and size == 0) {
        const len = (word >> 13) & 3;
        const is_tbx = (word >> 12) & 1;
        if (rn + len > 31) return .cold;
        const base = if (is_tbx != 0) @backingInt(FastOp.vtbx1_8b) else @backingInt(FastOp.vtbl1_8b);
        return @fromBackingInt(@intCast(base + len * 2 + q));
    }

    // AdvSIMD Copy (DUP/INS/UMOV/SMOV): bit 28..21 = 01110000, bit 15 = 0, bit 10 = 1
    if ((word & 0x9fe0_8400) == 0x0e00_0400) {
        const imm5 = (word >> 16) & 31;
        const imm4 = (word >> 11) & 15;
        if ((imm5 & 15) == 0) return .cold;
        const esz: u32 = @ctz(imm5);
        ir.ra = @intCast((imm5 >> @intCast(esz + 1)) << @intCast(esz));
        if (u != 0) {
            if (q == 0) return .cold;
            ir.rm = @intCast((imm4 >> @intCast(esz)) << @intCast(esz));
            return @fromBackingInt(@intCast(@backingInt(FastOp.vinse_b) + esz));
        }
        switch (imm4) {
            0 => return if (arr7(esz, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vdupe_8b) + a7)) else .cold,
            1 => {
                ir.rn = @intCast(rn);
                return if (arr7(esz, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vdupg_8b) + a7)) else .cold;
            },
            3 => {
                if (q == 0) return .cold;
                ir.rn = @intCast(rn);
                return @fromBackingInt(@intCast(@backingInt(FastOp.vinsg_b) + esz));
            },
            5 => {
                ir.rd = mapRdZr(rd);
                return switch ((esz << 1) | q) {
                    0 => .vsmov_bw,
                    1 => .vsmov_bx,
                    2 => .vsmov_hw,
                    3 => .vsmov_hx,
                    5 => .vsmov_sx,
                    else => .cold,
                };
            },
            7 => {
                if (q != @as(u32, @intFromBool(esz == 3))) return .cold;
                ir.rd = mapRdZr(rd);
                return @fromBackingInt(@intCast(@backingInt(FastOp.vumov_b) + esz));
            },
            else => return .cold,
        }
    }

    // AdvSIMD Scalar Copy (DUP Sd, Vn[idx]): 0x5e00_0400
    if ((word & 0xffe0_fc00) == 0x5e00_0400) {
        const imm5 = (word >> 16) & 31;
        if ((imm5 & 15) == 0) return .cold;
        const esz: u32 = @ctz(imm5);
        ir.ra = @intCast((imm5 >> @intCast(esz + 1)) << @intCast(esz));
        return @fromBackingInt(@intCast(@backingInt(FastOp.vdups_b) + esz));
    }

    // AdvSIMD Modified Immediate (MOVI/MVNI/ORRI/BICI): bit 28..23 = 011110, bit 22..19 = 0000, bit 10 = 1
    if ((word & 0x9ff8_0c00) == 0x0f00_0400) {
        const cmode = (word >> 12) & 15;
        const imm8 = (((word >> 16) & 7) << 5) | ((word >> 5) & 31);
        if (cmode == 14 and u == 1) {
            // MOVI Vd.2D (q=1) or MOVI Dd (q=0): each bit of imm8 expands to 0x00 or 0xff byte
            var v64: u64 = 0;
            for (0..8) |b| {
                if (((imm8 >> @intCast(b)) & 1) != 0) v64 |= @as(u64, 0xff) << @intCast(b * 8);
            }
            ir.imm = v64;
            return if (q != 0) .vmovi_2d else .vmovi_d;
        }
        if (cmode == 15) {
            // FMOV Vd.2S/4S, #imm (u=0) or FMOV Vd.2D, #imm (u=1, q=1)
            if (u == 0) {
                ir.imm = decodeFpImm(imm8, false) << 32;
                return @fromBackingInt(@intCast(@backingInt(FastOp.vmovi_8b) + q));
            }
            if (q != 0) {
                ir.imm = decodeFpImm(imm8, true);
                return .vmovi_2d;
            }
            return .cold;
        }
        const c3 = cmode >> 1;
        var val: u32 = 0;
        if (c3 <= 3) {
            val = imm8 << @intCast(8 * c3);
        } else if (c3 <= 5) {
            val = (imm8 << @intCast(8 * (c3 - 4))) * 0x0001_0001;
        } else if (c3 == 6) {
            val = if ((cmode & 1) != 0) ((imm8 << 16) | 0xffff) else ((imm8 << 8) | 0xff);
        } else if (cmode == 14 and u == 0) {
            val = imm8 * 0x0101_0101;
        } else {
            return .cold;
        }
        var base: FastOp = .vmovi_8b;
        if (c3 <= 5 and (cmode & 1) != 0) {
            base = if (u != 0) .vandi_8b else .vorri_8b;
            if (u != 0) val = ~val;
        } else if (u != 0 and c3 <= 6) {
            val = ~val;
        }
        ir.imm = (@as(u64, val) << 32);
        return @fromBackingInt(@intCast(@backingInt(base) + q));
    }

    // AdvSIMD Shift by Immediate (SHL, SSHR, USHR, SSRA, USRA, SHRN, SSHLL, USHLL)
    if ((word & 0x9f80_0400) == 0x0f00_0400) {
        const immh = (word >> 19) & 15;
        if (immh == 0) return .cold;
        const imm7 = (word >> 16) & 127;
        const esize_log: u32 = 31 - @clz(immh);
        const esize: u32 = @as(u32, 8) << @intCast(esize_log);
        const right: u8 = @truncate(imm7 -% 2 * esize);
        const left: u8 = @truncate(imm7 -% esize);
        const arr_raw = (esize_log << 1) | q;
        const opc = (u << 5) | ((word >> 11) & 31);
        return switch (opc) {
            0x00 => blk: { // SSHR
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vshls_8b) + a7)) else .cold;
            },
            0x20 => blk: { // USHR
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vshlu_8b) + a7)) else .cold;
            },
            0x02 => blk: { // SSRA
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vsras_8b) + a7)) else .cold;
            },
            0x22 => blk: { // USRA
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vsrau_8b) + a7)) else .cold;
            },
            0x04 => blk: { // SRSHR
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vsrshl_imm_8b) + a7)) else .cold;
            },
            0x24 => blk: { // URSHR
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vurshl_imm_8b) + a7)) else .cold;
            },
            0x06 => blk: { // SRSRA
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vsrsra_8b) + a7)) else .cold;
            },
            0x26 => blk: { // URSRA
                ir.ra = right;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vursra_8b) + a7)) else .cold;
            },
            0x28 => blk: { // SRI
                const shift: u32 = 2 * esize - imm7;
                const low_bits: u32 = esize - shift;
                const ins_mask: u64 = if (low_bits == 0) 0 else (@as(u64, 1) << @intCast(low_bits)) - 1;
                ir.ra = right;
                ir.imm = replicateLaneMask(esize, ~ins_mask);
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vsri_8b) + a7)) else .cold;
            },
            0x0a => blk: { // SHL
                ir.ra = left;
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vshlu_8b) + a7)) else .cold;
            },
            0x2a => blk: { // SLI
                const shift: u32 = imm7 - esize;
                const keep_mask: u64 = if (shift == 0) 0 else (@as(u64, 1) << @intCast(shift)) - 1;
                ir.ra = left;
                ir.imm = replicateLaneMask(esize, keep_mask);
                break :blk if (arr7(esize_log, q)) |a7| @fromBackingInt(@intCast(@backingInt(FastOp.vsli_8b) + a7)) else .cold;
            },
            0x10 => blk: { // SHRN/SHRN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vshrn_8b) + arr_raw)) else .cold;
            },
            0x11 => blk: { // RSHRN/RSHRN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vrshrn_8b) + arr_raw)) else .cold;
            },
            0x12 => blk: { // SQSHRN/SQSHRN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vsqshrn_8b) + arr_raw)) else .cold;
            },
            0x13 => blk: { // SQRSHRN/SQRSHRN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vsqrshrn_8b) + arr_raw)) else .cold;
            },
            0x30 => blk: { // SQSHRUN/SQSHRUN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vsqshrun_8b) + arr_raw)) else .cold;
            },
            0x31 => blk: { // SQRSHRUN/SQRSHRUN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vsqrshrun_8b) + arr_raw)) else .cold;
            },
            0x32 => blk: { // UQSHRN/UQSHRN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vuqshrn_8b) + arr_raw)) else .cold;
            },
            0x33 => blk: { // UQRSHRN/UQRSHRN2
                ir.ra = right;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vuqrshrn_8b) + arr_raw)) else .cold;
            },
            0x14 => blk: { // SSHLL/SSHLL2
                ir.ra = left;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vsshll_8b) + arr_raw)) else .cold;
            },
            0x34 => blk: { // USHLL/USHLL2
                ir.ra = left;
                break :blk if (arr_raw < 6) @fromBackingInt(@intCast(@backingInt(FastOp.vushll_8b) + arr_raw)) else .cold;
            },
            else => .cold,
        };
    }

    return .cold;
}

pub const HostSimdCaps = packed struct(u16) {
    aes: bool = false,
    pmull: bool = false,
    sha1: bool = false,
    sha2: bool = false,
    sha3: bool = false,
    sha512: bool = false,
    rdm: bool = false,
    dotprod: bool = false,
    fcma: bool = false,
    jscvt: bool = false,
    _pad: u6 = 0,
};

pub const NativeFpSimdKind = enum(u8) {
    pure_v,
    gpr_to_v,
    v_to_gpr,
};

/// Classifies an allocated `(op0 & 7) == 7` Scalar FP / AdvSIMD / Crypto word
/// for 1:1 native ARM64 JIT emission (`Arm64Jit`) when hardware `FPCR` mirrors
/// `cpu.fpcr & 0x07c0_0000`. Reuses `decodeFpSimd`'s `isa-diff`-verified decode.
pub fn classifyNativeFpSimd(word: u32, caps: HostSimdCaps) ?NativeFpSimdKind {
    // Scalar fixed-point SCVTF / UCVTF (int -> float with #fbits):
    // sf_0_0_11110_ftype_0_00_01x_scale_Rn_Rd -> bits [30:24]=0011110, [21]=0, [20:19]=00, [18:17]=01
    if ((word & 0x7f3e_0000) == 0x1e02_0000) {
        const ftype = (word >> 22) & 3;
        const sf = (word >> 31) & 1;
        const scale = (word >> 10) & 0x3f;
        if (ftype <= 1 and !(sf == 0 and scale < 32)) {
            return .gpr_to_v;
        }
    }

    var ir: FastInsn = .{};
    const op = decodeFpSimd(word, &ir);
    if (op == .cold) return null;

    switch (op) {
        .aese, .aesd, .aesmc, .aesimc => if (!caps.aes) return null,
        .pmull_1q, .pmull2_1q => if (!caps.pmull) return null,
        .sha1c, .sha1p, .sha1m, .sha1su0, .sha1h, .sha1su1 => if (!caps.sha1) return null,
        .sha256h, .sha256h2, .sha256su0, .sha256su1 => if (!caps.sha2) return null,
        .sha512h, .sha512h2, .sha512su0, .sha512su1 => if (!caps.sha512) return null,
        .eor3, .bcax, .rax1, .xar => if (!caps.sha3) return null,
        .vsqrdmlah_4h, .vsqrdmlah_8h, .vsqrdmlah_2s, .vsqrdmlah_4s,
        .vsqrdmlsh_4h, .vsqrdmlsh_8h, .vsqrdmlsh_2s, .vsqrdmlsh_4s,
        .ssqrdmlah_h, .ssqrdmlah_s, .ssqrdmlsh_h, .ssqrdmlsh_s,
        .vsqrdmlah_e_4h, .vsqrdmlah_e_8h, .vsqrdmlah_e_2s, .vsqrdmlah_e_4s,
        .vsqrdmlsh_e_4h, .vsqrdmlsh_e_8h, .vsqrdmlsh_e_2s, .vsqrdmlsh_e_4s,
        .ssqrdmlah_e_h, .ssqrdmlah_e_s, .ssqrdmlsh_e_h, .ssqrdmlsh_e_s => if (!caps.rdm) return null,
        .vsdot_2s, .vsdot_4s, .vudot_2s, .vudot_4s,
        .vsdot_e_2s, .vsdot_e_4s, .vudot_e_2s, .vudot_e_4s => if (!caps.dotprod) return null,
        .vfcadd90_2s, .vfcadd90_4s, .vfcadd90_2d,
        .vfcadd270_2s, .vfcadd270_4s, .vfcadd270_2d,
        .vfcmla0_2s, .vfcmla0_4s, .vfcmla0_2d,
        .vfcmla90_2s, .vfcmla90_4s, .vfcmla90_2d,
        .vfcmla180_2s, .vfcmla180_4s, .vfcmla180_2d,
        .vfcmla270_2s, .vfcmla270_4s, .vfcmla270_2d,
        .vfcmla_e0_4s, .vfcmla_e90_4s, .vfcmla_e180_4s, .vfcmla_e270_4s => if (!caps.fcma) return null,
        .fjcvtzs => {
            if (!caps.jscvt) return null;
            // Apple Silicon has a hardware erratum on FJCVTZS +subnormal with FPCR.FZ=1.
            if (comptime builtin.target.os.tag.isDarwin()) return null;
        },
        else => {},
    }

    return switch (op) {
        .fcvtzs_fix_ws,
        .fcvtzs_fix_xs,
        .fcvtzs_fix_wd,
        .fcvtzs_fix_xd,
        .fcvtzu_fix_ws,
        .fcvtzu_fix_xs,
        .fcvtzu_fix_wd,
        .fcvtzu_fix_xd,
        .fjcvtzs,
        .fmov_ws,
        .fmov_xd,
        .fmov_xd1,
        .fcvtzs_ws,
        .fcvtzs_xs,
        .fcvtzs_wd,
        .fcvtzs_xd,
        .fcvtzu_ws,
        .fcvtzu_xs,
        .fcvtzu_wd,
        .fcvtzu_xd,
        .fcvtns_ws,
        .fcvtns_xs,
        .fcvtns_wd,
        .fcvtns_xd,
        .fcvtps_ws,
        .fcvtps_xs,
        .fcvtps_wd,
        .fcvtps_xd,
        .fcvtms_ws,
        .fcvtms_xs,
        .fcvtms_wd,
        .fcvtms_xd,
        .fcvtnu_ws,
        .fcvtnu_xs,
        .fcvtnu_wd,
        .fcvtnu_xd,
        .fcvtpu_ws,
        .fcvtpu_xs,
        .fcvtpu_wd,
        .fcvtpu_xd,
        .fcvtmu_ws,
        .fcvtmu_xs,
        .fcvtmu_wd,
        .fcvtmu_xd,
        .fcvtas_ws,
        .fcvtas_xs,
        .fcvtas_wd,
        .fcvtas_xd,
        .fcvtau_ws,
        .fcvtau_xs,
        .fcvtau_wd,
        .fcvtau_xd,
        .vsmov_bw,
        .vsmov_bx,
        .vsmov_hw,
        .vsmov_hx,
        .vsmov_sx,
        .vumov_b,
        .vumov_h,
        .vumov_s,
        .vumov_d,
        => .v_to_gpr,

        .fmov_sw,
        .fmov_dx,
        .fmov_d1x,
        .scvtf_sw,
        .scvtf_sx,
        .scvtf_dw,
        .scvtf_dx,
        .ucvtf_sw,
        .ucvtf_sx,
        .ucvtf_dw,
        .ucvtf_dx,
        .vdupg_8b,
        .vdupg_16b,
        .vdupg_4h,
        .vdupg_8h,
        .vdupg_2s,
        .vdupg_4s,
        .vdupg_2d,
        .vinsg_b,
        .vinsg_h,
        .vinsg_s,
        .vinsg_d,
        => .gpr_to_v,

        else => .pure_v,
    };
}

test "classifyNativeFpSimd handles high GPRs x17..x31 and FCMP/FCCMP" {
    const caps: HostSimdCaps = .{};
    // FMOV x19, d0 (0x9e66_0013) and UMOV x19, v0.d[0] (0x4e08_3c13) must be .v_to_gpr even for rd >= v_slot (17).
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .v_to_gpr), classifyNativeFpSimd(0x9e66_0013, caps));
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .v_to_gpr), classifyNativeFpSimd(0x4e08_3c13, caps));
    // FCVTZS x30, d0 (0x9e78_001e) and FCVTZS xzr, d0 (0x9e78_001f) -> .v_to_gpr
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .v_to_gpr), classifyNativeFpSimd(0x9e78_001e, caps));
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .v_to_gpr), classifyNativeFpSimd(0x9e78_001f, caps));
    // FMOV d0, x19 (0x9e67_0260) and DUP v0.2d, x25 (0x4e08_0f20) -> .gpr_to_v
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .gpr_to_v), classifyNativeFpSimd(0x9e67_0260, caps));
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .gpr_to_v), classifyNativeFpSimd(0x4e08_0f20, caps));
    // FCMP d0, d1 (0x1e61_2000) and FCCMP d0, d1, #0, eq (0x1e61_0400) -> .pure_v (never .v_to_gpr!)
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .pure_v), classifyNativeFpSimd(0x1e61_2000, caps));
    try std.testing.expectEqual(@as(?NativeFpSimdKind, .pure_v), classifyNativeFpSimd(0x1e61_0400, caps));
}

fn replicateLaneMask(esize: u32, lane_mask: u64) u64 {
    return switch (esize) {
        8 => (lane_mask & 0xff) *% 0x0101_0101_0101_0101,
        16 => (lane_mask & 0xffff) *% 0x0001_0001_0001_0001,
        32 => (lane_mask & 0xffff_ffff) *% 0x0000_0001_0000_0001,
        64 => lane_mask,
        else => unreachable,
    };
}
