#if defined(__aarch64__)

#include "aarch64_fast_layout.h"

.arch armv8.4-a+crc+lse+aes+sha2+sha3

#ifdef __APPLE__
#define SYM(name) _##name
#define RODATA .section __TEXT,__const
#else
#define SYM(name) name
#define RODATA .section .rodata
#endif

.text
.p2align 4
.globl SYM(tinyarm_fast_run)
#ifdef __APPLE__
.private_extern SYM(tinyarm_fast_run)
#endif
SYM(tinyarm_fast_run):
    .cfi_startproc
    stp x29, x30, [sp, #-112]!
    .cfi_def_cfa_offset 112
    .cfi_offset x29, -112
    .cfi_offset x30, -104
    mov x29, sp
    .cfi_def_cfa x29, 112
    stp x19, x20, [sp, #16]
    .cfi_offset x19, -96
    .cfi_offset x20, -88
    stp x21, x22, [sp, #32]
    .cfi_offset x21, -80
    .cfi_offset x22, -72
    stp x23, x24, [sp, #48]
    .cfi_offset x23, -64
    .cfi_offset x24, -56
    stp x25, x26, [sp, #64]
    .cfi_offset x25, -48
    .cfi_offset x26, -40
    stp x27, x28, [sp, #80]
    .cfi_offset x27, -32
    .cfi_offset x28, -24
    mrs x9, fpcr
    str w9, [sp, #96]
    str w9, [sp, #104]

    mov x19, x0
    adr x24, Lfast_base
    b Lresolve

.macro SYNC_GUEST_FPCR
    ldr w9, [x19, #FS_FPCR]
    and w9, w9, #0x07c00000
    ldr w10, [sp, #104]
    cmp w9, w10
    b.eq 97f
    msr fpcr, x9
    str w9, [sp, #104]
97:
.endmacro

.macro RESTORE_HOST_FPCR
    ldr w9, [sp, #96]
    ldr w10, [sp, #104]
    cmp w9, w10
    b.eq 96f
    msr fpcr, x9
    str w9, [sp, #104]
96:
.endmacro

/* ============================================================================
 * Core Macros
 * ============================================================================ */

.macro DISPATCH
    ldrh w16, [x20, #IR_OFFSET]
    add x16, x24, w16, uxtw #2
    br x16
.endmacro

.macro NEXT n=1
    ldrh w16, [x20, #(IR_SIZE * \n + IR_OFFSET)]
    add x20, x20, #(IR_SIZE * \n)
    add x16, x24, w16, uxtw #2
    br x16
.endmacro

.macro READ_X dst, field, index=w9
    ldrb \index, [x20, #\field]
    ldr \dst, [x19, \index, uxtw #3]
.endmacro

.macro WRITE_X src, field=IR_RD, index=w9
    ldrb \index, [x20, #\field]
    str \src, [x19, \index, uxtw #3]
.endmacro

.macro COMMIT_STATE
    mrs x9, nzcv
    str w9, [x19, #FS_NZCV]
    and w9, w28, #RAS_MASK
    str w9, [x19, #FS_RAS_SP]
    asr x9, x28, #12
    add w9, w9, #1
    str w9, [x19, #FS_BUDGET]
    str x26, [x19, #FS_CUR_VA]
    str x25, [x19, #FS_CUR_INSNS]
.endmacro

/* Compute PC of current IR (x20) into x9 */
.macro CUR_PC dst=x9
    sub \dst, x20, x25
    add \dst, x26, \dst, lsr #2
.endmacro

/* Update FS_RETIRED from x20 - FS_RUN_START (used only in exact mode) */
.macro ACCOUNT_RUN extra=0
    tbz x27, #FLAG_EXACT, 99f
    ldr x9, [x19, #FS_RUN_START]
    sub x9, x20, x9
    lsr x9, x9, #4
.if \extra != 0
    add x9, x9, #\extra
.endif
    ldr x10, [x19, #FS_RETIRED]
    add x10, x10, x9
    str x10, [x19, #FS_RETIRED]
99:
.endmacro

/* ============================================================================
 * Base & Control Flow
 * ============================================================================ */

Lfast_base:
/* Offset 0: Lcold */
Lcold:
    ACCOUNT_RUN 0
    CUR_PC x13
    str x13, [x19, #FS_PC]
    COMMIT_STATE
    RESTORE_HOST_FPCR
    mov x0, x19
    mov x1, x20
    bl SYM(tinyarm_fast_cold)
    cbz x0, Lexit
    b Lreload

/* Ultra-fast SoftTLB refill stubs: x12 = faulting VA, x19..x28 preserved by C ABI! */
Ltlb_miss_r:
    tbnz x27, #FLAG_EXACT, Lcold
    mrs x15, nzcv
    str x15, [sp, #-16]!
    mov x0, x19
    mov x1, x12
    mov w2, #0
    bl SYM(tinyarm_fast_tlb_refill)
    ldr x15, [sp], #16
    msr nzcv, x15
    cbnz w0, Lcold
    DISPATCH

Ltlb_miss_w:
    tbnz x27, #FLAG_EXACT, Lcold
    mrs x15, nzcv
    str x15, [sp, #-16]!
    mov x0, x19
    mov x1, x12
    mov w2, #1
    bl SYM(tinyarm_fast_tlb_refill)
    ldr x15, [sp], #16
    msr nzcv, x15
    cbnz w0, Lcold
    DISPATCH

Lbudget_stop:
    ACCOUNT_RUN 0
    CUR_PC x13
    str x13, [x19, #FS_PC]
    COMMIT_STATE
    b Lexit

Lresolve:
    RESTORE_HOST_FPCR
    mov x0, x19
    bl SYM(tinyarm_fast_resolve)
    cbz x0, Lexit

Lreload:
    mov x20, x0
    SYNC_GUEST_FPCR
    ldr x21, [x19, #FS_TLB_R]
    ldr x22, [x19, #FS_TLB_W]
    ldr x23, [x19, #FS_TLB_GEN]
    ldr x25, [x19, #FS_CUR_INSNS]
    ldr x26, [x19, #FS_CUR_VA]
    ldr x27, [x19, #FS_FLAGS]
    ldr w28, [x19, #FS_RAS_SP]
    and w28, w28, #RAS_MASK
    ldrsw x9, [x19, #FS_BUDGET]
    sub x9, x9, #1
    orr x28, x28, x9, lsl #12
    str x20, [x19, #FS_RUN_START]
    ldr w9, [x19, #FS_NZCV]
    msr nzcv, x9
    DISPATCH

Lpoll:
    ACCOUNT_RUN 0
    CUR_PC x13
    str x13, [x19, #FS_PC]
    COMMIT_STATE
    RESTORE_HOST_FPCR
Lpoll_call:
    mov x0, x19
    bl SYM(tinyarm_fast_poll)
    cbz x0, Lexit
    /* Poll may have updated TLB/gen/PC; if x0 == 1 resume x20, else resolve */
    eor x9, x0, #1
    cbnz x9, Lreload
    SYNC_GUEST_FPCR
    and w28, w28, #RAS_MASK
    ldrsw x9, [x19, #FS_BUDGET]
    sub x9, x9, #1
    orr x28, x28, x9, lsl #12
    str x20, [x19, #FS_RUN_START]
    ldr w9, [x19, #FS_NZCV]
    msr nzcv, x9
    DISPATCH

Lcross_slow:
    str x13, [x19, #FS_PC]
    COMMIT_STATE
    b Lresolve

/* Jump to arbitrary target VA in x13 (already accounted or normal mode) */
Lcross_page:
    tbnz x27, #FLAG_EXACT, Lcross_slow
    tbnz x13, #0, Lcross_slow
    tbnz x13, #1, Lcross_slow
    /* SMP: sync shared decoded_epoch before hitting exec_cache or Lsame_page */
    tbz x27, #FLAG_SMP, 1f
    ldr x9, [x19, #FS_TLB_REQ_PTR]
    ldr x10, [x19, #FS_TLB_DONE]
    ldr x9, [x9]
    eor x9, x9, x10
    cbnz x9, Lcross_slow
1:
    eor x9, x13, x26
    lsr x9, x9, #12
    cbz x9, Lsame_page

    /* Check budget / async stop on cross-page (x28[63:12] = budget - 1) */
    sub x28, x28, #1, lsl #12
    tbnz x28, #63, Lcross_slow

    /* Direct-mapped 16384-entry exec_cache lookup (16 bytes/entry) */
    ldr x10, [x19, #FS_EXEC_GEN]
    and x11, x13, #0xfffffffffffff000
    orr x10, x11, x10
    ubfx x9, x13, #12, #EXEC_BITS
    ldr x14, [x19, #FS_EXEC_CACHE]
    add x14, x14, x9, lsl #4
    ldp x11, x12, [x14]
    eor x11, x11, x10
    cbnz x11, Lcross_slow

    /* Hit! Switch active page in 4 instructions */
    and x26, x13, #0xfffffffffffff000
    mov x25, x12
    and x9, x13, #0xffc
    add x20, x25, x9, lsl #2
    DISPATCH

Lsame_page:
    sub x28, x28, #1, lsl #12
    tbnz x28, #63, Lcross_slow
    and x9, x13, #0xffc
    add x20, x25, x9, lsl #2
    DISPATCH

Lpage_end:
    tbnz x27, #FLAG_EXACT, Lexact_page_end
    add x13, x26, #4096
    b Lcross_page

Lexact_page_end:
    ACCOUNT_RUN 0
    add x13, x26, #4096
    b Lcross_slow

Lexit:
    RESTORE_HOST_FPCR
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #112
    .cfi_def_cfa sp, 0
    ret

/* ============================================================================
 * Basic Move & Address Handlers
 * ============================================================================ */

Lnop:
    NEXT

Lmov_imm:
    ldr x14, [x20, #IR_IMM]
    WRITE_X x14
    NEXT

Ladr:
    ldr x14, [x20, #IR_IMM]
    add x14, x14, x26
    WRITE_X x14
    NEXT

Lmov_reg64:
    READ_X x14, IR_RM
    WRITE_X x14
    NEXT

Lmov_reg32:
    READ_X x14, IR_RM
    mov w14, w14
    WRITE_X x14
    NEXT

.macro MOVE_KEEP name, width
L\name:
    READ_X x10, IR_RD
    ldr x12, [x20, #IR_IMM]
    ldrb w11, [x20, #IR_AUX]
    mov w13, #0xffff
    lsl \width\()13, \width\()13, \width\()11
    bic \width\()10, \width\()10, \width\()13
    orr \width\()14, \width\()10, \width\()12
    WRITE_X x14
    NEXT
.endmacro

MOVE_KEEP movk32, w
MOVE_KEEP movk64, x

/* ============================================================================
 * Integer ALU (32-bit & 64-bit) — Hardware NZCV Live!
 * ============================================================================ */

.macro ALU name, op, width, source, shift=none
L\name:
    READ_X x10, IR_RN, w9
.ifc \source, imm
    ldr x12, [x20, #IR_IMM]
.else
    READ_X x12, IR_RM, w11
.endif
.ifnc \shift, none
    ldrb w11, [x20, #IR_RA]
    \shift \width\()12, \width\()12, \width\()11
.endif
    \op \width\()14, \width\()10, \width\()12
    WRITE_X x14
    NEXT
.endmacro

.macro ALU_WIDTH width, size
    ALU add_i\size, add, \width, imm
    ALU sub_i\size, sub, \width, imm
    ALU adds_i\size, adds, \width, imm
    ALU subs_i\size, subs, \width, imm
    ALU and_i\size, and, \width, imm
    ALU orr_i\size, orr, \width, imm
    ALU eor_i\size, eor, \width, imm
    ALU ands_i\size, ands, \width, imm
    ALU add_r\size, add, \width, reg
    ALU add_lsl\size, add, \width, reg, lsl
    ALU add_lsr\size, add, \width, reg, lsr
    ALU add_asr\size, add, \width, reg, asr
    ALU sub_r\size, sub, \width, reg
    ALU sub_lsl\size, sub, \width, reg, lsl
    ALU sub_lsr\size, sub, \width, reg, lsr
    ALU sub_asr\size, sub, \width, reg, asr
    ALU adds_r\size, adds, \width, reg
    ALU adds_lsl\size, adds, \width, reg, lsl
    ALU adds_lsr\size, adds, \width, reg, lsr
    ALU adds_asr\size, adds, \width, reg, asr
    ALU subs_r\size, subs, \width, reg
    ALU subs_lsl\size, subs, \width, reg, lsl
    ALU subs_lsr\size, subs, \width, reg, lsr
    ALU subs_asr\size, subs, \width, reg, asr
    ALU and_r\size, and, \width, reg
    ALU and_lsl\size, and, \width, reg, lsl
    ALU and_lsr\size, and, \width, reg, lsr
    ALU and_asr\size, and, \width, reg, asr
    ALU and_ror\size, and, \width, reg, ror
    ALU bic_r\size, bic, \width, reg
    ALU bic_lsl\size, bic, \width, reg, lsl
    ALU bic_lsr\size, bic, \width, reg, lsr
    ALU bic_asr\size, bic, \width, reg, asr
    ALU bic_ror\size, bic, \width, reg, ror
    ALU orr_r\size, orr, \width, reg
    ALU orr_lsl\size, orr, \width, reg, lsl
    ALU orr_lsr\size, orr, \width, reg, lsr
    ALU orr_asr\size, orr, \width, reg, asr
    ALU orr_ror\size, orr, \width, reg, ror
    ALU orn_r\size, orn, \width, reg
    ALU orn_lsl\size, orn, \width, reg, lsl
    ALU orn_lsr\size, orn, \width, reg, lsr
    ALU orn_asr\size, orn, \width, reg, asr
    ALU orn_ror\size, orn, \width, reg, ror
    ALU eor_r\size, eor, \width, reg
    ALU eor_lsl\size, eor, \width, reg, lsl
    ALU eor_lsr\size, eor, \width, reg, lsr
    ALU eor_asr\size, eor, \width, reg, asr
    ALU eor_ror\size, eor, \width, reg, ror
    ALU eon_r\size, eon, \width, reg
    ALU eon_lsl\size, eon, \width, reg, lsl
    ALU eon_lsr\size, eon, \width, reg, lsr
    ALU eon_asr\size, eon, \width, reg, asr
    ALU eon_ror\size, eon, \width, reg, ror
    ALU ands_r\size, ands, \width, reg
    ALU ands_lsl\size, ands, \width, reg, lsl
    ALU ands_lsr\size, ands, \width, reg, lsr
    ALU ands_asr\size, ands, \width, reg, asr
    ALU ands_ror\size, ands, \width, reg, ror
    ALU bics_r\size, bics, \width, reg
    ALU bics_lsl\size, bics, \width, reg, lsl
    ALU bics_lsr\size, bics, \width, reg, lsr
    ALU bics_asr\size, bics, \width, reg, asr
    ALU bics_ror\size, bics, \width, reg, ror
    ALU adc_r\size, adc, \width, reg
    ALU adcs_r\size, adcs, \width, reg
    ALU sbc_r\size, sbc, \width, reg
    ALU sbcs_r\size, sbcs, \width, reg
    ALU lsl_r\size, lsl, \width, reg
    ALU lsr_r\size, lsr, \width, reg
    ALU asr_r\size, asr, \width, reg
    ALU ror_r\size, ror, \width, reg
    ALU udiv_r\size, udiv, \width, reg
    ALU sdiv_r\size, sdiv, \width, reg
.endmacro

ALU_WIDTH w, 32
ALU_WIDTH x, 64

/* Extended Add/Sub: IR_AUX[2:0] = shift (0..4), IR_AUX[7] = signed, IR_RA = 64 - (8 << bytes_log) */
.macro EXT_ALU name, op, width
L\name:
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    ldrb w13, [x20, #IR_AUX]
    ldrb w11, [x20, #IR_RA]
    lsl x12, x12, x11
    tbnz w13, #7, 1f
    lsr x12, x12, x11
    b 2f
1:
    asr x12, x12, x11
2:
    and w13, w13, #7
    lsl x12, x12, x13
    \op \width\()14, \width\()10, \width\()12
    WRITE_X x14
    NEXT
.endmacro

EXT_ALU add_ext32, add, w
EXT_ALU adds_ext32, adds, w
EXT_ALU sub_ext32, sub, w
EXT_ALU subs_ext32, subs, w
EXT_ALU add_ext64, add, x
EXT_ALU adds_ext64, adds, x
EXT_ALU sub_ext64, sub, x
EXT_ALU subs_ext64, subs, x

/* ============================================================================
 * Shifts, Bitfields, Extract, Unary, Multiply, CRC32
 * ============================================================================ */

.macro SHIFT_IMM name, op, width
L\name:
    READ_X x10, IR_RN, w9
    ldrb w11, [x20, #IR_AUX]
    \op \width\()14, \width\()10, \width\()11
    WRITE_X x14
    NEXT
.endmacro

SHIFT_IMM lsl_i32, lsl, w
SHIFT_IMM lsl_i64, lsl, x
SHIFT_IMM lsr_i32, lsr, w
SHIFT_IMM lsr_i64, lsr, x
SHIFT_IMM asr_i32, asr, w
SHIFT_IMM asr_i64, asr, x

/* Bitfield: IR_RM = lsh, IR_RA = rsh (or pos for wrap) */
.macro BITFIELD name, width, shift, wrap
L\name:
    READ_X x10, IR_RN, w9
    ldrb w11, [x20, #IR_RM]
    ldrb w12, [x20, #IR_RA]
    lsl \width\()10, \width\()10, \width\()11
.if \wrap
    \shift \width\()10, \width\()10, \width\()11
    lsl \width\()14, \width\()10, \width\()12
.else
    \shift \width\()14, \width\()10, \width\()12
.endif
    WRITE_X x14
    NEXT
.endmacro

BITFIELD ubfx32, w, lsr, 0
BITFIELD ubfx64, x, lsr, 0
BITFIELD sbfx32, w, asr, 0
BITFIELD sbfx64, x, asr, 0
BITFIELD ubfiz32, w, lsr, 1
BITFIELD ubfiz64, x, lsr, 1
BITFIELD sbfiz32, w, asr, 1
BITFIELD sbfiz64, x, asr, 1

.macro INSERT name, width, wrap
L\name:
    READ_X x10, IR_RN, w9
    READ_X x14, IR_RD, w9
    ldrb w11, [x20, #IR_RM]
    ldrb w12, [x20, #IR_RA]
    mov \width\()13, #-1
.if \wrap
    lsl \width\()10, \width\()10, \width\()11
    lsl \width\()13, \width\()13, \width\()11
    lsr \width\()10, \width\()10, \width\()11
    lsr \width\()13, \width\()13, \width\()11
    lsl \width\()10, \width\()10, \width\()12
    lsl \width\()13, \width\()13, \width\()12
.else
    lsl \width\()10, \width\()10, \width\()11
    lsl \width\()13, \width\()13, \width\()11
    lsr \width\()10, \width\()10, \width\()12
    lsr \width\()13, \width\()13, \width\()12
.endif
    bic \width\()14, \width\()14, \width\()13
    orr \width\()14, \width\()14, \width\()10
    WRITE_X x14
    NEXT
.endmacro

INSERT bfxil32, w, 0
INSERT bfxil64, x, 0
INSERT bfi32, w, 1
INSERT bfi64, x, 1

.macro EXTRACT name, width
L\name:
    READ_X x12, IR_RM, w9
    ldrb w11, [x20, #IR_AUX]
    lsr \width\()14, \width\()12, \width\()11
    cbz w11, 1f
    READ_X x10, IR_RN, w9
    neg w11, w11
    lsl \width\()10, \width\()10, \width\()11
    orr \width\()14, \width\()14, \width\()10
1:
    WRITE_X x14
    NEXT
.endmacro

EXTRACT extr32, w
EXTRACT extr64, x

.macro UNARY name, op, width
L\name:
    READ_X x10, IR_RN, w9
    \op \width\()14, \width\()10
    WRITE_X x14
    NEXT
.endmacro

UNARY rbit32, rbit, w
UNARY rbit64, rbit, x
UNARY rev16w, rev16, w
UNARY rev16x, rev16, x
UNARY rev32w, rev, w
UNARY rev32x, rev32, x
UNARY rev64, rev, x
UNARY clz32, clz, w
UNARY clz64, clz, x
UNARY cls32, cls, w
UNARY cls64, cls, x

.macro MULACC name, op, result, input
L\name:
    READ_X x10, IR_RN, w9
    READ_X x11, IR_RM, w9
    READ_X x12, IR_RA, w9
    \op \result\()14, \input\()10, \input\()11, \result\()12
    WRITE_X x14
    NEXT
.endmacro

MULACC madd32, madd, w, w
MULACC msub32, msub, w, w
MULACC madd64, madd, x, x
MULACC msub64, msub, x, x
MULACC smaddl, smaddl, x, w
MULACC smsubl, smsubl, x, w
MULACC umaddl, umaddl, x, w
MULACC umsubl, umsubl, x, w
ALU smulh, smulh, x, reg
ALU umulh, umulh, x, reg

.macro CRC name, width
L\name:
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    \name w14, w10, \width\()12
    WRITE_X x14
    NEXT
.endmacro

CRC crc32b, w
CRC crc32h, w
CRC crc32w, w
CRC crc32x, x
CRC crc32cb, w
CRC crc32ch, w
CRC crc32cw, w
CRC crc32cx, x

/* ============================================================================
 * Conditional Select & Conditional Compare (Hardware NZCV Live!)
 * ============================================================================ */

.macro SELECT name, op, width, cc
L\name:
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    \op \width\()14, \width\()10, \width\()12, \cc
    WRITE_X x14
    NEXT
.endmacro

.macro COND_CMP name, cc
L\name:
    b.\cc Lccmp_apply
    ldrb w9, [x20, #IR_RA]
    lsl w9, w9, #28
    msr nzcv, x9
    NEXT
.endmacro

Lccmp_apply:
    READ_X x10, IR_RN, w9
    ldrb w13, [x20, #IR_FLAGS]
    tbnz w13, #IR_FLAG_IMM, 1f
    READ_X x12, IR_RM, w11
    b 2f
1:
    ldr x12, [x20, #IR_IMM]
2:
    tbnz w13, #IR_FLAG_WIDE, 3f
    tbnz w13, #IR_FLAG_SUB, 4f
    cmn w10, w12
    NEXT
3:
    tbnz w13, #IR_FLAG_SUB, 5f
    cmn x10, x12
    NEXT
4:
    cmp w10, w12
    NEXT
5:
    cmp x10, x12
    NEXT

.irp cc, eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al
    SELECT csel32_\cc, csel, w, \cc
    SELECT csinc32_\cc, csinc, w, \cc
    SELECT csinv32_\cc, csinv, w, \cc
    SELECT csneg32_\cc, csneg, w, \cc
    SELECT csel64_\cc, csel, x, \cc
    SELECT csinc64_\cc, csinc, x, \cc
    SELECT csinv64_\cc, csinv, x, \cc
    SELECT csneg64_\cc, csneg, x, \cc
    COND_CMP ccmp_\cc, \cc
.endr
/* cond=15 (nv) behaves identically to al on AArch64 */
SELECT csel32_nv, csel, w, al
SELECT csinc32_nv, csinc, w, al
SELECT csinv32_nv, csinv, w, al
SELECT csneg32_nv, csneg, w, al
SELECT csel64_nv, csel, x, al
SELECT csinc64_nv, csinc, x, al
SELECT csinv64_nv, csinv, x, al
SELECT csneg64_nv, csneg, x, al
COND_CMP ccmp_nv, al

/* ============================================================================
 * Branches, RAS, & Fused Compare-and-Branch
 * ============================================================================ */

.macro PUSH_RETURN
    sub x9, x20, x25
    add x9, x26, x9, lsr #2
    add x9, x9, #4
    str x9, [x19, #(30 * 8)]
    add x10, x20, #IR_SIZE
    orr x11, x26, x23
    and w15, w28, #RAS_MASK
    add x14, x19, #FS_RAS
    add x14, x14, x15, lsl #5
    stp x9, x10, [x14]
    stp x25, x11, [x14, #16]
    add w15, w15, #1
    bfi x28, x15, #0, #4
.endmacro

.macro BRANCH_TAKEN_INLINE exact=Lexact_branch, far=Lbranch_far, poll=Lpoll
    tbnz x27, #FLAG_EXACT, \exact
    ldrb w11, [x20, #IR_FLAGS]
    ldr x13, [x20, #IR_IMM]
    tbz w11, #IR_FLAG_INPAGE, \far
    ldrh w16, [x13, #IR_OFFSET]
    sub x9, x20, x13
    mov x20, x13
    add x16, x24, w16, uxtw #2
    tbnz x9, #63, 98f
    sub x28, x28, #1, lsl #12
    tbnz x28, #63, \poll
98:
    br x16
.endmacro

Lbl:
    PUSH_RETURN
Lbranch_taken:
Lb:
    BRANCH_TAKEN_INLINE

Lbranch_far:
    add x13, x26, x13
    b Lcross_page

Lexact_branch:
    ACCOUNT_RUN 1
    ldrb w11, [x20, #IR_FLAGS]
    ldr x13, [x20, #IR_IMM]
    tbz w11, #IR_FLAG_INPAGE, 1f
    sub x13, x13, x25
    add x13, x26, x13, lsr #2
    b Lcross_slow
1:
    add x13, x26, x13
    b Lcross_slow

.macro CHECK_CANONICAL_PC reg
    asr x9, \reg, #55
    add x9, x9, #1
    lsr x9, x9, #1
    cbnz x9, Lcold
.endmacro

Lblr:
    READ_X x13, IR_RN
    CHECK_CANONICAL_PC x13
    PUSH_RETURN
    tbnz x27, #FLAG_EXACT, Lexact_reg_branch
    b Lcross_page

Lbr:
    READ_X x13, IR_RN
    CHECK_CANONICAL_PC x13
    tbnz x27, #FLAG_EXACT, Lexact_reg_branch
    b Lcross_page

Lexact_reg_branch:
    ACCOUNT_RUN 1
    b Lcross_slow

Lret:
    READ_X x13, IR_RN
Lret_have_x13:
    CHECK_CANONICAL_PC x13
    tbnz x27, #FLAG_EXACT, Lexact_reg_branch
    tbz x27, #FLAG_SMP, 1f
    ldr x9, [x19, #FS_TLB_REQ_PTR]
    ldr x10, [x19, #FS_TLB_DONE]
    ldr x9, [x9]
    eor x9, x9, x10
    cbnz x9, Lcross_slow
1:
    sub w15, w28, #1
    and w15, w15, #RAS_MASK
    add x14, x19, #FS_RAS
    add x14, x14, x15, lsl #5
    ldp x9, x10, [x14]
    eor x9, x9, x13
    cbnz x9, Lcross_page
    ldp x11, x12, [x14, #16]
    and x14, x12, #0xfff
    eor x14, x14, x23
    cbnz x14, Lcross_page
    /* The RAS goes round, and so can a RET to itself: 16 count like one of the other branches */
    sub x28, x28, #1 << 8
    tbnz x28, #63, Lcross_slow
    bfi x28, x15, #0, #4
    mov x25, x11
    and x26, x12, #0xfffffffffffff000
    mov x20, x10
    DISPATCH

.macro ZERO_BRANCH name, width, cond
L\name:
    READ_X x10, IR_RD
    \cond \width\()10, 1f
    NEXT
1:
    BRANCH_TAKEN_INLINE
.endmacro

ZERO_BRANCH cbz32, w, cbz
ZERO_BRANCH cbz64, x, cbz
ZERO_BRANCH cbnz32, w, cbnz
ZERO_BRANCH cbnz64, x, cbnz

Ltbz:
    READ_X x10, IR_RD
    ldrb w11, [x20, #IR_AUX]
    lsr x10, x10, x11
    tbz x10, #0, 1f
    NEXT
1:
    BRANCH_TAKEN_INLINE

Ltbnz:
    READ_X x10, IR_RD
    ldrb w11, [x20, #IR_AUX]
    lsr x10, x10, x11
    tbnz x10, #0, 1f
    NEXT
1:
    BRANCH_TAKEN_INLINE

.macro COND_BR name, cc
L\name:
    b.\cc 1f
    NEXT
1:
    BRANCH_TAKEN_INLINE
.endmacro

/* Fused SUBS imm + B.cond (IR[0] = subs imm, IR[1] = b.cond) */
.macro FUSED_SUBSI name, cc, width
L\name:
    READ_X x10, IR_RN
    ldr x12, [x20, #IR_IMM]
    subs \width\()14, \width\()10, \width\()12
    WRITE_X x14
    b.\cc 1f
    NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE
.endmacro

/* Fused SUBS reg (optional lsl/lsr/asr in IR_AUX/IR_RA) + B.cond */
.macro FUSED_SUBSR name, cc, width
L\name:
    READ_X x10, IR_RN
    READ_X x12, IR_RM, w11
    ldrb w11, [x20, #IR_AUX]
    cbz w11, 3f
    ldrb w13, [x20, #IR_RA]
    tbnz w11, #1, 1f
    lsl \width\()12, \width\()12, \width\()13
    b 3f
1:
    tbnz w11, #0, 2f
    lsr \width\()12, \width\()12, \width\()13
    b 3f
2:
    asr \width\()12, \width\()12, \width\()13
3:
    subs \width\()14, \width\()10, \width\()12
    WRITE_X x14
    b.\cc 4f
    NEXT 2
4:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE
.endmacro

/* Fused ANDS imm (TST imm!) + B.cond */
.macro FUSED_ANDSI name, cc, width
L\name:
    READ_X x10, IR_RN
    ldr x12, [x20, #IR_IMM]
    ands \width\()14, \width\()10, \width\()12
    WRITE_X x14
    b.\cc 1f
    NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE
.endmacro

.irp cc, eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al
    COND_BR b_\cc, \cc
    FUSED_SUBSI f_subsi32_\cc, \cc, w
    FUSED_SUBSI f_subsi64_\cc, \cc, x
    FUSED_SUBSR f_subsr32_\cc, \cc, w
    FUSED_SUBSR f_subsr64_\cc, \cc, x
    FUSED_ANDSI f_andsi32_\cc, \cc, w
    FUSED_ANDSI f_andsi64_\cc, \cc, x
.endr
COND_BR b_nv, al
FUSED_SUBSI f_subsi32_nv, al, w
FUSED_SUBSI f_subsi64_nv, al, x
FUSED_SUBSR f_subsr32_nv, al, w
FUSED_SUBSR f_subsr64_nv, al, x
FUSED_ANDSI f_andsi32_nv, al, w
FUSED_ANDSI f_andsi64_nv, al, x

/* ============================================================================
 * SoftTLB & Addressing Macros (8–9 insns, ZERO user/kernel branch, ZERO NZCV clobber!)
 * ============================================================================ */

.macro TLB bank, bytes, cold=Lcold
.if \bytes > 1
    add x9, x12, #(\bytes - 1)
    and x10, x9, #0xfffffffffffff000
.else
    and x10, x12, #0xfffffffffffff000
.endif
    orr x10, x10, x23
    ubfx x9, x12, #12, #TLB_BITS
    add x9, \bank, x9, lsl #4
    ldp x9, x11, [x9]
    eor x9, x9, x10
.ifc \bank, x21
  .ifc \cold, Lcold
    cbnz x9, Ltlb_miss_r
  .else
    .ifc \cold, Lvcold
    cbnz x9, Ltlb_miss_r
    .else
      .ifc \cold, Lvcold3
    cbnz x9, Ltlb_miss_r
      .else
        .ifc \cold, Lvcold4
    cbnz x9, Ltlb_miss_r
        .else
          .ifc \cold, Lvcold5
    cbnz x9, Ltlb_miss_r
          .else
    cbnz x9, \cold
          .endif
        .endif
      .endif
    .endif
  .endif
.else
  .ifc \bank, x22
    .ifc \cold, Lcold
    cbnz x9, Ltlb_miss_w
    .else
      .ifc \cold, Lvcold
    cbnz x9, Ltlb_miss_w
      .else
        .ifc \cold, Lvcold3
    cbnz x9, Ltlb_miss_w
        .else
          .ifc \cold, Lvcold4
    cbnz x9, Ltlb_miss_w
          .else
            .ifc \cold, Lvcold5
    cbnz x9, Ltlb_miss_w
            .else
    cbnz x9, \cold
            .endif
          .endif
        .endif
      .endif
    .endif
  .else
    cbnz x9, \cold
  .endif
.endif
    add x12, x12, x11
.endmacro

.macro BASE cold=Lcold
    READ_X x10, IR_RN, w14
    tbz w14, #5, 1f
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, \cold
1:
.endmacro

.macro ADDRESS mode, extension=imm, cold=Lcold
    BASE \cold
.ifc \extension, imm
    ldr x13, [x20, #IR_IMM]
.else
    READ_X x13, IR_RM, w11
    ldrb w11, [x20, #IR_RA]
    .ifc \extension, uxtw
        mov w13, w13
    .endif
    .ifc \extension, sxtw
        sxtw x13, w13
    .endif
    lsl x13, x13, x11
.endif
.ifc \mode, post
    mov x12, x10
    add x13, x10, x13
.else
    add x12, x10, x13
    .ifc \mode, pre
        mov x13, x12
    .endif
.endif
.endmacro

.macro WRITEBACK mode
.ifnc \mode, off
    str x13, [x19, w14, uxtw #3]
.endif
.endmacro

/* Fused ADRP + ADD / ADRP + LDR */
Ladrp_add:
    ldr x14, [x20, #IR_IMM]
    add x14, x14, x26
    WRITE_X x14
    ldr x15, [x20, #IR_IMM2]
    add x15, x15, x14
    WRITE_X x15, IR_RM
    NEXT 2

.macro ADRP_LOAD name, width, bytes
L\name:
    ldr x14, [x20, #IR_IMM]
    add x14, x14, x26
    ldr x12, [x20, #IR_IMM2]
    add x12, x12, x14
    TLB x21, \bytes
    ldr \width\()15, [x12]
    WRITE_X x14
    WRITE_X x15, IR_RM
    NEXT 2
.endmacro

ADRP_LOAD adrp_ldr32, w, 4
ADRP_LOAD adrp_ldr64, x, 8

/* ============================================================================
 * Integer Memory (Single, Pair, Literal, Ordered, Exclusive, LSE Atomics)
 * ============================================================================ */

.macro MEM name, insn, width, bytes, dir, mode, extension
L\name:
    ADDRESS \mode, \extension
.ifc \dir, load
    TLB x21, \bytes
    \insn \width\()15, [x12]
    WRITEBACK \mode
    WRITE_X x15
.else
    TLB x22, \bytes
    READ_X x15, IR_RD
    \insn \width\()15, [x12]
    WRITEBACK \mode
.endif
    NEXT
.endmacro

.macro MEM_FORMS name, insn, width, bytes, dir
    MEM \name\()_off, \insn, \width, \bytes, \dir, off, imm
    MEM \name\()_pre, \insn, \width, \bytes, \dir, pre, imm
    MEM \name\()_post, \insn, \width, \bytes, \dir, post, imm
    MEM \name\()_uxtw, \insn, \width, \bytes, \dir, off, uxtw
    MEM \name\()_xreg, \insn, \width, \bytes, \dir, off, xreg
    MEM \name\()_sxtw, \insn, \width, \bytes, \dir, off, sxtw
.endmacro

MEM_FORMS str8, strb, w, 1, store
MEM_FORMS str16, strh, w, 2, store
MEM_FORMS str32, str, w, 4, store
MEM_FORMS str64, str, x, 8, store
MEM_FORMS ldr8, ldrb, w, 1, load
MEM_FORMS ldr16, ldrh, w, 2, load
MEM_FORMS ldr32, ldr, w, 4, load
MEM_FORMS ldr64, ldr, x, 8, load
MEM_FORMS ldrsb64, ldrsb, x, 1, load
MEM_FORMS ldrsh64, ldrsh, x, 2, load
MEM_FORMS ldrsw64, ldrsw, x, 4, load
MEM_FORMS ldrsb32, ldrsb, w, 1, load
MEM_FORMS ldrsh32, ldrsh, w, 2, load

.macro PAIR name, insn, width, bytes, dir, mode
L\name:
    ADDRESS \mode
.ifc \dir, load
    TLB x21, (\bytes * 2)
    \insn \width\()10, \width\()11, [x12]
    WRITEBACK \mode
    WRITE_X x10
    WRITE_X x11, IR_RM
.else
    TLB x22, (\bytes * 2)
    READ_X x10, IR_RD
    READ_X x11, IR_RM
    \insn \width\()10, \width\()11, [x12]
    WRITEBACK \mode
.endif
    NEXT
.endmacro

.macro PAIR_FORMS name, insn, width, bytes, dir
    PAIR \name\()_off, \insn, \width, \bytes, \dir, off
    PAIR \name\()_pre, \insn, \width, \bytes, \dir, pre
    PAIR \name\()_post, \insn, \width, \bytes, \dir, post
.endmacro

PAIR_FORMS stp32, stp, w, 4, store
PAIR_FORMS stp64, stp, x, 8, store
PAIR_FORMS ldp32, ldp, w, 4, load
PAIR_FORMS ldp64, ldp, x, 8, load
PAIR_FORMS ldpsw64, ldpsw, x, 4, load

.macro LITERAL name, insn, width, bytes
L\name:
    ldr x12, [x20, #IR_IMM]
    add x12, x12, x26
    TLB x21, \bytes
    \insn \width\()15, [x12]
    WRITE_X x15
    NEXT
.endmacro

LITERAL ldr32_lit, ldr, w, 4
LITERAL ldr64_lit, ldr, x, 8
LITERAL ldrsw_lit, ldrsw, x, 4

.macro ORDERED name, insn, width, bytes, dir
L\name:
    BASE
.if \bytes > 1
    and x9, x10, #(\bytes - 1)
    cbnz x9, Lcold
.endif
    mov x12, x10
.ifc \dir, load
    TLB x21, 1
    \insn \width\()15, [x12]
    WRITE_X x15
.else
    TLB x22, 1
    READ_X x15, IR_RD
    \insn \width\()15, [x12]
.endif
    NEXT
.endmacro

ORDERED ldar8, ldarb, w, 1, load
ORDERED ldar16, ldarh, w, 2, load
ORDERED ldar32, ldar, w, 4, load
ORDERED ldar64, ldar, x, 8, load
ORDERED stlr8, stlrb, w, 1, store
ORDERED stlr16, stlrh, w, 2, store
ORDERED stlr32, stlr, w, 4, store
ORDERED stlr64, stlr, x, 8, store

.macro EXCLUSIVE_LOAD name, insn, width, bytes
L\name:
    BASE
.if \bytes > 1
    and x9, x10, #(\bytes - 1)
    cbnz x9, Lcold
.endif
    mov x14, x10
    mov x12, x10
    TLB x21, 1
    \insn \width\()15, [x12]
    mov w9, #1
    strb w9, [x19, #FS_EXCL_VALID]
    mov w9, #\bytes
    strb w9, [x19, #FS_EXCL_SIZE]
    str x12, [x19, #FS_EXCL_HVA]
    str x14, [x19, #FS_EXCL_VA]
    str x15, [x19, #FS_EXCL_VAL]
    WRITE_X x15
    NEXT
.endmacro

EXCLUSIVE_LOAD ldxr8, ldrb, w, 1
EXCLUSIVE_LOAD ldxr16, ldrh, w, 2
EXCLUSIVE_LOAD ldxr32, ldr, w, 4
EXCLUSIVE_LOAD ldxr64, ldr, x, 8
EXCLUSIVE_LOAD ldaxr8, ldarb, w, 1
EXCLUSIVE_LOAD ldaxr16, ldarh, w, 2
EXCLUSIVE_LOAD ldaxr32, ldar, w, 4
EXCLUSIVE_LOAD ldaxr64, ldar, x, 8

.macro EXCLUSIVE_STORE name, cas_insn, st_insn, width, bytes
L\name:
    BASE
.if \bytes > 1
    and x9, x10, #(\bytes - 1)
    cbnz x9, Lcold
.endif
    mov x14, x10
    mov x12, x10
    TLB x22, 1
    mov w13, #1
    ldrb w9, [x19, #FS_EXCL_VALID]
    cbz w9, 2f
    ldr x9, [x19, #FS_EXCL_VA]
    eor x9, x9, x14
    lsr x9, x9, #6
    cbnz x9, 2f
    READ_X x15, IR_RD
    tbnz x27, #FLAG_SMP, 3f
    \st_insn \width\()15, [x12]
    mov w13, #0
    b 2f
3:
    ldrb w9, [x19, #FS_EXCL_SIZE]
    eor w9, w9, #\bytes
    cbnz w9, Lcold
    ldr x9, [x19, #FS_EXCL_HVA]
    eor x9, x9, x12
    cbnz x9, Lcold
    ldr x14, [x19, #FS_EXCL_VAL]
    mov x11, x14
    \cas_insn \width\()11, \width\()15, [x12]
    eor x11, x11, x14
.if \bytes < 8
    ubfx x11, x11, #0, #(\bytes * 8)
.endif
    cbnz x11, 2f
    mov w13, #0
2:
    strb wzr, [x19, #FS_EXCL_VALID]
    str xzr, [x19, #FS_EXCL_HVA]
    str xzr, [x19, #FS_EXCL_VA]
    WRITE_X x13, IR_RM
    NEXT
.endmacro

EXCLUSIVE_STORE stxr8, casb, strb, w, 1
EXCLUSIVE_STORE stxr16, cash, strh, w, 2
EXCLUSIVE_STORE stxr32, cas, str, w, 4
EXCLUSIVE_STORE stxr64, cas, str, x, 8
EXCLUSIVE_STORE stlxr8, casalb, stlrb, w, 1
EXCLUSIVE_STORE stlxr16, casalh, stlrh, w, 2
EXCLUSIVE_STORE stlxr32, casal, stlr, w, 4
EXCLUSIVE_STORE stlxr64, casal, stlr, x, 8

Lclrex:
    strb wzr, [x19, #FS_EXCL_VALID]
    str xzr, [x19, #FS_EXCL_HVA]
    str xzr, [x19, #FS_EXCL_VA]
    NEXT

Lbarrier_dmb:
    tbz x27, #FLAG_SMP, 1f
    dmb ish
1:
    NEXT

/* LSE Atomics: native hardware LSE passthrough (always AL ordering: safe & fast!) */
.macro LSE_OP name, insn, width, bytes
L\name:
    BASE
.if \bytes > 1
    and x9, x10, #(\bytes - 1)
    cbnz x9, Lcold
.endif
    mov x12, x10
    TLB x22, 1
    READ_X x15, IR_RM
    \insn \width\()15, \width\()14, [x12]
    WRITE_X x14
    NEXT
.endmacro

.macro LSE_FAMILY name, base_insn
    LSE_OP \name\()8,  \base_insn\()alb, w, 1
    LSE_OP \name\()16, \base_insn\()alh, w, 2
    LSE_OP \name\()32, \base_insn\()al,  w, 4
    LSE_OP \name\()64, \base_insn\()al,  x, 8
.endmacro

LSE_FAMILY ldadd, ldadd
LSE_FAMILY ldclr, ldclr
LSE_FAMILY ldeor, ldeor
LSE_FAMILY ldset, ldset
LSE_FAMILY ldsmax, ldsmax
LSE_FAMILY ldsmin, ldsmin
LSE_FAMILY ldumax, ldumax
LSE_FAMILY ldumin, ldumin
LSE_FAMILY swp, swp

.macro LSE_CAS name, insn, width, bytes
L\name:
    BASE
.if \bytes > 1
    and x9, x10, #(\bytes - 1)
    cbnz x9, Lcold
.endif
    mov x12, x10
    TLB x22, 1
    READ_X x14, IR_RM     /* Rs (expected, updated with old value) */
    READ_X x15, IR_RA     /* Rt (new value) */
    \insn \width\()14, \width\()15, [x12]
    WRITE_X x14           /* write old value to Rs (IR_RD = Rs or SINK) */
    NEXT
.endmacro

LSE_CAS cas8,  casalb, w, 1
LSE_CAS cas16, casalh, w, 2
LSE_CAS cas32, casal,  w, 4
LSE_CAS cas64, casal,  x, 8

/* ============================================================================
 * Fast System Registers & DC ZVA
 * ============================================================================ */

Lmrs_tpidr_el0:
    ldr x14, [x19, #FS_TPIDR_EL0]
    WRITE_X x14
    NEXT

Lmsr_tpidr_el0:
    READ_X x14, IR_RD
    str x14, [x19, #FS_TPIDR_EL0]
    NEXT

Lmrs_tpidrro_el0:
    ldr x14, [x19, #FS_TPIDRRO_EL0]
    WRITE_X x14
    NEXT

Lmrs_tpidr_el1:
    tbz x27, #FLAG_EL1, Lvcold
    ldr x14, [x19, #FS_TPIDR_EL1]
    WRITE_X x14
    NEXT

Lmrs_sp_el0:
    tbz x27, #FLAG_EL1, Lvcold
    ldr x14, [x19, #FS_SP_EL0]
    WRITE_X x14
    NEXT

Lmrs_nzcv:
    mrs x14, nzcv
    WRITE_X x14
    NEXT

Lmsr_nzcv:
    READ_X x14, IR_RD
    msr nzcv, x14
    NEXT

Lmrs_fpcr:
    ldr w14, [x19, #FS_FPCR]
    WRITE_X x14
    NEXT

Lmrs_fpsr:
    ldr w14, [x19, #FS_FPSR]
    WRITE_X x14
    NEXT

Lmrs_dczid:
    mov w14, #4
    tbnz x27, #FLAG_EL1, 1f
    ldr x9, [x19, #FS_SCTLR_EL1]
    tbnz x9, #14, 1f
    orr w14, w14, #0x10
1:
    WRITE_X x14
    NEXT

Ldc_zva:
    tbnz x27, #FLAG_EL1, 1f
    ldr x9, [x19, #FS_SCTLR_EL1]
    tbz x9, #14, Lvcold
1:
    READ_X x12, IR_RD
    and x12, x12, #~63
    TLB x22, 64, Lvcold
    movi v0.16b, #0
    stp q0, q0, [x12]
    stp q0, q0, [x12, #32]
    NEXT

/* ============================================================================
 * FP / SIMD Helpers & Memory
 * ============================================================================ */

Lvcold:
    b Lcold

.macro VFP_CHECK
.endmacro

.macro FP_ARITH_CHECK
.endmacro

/* ============================================================================
 * V2h: 4x Cloned Non-SP/Hot Handlers & Macro-Op Superinstructions
 * ============================================================================ */

Lvcold6:
    b Lcold

.purgem VFP_CHECK
.macro VFP_CHECK
.endmacro

.purgem FP_ARITH_CHECK
.macro FP_ARITH_CHECK
.endmacro

/* Software-pipelined NEXT helpers: preload next handler offset before final write */
.macro PRELOAD_NEXT n=1
    ldrh w16, [x20, #(IR_SIZE * \n + IR_OFFSET)]
.endmacro

.macro FINISH_NEXT n=1
    add x20, x20, #(IR_SIZE * \n)
    add x16, x24, w16, uxtw #2
    br x16
.endmacro

/* Non-SP offset load/store clones (no SP-align check, pipelined NEXT) */
.macro MEM_NOSP_CLONE name, insn, width, bytes, dir
.irp c, c0, c1, c2, c3
L\name\()_\c:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
.ifc \dir, load
    TLB x21, \bytes, Ltlb_miss_r
    PRELOAD_NEXT 1
    \insn \width\()15, [x12]
    WRITE_X x15
.else
    TLB x22, \bytes, Ltlb_miss_w
    PRELOAD_NEXT 1
    READ_X x15, IR_RD
    \insn \width\()15, [x12]
.endif
    FINISH_NEXT 1
.endr
.endmacro

MEM_NOSP_CLONE ldr64_nosp, ldr, x, 8, load
MEM_NOSP_CLONE ldr32_nosp, ldr, w, 4, load
MEM_NOSP_CLONE ldr8_nosp,  ldrb, w, 1, load
MEM_NOSP_CLONE str64_nosp, str, x, 8, store
MEM_NOSP_CLONE str32_nosp, str, w, 4, store
MEM_NOSP_CLONE str8_nosp,  strb, w, 1, store

/* Non-SP LDP/STP 64 clones */
.irp c, c0, c1, c2, c3
Lldp64_nosp_\c:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 16, Ltlb_miss_r
    PRELOAD_NEXT 1
    ldp x10, x11, [x12]
    WRITE_X x10
    WRITE_X x11, IR_RM
    FINISH_NEXT 1

Lstp64_nosp_\c:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x22, 16, Ltlb_miss_w
    PRELOAD_NEXT 1
    READ_X x10, IR_RD
    READ_X x11, IR_RM
    stp x10, x11, [x12]
    FINISH_NEXT 1

Lvldr128_nosp_\c:
    VFP_CHECK
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 16, Ltlb_miss_r
    PRELOAD_NEXT 1
    ldrb w9, [x20, #IR_RD]
    ldr q0, [x12]
    str q0, [x19, x9, lsl #4]
    FINISH_NEXT 1

Lvstr128_nosp_\c:
    VFP_CHECK
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x22, 16, Ltlb_miss_w
    PRELOAD_NEXT 1
    ldrb w9, [x20, #IR_RD]
    ldr q0, [x19, x9, lsl #4]
    str q0, [x12]
    FINISH_NEXT 1

Ladd_i64_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add x14, x10, x12
    WRITE_X x14
    FINISH_NEXT 1

Ladd_r64_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    add x14, x10, x12
    WRITE_X x14
    FINISH_NEXT 1

Lsub_i64_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    sub x14, x10, x12
    WRITE_X x14
    FINISH_NEXT 1

Ladd_i32_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add w14, w10, w12
    WRITE_X x14
    FINISH_NEXT 1

Lmov_reg64_\c:
    PRELOAD_NEXT 1
    READ_X x14, IR_RM
    WRITE_X x14
    FINISH_NEXT 1

Lmov_reg32_\c:
    PRELOAD_NEXT 1
    READ_X x14, IR_RM
    mov w14, w14
    WRITE_X x14
    FINISH_NEXT 1

Lmov_imm_\c:
    PRELOAD_NEXT 1
    ldr x14, [x20, #IR_IMM]
    WRITE_X x14
    FINISH_NEXT 1

Lvfmla_4s_\c:
    FP_ARITH_CHECK
    PRELOAD_NEXT 1
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    fmla v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 1

Lvfmul_4s_\c:
    FP_ARITH_CHECK
    PRELOAD_NEXT 1
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fmul v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 1
.endr

/* ---- Macro-Op Superinstructions (ir[0] at [x20], ir[1] at [x20, #IR_SIZE]) ---- */

/* Folded MOVZ + MOVK (imm pre-folded into ir[0].imm) */
Lmov_imm_2:
    PRELOAD_NEXT 2
    ldr x14, [x20, #IR_IMM]
    WRITE_X x14
    FINISH_NEXT 2

/* MOV64 + MOV64 (#1 static pair in Geekbench!) */
Lmov64_mov64:
    PRELOAD_NEXT 2
    READ_X x14, IR_RM, w9
    WRITE_X x14, IR_RD, w10
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x15, [x19, x9, lsl #3]
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

Lmov32_mov32:
    PRELOAD_NEXT 2
    READ_X x14, IR_RM, w9
    mov w14, w14
    WRITE_X x14, IR_RD, w10
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x15, [x19, x9, lsl #3]
    mov w15, w15
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

/* Local branch trampolines (within ±32 KiB for tbnz/tbz in Batch 2.2 handlers) */
Lbr2_exact: b Lexact_branch
Lbr2_far:   b Lbranch_far
Lbr2_poll:  b Lpoll

/* MOV64/MOV_IMM + BL (#2 static pair in Geekbench!) */
Lmov64_bl:
    READ_X x14, IR_RM, w9
    WRITE_X x14, IR_RD, w10
    add x20, x20, #IR_SIZE
    PUSH_RETURN
    BRANCH_TAKEN_INLINE Lbr2_exact, Lbr2_far, Lbr2_poll

Lmov_imm_bl:
    ldr x14, [x20, #IR_IMM]
    WRITE_X x14, IR_RD, w10
    add x20, x20, #IR_SIZE
    PUSH_RETURN
    BRANCH_TAKEN_INLINE Lbr2_exact, Lbr2_far, Lbr2_poll

Lmov64_b:
    READ_X x14, IR_RM, w9
    WRITE_X x14, IR_RD, w10
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr2_exact, Lbr2_far, Lbr2_poll

/* Same-base paired memory (1 TLB check for [va0 .. va1 + bytes - 1], unfused fallback on miss/straddle!) */
/* ir[0].aux = (off1 - off0) + bytes - 1 (<= 255), ir[0].ra = off1 - off0 (<= 240) */
.macro SAME_BASE_TLB bank, fallback
    ldrb w13, [x20, #IR_AUX]
    add x9, x12, x13
    and x10, x9, #0xfffffffffffff000
    orr x10, x10, x23
    ubfx x9, x12, #12, #TLB_BITS
    add x9, \bank, x9, lsl #4
    ldp x9, x11, [x9]
    eor x9, x9, x10
    cbnz x9, \fallback
    add x12, x12, x11
.endmacro

Lldr64_ldr64_same:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x21, Lldr64_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    ldr x14, [x12]
    ldr x15, [x12, x13]
    WRITE_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

Lstr64_str64_same:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x22, Lstr64_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    READ_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    ldr x15, [x19, x10, lsl #3]
    str x14, [x12]
    str x15, [x12, x13]
    FINISH_NEXT 2

Lldr32_ldr32_same:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x21, Lldr32_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    ldr w14, [x12]
    ldr w15, [x12, x13]
    WRITE_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

Lstr32_str32_same:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x22, Lstr32_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    READ_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    ldr x15, [x19, x10, lsl #3]
    str w14, [x12]
    str w15, [x12, x13]
    FINISH_NEXT 2

Lldp64_ldp64_same:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x21, Lldp64_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    add x14, x12, x13
    ldp x10, x11, [x12]
    ldp x12, x13, [x14]
    WRITE_X x10, IR_RD, w9
    WRITE_X x11, IR_RM, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x12, [x19, x9, lsl #3]
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    str x13, [x19, x9, lsl #3]
    FINISH_NEXT 2

Lstp64_stp64_same:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x22, Lstp64_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    add x14, x12, x13
    READ_X x10, IR_RD, w9
    READ_X x11, IR_RM, w9
    stp x10, x11, [x12]
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    ldr x10, [x19, x9, lsl #3]
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x11, [x19, x9, lsl #3]
    stp x10, x11, [x14]
    FINISH_NEXT 2

Lvldr128_vldr128_same:
    VFP_CHECK
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x21, Lvldr128_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    ldr q0, [x12]
    ldr q1, [x12, x13]
    ldrb w9, [x20, #IR_RD]
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str q0, [x19, x9, lsl #4]
    str q1, [x19, x10, lsl #4]
    FINISH_NEXT 2

Lvstr128_vstr128_same:
    VFP_CHECK
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x22, Lvstr128_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    ldrb w9, [x20, #IR_RD]
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    ldr q0, [x19, x9, lsl #4]
    ldr q1, [x19, x10, lsl #4]
    str q0, [x12]
    str q1, [x12, x13]
    FINISH_NEXT 2

/* Load + CBZ/CBNZ (zero STLF stall!) */
.macro LDR_ZBR name, ld, width, bytes, zcond, fallback
L\name:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, \bytes, \fallback
    \ld \width\()15, [x12]
    WRITE_X x15, IR_RD, w9
    \zcond \width\()15, 1f
    NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr2_exact, Lbr2_far, Lbr2_poll
.endmacro

LDR_ZBR ldr64_cbz64,  ldr, x, 8, cbz,  Lldr64_off
LDR_ZBR ldr64_cbnz64, ldr, x, 8, cbnz, Lldr64_off
LDR_ZBR ldr32_cbz32,  ldr, w, 4, cbz,  Lldr32_off
LDR_ZBR ldr32_cbnz32, ldr, w, 4, cbnz, Lldr32_off

/* Load-use chains (zero STLF stall when rd0 == rn1/rm1!) */
Lldr64_add_i64:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 8, Lldr64_off
    PRELOAD_NEXT 2
    ldr x15, [x12]
    WRITE_X x15, IR_RD, w9
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add x14, x15, x13
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x10, lsl #3]
    FINISH_NEXT 2

Lldr64_add_r64:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 8, Lldr64_off
    PRELOAD_NEXT 2
    ldr x15, [x12]
    WRITE_X x15, IR_RD, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x9, lsl #3]
    ldrb w11, [x20, #(IR_SIZE + IR_RM)]
    ldr x12, [x19, x11, lsl #3]
    add x14, x10, x12
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x9, lsl #3]
    FINISH_NEXT 2

Lldr64_mov64:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 8, Lldr64_off
    PRELOAD_NEXT 2
    ldr x15, [x12]
    WRITE_X x15, IR_RD, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x14, [x19, x9, lsl #3]
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x10, lsl #3]
    FINISH_NEXT 2

/* Address compute + load/store (only when add writes non-SP base or independent reg) */
Ladd_i64_ldr64:
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add x14, x10, x12
    /* Load uses [x19, ir[1].rn]; for safety compute addr from x14 when ir[0].rd == ir[1].rn, else fallback */
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add x12, x14, x13
    TLB x21, 8, Ladd_i64
    PRELOAD_NEXT 2
    ldr x15, [x12]
    WRITE_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

Ladd_i64_str64:
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add x14, x10, x12
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add x12, x14, x13
    TLB x22, 8, Ladd_i64
    PRELOAD_NEXT 2
    WRITE_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    ldr x15, [x19, x10, lsl #3]
    str x15, [x12]
    FINISH_NEXT 2

/* ALU + ALU chains */
Ladd_i64_add_i64:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add x14, x10, x12
    WRITE_X x14, IR_RD, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x9, lsl #3]
    ldr x12, [x20, #(IR_SIZE + IR_IMM)]
    add x14, x10, x12
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x9, lsl #3]
    FINISH_NEXT 2

Ladd_r64_add_r64:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    add x14, x10, x12
    WRITE_X x14, IR_RD, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x9, lsl #3]
    ldrb w11, [x20, #(IR_SIZE + IR_RM)]
    ldr x12, [x19, x11, lsl #3]
    add x14, x10, x12
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x9, lsl #3]
    FINISH_NEXT 2

Ladd_i64_mov64:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add x14, x10, x12
    WRITE_X x14, IR_RD, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x15, [x19, x9, lsl #3]
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

Lmov64_add_i64:
    PRELOAD_NEXT 2
    READ_X x14, IR_RM, w9
    WRITE_X x14, IR_RD, w10
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x9, lsl #3]
    ldr x12, [x20, #(IR_SIZE + IR_IMM)]
    add x15, x10, x12
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

Llsr_i64_and_i64:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    ldrb w11, [x20, #IR_AUX]
    lsr x14, x10, x11
    WRITE_X x14, IR_RD, w9
    ldr x12, [x20, #(IR_SIZE + IR_IMM)]
    and x15, x14, x12
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 2

/* Epilogue fusion: LDP x29, x30, [sp], #imm + RET (zero STLF stall on x30!) */
Lldp64_post_ret:
    BASE Lldp64_post
    ldr x13, [x20, #IR_IMM]
    mov x12, x10
    add x15, x10, x13
    TLB x21, 16, Lldp64_post
    ldp x10, x11, [x12]
    str x15, [x19, w14, uxtw #3]
    WRITE_X x10, IR_RD, w9
    WRITE_X x11, IR_RM, w9
    add x20, x20, #IR_SIZE
    mov x13, x11
    b Lret_have_x13

/* Hardware-fused AES (triggers Apple Silicon native aese+aesmc fusion!) */
Laese_aesmc:
    VFP_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    aese v0.16b, v1.16b
    aesmc v0.16b, v0.16b
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

Laesd_aesimc:
    VFP_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    aesd v0.16b, v1.16b
    aesimc v0.16b, v0.16b
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

/* Paired NEON FP 4S chains (Ray Tracer / HDR / Photo Filter / Blur / SfM) */
Lvfmla4s_vfmla4s:
    FP_ARITH_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    fmla v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    fmla v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

Lvfmul4s_vfmul4s:
    FP_ARITH_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fmul v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fmul v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

Lvfmul4s_vfadd4s:
    FP_ARITH_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fmul v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fadd v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

/* ============================================================================
 * V2i: Batch 3 — xreg/uxtw/sp clones, ALU clones, branch/CMP clones, 2-op & 3-op fusions
 * ============================================================================ */

Lvcold7:
    b Lcold

.purgem VFP_CHECK
.macro VFP_CHECK
.endmacro

.purgem FP_ARITH_CHECK
.macro FP_ARITH_CHECK
.endmacro

/* Cloned non-SP xreg memory handlers (array indexing — huge in File Compression!) */
.macro MEM_XREG_NOSP_CLONE name, insn, width, bytes, dir
.irp c, c0, c1, c2, c3
L\name\()_\c:
    READ_X x10, IR_RN, w14
    READ_X x13, IR_RM, w11
.if \bytes > 1
    ldrb w11, [x20, #IR_RA]
    lsl x13, x13, x11
.endif
    add x12, x10, x13
.ifc \dir, load
    TLB x21, \bytes, Ltlb_miss_r
    PRELOAD_NEXT 1
    \insn \width\()14, [x12]
    WRITE_X x14
.else
    TLB x22, \bytes, Ltlb_miss_w
    PRELOAD_NEXT 1
    READ_X x14, IR_RD
    \insn \width\()14, [x12]
.endif
    FINISH_NEXT 1
.endr
.endmacro

MEM_XREG_NOSP_CLONE ldr64_xreg_nosp, ldr,  x, 8, load
MEM_XREG_NOSP_CLONE str64_xreg_nosp, str,  x, 8, store
MEM_XREG_NOSP_CLONE ldr32_xreg_nosp, ldr,  w, 4, load
MEM_XREG_NOSP_CLONE str32_xreg_nosp, str,  w, 4, store
MEM_XREG_NOSP_CLONE ldr16_xreg_nosp, ldrh, w, 2, load
MEM_XREG_NOSP_CLONE str16_xreg_nosp, strh, w, 2, store
MEM_XREG_NOSP_CLONE ldr8_xreg_nosp,  ldrb, w, 1, load
MEM_XREG_NOSP_CLONE str8_xreg_nosp,  strb, w, 1, store

/* Cloned non-SP uxtw memory handlers */
.macro MEM_UXTW_NOSP_CLONE name, insn, width, bytes, dir
.irp c, c0, c1, c2, c3
L\name\()_\c:
    READ_X x10, IR_RN, w14
    READ_X x13, IR_RM, w11
    mov w13, w13
.if \bytes > 1
    ldrb w11, [x20, #IR_RA]
    lsl x13, x13, x11
.endif
    add x12, x10, x13
.ifc \dir, load
    TLB x21, \bytes, Ltlb_miss_r
    PRELOAD_NEXT 1
    \insn \width\()14, [x12]
    WRITE_X x14
.else
    TLB x22, \bytes, Ltlb_miss_w
    PRELOAD_NEXT 1
    READ_X x14, IR_RD
    \insn \width\()14, [x12]
.endif
    FINISH_NEXT 1
.endr
.endmacro

MEM_UXTW_NOSP_CLONE ldr64_uxtw_nosp, ldr,  x, 8, load
MEM_UXTW_NOSP_CLONE ldr32_uxtw_nosp, ldr,  w, 4, load
MEM_UXTW_NOSP_CLONE str32_uxtw_nosp, str,  w, 4, store
MEM_UXTW_NOSP_CLONE ldr8_uxtw_nosp,  ldrb, w, 1, load

/* Cloned SP-relative stack loads/stores (direct FS_FAST_SP load!) */
.irp c, c0, c1, c2, c3
Lldr64_sp_\c:
    ldr x10, [x19, #FS_FAST_SP]
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, Lvcold7
1:
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 8, Ltlb_miss_r
    PRELOAD_NEXT 1
    ldr x14, [x12]
    WRITE_X x14
    FINISH_NEXT 1

Lstr64_sp_\c:
    ldr x10, [x19, #FS_FAST_SP]
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, Lvcold7
1:
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x22, 8, Ltlb_miss_w
    PRELOAD_NEXT 1
    READ_X x14, IR_RD
    str x14, [x12]
    FINISH_NEXT 1

Lldp64_sp_\c:
    ldr x10, [x19, #FS_FAST_SP]
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, Lvcold7
1:
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 16, Ltlb_miss_r
    PRELOAD_NEXT 1
    ldp x14, x15, [x12]
    WRITE_X x14, IR_RD, w9
    WRITE_X x15, IR_RM, w10
    FINISH_NEXT 1

Lstp64_sp_\c:
    ldr x10, [x19, #FS_FAST_SP]
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, Lvcold7
1:
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x22, 16, Ltlb_miss_w
    PRELOAD_NEXT 1
    READ_X x14, IR_RD, w9
    READ_X x15, IR_RM, w10
    stp x14, x15, [x12]
    FINISH_NEXT 1
.endr

/* 4x cloned pipelined ALU handlers (top 18 uncloned ops from File Compression sample!) */
.macro ALU_IMM_CLONE name, op, width
.irp c, c0, c1, c2, c3
L\name\()_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    \op \width\()14, \width\()10, \width\()12
    WRITE_X x14, IR_RD, w10
    FINISH_NEXT 1
.endr
.endmacro

.macro ALU_REG_CLONE name, op, width
.irp c, c0, c1, c2, c3
L\name\()_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    \op \width\()14, \width\()10, \width\()12
    WRITE_X x14, IR_RD, w10
    FINISH_NEXT 1
.endr
.endmacro

.macro ALU_LSL_CLONE name, op, width
.irp c, c0, c1, c2, c3
L\name\()_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    ldrb w13, [x20, #IR_RA]
    lsl \width\()12, \width\()12, \width\()13
    \op \width\()14, \width\()10, \width\()12
    WRITE_X x14, IR_RD, w10
    FINISH_NEXT 1
.endr
.endmacro

.macro SHIFT_IMM_CLONE name, op, width
.irp c, c0, c1, c2, c3
L\name\()_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RN, w9
    ldrb w11, [x20, #IR_AUX]
    \op \width\()14, \width\()10, \width\()11
    WRITE_X x14, IR_RD, w10
    FINISH_NEXT 1
.endr
.endmacro

ALU_IMM_CLONE   sub_i32,   sub, w
ALU_REG_CLONE   add_r32,   add, w
ALU_REG_CLONE   sub_r32,   sub, w
ALU_REG_CLONE   sub_r64,   sub, x
ALU_IMM_CLONE   and_i32,   and, w
ALU_IMM_CLONE   and_i64,   and, x
ALU_REG_CLONE   and_r32,   and, w
ALU_REG_CLONE   and_r64,   and, x
ALU_REG_CLONE   orr_r32,   orr, w
ALU_REG_CLONE   orr_r64,   orr, x
ALU_REG_CLONE   eor_r32,   eor, w
ALU_REG_CLONE   eor_r64,   eor, x
ALU_LSL_CLONE   add_lsl64, add, x
ALU_LSL_CLONE   add_lsl32, add, w
SHIFT_IMM_CLONE lsl_i64,   lsl, x
SHIFT_IMM_CLONE lsr_i64,   lsr, x
SHIFT_IMM_CLONE lsl_i32,   lsl, w
SHIFT_IMM_CLONE lsr_i32,   lsr, w

/* Local branch trampolines for V2i handlers (within ±32 KiB for tbnz/tbz) */
Lbr3_exact: b Lexact_branch
Lbr3_far:   b Lbranch_far
Lbr3_poll:  b Lpoll

/* 4x cloned CBZ/CBNZ/B with fallthrough preload */
.macro ZBR_CLONE name, width, cond
.irp c, c0, c1, c2, c3
L\name\()_\c:
    PRELOAD_NEXT 1
    READ_X x10, IR_RD
    \cond \width\()10, 1f
    FINISH_NEXT 1
1:
    BRANCH_TAKEN_INLINE Lbr3_exact, Lbr3_far, Lbr3_poll
.endr
.endmacro

ZBR_CLONE cbz64,  x, cbz
ZBR_CLONE cbnz64, x, cbnz
ZBR_CLONE cbz32,  w, cbz
ZBR_CLONE cbnz32, w, cbnz

.irp c, c0, c1, c2, c3
Lb_clone_\c:
    BRANCH_TAKEN_INLINE Lbr3_exact, Lbr3_far, Lbr3_poll
.endr

/* 4x cloned CMP + B.cond (NO WRITE_X to REG_SINK! Preloaded fallthrough!) */
.macro CMPI_BR_ONE width, suffix, cc
.irp c, c0, c1, c2, c3
Lf_cmpi\suffix\()_\cc\()_\c:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN
    ldr x12, [x20, #IR_IMM]
    cmp \width\()10, \width\()12
    b.\cc 1f
    FINISH_NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr3_exact, Lbr3_far, Lbr3_poll
.endr
.endmacro

.macro CMPR_BR_ONE width, suffix, cc
.irp c, c0, c1, c2, c3
Lf_cmpr\suffix\()_\cc\()_\c:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN
    READ_X x12, IR_RM, w11
    cmp \width\()10, \width\()12
    b.\cc 1f
    FINISH_NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr3_exact, Lbr3_far, Lbr3_poll
.endr
.endmacro

.macro B_CLONE_ONE cc
.irp c, c0, c1, c2, c3
Lb_\cc\()_clone_\c:
    PRELOAD_NEXT 1
    b.\cc 1f
    FINISH_NEXT 1
1:
    BRANCH_TAKEN_INLINE Lbr3_exact, Lbr3_far, Lbr3_poll
.endr
.endmacro

.irp cc, eq, ne, hs, lo, hi, ls, ge, lt
    CMPI_BR_ONE x, 64, \cc
    CMPI_BR_ONE w, 32, \cc
    CMPR_BR_ONE x, 64, \cc
    CMPR_BR_ONE w, 32, \cc
    B_CLONE_ONE \cc
.endr

/* ============================================================================
 * 3-Op Superinstructions (3 guest insns -> 1 br x16!)
 * ============================================================================ */

Lbr3b_exact: b Lexact_branch
Lbr3b_far:   b Lbranch_far
Lbr3b_poll:  b Lpoll

/* Loop counter tail: ADD Rd, Rn, #imm; CMP Rd, Rm; B.NE / B.LO target */
.macro ADD_CMPR_BR name, width, cc
L\name:
    PRELOAD_NEXT 3
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add \width\()14, \width\()10, \width\()12
    WRITE_X x14, IR_RD, w9
    ldrb w11, [x20, #(IR_SIZE + IR_RM)]
    ldr x12, [x19, x11, lsl #3]
    cmp \width\()14, \width\()12
    b.\cc 1f
    FINISH_NEXT 3
1:
    add x20, x20, #(IR_SIZE * 2)
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endmacro

ADD_CMPR_BR add_i64_cmpr64_bne, x, ne
ADD_CMPR_BR add_i64_cmpr64_blo, x, lo
ADD_CMPR_BR add_i32_cmpr32_bne, w, ne
ADD_CMPR_BR add_i32_cmpr32_blo, w, lo

.macro ADD_CMPI_BR name, width, cc
L\name:
    PRELOAD_NEXT 3
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    add \width\()14, \width\()10, \width\()12
    WRITE_X x14, IR_RD, w9
    ldr x12, [x20, #(IR_SIZE + IR_IMM)]
    cmp \width\()14, \width\()12
    b.\cc 1f
    FINISH_NEXT 3
1:
    add x20, x20, #(IR_SIZE * 2)
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endmacro

ADD_CMPI_BR add_i64_cmpi64_bne, x, ne
ADD_CMPI_BR add_i64_cmpi64_blo, x, lo
ADD_CMPI_BR add_i32_cmpi32_bne, w, ne
ADD_CMPI_BR add_i32_cmpi32_blo, w, lo

/* Load + Compare imm + Branch: LDR Rd, [Rn, #off]; CMP Rd, #imm; B.EQ/NE target */
.macro LDR_CMPI_BR name, ld, width, bytes, cc
L\name:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, \bytes, Ltlb_miss_r
    PRELOAD_NEXT 3
    \ld \width\()15, [x12]
    WRITE_X x15, IR_RD, w9
    ldr x12, [x20, #(IR_SIZE + IR_IMM)]
    cmp \width\()15, \width\()12
    b.\cc 1f
    FINISH_NEXT 3
1:
    add x20, x20, #(IR_SIZE * 2)
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endmacro

LDR_CMPI_BR ldr64_cmpi64_beq, ldr,  x, 8, eq
LDR_CMPI_BR ldr64_cmpi64_bne, ldr,  x, 8, ne
LDR_CMPI_BR ldr32_cmpi32_beq, ldr,  w, 4, eq
LDR_CMPI_BR ldr32_cmpi32_bne, ldr,  w, 4, ne
LDR_CMPI_BR ldr8_cmpi32_beq,  ldrb, w, 1, eq
LDR_CMPI_BR ldr8_cmpi32_bne,  ldrb, w, 1, ne

/* Global load: ADRP Rd, pg; ADD Rd, Rd, #lo; LDR Rt, [Rd, #off] (when rd0 == rd1 == rn2) */
Ladrp_add_ldr64:
    ldr x14, [x20, #IR_IMM]
    ldr x15, [x20, #(IR_SIZE + IR_IMM)]
    add x14, x14, x26
    add x14, x14, x15
    ldr x13, [x20, #(IR_SIZE * 2 + IR_IMM)]
    add x12, x14, x13
    TLB x21, 8, Ltlb_miss_r
    PRELOAD_NEXT 3
    ldr x15, [x12]
    WRITE_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE * 2 + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 3

Ladrp_add_ldr32:
    ldr x14, [x20, #IR_IMM]
    ldr x15, [x20, #(IR_SIZE + IR_IMM)]
    add x14, x14, x26
    add x14, x14, x15
    ldr x13, [x20, #(IR_SIZE * 2 + IR_IMM)]
    add x12, x14, x13
    TLB x21, 4, Ltlb_miss_r
    PRELOAD_NEXT 3
    ldr w15, [x12]
    WRITE_X x14, IR_RD, w9
    ldrb w10, [x20, #(IR_SIZE * 2 + IR_RD)]
    str x15, [x19, x10, lsl #3]
    FINISH_NEXT 3

/* ============================================================================
 * 2-Op Superinstructions: CMP+CSEL, ADDS/ANDSR/FCMP+B.cc, LDR+STR, SUB+CBZ, NEON
 * ============================================================================ */

.macro CMPI_CSEL width, suffix
.irp cc, eq, ne, lo, hs, lt, ge
Lf_cmpi\suffix\()_csel_\cc:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    cmp \width\()10, \width\()12
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x9, lsl #3]
    ldrb w11, [x20, #(IR_SIZE + IR_RM)]
    ldr x12, [x19, x11, lsl #3]
    csel \width\()14, \width\()10, \width\()12, \cc
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x9, lsl #3]
    FINISH_NEXT 2
.endr
.endmacro

.macro CMPR_CSEL width, suffix
.irp cc, eq, ne, lo, hs, lt, ge
Lf_cmpr\suffix\()_csel_\cc:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    READ_X x12, IR_RM, w11
    cmp \width\()10, \width\()12
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x9, lsl #3]
    ldrb w11, [x20, #(IR_SIZE + IR_RM)]
    ldr x12, [x19, x11, lsl #3]
    csel \width\()14, \width\()10, \width\()12, \cc
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x9, lsl #3]
    FINISH_NEXT 2
.endr
.endmacro

CMPI_CSEL x, 64
CMPI_CSEL w, 32
CMPR_CSEL x, 64
CMPR_CSEL w, 32

.macro ADDS_I_BR name, width, cc
L\name:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN
    ldr x12, [x20, #IR_IMM]
    adds \width\()14, \width\()10, \width\()12
    WRITE_X x14
    b.\cc 1f
    FINISH_NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endmacro

ADDS_I_BR f_addsi64_eq, x, eq
ADDS_I_BR f_addsi64_ne, x, ne
ADDS_I_BR f_addsi32_eq, w, eq
ADDS_I_BR f_addsi32_ne, w, ne

.macro ANDS_R_BR name, width, cc
L\name:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN
    READ_X x12, IR_RM, w11
    ands \width\()14, \width\()10, \width\()12
    WRITE_X x14
    b.\cc 1f
    FINISH_NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endmacro

ANDS_R_BR f_andsr64_eq, x, eq
ANDS_R_BR f_andsr64_ne, x, ne
ANDS_R_BR f_andsr32_eq, w, eq
ANDS_R_BR f_andsr32_ne, w, ne

.macro FCMP_BR r, suffix
.irp cc, eq, ne, mi, pl, gt, ge, lt, le
Lf_fcmp_\suffix\()_\cc:
    FP_ARITH_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcmp \r\()1, \r\()2
    b.\cc 1f
    FINISH_NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endr
.endmacro

FCMP_BR s, s
FCMP_BR d, d

/* Memory copy pair: LDR Rt, [Rn, #off0]; STR Rt, [Rm, #off1] (non-SP, zero STLF stall!) */
.macro LDR_STR_COPY name, ld, st, width, bytes, fallback
L\name:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, \bytes, \fallback
    mov x15, x12
    ldrb w14, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add x12, x10, x13
    TLB x22, \bytes, \fallback
    PRELOAD_NEXT 2
    \ld \width\()14, [x15]
    WRITE_X x14, IR_RD, w9
    \st \width\()14, [x12]
    FINISH_NEXT 2
.endmacro

LDR_STR_COPY ldr64_str64, ldr,  str,  x, 8, Lldr64_off
LDR_STR_COPY ldr32_str32, ldr,  str,  w, 4, Lldr32_off
LDR_STR_COPY ldr8_str8,   ldrb, strb, w, 1, Lldr8_off

Lldr32_add_i32:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 4, Ltlb_miss_r
    PRELOAD_NEXT 2
    ldr w15, [x12]
    WRITE_X x15, IR_RD, w9
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add w14, w15, w13
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    str x14, [x19, x10, lsl #3]
    FINISH_NEXT 2

.macro SUB_I_ZBR name, width, zcond
L\name:
    PRELOAD_NEXT 2
    READ_X x10, IR_RN, w9
    ldr x12, [x20, #IR_IMM]
    sub \width\()14, \width\()10, \width\()12
    WRITE_X x14, IR_RD, w9
    \zcond \width\()14, 1f
    FINISH_NEXT 2
1:
    add x20, x20, #IR_SIZE
    BRANCH_TAKEN_INLINE Lbr3b_exact, Lbr3b_far, Lbr3b_poll
.endmacro

SUB_I_ZBR sub_i64_cbz64,  x, cbz
SUB_I_ZBR sub_i64_cbnz64, x, cbnz
SUB_I_ZBR sub_i32_cbz32,  w, cbz
SUB_I_ZBR sub_i32_cbnz32, w, cbnz

/* NEON VLDR128 + VFMLA/VFMUL + VSDOT+VSDOT */
Lvldr128_vfmla4s:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 16, Ltlb_miss_r
    PRELOAD_NEXT 2
    ldr q1, [x12]
    ldrb w9, [x20, #IR_RD]
    str q1, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    fmla v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

Lvldr128_vfmul4s:
    READ_X x10, IR_RN, w14
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 16, Ltlb_miss_r
    PRELOAD_NEXT 2
    ldr q1, [x12]
    ldrb w9, [x20, #IR_RD]
    str q1, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fmul v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

Lvsdot4s_vsdot4s:
    VFP_CHECK
    PRELOAD_NEXT 2
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    sdot v0.4s, v1.16b, v2.16b
    str q0, [x19, x11, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    sdot v0.4s, v1.16b, v2.16b
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2

/* Paired SP-relative STP64+STP64 and LDP64+LDP64 (prologues & epilogues!) */
Lstp64_stp64_sp:
    ldr x10, [x19, #FS_FAST_SP]
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, Lvcold7
1:
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x22, Lstp64_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    add x14, x12, x13
    READ_X x10, IR_RD, w9
    READ_X x11, IR_RM, w9
    stp x10, x11, [x12]
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    ldr x10, [x19, x9, lsl #3]
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x11, [x19, x9, lsl #3]
    stp x10, x11, [x14]
    FINISH_NEXT 2

Lldp64_ldp64_sp:
    ldr x10, [x19, #FS_FAST_SP]
    tbz x27, #FLAG_SP_ALIGN, 1f
    and x9, x10, #15
    cbnz x9, Lvcold7
1:
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    SAME_BASE_TLB x21, Lldp64_off
    PRELOAD_NEXT 2
    ldrb w13, [x20, #IR_RA]
    add x14, x12, x13
    ldp x10, x11, [x12]
    ldp x12, x13, [x14]
    WRITE_X x10, IR_RD, w9
    WRITE_X x11, IR_RM, w9
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str x12, [x19, x9, lsl #3]
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    str x13, [x19, x9, lsl #3]
    FINISH_NEXT 2

/* ============================================================================
 * V2j: LD/ST 2..4 single-lane, fixed-point FCVTZS/FCVTZU, native memcpy/memset
 *      loops, & zero-branch unrolled NEON/Mem superinstructions
 * ============================================================================ */
Lvcold_v2j:
    b Lcold
Lloop_poll:
    b Lpoll
Lloop_fb_vldr128:
    b Lvldr128_post
Lloop_fb_subs64:
    b Lsubs_i64
Lloop_fb_vstp128:
    b Lvstp128_off
Lloop_fb_add64:
    b Ladd_i64
Lloop_fb_vldp128_pre:
    b Lvldp128_pre
Lloop_fb_vldr128_off:
    b Lvldr128_off

/* AdvSIMD LD2/3/4 & ST2/3/4 single-element lane (flags: 0=off, 2=post-imm, 6=post-reg) */
.macro VLDSTN_LANE dir, n, sz, ldinsn, stinsn, reg, bytes
Lv\dir\()\n\()l_\sz:
    BASE Lvcold_v2j
    mov x12, x10
    mov x15, x10
.ifc \dir, ld
    TLB x21, (\n * \bytes), Ltlb_miss_r
.else
    TLB x22, (\n * \bytes), Ltlb_miss_w
.endif
    ldrb w9, [x20, #IR_RD]
    ldrb w11, [x20, #IR_AUX]
    add x9, x19, x9, lsl #4
    add x9, x9, x11
.ifc \dir, ld
    \ldinsn \reg\()10, [x12]
    \ldinsn \reg\()11, [x12, #\bytes]
    \stinsn \reg\()10, [x9]
    \stinsn \reg\()11, [x9, #16]
  .if \n >= 3
    \ldinsn \reg\()10, [x12, #(\bytes * 2)]
    \stinsn \reg\()10, [x9, #32]
  .endif
  .if \n >= 4
    \ldinsn \reg\()11, [x12, #(\bytes * 3)]
    \stinsn \reg\()11, [x9, #48]
  .endif
.else
    \ldinsn \reg\()10, [x9]
    \ldinsn \reg\()11, [x9, #16]
    \stinsn \reg\()10, [x12]
    \stinsn \reg\()11, [x12, #\bytes]
  .if \n >= 3
    \ldinsn \reg\()10, [x9, #32]
    \stinsn \reg\()10, [x12, #(\bytes * 2)]
  .endif
  .if \n >= 4
    \ldinsn \reg\()11, [x9, #48]
    \stinsn \reg\()11, [x12, #(\bytes * 3)]
  .endif
.endif
    ldrb w11, [x20, #IR_FLAGS]
    tbz w11, #1, 2f
    tbnz w11, #2, 1f
    add x13, x15, #(\n * \bytes)
    str x13, [x19, w14, uxtw #3]
    NEXT
1:
    READ_X x13, IR_RM, w11
    add x13, x15, x13
    str x13, [x19, w14, uxtw #3]
2:
    NEXT
.endmacro

.irp n, 2, 3, 4
  .irp dir, ld, st
    VLDSTN_LANE \dir, \n, b, ldrb, strb, w, 1
    VLDSTN_LANE \dir, \n, h, ldrh, strh, w, 2
    VLDSTN_LANE \dir, \n, s, ldr,  str,  w, 4
    VLDSTN_LANE \dir, \n, d, ldr,  str,  x, 8
  .endr
.endr

/* Scalar Fixed-Point FCVTZS / FCVTZU: ir.imm holds exact 2^fbits float/double */
.macro FP_TO_FIX name, insn, gr, fr
L\name:
    PRELOAD_NEXT 1
    ldrb w9, [x20, #IR_RN]
    ldr q1, [x19, x9, lsl #4]
    ldr \fr\()2, [x20, #IR_IMM]
    fmul \fr\()0, \fr\()1, \fr\()2
    \insn \gr\()14, \fr\()0
    WRITE_X x14
    FINISH_NEXT 1
.endmacro

FP_TO_FIX fcvtzs_fix_ws, fcvtzs, w, s
FP_TO_FIX fcvtzs_fix_xs, fcvtzs, x, s
FP_TO_FIX fcvtzs_fix_wd, fcvtzs, w, d
FP_TO_FIX fcvtzs_fix_xd, fcvtzs, x, d
FP_TO_FIX fcvtzu_fix_ws, fcvtzu, w, s
FP_TO_FIX fcvtzu_fix_xs, fcvtzu, x, s
FP_TO_FIX fcvtzu_fix_wd, fcvtzu, w, d
FP_TO_FIX fcvtzu_fix_xd, fcvtzu, x, d

/* Page-bounded native memcpy (16B post-inc) & memset (16B stp post-inc) loops */
Lloop_memcpy_q16:
    tbnz x27, #FLAG_EXACT, Lloop_fb_vldr128
    ldrb w5, [x20, #(IR_SIZE + IR_RD)]
    ldr x6, [x19, x5, lsl #3]
    sub x9, x6, #2
    lsr x9, x9, #28
    cbnz x9, Lloop_fb_vldr128
    ldrb w7, [x20, #IR_RN]
    ldr x12, [x19, x7, lsl #3]
    mov x4, x12
    TLB x21, 16, Lvldr128_post
    mov x14, x12
    ldrb w8, [x20, #(IR_SIZE * 2 + IR_RN)]
    ldr x12, [x19, x8, lsl #3]
    mov x3, x12
    TLB x22, 16, Lvldr128_post
    and x9, x4, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x9, x9, #4
    and x11, x3, #0xfff
    sub x11, x10, x11
    lsr x11, x11, #4
    cmp x9, x11
    csel x15, x9, x11, lo
    cmp x6, x15
    csel x15, x6, x15, lo
    mov x10, x15
1:
    ldr q0, [x14], #16
    str q0, [x12], #16
    subs x15, x15, #1
    b.ne 1b
    ldrb w9, [x20, #IR_RD]
    str q0, [x19, x9, lsl #4]
    add x4, x4, x10, lsl #4
    str x4, [x19, x7, lsl #3]
    add x3, x3, x10, lsl #4
    str x3, [x19, x8, lsl #3]
    sub x6, x6, x10
    str x6, [x19, x5, lsl #3]
    add x9, x6, #1
    subs x9, x9, #1
    b.eq 2f
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_memcpy_q16
2:
    NEXT 4

Lloop_memset_stp16:
    tbnz x27, #FLAG_EXACT, Lloop_fb_subs64
    ldrb w5, [x20, #IR_RD]
    ldr x6, [x19, x5, lsl #3]
    sub x9, x6, #2
    lsr x9, x9, #28
    cbnz x9, Lloop_fb_subs64
    ldrb w8, [x20, #(IR_SIZE + IR_RN)]
    ldr x12, [x19, x8, lsl #3]
    mov x3, x12
    TLB x22, 16, Lsubs_i64
    and x9, x3, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x15, x9, #4
    cmp x6, x15
    csel x15, x6, x15, lo
    mov x10, x15
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    ldr x13, [x19, x9, lsl #3]
    ldrb w9, [x20, #(IR_SIZE + IR_RM)]
    ldr x14, [x19, x9, lsl #3]
1:
    stp x13, x14, [x12], #16
    subs x15, x15, #1
    b.ne 1b
    add x3, x3, x10, lsl #4
    str x3, [x19, x8, lsl #3]
    sub x6, x6, x10
    str x6, [x19, x5, lsl #3]
    add x9, x6, #1
    subs x9, x9, #1
    b.eq 2f
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_memset_stp16
2:
    NEXT 3

/* Glibc memcpy/memmove forward 64B pipelined loop (8 insns) */
Lloop_glibc_memcpy64:
    tbnz x27, #FLAG_EXACT, Lloop_fb_vstp128
    ldrb w5, [x20, #(IR_SIZE * 6 + IR_RD)]   // Rc idx
    ldr x6, [x19, x5, lsl #3]                // Rc
    sub x9, x6, #65
    lsr x9, x9, #28
    cbnz x9, Lloop_fb_vstp128                // require 65 <= Rc <= 2^28+64
    ldrb w8, [x20, #IR_RN]                   // Rd idx
    ldr x3, [x19, x8, lsl #3]                // Rd
    add x12, x3, #16                         // dst_va = Rd + 0x10
    TLB x22, 64, Lvstp128_off
    mov x0, x12                              // x0 = dst_hva
    ldrb w7, [x20, #(IR_SIZE + IR_RN)]       // Rs idx
    ldr x4, [x19, x7, lsl #3]                // Rs
    add x12, x4, #80                         // src_va = Rs + 0x50
    TLB x21, 64, Lvstp128_off                // x12 = src_hva
    // Page-safe 64B chunk count: min(((Rc-1)>>6)+1, (4096-((Rd+16)&4095))>>6, (4096-((Rs+80)&4095))>>6)
    add x9, x3, #16
    and x9, x9, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x9, x9, #6                           // dst_rem (1..64)
    add x11, x4, #80
    and x11, x11, #0xfff
    sub x11, x10, x11
    lsr x11, x11, #6                         // src_rem (1..64)
    cmp x9, x11
    csel x15, x9, x11, lo
    sub x9, x6, #1
    lsr x9, x9, #6
    add x9, x9, #1                           // total_iters
    cmp x9, x15
    csel x15, x9, x15, lo                    // n (1..64)
    mov x10, x15                             // save n
    // Load initial qA, qB, qC, qD
    ldrb w1, [x20, #IR_RD]
    ldrb w2, [x20, #IR_RM]
    ldrb w13, [x20, #(IR_SIZE * 2 + IR_RD)]
    ldrb w14, [x20, #(IR_SIZE * 2 + IR_RM)]
    ldr q0, [x19, x1, lsl #4]
    ldr q1, [x19, x2, lsl #4]
    ldr q2, [x19, x13, lsl #4]
    ldr q3, [x19, x14, lsl #4]
1:
    stp q0, q1, [x0]
    ldp q0, q1, [x12]
    stp q2, q3, [x0, #32]
    ldp q2, q3, [x12, #32]
    add x0, x0, #64
    add x12, x12, #64
    subs x15, x15, #1
    b.ne 1b
    // Commit qA..qD, Rs, Rd, Rc, exact final NZCV
    str q0, [x19, x1, lsl #4]
    str q1, [x19, x2, lsl #4]
    str q2, [x19, x13, lsl #4]
    str q3, [x19, x14, lsl #4]
    add x4, x4, x10, lsl #6
    str x4, [x19, x7, lsl #3]
    add x3, x3, x10, lsl #6
    str x3, [x19, x8, lsl #3]
    sub x6, x6, x10, lsl #6
    str x6, [x19, x5, lsl #3]
    add x9, x6, #64
    subs x9, x9, #64
    b.ls 2f
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_glibc_memcpy64
2:
    NEXT 8

/* Glibc memset dc zva 64B zero-fill loop (4 insns) */
Lloop_glibc_memset_zva64:
    tbnz x27, #FLAG_EXACT, Lloop_fb_add64
    ldrb w5, [x20, #(IR_SIZE * 2 + IR_RD)]   // Rc idx
    ldr x6, [x19, x5, lsl #3]                // Rc
    sub x9, x6, #65
    lsr x9, x9, #28
    cbnz x9, Lloop_fb_add64
    ldrb w8, [x20, #IR_RD]                   // Rd idx
    ldr x3, [x19, x8, lsl #3]                // Rd
    and x9, x3, #63
    cbnz x9, Lloop_fb_add64                  // require 64B-aligned Rd
    add x12, x3, #64                         // dst_va = Rd + 64
    TLB x22, 64, Ladd_i64
    add x9, x3, #64
    and x9, x9, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x15, x9, #6                          // dst_rem (1..64)
    sub x9, x6, #1
    lsr x9, x9, #6
    add x9, x9, #1
    cmp x9, x15
    csel x15, x9, x15, lo
    mov x10, x15
    movi v0.16b, #0
1:
    stp q0, q0, [x12]
    stp q0, q0, [x12, #32]
    add x12, x12, #64
    subs x15, x15, #1
    b.ne 1b
    add x3, x3, x10, lsl #6
    str x3, [x19, x8, lsl #3]
    sub x6, x6, x10, lsl #6
    str x6, [x19, x5, lsl #3]
    add x9, x6, #64
    subs x9, x9, #64
    b.ls 2f
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_glibc_memset_zva64
2:
    NEXT 4

/* Glibc memset stp q0,q0 64B fill loop (5 insns) */
Lloop_glibc_memset_q64:
    tbnz x27, #FLAG_EXACT, Lloop_fb_vstp128
    ldrb w5, [x20, #(IR_SIZE * 3 + IR_RD)]   // Rc idx
    ldr x6, [x19, x5, lsl #3]                // Rc
    sub x9, x6, #65
    lsr x9, x9, #28
    cbnz x9, Lloop_fb_vstp128
    ldrb w8, [x20, #IR_RN]                   // Rd idx
    ldr x3, [x19, x8, lsl #3]                // Rd
    add x12, x3, #32                         // dst_va = Rd + 0x20
    TLB x22, 64, Lvstp128_off
    add x9, x3, #32
    and x9, x9, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x15, x9, #6                          // dst_rem (1..64)
    sub x9, x6, #1
    lsr x9, x9, #6
    add x9, x9, #1
    cmp x9, x15
    csel x15, x9, x15, lo
    mov x10, x15
    ldrb w9, [x20, #IR_RD]
    ldr q0, [x19, x9, lsl #4]
1:
    stp q0, q0, [x12]
    stp q0, q0, [x12, #32]
    add x12, x12, #64
    subs x15, x15, #1
    b.ne 1b
    add x3, x3, x10, lsl #6
    str x3, [x19, x8, lsl #3]
    sub x6, x6, x10, lsl #6
    str x6, [x19, x5, lsl #3]
    add x9, x6, #64
    subs x9, x9, #64
    b.ls 2f
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_glibc_memset_q64
2:
    NEXT 5

/* Glibc strlen 32B NEON scan loop (6 insns, preserves NZCV!) */
Lloop_glibc_strlen32:
    tbnz x27, #FLAG_EXACT, Lloop_fb_vldp128_pre
    ldrb w7, [x20, #IR_RN]                   // Rs idx
    ldr x3, [x19, x7, lsl #3]                // Rs
    add x12, x3, #32                         // src_va = Rs + 32
    and x9, x12, #31
    cbnz x9, Lloop_fb_vldp128_pre            // require 32B-aligned
    TLB x21, 32, Lvldp128_pre
    add x9, x3, #32
    and x9, x9, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x15, x9, #5                          // rem (1..128)
    mov x10, x15
1:
    ldp q1, q2, [x12], #32
    uminp v0.16b, v1.16b, v2.16b
    uminp v0.16b, v0.16b, v0.16b
    cmeq v0.8b, v0.8b, #0
    fmov x14, d0
    cbnz x14, 2f
    sub x15, x15, #1
    cbnz x15, 1b
    // Reached page end without NUL: iters_done = x10
    add x3, x3, x10, lsl #5
    str x3, [x19, x7, lsl #3]
    ldrb w9, [x20, #IR_RD]
    ldrb w11, [x20, #IR_RM]
    str q1, [x19, x9, lsl #4]
    str q2, [x19, x11, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str q0, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE * 4 + IR_RD)]
    str x14, [x19, x9, lsl #3]
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_glibc_strlen32
2:
    sub x10, x10, x15
    add x10, x10, #1
    add x3, x3, x10, lsl #5
    str x3, [x19, x7, lsl #3]
    ldrb w9, [x20, #IR_RD]
    ldrb w11, [x20, #IR_RM]
    str q1, [x19, x9, lsl #4]
    str q2, [x19, x11, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str q0, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE * 4 + IR_RD)]
    str x14, [x19, x9, lsl #3]
    NEXT 6

/* Glibc memcmp 64B NEON compare loop (20 insns) */
Lloop_glibc_memcmp64:
    tbnz x27, #FLAG_EXACT, Lloop_fb_vldr128_off
    ldrb w5, [x20, #(IR_SIZE * 2 + IR_RD)]   // Rc idx
    ldr x6, [x19, x5, lsl #3]                // Rc
    sub x9, x6, #65
    lsr x9, x9, #28
    cbnz x9, Lloop_fb_vldr128_off
    ldrb w7, [x20, #IR_RN]                   // p0 idx
    ldr x3, [x19, x7, lsl #3]                // p0
    add x12, x3, #16
    TLB x21, 64, Lvldr128_off
    mov x0, x12                              // x0 = p0_hva
    ldrb w8, [x20, #(IR_SIZE + IR_RN)]       // p1 idx
    ldr x4, [x19, x8, lsl #3]                // p1
    add x12, x4, #16
    TLB x21, 64, Lvldr128_off                // x12 = p1_hva
    add x9, x3, #16
    and x9, x9, #0xfff
    mov x10, #4096
    sub x9, x10, x9
    lsr x9, x9, #6
    add x11, x4, #16
    and x11, x11, #0xfff
    sub x11, x10, x11
    lsr x11, x11, #6
    cmp x9, x11
    csel x15, x9, x11, lo
    sub x9, x6, #1
    lsr x9, x9, #6
    add x9, x9, #1
    cmp x9, x15
    csel x15, x9, x15, lo
    mov x10, x15
1:
    ldp q0, q2, [x0]
    ldp q1, q3, [x12]
    eor v0.16b, v0.16b, v1.16b
    eor v1.16b, v2.16b, v3.16b
    umaxp v0.16b, v0.16b, v1.16b
    ldp q2, q4, [x0, #32]
    ldp q3, q5, [x12, #32]
    eor v1.16b, v2.16b, v3.16b
    eor v2.16b, v4.16b, v5.16b
    umaxp v1.16b, v1.16b, v2.16b
    umaxp v0.16b, v0.16b, v1.16b
    umaxp v0.16b, v0.16b, v0.16b
    fmov x14, d0
    cbnz x14, 2f
    add x0, x0, #64
    add x12, x12, #64
    sub x15, x15, #1
    cbnz x15, 1b
    b 3f
2:
    sub x10, x10, x15
    add x10, x10, #1
3:
    // Commit v0..v5, p0, p1, Rc, Rt, exact final NZCV
    ldrb w9, [x20, #IR_RD]
    str q0, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE + IR_RD)]
    str q1, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE * 3 + IR_RD)]
    str q2, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE * 4 + IR_RD)]
    str q3, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE * 10 + IR_RD)]
    str q4, [x19, x9, lsl #4]
    ldrb w9, [x20, #(IR_SIZE * 11 + IR_RD)]
    str q5, [x19, x9, lsl #4]
    add x3, x3, x10, lsl #6
    str x3, [x19, x7, lsl #3]
    add x4, x4, x10, lsl #6
    str x4, [x19, x8, lsl #3]
    sub x6, x6, x10, lsl #6
    str x6, [x19, x5, lsl #3]
    ldrb w9, [x20, #(IR_SIZE * 17 + IR_RD)]
    str x14, [x19, x9, lsl #3]
    add x9, x6, #64
    subs x9, x9, #64
    ccmp x14, #0, #0, hi
    b.ne 4f
    sub x28, x28, x10, lsl #12
    tbnz x28, #63, Lloop_poll
    b Lloop_glibc_memcmp64
4:
    NEXT 20

/* Zero-branch unrolled 4-op & 2-op straight-line NEON/Mem superinstructions */
Lvsdot4s_x4:
    PRELOAD_NEXT 4
.irp k, 0, 1, 2, 3
    ldrb w9,  [x20, #(IR_SIZE * \k + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE * \k + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE * \k + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    sdot v0.4s, v1.16b, v2.16b
    str q0, [x19, x11, lsl #4]
.endr
    FINISH_NEXT 4

Lvfmla4s_x4:
    PRELOAD_NEXT 4
.irp k, 0, 1, 2, 3
    ldrb w9,  [x20, #(IR_SIZE * \k + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE * \k + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE * \k + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    fmla v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
.endr
    FINISH_NEXT 4

Lvfmul_e_4s_x4:
    PRELOAD_NEXT 4
.irp k, 0, 1, 2, 3
    ldrb w9,  [x20, #(IR_SIZE * \k + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE * \k + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE * \k + IR_RD)]
    ldrb w12, [x20, #(IR_SIZE * \k + IR_AUX)]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr s2, [x10, x12]
    fmul v0.4s, v1.4s, v2.s[0]
    str q0, [x19, x11, lsl #4]
.endr
    FINISH_NEXT 4

Lvldr128_nosp_x4:
    ldrb w14, [x20, #IR_RN]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 16, Lvldr128_off
    mov x4, x12
    ldrb w14, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add x12, x10, x13
    TLB x21, 16, Lvldr128_off
    mov x5, x12
    ldrb w14, [x20, #(IR_SIZE * 2 + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE * 2 + IR_IMM)]
    add x12, x10, x13
    TLB x21, 16, Lvldr128_off
    mov x6, x12
    ldrb w14, [x20, #(IR_SIZE * 3 + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE * 3 + IR_IMM)]
    add x12, x10, x13
    TLB x21, 16, Lvldr128_off
    PRELOAD_NEXT 4
    ldr q0, [x4]
    ldr q1, [x5]
    ldr q2, [x6]
    ldr q3, [x12]
    ldrb w9,  [x20, #IR_RD]
    ldrb w10, [x20, #(IR_SIZE + IR_RD)]
    ldrb w11, [x20, #(IR_SIZE * 2 + IR_RD)]
    ldrb w14, [x20, #(IR_SIZE * 3 + IR_RD)]
    str q0, [x19, x9, lsl #4]
    str q1, [x19, x10, lsl #4]
    str q2, [x19, x11, lsl #4]
    str q3, [x19, x14, lsl #4]
    FINISH_NEXT 4

.macro VUSHLL0_PAIR name, i0, t0, i1, t1
L\name:
    PRELOAD_NEXT 2
    ldrb w9,  [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \i0 v0.8h, v1.\t0, #0
    str q0, [x19, x11, lsl #4]
    ldrb w9,  [x20, #(IR_SIZE + IR_RN)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q2, [x19, x9, lsl #4]
    \i1 v3.8h, v2.\t1, #0
    str q3, [x19, x11, lsl #4]
    FINISH_NEXT 2
.endmacro

VUSHLL0_PAIR vushll0_ll, ushll,  8b,  ushll,  8b
VUSHLL0_PAIR vushll0_lh, ushll,  8b,  ushll2, 16b
VUSHLL0_PAIR vushll0_hl, ushll2, 16b, ushll,  8b
VUSHLL0_PAIR vushll0_hh, ushll2, 16b, ushll2, 16b

.macro VUMULL4S_PAIR name, i0, t0, i1, t1, acc
L\name:
    PRELOAD_NEXT 2
    ldrb w9,  [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
.if \acc
    ldr q0, [x19, x11, lsl #4]
.endif
    \i0 v0.4s, v1.\t0, v2.\t0
    str q0, [x19, x11, lsl #4]
    ldrb w9,  [x20, #(IR_SIZE + IR_RN)]
    ldrb w10, [x20, #(IR_SIZE + IR_RM)]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
.if \acc
    ldr q0, [x19, x11, lsl #4]
.endif
    \i1 v0.4s, v1.\t1, v2.\t1
    str q0, [x19, x11, lsl #4]
    FINISH_NEXT 2
.endmacro

VUMULL4S_PAIR vumull4s_ll, umull,  4h, umull,  4h, 0
VUMULL4S_PAIR vumull4s_lh, umull,  4h, umull2, 8h, 0
VUMULL4S_PAIR vumull4s_hl, umull2, 8h, umull,  4h, 0
VUMULL4S_PAIR vumull4s_hh, umull2, 8h, umull2, 8h, 0
VUMULL4S_PAIR vumlal4s_ll, umlal,  4h, umlal,  4h, 1
VUMULL4S_PAIR vumlal4s_lh, umlal,  4h, umlal2, 8h, 1
VUMULL4S_PAIR vumlal4s_hl, umlal2, 8h, umlal,  4h, 1
VUMULL4S_PAIR vumlal4s_hh, umlal2, 8h, umlal2, 8h, 1

Lldr8_nosp_x4:
    ldrb w14, [x20, #IR_RN]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
    TLB x21, 1, Lldr8_off
    mov x4, x12
    ldrb w14, [x20, #(IR_SIZE + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE + IR_IMM)]
    add x12, x10, x13
    TLB x21, 1, Lldr8_off
    mov x5, x12
    ldrb w14, [x20, #(IR_SIZE * 2 + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE * 2 + IR_IMM)]
    add x12, x10, x13
    TLB x21, 1, Lldr8_off
    mov x6, x12
    ldrb w14, [x20, #(IR_SIZE * 3 + IR_RN)]
    ldr x10, [x19, x14, lsl #3]
    ldr x13, [x20, #(IR_SIZE * 3 + IR_IMM)]
    add x12, x10, x13
    TLB x21, 1, Lldr8_off
    PRELOAD_NEXT 4
    ldrb w14, [x4]
    ldrb w15, [x5]
    ldrb w9,  [x6]
    ldrb w10, [x12]
    ldrb w11, [x20, #IR_RD]
    str x14, [x19, x11, lsl #3]
    ldrb w11, [x20, #(IR_SIZE + IR_RD)]
    str x15, [x19, x11, lsl #3]
    ldrb w11, [x20, #(IR_SIZE * 2 + IR_RD)]
    str x9,  [x19, x11, lsl #3]
    ldrb w11, [x20, #(IR_SIZE * 3 + IR_RD)]
    str x10, [x19, x11, lsl #3]
    FINISH_NEXT 4


.macro VMEM name, reg, bytes, dir, mode, extension
Lv\name:
    VFP_CHECK
    ADDRESS \mode, \extension, Lvcold
.ifc \dir, load
    TLB x21, \bytes, Lvcold
    ldr \reg\()0, [x12]
    ldrb w9, [x20, #IR_RD]
    str q0, [x19, x9, lsl #4]
.else
    TLB x22, \bytes, Lvcold
    ldrb w9, [x20, #IR_RD]
    ldr q0, [x19, x9, lsl #4]
    str \reg\()0, [x12]
.endif
    WRITEBACK \mode
    NEXT
.endmacro

.macro VMEM_FORMS name, reg, bytes, dir
    VMEM \name\()_off, \reg, \bytes, \dir, off, imm
    VMEM \name\()_pre, \reg, \bytes, \dir, pre, imm
    VMEM \name\()_post, \reg, \bytes, \dir, post, imm
    VMEM \name\()_uxtw, \reg, \bytes, \dir, off, uxtw
    VMEM \name\()_xreg, \reg, \bytes, \dir, off, xreg
    VMEM \name\()_sxtw, \reg, \bytes, \dir, off, sxtw
.endmacro

VMEM_FORMS str8, b, 1, store
VMEM_FORMS str16, h, 2, store
VMEM_FORMS str32, s, 4, store
VMEM_FORMS str64, d, 8, store
VMEM_FORMS str128, q, 16, store
VMEM_FORMS ldr8, b, 1, load
VMEM_FORMS ldr16, h, 2, load
VMEM_FORMS ldr32, s, 4, load
VMEM_FORMS ldr64, d, 8, load
VMEM_FORMS ldr128, q, 16, load

.macro VPAIR name, reg, bytes, dir, mode
Lv\name:
    VFP_CHECK
    ADDRESS \mode, imm, Lvcold
.ifc \dir, load
    TLB x21, (\bytes * 2), Lvcold
    ldp \reg\()0, \reg\()1, [x12]
    ldrb w9, [x20, #IR_RD]
    ldrb w10, [x20, #IR_RM]
    str q0, [x19, x9, lsl #4]
    str q1, [x19, x10, lsl #4]
.else
    TLB x22, (\bytes * 2), Lvcold
    ldrb w9, [x20, #IR_RD]
    ldrb w10, [x20, #IR_RM]
    ldr q0, [x19, x9, lsl #4]
    ldr q1, [x19, x10, lsl #4]
    stp \reg\()0, \reg\()1, [x12]
.endif
    WRITEBACK \mode
    NEXT
.endmacro

.macro VPAIR_FORMS name, reg, bytes, dir
    VPAIR \name\()_off, \reg, \bytes, \dir, off
    VPAIR \name\()_pre, \reg, \bytes, \dir, pre
    VPAIR \name\()_post, \reg, \bytes, \dir, post
.endmacro

VPAIR_FORMS stp32, s, 4, store
VPAIR_FORMS stp64, d, 8, store
VPAIR_FORMS stp128, q, 16, store
VPAIR_FORMS ldp32, s, 4, load
VPAIR_FORMS ldp64, d, 8, load
VPAIR_FORMS ldp128, q, 16, load

.macro VLITERAL name, reg, bytes
Lv\name:
    VFP_CHECK
    ldr x12, [x20, #IR_IMM]
    add x12, x12, x26
    TLB x21, \bytes, Lvcold
    ldr \reg\()0, [x12]
    ldrb w9, [x20, #IR_RD]
    str q0, [x19, x9, lsl #4]
    NEXT
.endmacro

VLITERAL ldr32_lit, s, 4
VLITERAL ldr64_lit, d, 8
VLITERAL ldr128_lit, q, 16

.macro VLIST insn, count, t, addr
.if \count == 1
    \insn {v16.\t}, \addr
.elseif \count == 2
    \insn {v16.\t, v17.\t}, \addr
.elseif \count == 3
    \insn {v16.\t, v17.\t, v18.\t}, \addr
.else
    \insn {v16.\t, v17.\t, v18.\t, v19.\t}, \addr
.endif
.endmacro

.macro VLDST1 name, dir, count, t, bytes, mode
Lv\name:
    VFP_CHECK
    BASE Lvcold
    mov x12, x10
.ifc \mode, post
    add x13, x10, #(\count * \bytes)
.endif
.ifc \mode, postr
    READ_X x13, IR_RM, w11
    add x13, x10, x13
.endif
.ifc \dir, ld
    TLB x21, (\count * \bytes), Lvcold
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    VLIST ld1, \count, \t, [x12]
    VLIST st1, \count, 16b, [x9]
.else
    TLB x22, (\count * \bytes), Lvcold
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    VLIST ld1, \count, 16b, [x9]
    VLIST st1, \count, \t, [x12]
.endif
    WRITEBACK \mode
    NEXT
.endmacro

.macro VLDST1_FORMS dir, count
    VLDST1 \dir\()1_\count\()_8b_off, \dir, \count, 8b, 8, off
    VLDST1 \dir\()1_\count\()_8b_post, \dir, \count, 8b, 8, post
    VLDST1 \dir\()1_\count\()_8b_postr, \dir, \count, 8b, 8, postr
    VLDST1 \dir\()1_\count\()_16b_off, \dir, \count, 16b, 16, off
    VLDST1 \dir\()1_\count\()_16b_post, \dir, \count, 16b, 16, post
    VLDST1 \dir\()1_\count\()_16b_postr, \dir, \count, 16b, 16, postr
.endmacro

.irp count, 1, 2, 3, 4
    VLDST1_FORMS st, \count
    VLDST1_FORMS ld, \count
.endr

/* ============================================================================
 * Scalar FP Native Passthrough (f32 & f64)
 * ============================================================================ */

.macro FP_BIN name, insn, r
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn \r\()0, \r\()1, \r\()2
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

FP_BIN fadd_s, fadd, s
FP_BIN fadd_d, fadd, d
FP_BIN fsub_s, fsub, s
FP_BIN fsub_d, fsub, d
FP_BIN fmul_s, fmul, s
FP_BIN fmul_d, fmul, d
FP_BIN fdiv_s, fdiv, s
FP_BIN fdiv_d, fdiv, d
FP_BIN fnmul_s, fnmul, s
FP_BIN fnmul_d, fnmul, d
FP_BIN fmax_s, fmax, s
FP_BIN fmax_d, fmax, d
FP_BIN fmin_s, fmin, s
FP_BIN fmin_d, fmin, d
FP_BIN fmaxnm_s, fmaxnm, s
FP_BIN fmaxnm_d, fmaxnm, d
FP_BIN fminnm_s, fminnm, s
FP_BIN fminnm_d, fminnm, d

.macro FP_FMA name, insn, r
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w12, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q3, [x19, x12, lsl #4]
    \insn \r\()0, \r\()1, \r\()2, \r\()3
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

FP_FMA fmadd_s, fmadd, s
FP_FMA fmadd_d, fmadd, d
FP_FMA fmsub_s, fmsub, s
FP_FMA fmsub_d, fmsub, d
FP_FMA fnmadd_s, fnmadd, s
FP_FMA fnmadd_d, fnmadd, d
FP_FMA fnmsub_s, fnmsub, s
FP_FMA fnmsub_d, fnmsub, d

.macro FP_UNARY name, insn, r, check_fpcr=1
L\name:
.if \check_fpcr
    FP_ARITH_CHECK
.else
    VFP_CHECK
.endif
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn \r\()0, \r\()1
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

FP_UNARY fmov_s, fmov, s, 0
FP_UNARY fmov_d, fmov, d, 0
FP_UNARY fabs_s, fabs, s, 0
FP_UNARY fabs_d, fabs, d, 0
FP_UNARY fneg_s, fneg, s, 0
FP_UNARY fneg_d, fneg, d, 0
FP_UNARY fsqrt_s, fsqrt, s, 1
FP_UNARY fsqrt_d, fsqrt, d, 1
FP_UNARY frintn_s, frintn, s, 1
FP_UNARY frintn_d, frintn, d, 1
FP_UNARY frintp_s, frintp, s, 1
FP_UNARY frintp_d, frintp, d, 1
FP_UNARY frintm_s, frintm, s, 1
FP_UNARY frintm_d, frintm, d, 1
FP_UNARY frintz_s, frintz, s, 1
FP_UNARY frintz_d, frintz, d, 1
FP_UNARY frinta_s, frinta, s, 1
FP_UNARY frinta_d, frinta, d, 1

Lfcvt_ds:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    fcvt d0, s1
    str q0, [x19, x11, lsl #4]
    NEXT

Lfcvt_sd:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    fcvt s0, d1
    str q0, [x19, x11, lsl #4]
    NEXT

Lfcmp_s:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcmp s1, s2
    NEXT

Lfcmp_d:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcmp d1, d2
    NEXT

Lfcmpz_s:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldr q1, [x19, x9, lsl #4]
    fcmp s1, #0.0
    NEXT

Lfcmpz_d:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldr q1, [x19, x9, lsl #4]
    fcmp d1, #0.0
    NEXT

Lfmov_imm_s:
    VFP_CHECK
    ldr s0, [x20, #IR_IMM]
    ldrb w11, [x20, #IR_RD]
    str q0, [x19, x11, lsl #4]
    NEXT

Lfmov_imm_d:
    VFP_CHECK
    ldr d0, [x20, #IR_IMM]
    ldrb w11, [x20, #IR_RD]
    str q0, [x19, x11, lsl #4]
    NEXT

Lfmov_ws:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ldr w12, [x9]
    str x12, [x19, x11, lsl #3]
    NEXT

Lfmov_sw:
    VFP_CHECK
    READ_X x12, IR_RN
    ldrb w11, [x20, #IR_RD]
    mov w12, w12
    add x11, x19, x11, lsl #4
    stp x12, xzr, [x11]
    NEXT

Lfmov_xd:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ldr x12, [x9]
    str x12, [x19, x11, lsl #3]
    NEXT

Lfmov_dx:
    VFP_CHECK
    READ_X x12, IR_RN
    ldrb w11, [x20, #IR_RD]
    add x11, x19, x11, lsl #4
    stp x12, xzr, [x11]
    NEXT

Lfmov_xd1:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ldr x12, [x9, #8]
    str x12, [x19, x11, lsl #3]
    NEXT

Lfmov_d1x:
    VFP_CHECK
    READ_X x12, IR_RN
    ldrb w11, [x20, #IR_RD]
    add x11, x19, x11, lsl #4
    str x12, [x11, #8]
    NEXT

.macro INT_TO_FP name, insn, fr, gr
L\name:
    FP_ARITH_CHECK
    READ_X x10, IR_RN
    ldrb w11, [x20, #IR_RD]
    \insn \fr\()0, \gr\()10
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

INT_TO_FP scvtf_sw, scvtf, s, w
INT_TO_FP scvtf_sx, scvtf, s, x
INT_TO_FP scvtf_dw, scvtf, d, w
INT_TO_FP scvtf_dx, scvtf, d, x
INT_TO_FP ucvtf_sw, ucvtf, s, w
INT_TO_FP ucvtf_sx, ucvtf, s, x
INT_TO_FP ucvtf_dw, ucvtf, d, w
INT_TO_FP ucvtf_dx, ucvtf, d, x

.macro FP_TO_INT name, insn, gr, fr
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldr q1, [x19, x9, lsl #4]
    \insn \gr\()14, \fr\()1
    WRITE_X x14
    NEXT
.endmacro

FP_TO_INT fcvtzs_ws, fcvtzs, w, s
FP_TO_INT fcvtzs_xs, fcvtzs, x, s
FP_TO_INT fcvtzs_wd, fcvtzs, w, d
FP_TO_INT fcvtzs_xd, fcvtzs, x, d
FP_TO_INT fcvtzu_ws, fcvtzu, w, s
FP_TO_INT fcvtzu_xs, fcvtzu, x, s
FP_TO_INT fcvtzu_wd, fcvtzu, w, d
FP_TO_INT fcvtzu_xd, fcvtzu, x, d
FP_TO_INT fcvtas_ws, fcvtas, w, s
FP_TO_INT fcvtas_xs, fcvtas, x, s
FP_TO_INT fcvtas_wd, fcvtas, w, d
FP_TO_INT fcvtas_xd, fcvtas, x, d
FP_TO_INT fcvtms_ws, fcvtms, w, s
FP_TO_INT fcvtms_xs, fcvtms, x, s
FP_TO_INT fcvtms_wd, fcvtms, w, d
FP_TO_INT fcvtms_xd, fcvtms, x, d
FP_TO_INT fcvtps_ws, fcvtps, w, s
FP_TO_INT fcvtps_xs, fcvtps, x, s
FP_TO_INT fcvtps_wd, fcvtps, w, d
FP_TO_INT fcvtps_xd, fcvtps, x, d
FP_TO_INT fcvtns_ws, fcvtns, w, s
FP_TO_INT fcvtns_xs, fcvtns, x, s
FP_TO_INT fcvtns_wd, fcvtns, w, d
FP_TO_INT fcvtns_xd, fcvtns, x, d

Lfjcvtzs:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldr q1, [x19, x9, lsl #4]
    fjcvtzs w14, d1
    WRITE_X x14
    NEXT

.macro FP_SEL name, r, cc
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcsel \r\()0, \r\()1, \r\()2, \cc
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp cc, eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al
    FP_SEL fcsel_s_\cc, s, \cc
    FP_SEL fcsel_d_\cc, d, \cc
.endr
FP_SEL fcsel_s_nv, s, al
FP_SEL fcsel_d_nv, d, al

/* ============================================================================
 * AdvSIMD NEON Native Passthrough
 * ============================================================================ */

.purgem VFP_CHECK
.macro VFP_CHECK
.endmacro

.purgem FP_ARITH_CHECK
.macro FP_ARITH_CHECK
.endmacro

.p2align 4
Lvext_index:
    .byte 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    .byte 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31

.macro V3 name, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V3D name, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V2 name, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\t, v1.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V2Z name, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\t, v1.\t, #0
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V_EACH shape, name, insn, arrs:vararg
.irp arr, \arrs
    \shape \name, \insn, \arr
.endr
.endmacro

V_EACH V3, and, and, 8b, 16b
V_EACH V3, bic, bic, 8b, 16b
V_EACH V3, orr, orr, 8b, 16b
V_EACH V3, orn, orn, 8b, 16b
V_EACH V3, eor, eor, 8b, 16b
V_EACH V3D, bsl, bsl, 8b, 16b
V_EACH V3D, bit, bit, 8b, 16b
V_EACH V3D, bif, bif, 8b, 16b
V_EACH V2, not, not, 8b, 16b
V_EACH V2, cnt, cnt, 8b, 16b
V_EACH V2, rbit, rbit, 8b, 16b
V_EACH V2, rev16, rev16, 8b, 16b
V_EACH V2, rev32, rev32, 8b, 16b, 4h, 8h
V_EACH V2, rev64, rev64, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V2, clz, clz, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V2, cls, cls, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3, smax, smax, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3, umax, umax, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3, smin, smin, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3, umin, umin, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3, mul, mul, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3D, mla, mla, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3D, mls, mls, 8b, 16b, 4h, 8h, 2s, 4s
V_EACH V3, add, add, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, sub, sub, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, cmgt, cmgt, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, cmhi, cmhi, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, cmge, cmge, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, cmhs, cmhs, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, cmtst, cmtst, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, cmeq, cmeq, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, sshl, sshl, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, ushl, ushl, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, addp, addp, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2Z, cmgt0, cmgt, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2Z, cmge0, cmge, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2Z, cmeq0, cmeq, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2Z, cmle0, cmle, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2Z, cmlt0, cmlt, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2, abs, abs, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V2, neg, neg, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, uzp1, uzp1, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, trn1, trn1, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, zip1, zip1, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, uzp2, uzp2, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, trn2, trn2, 8b, 16b, 4h, 8h, 2s, 4s, 2d
V_EACH V3, zip2, zip2, 8b, 16b, 4h, 8h, 2s, 4s, 2d

/* Vector immediate movi / orri / andi */
.macro VIMM name, op, t, st
Lv\name\()_\t:
    VFP_CHECK
    ldr w9, [x20, #IR_IMM_HI]
    ldrb w11, [x20, #IR_RD]
.ifc \op, mov
    dup v0.\st, w9
.else
    ldr q0, [x19, x11, lsl #4]
    dup v1.\st, w9
    \op v0.\t, v0.\t, v1.\t
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VIMM movi, mov, 8b, 2s
VIMM movi, mov, 16b, 4s
VIMM orri, orr, 8b, 2s
VIMM orri, orr, 16b, 4s
VIMM andi, and, 8b, 2s
VIMM andi, and, 16b, 4s

/* Vector EXT */
Lvext_8b:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_RA]
    adr x13, Lvext_index
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr d3, [x13, x12]
    zip1 v1.2d, v1.2d, v2.2d
    tbl v0.8b, {v1.16b}, v3.8b
    str q0, [x19, x11, lsl #4]
    NEXT

Lvext_16b:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_RA]
    adr x13, Lvext_index
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q3, [x13, x12]
    tbl v0.16b, {v1.16b, v2.16b}, v3.16b
    str q0, [x19, x11, lsl #4]
    NEXT

/* Vector TBL / TBX */
.macro VTBL name, insn, count, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ldr q1, [x19, x10, lsl #4]
    VLIST ld1, \count, 16b, [x9]
.ifc \insn, tbx
    ldr q0, [x19, x11, lsl #4]
.endif
.if \count == 1
    \insn v0.\t, {v16.16b}, v1.\t
.elseif \count == 2
    \insn v0.\t, {v16.16b, v17.16b}, v1.\t
.elseif \count == 3
    \insn v0.\t, {v16.16b, v17.16b, v18.16b}, v1.\t
.else
    \insn v0.\t, {v16.16b, v17.16b, v18.16b, v19.16b}, v1.\t
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp insn, tbl, tbx
.irp count, 1, 2, 3, 4
    VTBL \insn\()\count, \insn, \count, 8b
    VTBL \insn\()\count, \insn, \count, 16b
.endr
.endr

/* Across-vector reductions */
.macro VACROSS name, insn, t, r
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn \r\()0, v1.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VACROSS_FAMILY name, insn, wide
.if \wide
    VACROSS \name, \insn, 8b, h
    VACROSS \name, \insn, 16b, h
    VACROSS \name, \insn, 4h, s
    VACROSS \name, \insn, 8h, s
    VACROSS \name, \insn, 4s, d
.else
    VACROSS \name, \insn, 8b, b
    VACROSS \name, \insn, 16b, b
    VACROSS \name, \insn, 4h, h
    VACROSS \name, \insn, 8h, h
    VACROSS \name, \insn, 4s, s
.endif
.endmacro

VACROSS_FAMILY addv, addv, 0
VACROSS_FAMILY saddlv, saddlv, 1
VACROSS_FAMILY uaddlv, uaddlv, 1
VACROSS_FAMILY smaxv, smaxv, 0
VACROSS_FAMILY umaxv, umaxv, 0
VACROSS_FAMILY sminv, sminv, 0
VACROSS_FAMILY uminv, uminv, 0

/* Narrowing / Widening / Shifts */
.macro VNARROW name, t, wt, q, shift
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
.if \shift
    ldrb w10, [x20, #IR_RA]
    dup v3.16b, w10
    ushl v1.\wt, v1.\wt, v3.\wt
.endif
.if \q
    ldr q0, [x19, x11, lsl #4]
    xtn2 v0.\t, v1.\wt
.else
    xtn v0.\t, v1.\wt
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VNARROW_FAMILY name, shift
    VNARROW \name, 8b, 8h, 0, \shift
    VNARROW \name, 16b, 8h, 1, \shift
    VNARROW \name, 4h, 4s, 0, \shift
    VNARROW \name, 8h, 4s, 1, \shift
    VNARROW \name, 2s, 2d, 0, \shift
    VNARROW \name, 4s, 2d, 1, \shift
.endmacro

VNARROW_FAMILY xtn, 0
VNARROW_FAMILY shrn, 1

.macro VWIDEN name, insn, t, wt, q
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    dup v3.16b, w10
.if \q
    \insn\()2 v0.\wt, v1.\t, #0
.else
    \insn v0.\wt, v1.\t, #0
.endif
    ushl v0.\wt, v0.\wt, v3.\wt
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VWIDEN_FAMILY name, insn
    VWIDEN \name, \insn, 8b, 8h, 0
    VWIDEN \name, \insn, 16b, 8h, 1
    VWIDEN \name, \insn, 4h, 4s, 0
    VWIDEN \name, \insn, 8h, 4s, 1
    VWIDEN \name, \insn, 2s, 2d, 0
    VWIDEN \name, \insn, 4s, 2d, 1
.endmacro

VWIDEN_FAMILY sshll, sshll
VWIDEN_FAMILY ushll, ushll

.macro VSHIFT name, acc, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    dup v3.16b, w10
.if \acc
    ldr q0, [x19, x11, lsl #4]
    \insn v1.\t, v1.\t, v3.\t
    add v0.\t, v0.\t, v1.\t
.else
    \insn v0.\t, v1.\t, v3.\t
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VSHIFT_FAMILY name, acc, insn
.irp t, 8b, 16b, 4h, 8h, 2s, 4s, 2d
    VSHIFT \name, \acc, \insn, \t
.endr
.endmacro

VSHIFT_FAMILY shlu, 0, ushl
VSHIFT_FAMILY shls, 0, sshl
VSHIFT_FAMILY srau, 1, ushl
VSHIFT_FAMILY sras, 1, sshl

/* DUP / INS / UMOV / SMOV */
.macro VDUPE t
Lvdupe_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    add x9, x9, x10
    ld1r {v0.\t}, [x9]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp t, 8b, 16b, 4h, 8h, 2s, 4s, 2d
    VDUPE \t
.endr

.macro VDUPG t, r
Lvdupg_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr x10, [x19, x9, lsl #3]
    dup v0.\t, \r\()10
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VDUPG 8b, w
VDUPG 16b, w
VDUPG 4h, w
VDUPG 8h, w
VDUPG 2s, w
VDUPG 4s, w
VDUPG 2d, x

Lvcold2:
    b Lcold

.macro VINSG s, st, r
Lvinsg_\s:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr x12, [x19, x9, lsl #3]
    add x11, x19, x11, lsl #4
    \st \r\()12, [x11, x10]
    NEXT
.endmacro

VINSG b, strb, w
VINSG h, strh, w
VINSG s, str, w
VINSG d, str, x

.macro VINSE s, ld, st, r
Lvinse_\s:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_RA]
    add x9, x19, x9, lsl #4
    add x11, x19, x11, lsl #4
    \ld \r\()13, [x9, x10]
    \st \r\()13, [x11, x12]
    NEXT
.endmacro

VINSE b, ldrb, strb, w
VINSE h, ldrh, strh, w
VINSE s, ldr, str, w
VINSE d, ldr, str, x

.macro VDUPS s
Lvdups_\s:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ldr \s\()0, [x9, x10]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VDUPS b
VDUPS h
VDUPS s
VDUPS d

.macro VMOVG name, ld, r
Lv\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    \ld \r\()12, [x9, x10]
    str x12, [x19, x11, lsl #3]
    NEXT
.endmacro

VMOVG umov_b, ldrb, w
VMOVG umov_h, ldrh, w
VMOVG umov_s, ldr, w
VMOVG umov_d, ldr, x
VMOVG smov_bw, ldrsb, w
VMOVG smov_bx, ldrsb, x
VMOVG smov_hw, ldrsh, w
VMOVG smov_hx, ldrsh, x
VMOVG smov_sx, ldrsw, x

/* ============================================================================
 * Vector Floating-Point (2s, 4s, 2d)
 * ============================================================================ */

.macro VF3 name, insn, t
Lv\name\()_\t:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VF3D name, insn, t
Lv\name\()_\t:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VF2 name, insn, t, check_fpcr=1
Lv\name\()_\t:
.if \check_fpcr
    FP_ARITH_CHECK
.else
    VFP_CHECK
.endif
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\t, v1.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp t, 2s, 4s, 2d
    VF3 fadd, fadd, \t
    VF3 fsub, fsub, \t
    VF3 fmul, fmul, \t
    VF3 fdiv, fdiv, \t
    VF3D fmla, fmla, \t
    VF3D fmls, fmls, \t
    VF3 fmax, fmax, \t
    VF3 fmin, fmin, \t
    VF2 fabs, fabs, \t, 0
    VF2 fneg, fneg, \t, 0
    VF2 fsqrt, fsqrt, \t, 1
.endr

/* ============================================================================
 * Crypto Native Hardware Passthrough (AES, PMULL, SHA1, SHA256, SHA512, SHA3)
 * ============================================================================ */

Laese:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    aese v0.16b, v1.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Laesd:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    aesd v0.16b, v1.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Laesmc:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    aesmc v0.16b, v1.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Laesimc:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    aesimc v0.16b, v1.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Lpmull_8b:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    pmull v0.8h, v1.8b, v2.8b
    str q0, [x19, x11, lsl #4]
    NEXT

Lpmull2_16b:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    pmull2 v0.8h, v1.16b, v2.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Lpmull_1q:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    pmull v0.1q, v1.1d, v2.1d
    str q0, [x19, x11, lsl #4]
    NEXT

Lpmull2_1q:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    pmull2 v0.1q, v1.2d, v2.2d
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha1c:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha1c q0, s1, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha1p:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha1p q0, s1, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha1m:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha1m q0, s1, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha1su0:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha1su0 v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha1h:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    sha1h s0, s1
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha1su1:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    sha1su1 v0.4s, v1.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha256h:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha256h q0, q1, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha256h2:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha256h2 q0, q1, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha256su0:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    sha256su0 v0.4s, v1.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha256su1:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha256su1 v0.4s, v1.4s, v2.4s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha512h:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha512h q0, q1, v2.2d
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha512h2:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha512h2 q0, q1, v2.2d
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha512su0:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    sha512su0 v0.2d, v1.2d
    str q0, [x19, x11, lsl #4]
    NEXT

Lsha512su1:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    sha512su1 v0.2d, v1.2d, v2.2d
    str q0, [x19, x11, lsl #4]
    NEXT

Leor3:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w12, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q3, [x19, x12, lsl #4]
    eor3 v0.16b, v1.16b, v2.16b, v3.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Lbcax:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w12, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q3, [x19, x12, lsl #4]
    bcax v0.16b, v1.16b, v2.16b, v3.16b
    str q0, [x19, x11, lsl #4]
    NEXT

Lrax1:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    rax1 v0.2d, v1.2d, v2.2d
    str q0, [x19, x11, lsl #4]
    NEXT

/* ============================================================================
 * V2: Unprivileged LDTR/STTR, System/Cache/Barrier/Timer, Extended NEON/VFP
 * ============================================================================ */

.purgem VFP_CHECK
.macro VFP_CHECK
.endmacro

.purgem FP_ARITH_CHECK
.macro FP_ARITH_CHECK
.endmacro

/* Unprivileged LDTR/STTR: uses EL0 TLB bank (x21/x22 - 2*tlb_entries*16 at EL1) */
.macro UNPRIV_MEM name, insn, width, bytes, dir
L\name:
    BASE Lvcold3
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
.ifc \dir, load
    mov x15, x21
    tbz x27, #FLAG_EL1, 1f
    sub x15, x15, #TLB_EL_STRIDE_LSL12, lsl #12
1:
    TLB x15, \bytes, Lvcold3
    \insn \width\()14, [x12]
    WRITE_X x14
.else
    mov x15, x22
    tbz x27, #FLAG_EL1, 1f
    sub x15, x15, #TLB_EL_STRIDE_LSL12, lsl #12
1:
    TLB x15, \bytes, Lvcold3
    READ_X x14, IR_RD
    \insn \width\()14, [x12]
.endif
    NEXT
.endmacro

UNPRIV_MEM sttr8, strb, w, 1, store
UNPRIV_MEM sttr16, strh, w, 2, store
UNPRIV_MEM sttr32, str, w, 4, store
UNPRIV_MEM sttr64, str, x, 8, store
UNPRIV_MEM ldtr8, ldrb, w, 1, load
UNPRIV_MEM ldtr16, ldrh, w, 2, load
UNPRIV_MEM ldtr32, ldr, w, 4, load
UNPRIV_MEM ldtr64, ldr, x, 8, load
UNPRIV_MEM ldtrsb64, ldrsb, x, 1, load
UNPRIV_MEM ldtrsh64, ldrsh, x, 2, load
UNPRIV_MEM ldtrsw64, ldrsw, x, 4, load
UNPRIV_MEM ldtrsb32, ldrsb, w, 1, load
UNPRIV_MEM ldtrsh32, ldrsh, w, 2, load

/* DC CVAC / CVAU / CIVAC: verify read translation via TLB_R */
Ldc_cvac:
    tbnz x27, #FLAG_EL1, 1f
    ldr x9, [x19, #FS_SCTLR_EL1]
    tbz x9, #26, Lvcold3
1:
    READ_X x12, IR_RD
    TLB x21, 1, Lvcold3
    NEXT

/* DC CVAU: CTR_EL0.IDC=1, pure NOP after EL0 UCI check (no translation) */
Ldc_cvau:
    tbnz x27, #FLAG_EL1, 1f
    ldr x9, [x19, #FS_SCTLR_EL1]
    tbz x9, #26, Lvcold3
1:
    NEXT

/* IC IVAU: on single-core a NOP for the page of the last one (Cpu.smp_ic_last_page), after
   verifying the read translation; else, and always on SMP, a zero-copy fast path */
Lic_ivau:
    tbnz x27, #FLAG_SMP, Lvcold3
    tbnz x27, #FLAG_EL1, 1f
    ldr x9, [x19, #FS_SCTLR_EL1]
    tbz x9, #26, Lvcold3
1:
    READ_X x12, IR_RD
    TLB x21, 1, Lvcold3
    and x10, x12, #0xfffffffffffff000   /* x12 is a host address now */
    ldr x9, [x19, #FS_IC_PAGE_PTR]
    ldr x9, [x9]
    eor x9, x9, x10
    cbnz x9, Lvcold3
    NEXT

/* ISB: pure NOP on single-core; on SMP check shared decoded_epoch */
Lbarrier_isb:
    tbz x27, #FLAG_SMP, 1f
    ldr x9, [x19, #FS_TLB_REQ_PTR]
    cbz x9, Lvcold3
    ldar x9, [x9]
    ldr x10, [x19, #FS_TLB_DONE]
    eor x9, x9, x10
    cbnz x9, Lvcold3
1:
    NEXT

/* DAIFSet / DAIFClr / MRS DAIF / MSR DAIF (EL1 fast path) */
Lmsr_daifset:
    tbz x27, #FLAG_EL1, Lvcold3
    ldrb w10, [x20, #IR_RA]
    ldr w11, [x19, #FS_DAIF]
    orr w11, w11, w10, lsl #6
    str w11, [x19, #FS_DAIF]
    NEXT

Lmsr_daifclr:
    tbz x27, #FLAG_EL1, Lvcold3
    ldrb w10, [x20, #IR_RA]
    tbz w10, #1, 1f
    /* Unmasking IRQ: check if an IRQ is pending (SMP signal < pmr; UP -> cold) */
    ldr x14, [x19, #FS_IRQ_SIG_PTR]
    cbz x14, Lvcold3
    ldar w9, [x14]
    ldr x11, [x19, #FS_ICC_PMR]
    sub x9, x9, x11
    tbnz x9, #63, Lvcold3
1:
    ldr w11, [x19, #FS_DAIF]
    bic w11, w11, w10, lsl #6
    str w11, [x19, #FS_DAIF]
    NEXT

Lmrs_daif:
    tbz x27, #FLAG_EL1, Lvcold3
    ldr w14, [x19, #FS_DAIF]
    and w14, w14, #0x3c0
    WRITE_X x14
    NEXT

Lmsr_daif:
    tbz x27, #FLAG_EL1, Lvcold3
    READ_X x14, IR_RD
    and w14, w14, #0x3c0
    tbnz w14, #7, 1f
    ldr x15, [x19, #FS_IRQ_SIG_PTR]
    cbz x15, Lvcold3
    ldar w9, [x15]
    ldr x11, [x19, #FS_ICC_PMR]
    sub x9, x9, x11
    tbnz x9, #63, Lvcold3
1:
    str w14, [x19, #FS_DAIF]
    NEXT

Lmsr_sp_el0:
    tbz x27, #FLAG_EL1, Lvcold3
    READ_X x14, IR_RD
    str x14, [x19, #FS_SP_EL0]
    NEXT

Lmsr_tpidr_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    READ_X x14, IR_RD
    str x14, [x19, #FS_TPIDR_EL1]
    NEXT

Lmrs_cntpct:
    tbz x27, #FLAG_EL1, Lvcold3
Lmrs_cntvct:
    mrs x9, nzcv
    str w9, [x19, #FS_NZCV]
    mov x0, x19
    bl SYM(tinyarm_fast_cntvct)
    ldr w9, [x19, #FS_NZCV]
    msr nzcv, x9
    WRITE_X x0
    NEXT

/* Vector Saturating & Scalar Three-Same AdvSIMD */
.irp t, 8b, 16b, 4h, 8h, 2s, 4s, 2d
    V3 sqadd, sqadd, \t
    V3 uqadd, uqadd, \t
    V3 sqsub, sqsub, \t
    V3 uqsub, uqsub, \t
.endr

.macro VS3 name, insn, r
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn \r\()0, \r\()1, \r\()2
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp r, b, h, s, d
    VS3 ssqadd_\r, sqadd, \r
    VS3 suqadd_\r, uqadd, \r
    VS3 ssqsub_\r, sqsub, \r
    VS3 suqsub_\r, uqsub, \r
.endr
VS3 sadd_d, add, d
VS3 ssub_d, sub, d

/* Widening three-different: dest wide, both sources narrow (or high half for *2) */
.macro V3L name, insn, td, ts, accum=0
Lv\name\()_\ts:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
.if \accum
    ldr q0, [x19, x11, lsl #4]
.endif
    \insn v0.\td, v1.\ts, v2.\ts
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V3L_ALL name, insn, accum=0
    V3L \name, \insn, 8h, 8b, \accum
    V3L \name, \insn\()2, 8h, 16b, \accum
    V3L \name, \insn, 4s, 4h, \accum
    V3L \name, \insn\()2, 4s, 8h, \accum
    V3L \name, \insn, 2d, 2s, \accum
    V3L \name, \insn\()2, 2d, 4s, \accum
.endmacro

V3L_ALL saddl, saddl, 0
V3L_ALL uaddl, uaddl, 0
V3L_ALL ssubl, ssubl, 0
V3L_ALL usubl, usubl, 0

/* Widening W: dest wide, rn wide, rm narrow */
.macro V3W name, insn, td, ts
Lv\name\()_\ts:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\td, v1.\td, v2.\ts
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V3W_ALL name, insn
    V3W \name, \insn, 8h, 8b
    V3W \name, \insn\()2, 8h, 16b
    V3W \name, \insn, 4s, 4h
    V3W \name, \insn\()2, 4s, 8h
    V3W \name, \insn, 2d, 2s
    V3W \name, \insn\()2, 2d, 4s
.endmacro

V3W_ALL saddw, saddw
V3W_ALL uaddw, uaddw
V3W_ALL ssubw, ssubw
V3W_ALL usubw, usubw

Lvcold3:
    b Lcold

V3L_ALL smull, smull, 0
V3L_ALL umull, umull, 0
V3L_ALL smlal, smlal, 1
V3L_ALL umlal, umlal, 1
V3L_ALL smlsl, smlsl, 1
V3L_ALL umlsl, umlsl, 1

/* Pairwise add long (SADDLP / UADDLP / SADALP / UADALP) */
.macro V2LP name, insn, td, ts, accum=0
Lv\name\()_\ts:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
.if \accum
    ldr q0, [x19, x11, lsl #4]
.endif
    \insn v0.\td, v1.\ts
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro V2LP_ALL name, insn, accum=0
    V2LP \name, \insn, 4h, 8b, \accum
    V2LP \name, \insn, 8h, 16b, \accum
    V2LP \name, \insn, 2s, 4h, \accum
    V2LP \name, \insn, 4s, 8h, \accum
    V2LP \name, \insn, 1d, 2s, \accum
    V2LP \name, \insn, 2d, 4s, \accum
.endmacro

V2LP_ALL saddlp, saddlp, 0
V2LP_ALL uaddlp, uaddlp, 0
V2LP_ALL sadalp, sadalp, 1
V2LP_ALL uadalp, uadalp, 1

V3 pmul, pmul, 8b
V3 pmul, pmul, 16b

/* SHLL / SHLL2 */
.macro VSHLL_OP insn, td, ts, sh
Lvshll_\ts:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\td, v1.\ts, #\sh
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VSHLL_OP shll,  8h, 8b,  8
VSHLL_OP shll2, 8h, 16b, 8
VSHLL_OP shll,  4s, 4h,  16
VSHLL_OP shll2, 4s, 8h,  16
VSHLL_OP shll,  2d, 2s,  32
VSHLL_OP shll2, 2d, 4s,  32

/* Saturating narrowing extract (SQXTN / UQXTN / SQXTUN) */
.macro VXTN_OP name, insn, td, ts, is_hi
Lv\name\()_\td:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
.if \is_hi
    ldr q0, [x19, x11, lsl #4]
.endif
    \insn v0.\td, v1.\ts
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VXTN_ALL name, insn
    VXTN_OP \name, \insn, 8b, 8h, 0
    VXTN_OP \name, \insn\()2, 16b, 8h, 1
    VXTN_OP \name, \insn, 4h, 4s, 0
    VXTN_OP \name, \insn\()2, 8h, 4s, 1
    VXTN_OP \name, \insn, 2s, 2d, 0
    VXTN_OP \name, \insn\()2, 4s, 2d, 1
.endmacro

VXTN_ALL sqxtn, sqxtn
VXTN_ALL uqxtn, uqxtn
VXTN_ALL sqxtun, sqxtun

Lvmovi_2d:
    VFP_CHECK
    ldr x9, [x20, #IR_IMM]
    ldrb w11, [x20, #IR_RD]
    add x11, x19, x11, lsl #4
    stp x9, x9, [x11]
    NEXT

/* Vector FP extras (2s, 4s, 2d) */
.macro VF2Z name, insn, t
Lv\name\()_\t:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\t, v1.\t, #0.0
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp t, 2s, 4s, 2d
    VF3 fmaxnm, fmaxnm, \t
    VF3 fminnm, fminnm, \t
    VF3 faddp, faddp, \t
    VF3 fcmeq, fcmeq, \t
    VF3 fcmgt, fcmgt, \t
    VF3 fcmge, fcmge, \t
    VF2Z fcmeq0, fcmeq, \t
    VF2Z fcmgt0, fcmgt, \t
    VF2Z fcmge0, fcmge, \t
    VF2Z fcmle0, fcmle, \t
    VF2Z fcmlt0, fcmlt, \t
    VF2 scvtf, scvtf, \t, 1
    VF2 ucvtf, ucvtf, \t, 1
    VF2 fcvtzs, fcvtzs, \t, 1
    VF2 fcvtzu, fcvtzu, \t, 1
    VF2 fcvtns, fcvtns, \t, 1
    VF2 fcvtms, fcvtms, \t, 1
    VF2 fcvtps, fcvtps, \t, 1
    VF2 fcvtas, fcvtas, \t, 1
    VF2 frintn, frintn, \t, 1
    VF2 frintm, frintm, \t, 1
    VF2 frintp, frintp, \t, 1
    VF2 frintz, frintz, \t, 1
    VF2 frinta, frinta, \t, 1
.endr

/* AdvSIMD LD1R (8 arrangements x 3 modes: off, post, postr) */
.macro VLD1R_ONE arr, bytes, mode
Lvld1r_\arr\()_\mode:
    VFP_CHECK
    BASE Lvcold3
    mov x12, x10
.ifc \mode, post
    add x13, x10, #\bytes
.endif
.ifc \mode, postr
    READ_X x13, IR_RM, w11
    add x13, x10, x13
.endif
    TLB x21, \bytes, Lvcold3
    ld1r {v0.\arr}, [x12]
    ldrb w9, [x20, #IR_RD]
    str q0, [x19, x9, lsl #4]
.ifc \mode, post
    str x13, [x19, w14, uxtw #3]
.endif
.ifc \mode, postr
    str x13, [x19, w14, uxtw #3]
.endif
    NEXT
.endmacro

.macro VLD1R_ARR arr, bytes
    VLD1R_ONE \arr, \bytes, off
    VLD1R_ONE \arr, \bytes, post
    VLD1R_ONE \arr, \bytes, postr
.endmacro

VLD1R_ARR 8b, 1
VLD1R_ARR 16b, 1
VLD1R_ARR 4h, 2
VLD1R_ARR 8h, 2
VLD1R_ARR 2s, 4
VLD1R_ARR 4s, 4
VLD1R_ARR 1d, 8
VLD1R_ARR 2d, 8

Lmrs_ctr_el0:
    tbnz x27, #FLAG_EL1, 1f
    ldr x9, [x19, #FS_SCTLR_EL1]
    tbz x9, #15, Lvcold3
1:
    mov w14, #0xc004
    movk w14, #0x9444, lsl #16
    WRITE_X x14
    NEXT

Lbarrier_dsb:
    tbnz x27, #FLAG_SMP, Lvcold3
    NEXT

Lvmovi_d:
    VFP_CHECK
    ldr x9, [x20, #IR_IMM]
    ldrb w11, [x20, #IR_RD]
    add x11, x19, x11, lsl #4
    stp x9, xzr, [x11]
    NEXT

.irp t, 8b, 16b, 4h, 8h, 2s, 4s
    V3 smaxp, smaxp, \t
    V3 umaxp, umaxp, \t
    V3 sminp, sminp, \t
    V3 uminp, uminp, \t
.endr

/* V2c: Kernel exception-entry/exit sysregs (EL1 only) */
Lmrs_elr_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    ldr x14, [x19, #FS_ELR_EL1]
    WRITE_X x14
    NEXT

Lmsr_elr_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    READ_X x14, IR_RD
    str x14, [x19, #FS_ELR_EL1]
    NEXT

Lmrs_spsr_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    ldr x14, [x19, #FS_SPSR_EL1]
    WRITE_X x14
    NEXT

Lmsr_spsr_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    READ_X x14, IR_RD
    str x14, [x19, #FS_SPSR_EL1]
    NEXT

Lmrs_esr_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    ldr x14, [x19, #FS_ESR_EL1]
    WRITE_X x14
    NEXT

Lmrs_far_el1:
    tbz x27, #FLAG_EL1, Lvcold3
    ldr x14, [x19, #FS_FAR_EL1]
    WRITE_X x14
    NEXT

Lmsr_tpidrro_el0:
    tbz x27, #FLAG_EL1, Lvcold3
    READ_X x14, IR_RD
    str x14, [x19, #FS_TPIDRRO_EL0]
    NEXT

/* V2d: Compiler / OpenBLAS / Julia hot ops */
Lmrs_cntfrq_el0:
    mov w14, #0xaca0
    movk w14, #0x03b9, lsl #16
    WRITE_X x14
    NEXT

Lwfe:
    tbz x27, #FLAG_SMP, Lvcold3
    yield
    sub x28, x28, #16, lsl #12
    tbnz x28, #63, Lpoll_wfe
    NEXT

Lpoll_wfe:
    add x20, x20, #IR_SIZE
    ACCOUNT_RUN 0
    CUR_PC x13
    str x13, [x19, #FS_PC]
    COMMIT_STATE
    mov w9, #-1024
    str w9, [x19, #FS_BUDGET]
    b Lpoll_call

Lsaddp_d:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    addp d0, v1.2d
    str q0, [x19, x11, lsl #4]
    NEXT

/* AdvSIMD FP multiply / FMA by element (.2s, .4s, .2d) */
.macro VF_ELEM name, insn, arr, lreg, is_acc
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr \lreg\()2, [x10, x12]
.if \is_acc
    ldr q0, [x19, x11, lsl #4]
.endif
    \insn v0.\arr, v1.\arr, v2.\lreg\()[0]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VF_ELEM vfmla_e_2s, fmla, 2s, s, 1
VF_ELEM vfmla_e_4s, fmla, 4s, s, 1
VF_ELEM vfmla_e_2d, fmla, 2d, d, 1
VF_ELEM vfmls_e_2s, fmls, 2s, s, 1
VF_ELEM vfmls_e_4s, fmls, 4s, s, 1
VF_ELEM vfmls_e_2d, fmls, 2d, d, 1
VF_ELEM vfmul_e_2s, fmul, 2s, s, 0
VF_ELEM vfmul_e_4s, fmul, 4s, s, 0
VF_ELEM vfmul_e_2d, fmul, 2d, d, 0

/* AdvSIMD LD2 / ST2 multiple structures (7 arrangements x 3 modes) */
.macro VLDST2_ONE dir, arr, bytes, mode
Lv\dir\()2_\arr\()_\mode:
    VFP_CHECK
    BASE Lvcold3
    mov x12, x10
.ifc \mode, post
    add x13, x10, #\bytes
.endif
.ifc \mode, postr
    READ_X x13, IR_RM, w11
    add x13, x10, x13
.endif
.ifc \dir, ld
    TLB x21, \bytes, Lvcold3
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ld2 {v16.\arr, v17.\arr}, [x12]
    st1 {v16.16b, v17.16b}, [x9]
.else
    TLB x22, \bytes, Lvcold3
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ld1 {v16.16b, v17.16b}, [x9]
    st2 {v16.\arr, v17.\arr}, [x12]
.endif
    WRITEBACK \mode
    NEXT
.endmacro

.macro VLDST2_ARR dir, arr, bytes
    VLDST2_ONE \dir, \arr, \bytes, off
    VLDST2_ONE \dir, \arr, \bytes, post
    VLDST2_ONE \dir, \arr, \bytes, postr
.endmacro

.irp dir, ld, st
    VLDST2_ARR \dir, 8b, 16
    VLDST2_ARR \dir, 16b, 32
    VLDST2_ARR \dir, 4h, 16
    VLDST2_ARR \dir, 8h, 32
    VLDST2_ARR \dir, 2s, 16
    VLDST2_ARR \dir, 4s, 32
    VLDST2_ARR \dir, 2d, 32
.endr

/* ============================================================================
 * V2e: ARMv8.1-v8.5 ISA passthrough
 *      (LRCPC, LRCPC2, FlagM/FlagM2, SHA3 XAR, RDM, DotProd, FCMA)
 * ============================================================================ */

/* FEAT_LRCPC: LDAPR{B,H} (unaligned OK within 16B granule, flag-preserving check) */
.macro RCPC_LOAD name, insn, width, bytes
L\name:
    BASE Lvcold3
.if \bytes > 1
    and x9, x10, #15
    add x9, x9, #(\bytes - 1)
    tbnz x9, #4, Lvcold3
.endif
    mov x12, x10
    TLB x21, \bytes, Lvcold3
    \insn \width\()15, [x12]
    WRITE_X x15
    NEXT
.endmacro

RCPC_LOAD ldapr8, ldaprb, w, 1
RCPC_LOAD ldapr16, ldaprh, w, 2
RCPC_LOAD ldapr32, ldapr, w, 4
RCPC_LOAD ldapr64, ldapr, x, 8

/* FEAT_LRCPC2: LDAPUR* / STLUR* (signed imm9, unaligned OK within 16B granule) */
.macro RCPC2_MEM name, insn, width, bytes, dir
L\name:
    BASE Lvcold3
    ldr x13, [x20, #IR_IMM]
    add x12, x10, x13
.if \bytes > 1
    and x9, x12, #15
    add x9, x9, #(\bytes - 1)
    tbnz x9, #4, Lvcold3
.endif
.ifc \dir, load
    TLB x21, \bytes, Lvcold3
    \insn \width\()15, [x12]
    WRITE_X x15
.else
    TLB x22, \bytes, Lvcold3
    READ_X x15, IR_RD
    \insn \width\()15, [x12]
.endif
    NEXT
.endmacro

RCPC2_MEM ldapur8, ldaprb, w, 1, load
RCPC2_MEM ldapur16, ldaprh, w, 2, load
RCPC2_MEM ldapur32, ldapr, w, 4, load
RCPC2_MEM ldapur64, ldapr, x, 8, load
RCPC2_MEM ldapursb32, ldapursb, w, 1, load
RCPC2_MEM ldapursb64, ldapursb, x, 1, load
RCPC2_MEM ldapursh32, ldapursh, w, 2, load
RCPC2_MEM ldapursh64, ldapursh, x, 2, load
RCPC2_MEM ldapursw64, ldapursw, x, 4, load
RCPC2_MEM stlur8, stlrb, w, 1, store
RCPC2_MEM stlur16, stlrh, w, 2, store
RCPC2_MEM stlur32, stlr, w, 4, store
RCPC2_MEM stlur64, stlr, x, 8, store

/* FEAT_FlagM & FEAT_FlagM2: live host NZCV */
Lcfinv:
    cfinv
    NEXT

Lrmif:
    READ_X x10, IR_RN
    ldrb w11, [x20, #IR_RA]
    ror x10, x10, x11
    lsl x10, x10, #28
    ldrb w12, [x20, #IR_RM]
    lsl x12, x12, #28
    mrs x13, nzcv
    bic x13, x13, x12
    and x10, x10, x12
    orr x13, x13, x10
    msr nzcv, x13
    NEXT

Lsetf8:
    READ_X x10, IR_RN
    setf8 w10
    NEXT

Lsetf16:
    READ_X x10, IR_RN
    setf16 w10
    NEXT

Laxflag:
    mrs x9, nzcv
    and x10, x9, #(1 << 28)
    orr x11, x9, x10, lsl #2
    bic x12, x9, x10, lsl #1
    and x11, x11, #(1 << 30)
    and x12, x12, #(1 << 29)
    orr x10, x11, x12
    msr nzcv, x10
    NEXT

Lxaflag:
    mrs x9, nzcv
    ubfx x10, x9, #30, #1
    ubfx x11, x9, #29, #1
    orr x12, x10, x11
    eor x13, x12, #1
    and x14, x10, x11
    bic x15, x10, x11
    lsl x13, x13, #31
    orr x13, x13, x14, lsl #30
    orr x13, x13, x12, lsl #29
    orr x13, x13, x15, lsl #28
    msr nzcv, x13
    NEXT

/* FEAT_SHA3: XAR Vd.2D, Vn.2D, Vm.2D, #imm6 */
Lxar:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_RA]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    eor v0.16b, v1.16b, v2.16b
    umov x13, v0.d[0]
    umov x14, v0.d[1]
    ror x13, x13, x12
    ror x14, x14, x12
    ins v0.d[0], x13
    ins v0.d[1], x14
    str q0, [x19, x11, lsl #4]
    NEXT

/* FEAT_RDM: SQRDMLAH / SQRDMLSH (vector, scalar, by element) */
.macro VRDM_VEC name, insn, arr
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\arr, v1.\arr, v2.\arr
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VRDM_VEC vsqrdmlah_4h, sqrdmlah, 4h
VRDM_VEC vsqrdmlah_8h, sqrdmlah, 8h
VRDM_VEC vsqrdmlah_2s, sqrdmlah, 2s
VRDM_VEC vsqrdmlah_4s, sqrdmlah, 4s
VRDM_VEC vsqrdmlsh_4h, sqrdmlsh, 4h
VRDM_VEC vsqrdmlsh_8h, sqrdmlsh, 8h
VRDM_VEC vsqrdmlsh_2s, sqrdmlsh, 2s
VRDM_VEC vsqrdmlsh_4s, sqrdmlsh, 4s

.macro VRDM_SCALAR name, insn, reg
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn \reg\()0, \reg\()1, \reg\()2
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VRDM_SCALAR ssqrdmlah_h, sqrdmlah, h
VRDM_SCALAR ssqrdmlah_s, sqrdmlah, s
VRDM_SCALAR ssqrdmlsh_h, sqrdmlsh, h
VRDM_SCALAR ssqrdmlsh_s, sqrdmlsh, s

.macro VRDM_ELEM name, insn, arr, lreg
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr \lreg\()2, [x10, x12]
    \insn v0.\arr, v1.\arr, v2.\lreg\()[0]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VRDM_ELEM vsqrdmlah_e_4h, sqrdmlah, 4h, h
VRDM_ELEM vsqrdmlah_e_8h, sqrdmlah, 8h, h
VRDM_ELEM vsqrdmlah_e_2s, sqrdmlah, 2s, s
VRDM_ELEM vsqrdmlah_e_4s, sqrdmlah, 4s, s
VRDM_ELEM vsqrdmlsh_e_4h, sqrdmlsh, 4h, h
VRDM_ELEM vsqrdmlsh_e_8h, sqrdmlsh, 8h, h
VRDM_ELEM vsqrdmlsh_e_2s, sqrdmlsh, 2s, s
VRDM_ELEM vsqrdmlsh_e_4s, sqrdmlsh, 4s, s

.macro VRDM_SELEM name, insn, lreg
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr \lreg\()2, [x10, x12]
    \insn \lreg\()0, \lreg\()1, v2.\lreg\()[0]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VRDM_SELEM ssqrdmlah_e_h, sqrdmlah, h
VRDM_SELEM ssqrdmlah_e_s, sqrdmlah, s
VRDM_SELEM ssqrdmlsh_e_h, sqrdmlsh, h
VRDM_SELEM ssqrdmlsh_e_s, sqrdmlsh, s

/* FEAT_DotProd: SDOT / UDOT (vector & by element) */
.macro VDOT_VEC name, insn, darr, sarr
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\darr, v1.\sarr, v2.\sarr
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VDOT_VEC vsdot_2s, sdot, 2s, 8b
VDOT_VEC vsdot_4s, sdot, 4s, 16b
VDOT_VEC vudot_2s, udot, 2s, 8b
VDOT_VEC vudot_4s, udot, 4s, 16b

.macro VDOT_ELEM name, insn, darr, sarr
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr s2, [x10, x12]
    \insn v0.\darr, v1.\sarr, v2.4b[0]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VDOT_ELEM vsdot_e_2s, sdot, 2s, 8b
VDOT_ELEM vsdot_e_4s, sdot, 4s, 16b
VDOT_ELEM vudot_e_2s, udot, 2s, 8b
VDOT_ELEM vudot_e_4s, udot, 4s, 16b

/* FEAT_FCMA: FCADD / FCMLA (vector & by element) */
.macro VFCADD_ROT name, arr, rot
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcadd v0.\arr, v1.\arr, v2.\arr, #\rot
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VFCADD_ROT vfcadd90_2s, 2s, 90
VFCADD_ROT vfcadd90_4s, 4s, 90
VFCADD_ROT vfcadd90_2d, 2d, 90
VFCADD_ROT vfcadd270_2s, 2s, 270
VFCADD_ROT vfcadd270_4s, 4s, 270
VFCADD_ROT vfcadd270_2d, 2d, 270

.macro VFCMLA_ROT name, arr, rot
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcmla v0.\arr, v1.\arr, v2.\arr, #\rot
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VFCMLA_ROT vfcmla0_2s, 2s, 0
VFCMLA_ROT vfcmla0_4s, 4s, 0
VFCMLA_ROT vfcmla0_2d, 2d, 0
VFCMLA_ROT vfcmla90_2s, 2s, 90
VFCMLA_ROT vfcmla90_4s, 4s, 90
VFCMLA_ROT vfcmla90_2d, 2d, 90
VFCMLA_ROT vfcmla180_2s, 2s, 180
VFCMLA_ROT vfcmla180_4s, 4s, 180
VFCMLA_ROT vfcmla180_2d, 2d, 180
VFCMLA_ROT vfcmla270_2s, 2s, 270
VFCMLA_ROT vfcmla270_4s, 4s, 270
VFCMLA_ROT vfcmla270_2d, 2d, 270

.macro VFCMLA_ELEM name, rot
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q0, [x19, x11, lsl #4]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr d2, [x10, x12]
    fcmla v0.4s, v1.4s, v2.s[0], #\rot
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VFCMLA_ELEM vfcmla_e0_4s, 0
VFCMLA_ELEM vfcmla_e90_4s, 90
VFCMLA_ELEM vfcmla_e180_4s, 180
VFCMLA_ELEM vfcmla_e270_4s, 270

/* ============================================================================
 * V2f: High-impact real-world cold-op bypasses
 * ============================================================================ */

Lvcold4:
    b Lcold

.purgem VFP_CHECK
.macro VFP_CHECK
.endmacro
.purgem FP_ARITH_CHECK
.macro FP_ARITH_CHECK
.endmacro

/* Scalar FP conditional compare (FCCMP / FCCMPE) */
.macro FP_CCMP name, r, cc
L\name:
    FP_ARITH_CHECK
    b.\cc 1f
    ldrb w9, [x20, #IR_RA]
    lsl w9, w9, #28
    msr nzcv, x9
    NEXT
1:
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fcmp \r\()1, \r\()2
    NEXT
.endmacro

.irp cc, eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al
    FP_CCMP fccmp_s_\cc, s, \cc
    FP_CCMP fccmp_d_\cc, d, \cc
.endr
FP_CCMP fccmp_s_nv, s, al
FP_CCMP fccmp_d_nv, d, al

/* Scalar FP -> unsigned int with explicit rounding (FCVT{N,P,M,A}U) */
.macro FP_TO_INT3 name, insn, ireg, freg
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldr q1, [x19, x9, lsl #4]
    \insn \ireg\()14, \freg\()1
    WRITE_X x14
    NEXT
.endmacro

FP_TO_INT3 fcvtnu_ws, fcvtnu, w, s
FP_TO_INT3 fcvtnu_xs, fcvtnu, x, s
FP_TO_INT3 fcvtnu_wd, fcvtnu, w, d
FP_TO_INT3 fcvtnu_xd, fcvtnu, x, d
FP_TO_INT3 fcvtpu_ws, fcvtpu, w, s
FP_TO_INT3 fcvtpu_xs, fcvtpu, x, s
FP_TO_INT3 fcvtpu_wd, fcvtpu, w, d
FP_TO_INT3 fcvtpu_xd, fcvtpu, x, d
FP_TO_INT3 fcvtmu_ws, fcvtmu, w, s
FP_TO_INT3 fcvtmu_xs, fcvtmu, x, s
FP_TO_INT3 fcvtmu_wd, fcvtmu, w, d
FP_TO_INT3 fcvtmu_xd, fcvtmu, x, d
FP_TO_INT3 fcvtau_ws, fcvtau, w, s
FP_TO_INT3 fcvtau_xs, fcvtau, x, s
FP_TO_INT3 fcvtau_wd, fcvtau, w, d
FP_TO_INT3 fcvtau_xd, fcvtau, x, d

/* Scalar FRINTI/FRINTX & FCVT half-precision & scalar AdvSIMD SCVTF/UCVTF/FCVTZS/FCVTZU */
.macro FP_UNARY3 name, insn, dreg, sreg
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn \dreg\()0, \sreg\()1
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

FP_UNARY3 frinti_s, frinti, s, s
FP_UNARY3 frinti_d, frinti, d, d
FP_UNARY3 frintx_s, frintx, s, s
FP_UNARY3 frintx_d, frintx, d, d
FP_UNARY3 fcvt_sh, fcvt, s, h
FP_UNARY3 fcvt_dh, fcvt, d, h
FP_UNARY3 fcvt_hs, fcvt, h, s
FP_UNARY3 fcvt_hd, fcvt, h, d
FP_UNARY3 sscvtf_s, scvtf, s, s
FP_UNARY3 sscvtf_d, scvtf, d, d
FP_UNARY3 sucvtf_s, ucvtf, s, s
FP_UNARY3 sucvtf_d, ucvtf, d, d
FP_UNARY3 sfcvtzs_s, fcvtzs, s, s
FP_UNARY3 sfcvtzs_d, fcvtzs, d, d
FP_UNARY3 sfcvtzu_s, fcvtzu, s, s
FP_UNARY3 sfcvtzu_d, fcvtzu, d, d

/* Scalar FABD & Scalar Pairwise FADDP */
Lsfabd_s:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fabd s0, s1, s2
    str q0, [x19, x11, lsl #4]
    NEXT

Lsfabd_d:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    fabd d0, d1, d2
    str q0, [x19, x11, lsl #4]
    NEXT

Lsfaddp_s:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    faddp s0, v1.2s
    str q0, [x19, x11, lsl #4]
    NEXT

Lsfaddp_d:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    faddp d0, v1.2d
    str q0, [x19, x11, lsl #4]
    NEXT

/* Vector FP extras: FABD, FCVT{N,M,P,A}U, FRINTI/FRINTX */
.macro VF3_V2F name, insn, t
Lv\name\()_\t:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VF2_V2F name, insn, t
Lv\name\()_\t:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\t, v1.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp t, 2s, 4s, 2d
    VF3_V2F fabd, fabd, \t
    VF2_V2F fcvtnu, fcvtnu, \t
    VF2_V2F fcvtmu, fcvtmu, \t
    VF2_V2F fcvtpu, fcvtpu, \t
    VF2_V2F fcvtau, fcvtau, \t
    VF2_V2F frinti, frinti, \t
    VF2_V2F frintx, frintx, \t
.endr

/* Vector FCVTL/FCVTL2 & FCVTN/FCVTN2 */
.macro VFCVTLN name, insn, darr, sarr, load_dst
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
.if \load_dst
    ldr q0, [x19, x11, lsl #4]
.endif
    ldr q1, [x19, x9, lsl #4]
    \insn v0.\darr, v1.\sarr
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VFCVTLN vfcvtl_4s,  fcvtl,  4s, 4h, 0
VFCVTLN vfcvtl2_4s, fcvtl2, 4s, 8h, 0
VFCVTLN vfcvtl_2d,  fcvtl,  2d, 2s, 0
VFCVTLN vfcvtl2_2d, fcvtl2, 2d, 4s, 0
VFCVTLN vfcvtn_4h,  fcvtn,  4h, 4s, 0
VFCVTLN vfcvtn2_8h, fcvtn2, 8h, 4s, 1
VFCVTLN vfcvtn_2s,  fcvtn,  2s, 2d, 0
VFCVTLN vfcvtn2_4s, fcvtn2, 4s, 2d, 1

/* Vector FMAXV/FMINV/FMAXNMV/FMINNMV (4S) */
.macro VFMAXV4S name, insn
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn s0, v1.4s
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

VFMAXV4S vfmaxv_4s,   fmaxv
VFMAXV4S vfminv_4s,   fminv
VFMAXV4S vfmaxnmv_4s, fmaxnmv
VFMAXV4S vfminnmv_4s, fminnmv

/* LSE CASP (32-bit & 64-bit pair native caspal) */
.macro LSE_CASP name, w, bytes
L\name:
    BASE Lvcold4
    and x9, x10, #(\bytes - 1)
    cbnz x9, Lvcold4
    mov x12, x10
    TLB x22, \bytes, Lvcold4
    ldrb w9, [x20, #IR_RM]
    add x9, x19, x9, lsl #3
    ldp x0, x1, [x9]
    ldrb w10, [x20, #IR_RA]
    add x10, x19, x10, lsl #3
    ldp x2, x3, [x10]
    caspal \w\()0, \w\()1, \w\()2, \w\()3, [x12]
    stp x0, x1, [x9]
    NEXT
.endmacro

LSE_CASP casp32, w, 8
LSE_CASP casp64, x, 16

/* AdvSIMD LD1/ST1 single-element lane (B/H/S/D x off/post-imm[pre]/post-reg[post]) */
.macro VLDST1_LANE dir, sz, ldinsn, stinsn, reg, bytes, mode
Lv\dir\()1l_\sz\()_\mode:
    VFP_CHECK
    BASE Lvcold4
    mov x12, x10
.ifc \mode, pre
    add x13, x10, #\bytes
.endif
.ifc \mode, post
    READ_X x13, IR_RM, w11
    add x13, x10, x13
.endif
.ifc \dir, ld
    TLB x21, \bytes, Lvcold4
    \ldinsn \reg\()15, [x12]
    ldrb w9, [x20, #IR_RD]
    ldrb w11, [x20, #IR_AUX]
    add x9, x19, x9, lsl #4
    \stinsn \reg\()15, [x9, x11]
.else
    TLB x22, \bytes, Lvcold4
    ldrb w9, [x20, #IR_RD]
    ldrb w11, [x20, #IR_AUX]
    add x9, x19, x9, lsl #4
    \ldinsn \reg\()15, [x9, x11]
    \stinsn \reg\()15, [x12]
.endif
.ifc \mode, pre
    str x13, [x19, w14, uxtw #3]
.endif
.ifc \mode, post
    str x13, [x19, w14, uxtw #3]
.endif
    NEXT
.endmacro

.macro VLDST1_LANE_SZ dir, sz, ldinsn, stinsn, reg, bytes
    VLDST1_LANE \dir, \sz, \ldinsn, \stinsn, \reg, \bytes, off
    VLDST1_LANE \dir, \sz, \ldinsn, \stinsn, \reg, \bytes, pre
    VLDST1_LANE \dir, \sz, \ldinsn, \stinsn, \reg, \bytes, post
.endmacro

.irp dir, ld, st
    VLDST1_LANE_SZ \dir, b, ldrb, strb, w, 1
    VLDST1_LANE_SZ \dir, h, ldrh, strh, w, 2
    VLDST1_LANE_SZ \dir, s, ldr,  str,  w, 4
    VLDST1_LANE_SZ \dir, d, ldr,  str,  x, 8
.endr

/* AdvSIMD LD3 / ST3 & LD4 / ST4 multiple structures */
.macro VLDST3_ONE dir, arr, bytes, mode
Lv\dir\()3_\arr\()_\mode:
    VFP_CHECK
    BASE Lvcold4
    mov x12, x10
.ifc \mode, post
    add x13, x10, #\bytes
.endif
.ifc \mode, postr
    READ_X x13, IR_RM, w11
    add x13, x10, x13
.endif
.ifc \dir, ld
    TLB x21, \bytes, Lvcold4
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ld3 {v16.\arr, v17.\arr, v18.\arr}, [x12]
    st1 {v16.16b, v17.16b, v18.16b}, [x9]
.else
    TLB x22, \bytes, Lvcold4
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ld1 {v16.16b, v17.16b, v18.16b}, [x9]
    st3 {v16.\arr, v17.\arr, v18.\arr}, [x12]
.endif
    WRITEBACK \mode
    NEXT
.endmacro

.macro VLDST4_ONE dir, arr, bytes, mode
Lv\dir\()4_\arr\()_\mode:
    VFP_CHECK
    BASE Lvcold4
    mov x12, x10
.ifc \mode, post
    add x13, x10, #\bytes
.endif
.ifc \mode, postr
    READ_X x13, IR_RM, w11
    add x13, x10, x13
.endif
.ifc \dir, ld
    TLB x21, \bytes, Lvcold4
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ld4 {v16.\arr, v17.\arr, v18.\arr, v19.\arr}, [x12]
    st1 {v16.16b, v17.16b, v18.16b, v19.16b}, [x9]
.else
    TLB x22, \bytes, Lvcold4
    ldrb w9, [x20, #IR_RD]
    add x9, x19, x9, lsl #4
    ld1 {v16.16b, v17.16b, v18.16b, v19.16b}, [x9]
    st4 {v16.\arr, v17.\arr, v18.\arr, v19.\arr}, [x12]
.endif
    WRITEBACK \mode
    NEXT
.endmacro

.irp dir, ld, st
    VLDST3_ONE \dir, 8b,  24, off
    VLDST3_ONE \dir, 8b,  24, post
    VLDST3_ONE \dir, 8b,  24, postr
    VLDST3_ONE \dir, 16b, 48, off
    VLDST3_ONE \dir, 16b, 48, post
    VLDST3_ONE \dir, 16b, 48, postr
    VLDST3_ONE \dir, 4h,  24, off
    VLDST3_ONE \dir, 4h,  24, post
    VLDST3_ONE \dir, 4h,  24, postr
    VLDST3_ONE \dir, 8h,  48, off
    VLDST3_ONE \dir, 8h,  48, post
    VLDST3_ONE \dir, 8h,  48, postr
    VLDST3_ONE \dir, 2s,  24, off
    VLDST3_ONE \dir, 2s,  24, post
    VLDST3_ONE \dir, 2s,  24, postr
    VLDST3_ONE \dir, 4s,  48, off
    VLDST3_ONE \dir, 4s,  48, post
    VLDST3_ONE \dir, 4s,  48, postr
    VLDST3_ONE \dir, 2d,  48, off
    VLDST3_ONE \dir, 2d,  48, post
    VLDST3_ONE \dir, 2d,  48, postr
.endr

.irp dir, ld, st
    VLDST4_ONE \dir, 8b,  32, off
    VLDST4_ONE \dir, 8b,  32, post
    VLDST4_ONE \dir, 8b,  32, postr
    VLDST4_ONE \dir, 16b, 64, off
    VLDST4_ONE \dir, 16b, 64, post
    VLDST4_ONE \dir, 16b, 64, postr
    VLDST4_ONE \dir, 4h,  32, off
    VLDST4_ONE \dir, 4h,  32, post
    VLDST4_ONE \dir, 4h,  32, postr
    VLDST4_ONE \dir, 8h,  64, off
    VLDST4_ONE \dir, 8h,  64, post
    VLDST4_ONE \dir, 8h,  64, postr
    VLDST4_ONE \dir, 2s,  32, off
    VLDST4_ONE \dir, 2s,  32, post
    VLDST4_ONE \dir, 2s,  32, postr
    VLDST4_ONE \dir, 4s,  64, off
    VLDST4_ONE \dir, 4s,  64, post
    VLDST4_ONE \dir, 4s,  64, postr
    VLDST4_ONE \dir, 2d,  64, off
    VLDST4_ONE \dir, 2d,  64, post
    VLDST4_ONE \dir, 2d,  64, postr
.endr

/* ============================================================================
 * V2g: Geekbench 6 hot NEON/FP/DSP/Shift-Insert/System bypasses
 * ============================================================================ */

Lvcold5:
    b Lcold

.purgem VFP_CHECK
.macro VFP_CHECK
.endmacro

.purgem FP_ARITH_CHECK
.macro FP_ARITH_CHECK
.endmacro

Lmsr_dit:
    ldrb w9, [x20, #IR_RA]
    strb w9, [x19, #FS_DIT]
    NEXT

/* Vector FP reciprocal / rsqrt estimates & Newton steps */
.irp t, 2s, 4s, 2d
    VF2 frecpe, frecpe, \t
    VF2 frsqrte, frsqrte, \t
    VF3 frecps, frecps, \t
    VF3 frsqrts, frsqrts, \t
.endr

/* Scalar FP reciprocal / rsqrt estimates & Newton steps */
.macro SFP2_V2G name, insn, r
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    \insn \r\()0, \r\()1
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro SFP3_V2G name, insn, r
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn \r\()0, \r\()1, \r\()2
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

SFP2_V2G sfrecpe_s, frecpe, s
SFP2_V2G sfrecpe_d, frecpe, d
SFP2_V2G sfrsqrte_s, frsqrte, s
SFP2_V2G sfrsqrte_d, frsqrte, d
SFP3_V2G sfrecps_s, frecps, s
SFP3_V2G sfrecps_d, frecps, d
SFP3_V2G sfrsqrts_s, frsqrts, s
SFP3_V2G sfrsqrts_d, frsqrts, d
SFP2_V2G sfrecpx_s, frecpx, s
SFP2_V2G sfrecpx_d, frecpx, d

/* Scalar AdvSIMD FP multiply / FMA by element */
.macro SF_ELEM name, insn, r, is_acc
L\name:
    FP_ARITH_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr \r\()2, [x10, x12]
.if \is_acc
    ldr q0, [x19, x11, lsl #4]
.endif
    \insn \r\()0, \r\()1, v2.\r\()[0]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

SF_ELEM sfmla_e_s, fmla, s, 1
SF_ELEM sfmla_e_d, fmla, d, 1
SF_ELEM sfmls_e_s, fmls, s, 1
SF_ELEM sfmls_e_d, fmls, d, 1
SF_ELEM sfmul_e_s, fmul, s, 0
SF_ELEM sfmul_e_d, fmul, d, 0

/* SRI / SLI (Shift Right/Left and Insert): IR_RA = signed shift, IR_IMM = replicated 64-bit keep_mask */
.macro VSHIFT_INS name, t, bsl_t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr x12, [x20, #IR_IMM]
    ldr q1, [x19, x9, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    dup v2.16b, w10
    ushl v1.\t, v1.\t, v2.\t
    dup v3.2d, x12
    bsl v3.\bsl_t, v0.\bsl_t, v1.\bsl_t
    str q3, [x19, x11, lsl #4]
    NEXT
.endmacro

.irp name, sri, sli
    VSHIFT_INS \name, 8b, 8b
    VSHIFT_INS \name, 16b, 16b
    VSHIFT_INS \name, 4h, 8b
    VSHIFT_INS \name, 8h, 16b
    VSHIFT_INS \name, 2s, 8b
    VSHIFT_INS \name, 4s, 16b
    VSHIFT_INS \name, 2d, 16b
.endr

/* Vector three-same integer binop/acc helpers */
.macro VBIN_V2G name, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VACC_V2G name, insn, t
Lv\name\()_\t:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
    ldr q0, [x19, x11, lsl #4]
    \insn v0.\t, v1.\t, v2.\t
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

/* Rounding & saturating register shifts (V7) */
.irp t, 8b, 16b, 4h, 8h, 2s, 4s, 2d
    VBIN_V2G srshl, srshl, \t
    VBIN_V2G urshl, urshl, \t
    VBIN_V2G sqshl, sqshl, \t
    VBIN_V2G uqshl, uqshl, \t
    VBIN_V2G sqrshl, sqrshl, \t
    VBIN_V2G uqrshl, uqrshl, \t
.endr

/* Rounding immediate right shifts & shift-accumulate (SRSHR/URSHR/SRSRA/URSRA) */
VSHIFT_FAMILY srshl_imm, 0, srshl
VSHIFT_FAMILY urshl_imm, 0, urshl
VSHIFT_FAMILY srsra, 1, srshl
VSHIFT_FAMILY ursra, 1, urshl

/* Narrowing shifts: RSHRN, SQSHRN, UQSHRN, SQRSHRN, UQRSHRN, SQSHRUN, SQRSHRUN */
.macro VNARROW_SHIFT name, sh_insn, xtn_insn, nt, wt, hi
Lv\name\()_\nt:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RA]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    dup v3.16b, w10
    \sh_insn v1.\wt, v1.\wt, v3.\wt
.if \hi
    ldr q0, [x19, x11, lsl #4]
    \xtn_insn\()2 v0.\nt, v1.\wt
.else
    \xtn_insn v0.\nt, v1.\wt
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VNARROW_SHIFT_FAMILY name, sh_insn, xtn_insn
    VNARROW_SHIFT \name, \sh_insn, \xtn_insn, 8b,  8h, 0
    VNARROW_SHIFT \name, \sh_insn, \xtn_insn, 16b, 8h, 1
    VNARROW_SHIFT \name, \sh_insn, \xtn_insn, 4h,  4s, 0
    VNARROW_SHIFT \name, \sh_insn, \xtn_insn, 8h,  4s, 1
    VNARROW_SHIFT \name, \sh_insn, \xtn_insn, 2s,  2d, 0
    VNARROW_SHIFT \name, \sh_insn, \xtn_insn, 4s,  2d, 1
.endmacro

VNARROW_SHIFT_FAMILY rshrn,    urshl, xtn
VNARROW_SHIFT_FAMILY sqshrn,   sshl,  sqxtn
VNARROW_SHIFT_FAMILY uqshrn,   ushl,  uqxtn
VNARROW_SHIFT_FAMILY sqrshrn,  srshl, sqxtn
VNARROW_SHIFT_FAMILY uqrshrn,  urshl, uqxtn
VNARROW_SHIFT_FAMILY sqshrun,  sshl,  sqxtun
VNARROW_SHIFT_FAMILY sqrshrun, srshl, sqxtun

/* Halving add/sub & absolute difference (V6) */
.irp t, 8b, 16b, 4h, 8h, 2s, 4s
    VBIN_V2G shadd,  shadd,  \t
    VBIN_V2G uhadd,  uhadd,  \t
    VBIN_V2G srhadd, srhadd, \t
    VBIN_V2G urhadd, urhadd, \t
    VBIN_V2G shsub,  shsub,  \t
    VBIN_V2G uhsub,  uhsub,  \t
    VBIN_V2G sabd,   sabd,   \t
    VBIN_V2G uabd,   uabd,   \t
    VACC_V2G saba,   saba,   \t
    VACC_V2G uaba,   uaba,   \t
.endr

/* Widening SABDL/UABDL/SABAL/UABAL (V6) */
.macro VDIFF_LONG name, insn, nt, wt, hi, acc
Lv\name\()_\nt:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
.if \acc
    ldr q0, [x19, x11, lsl #4]
.endif
.if \hi
    \insn\()2 v0.\wt, v1.\nt, v2.\nt
.else
    \insn v0.\wt, v1.\nt, v2.\nt
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VDIFF_LONG_FAMILY name, insn, acc
    VDIFF_LONG \name, \insn, 8b,  8h, 0, \acc
    VDIFF_LONG \name, \insn, 16b, 8h, 1, \acc
    VDIFF_LONG \name, \insn, 4h,  4s, 0, \acc
    VDIFF_LONG \name, \insn, 8h,  4s, 1, \acc
    VDIFF_LONG \name, \insn, 2s,  2d, 0, \acc
    VDIFF_LONG \name, \insn, 4s,  2d, 1, \acc
.endmacro

VDIFF_LONG_FAMILY sabdl, sabdl, 0
VDIFF_LONG_FAMILY uabdl, uabdl, 0
VDIFF_LONG_FAMILY sabal, sabal, 1
VDIFF_LONG_FAMILY uabal, uabal, 1

/* Narrowing high add/sub: ADDHN/RADDHN/SUBHN/RSUBHN (V6) */
.macro VDIFF_NARROW name, insn, nt, wt, hi
Lv\name\()_\nt:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldr q1, [x19, x9, lsl #4]
    ldr q2, [x19, x10, lsl #4]
.if \hi
    ldr q0, [x19, x11, lsl #4]
    \insn\()2 v0.\nt, v1.\wt, v2.\wt
.else
    \insn v0.\nt, v1.\wt, v2.\wt
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VDIFF_NARROW_FAMILY name, insn
    VDIFF_NARROW \name, \insn, 8b,  8h, 0
    VDIFF_NARROW \name, \insn, 16b, 8h, 1
    VDIFF_NARROW \name, \insn, 4h,  4s, 0
    VDIFF_NARROW \name, \insn, 8h,  4s, 1
    VDIFF_NARROW \name, \insn, 2s,  2d, 0
    VDIFF_NARROW \name, \insn, 4s,  2d, 1
.endmacro

VDIFF_NARROW_FAMILY addhn,  addhn
VDIFF_NARROW_FAMILY raddhn, raddhn
VDIFF_NARROW_FAMILY subhn,  subhn
VDIFF_NARROW_FAMILY rsubhn, rsubhn

/* SQDMULH / SQRDMULH (vector 4h/8h/2s/4s) */
.irp t, 4h, 8h, 2s, 4s
    VBIN_V2G sqdmulh,  sqdmulh,  \t
    VBIN_V2G sqrdmulh, sqrdmulh, \t
.endr

/* Integer vector multiply / MAC / SQDMULH by element (4h/8h/2s/4s) */
.macro VI_ELEM name, insn, arr, lreg, is_acc
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr \lreg\()2, [x10, x12]
.if \is_acc
    ldr q0, [x19, x11, lsl #4]
.endif
    \insn v0.\arr, v1.\arr, v2.\lreg\()[0]
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VI_ELEM4 base, insn, is_acc
    VI_ELEM \base\()_4h, \insn, 4h, h, \is_acc
    VI_ELEM \base\()_8h, \insn, 8h, h, \is_acc
    VI_ELEM \base\()_2s, \insn, 2s, s, \is_acc
    VI_ELEM \base\()_4s, \insn, 4s, s, \is_acc
.endmacro

VI_ELEM4 vmul_e,      mul,      0
VI_ELEM4 vmla_e,      mla,      1
VI_ELEM4 vmls_e,      mls,      1
VI_ELEM4 vsqdmulh_e,  sqdmulh,  0
VI_ELEM4 vsqrdmulh_e, sqrdmulh, 0

/* Widening integer multiply / MAC by element (SMULL/UMULL/SMLAL/UMLAL/SMLSL/UMLSL) */
.macro VIL_ELEM name, insn, nt, wt, lreg, hi, is_acc
L\name:
    VFP_CHECK
    ldrb w9, [x20, #IR_RN]
    ldrb w10, [x20, #IR_RM]
    ldrb w11, [x20, #IR_RD]
    ldrb w12, [x20, #IR_AUX]
    ldr q1, [x19, x9, lsl #4]
    add x10, x19, x10, lsl #4
    ldr \lreg\()2, [x10, x12]
.if \is_acc
    ldr q0, [x19, x11, lsl #4]
.endif
.if \hi
    \insn\()2 v0.\wt, v1.\nt, v2.\lreg\()[0]
.else
    \insn v0.\wt, v1.\nt, v2.\lreg\()[0]
.endif
    str q0, [x19, x11, lsl #4]
    NEXT
.endmacro

.macro VIL_ELEM4 base, insn, is_acc
    VIL_ELEM \base\()_4h, \insn, 4h, 4s, h, 0, \is_acc
    VIL_ELEM \base\()_8h, \insn, 8h, 4s, h, 1, \is_acc
    VIL_ELEM \base\()_2s, \insn, 2s, 2d, s, 0, \is_acc
    VIL_ELEM \base\()_4s, \insn, 4s, 2d, s, 1, \is_acc
.endmacro

VIL_ELEM4 vsmull_e, smull, 0
VIL_ELEM4 vumull_e, umull, 0
VIL_ELEM4 vsmlal_e, smlal, 1
VIL_ELEM4 vumlal_e, umlal, 1
VIL_ELEM4 vsmlsl_e, smlsl, 1
VIL_ELEM4 vumlsl_e, umlsl, 1


.cfi_endproc

/* ============================================================================
 * Handler Offset Table (relative to Lfast_base)
 * ============================================================================ */

RODATA
.p2align 1
.globl SYM(tinyarm_fast_offsets)
#ifdef __APPLE__
.private_extern SYM(tinyarm_fast_offsets)
#endif
SYM(tinyarm_fast_offsets):
.macro FAST_OFFSETS op, suffixes:vararg
.irp suffix, \suffixes
    .short (L\op\()_\suffix - Lfast_base) >> 2
.endr
.endmacro

.macro FAST_OFFSETS_CAT op, suffixes:vararg
.irp suffix, \suffixes
    .short (L\op\()\suffix - Lfast_base) >> 2
.endr
.endmacro

#define FAST_OP(op)      .short (L##op - Lfast_base) >> 2
#define FAST_COND16(op)  FAST_OFFSETS op, eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al, nv
#define FAST_MEM3(op)    FAST_OFFSETS op, off, pre, post
#define FAST_MEM6(op)    FAST_OFFSETS op, off, pre, post, uxtw, xreg, sxtw
#define FAST_LSE4(op)    FAST_OFFSETS_CAT op, 8, 16, 32, 64
#define FAST_LDST1(op)   FAST_OFFSETS op, 8b_off, 8b_post, 8b_postr, 16b_off, 16b_post, 16b_postr
#define FAST_V2(op)      FAST_OFFSETS op, 8b, 16b
#define FAST_V4(op)      FAST_OFFSETS op, 8b, 16b, 4h, 8h
#define FAST_V5(op)      FAST_OFFSETS op, 8b, 16b, 4h, 8h, 4s
#define FAST_V6(op)      FAST_OFFSETS op, 8b, 16b, 4h, 8h, 2s, 4s
#define FAST_V7(op)      FAST_OFFSETS op, 8b, 16b, 4h, 8h, 2s, 4s, 2d
#define FAST_BHSD(op)    FAST_OFFSETS op, b, h, s, d
#define FAST_VF3(op)     FAST_OFFSETS op, 2s, 4s, 2d
#define FAST_LD1R(op)    FAST_OFFSETS op, 8b_off, 8b_post, 8b_postr, 16b_off, 16b_post, 16b_postr, 4h_off, 4h_post, 4h_postr, 8h_off, 8h_post, 8h_postr, 2s_off, 2s_post, 2s_postr, 4s_off, 4s_post, 4s_postr, 1d_off, 1d_post, 1d_postr, 2d_off, 2d_post, 2d_postr
#define FAST_LDST2(op)   FAST_OFFSETS op, 8b_off, 8b_post, 8b_postr, 16b_off, 16b_post, 16b_postr, 4h_off, 4h_post, 4h_postr, 8h_off, 8h_post, 8h_postr, 2s_off, 2s_post, 2s_postr, 4s_off, 4s_post, 4s_postr, 2d_off, 2d_post, 2d_postr

#include "aarch64_fast_ops.inc"
    .short 0xdead

#ifdef __APPLE__
.subsections_via_symbols
#endif

#endif
