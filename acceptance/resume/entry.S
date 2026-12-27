// guest.zig's entry and vectors.
.arch armv8.2-a+fp+simd+lse
.section .text.boot, "ax"
.global _start, coreEntry
// The guest is loaded at 0x40080000 and linked at the same place of the upper half, where a
// kernel runs: an engine treats code there and in the lower half differently. The tables
// are guest.zig's: the first GB is devices, the second RAM, in the third are the windows.
_start:
  mov x0, #0
  ldr x1, =0x43000000
  ldr x2, =0x00000405
  ldr x3, =0x40000701
  stp x2, x3, [x1]
  ldr x2, =0x43001003
  str x2, [x1, #16]
  ldr x2, =0x43002003
  str x2, [x1, #0x1000]
// x0: the core, as PSCI CPU_ON passes it.
coreEntry:
  mov x1, #0x00ff                 // attribute 0: normal, write-back; 1: device
  msr mair_el1, x1
  ldr x1, =0x2b5193519            // both halves: 39 bits, 4 KB, write-back, inner shareable
  msr tcr_el1, x1
  ldr x1, =0x43000000
  msr ttbr1_el1, x1
  movk x1, #7, lsl #48            // the ASID
  msr ttbr0_el1, x1
  isb
  tlbi vmalle1
  dsb nsh
  isb
  mrs x1, sctlr_el1
  mov x2, #0x1005                 // M, C, I
  orr x1, x1, x2
  msr sctlr_el1, x1
  isb
  ldr x1, =1f
  br x1
1:ldr x1, =0xffffff8040300000
  add x1, x1, x0, lsl #16
  mov sp, x1
  msr tpidr_el1, x0
  mov x1, #3 << 20                // FP and SIMD are not trapped
  msr cpacr_el1, x1
  ldr x1, =vectors
  msr vbar_el1, x1
  isb
  bl coreMain
1: wfi
  b 1b
.ltorg

.balign 2048
vectors:
.macro vector to
  .balign 128
  b \to
.endm
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector irq
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected
  vector unexpected

irq:
  sub sp, sp, #192
  stp x0, x1, [sp]
  stp x2, x3, [sp, #16]
  stp x4, x5, [sp, #32]
  stp x6, x7, [sp, #48]
  stp x8, x9, [sp, #64]
  stp x10, x11, [sp, #80]
  stp x12, x13, [sp, #96]
  stp x14, x15, [sp, #112]
  stp x16, x17, [sp, #128]
  stp x18, x29, [sp, #144]
  mrs x0, elr_el1
  mrs x1, spsr_el1
  stp x30, x0, [sp, #160]
  str x1, [sp, #176]
  bl interrupt
  ldr x1, [sp, #176]
  ldp x30, x0, [sp, #160]
  msr elr_el1, x0
  msr spsr_el1, x1
  ldp x18, x29, [sp, #144]
  ldp x16, x17, [sp, #128]
  ldp x14, x15, [sp, #112]
  ldp x12, x13, [sp, #96]
  ldp x10, x11, [sp, #80]
  ldp x8, x9, [sp, #64]
  ldp x6, x7, [sp, #48]
  ldp x4, x5, [sp, #32]
  ldp x2, x3, [sp, #16]
  ldp x0, x1, [sp]
  add sp, sp, #192
  eret

unexpected:
  mrs x0, esr_el1
  mrs x1, elr_el1
  mrs x2, far_el1
  bl exception
