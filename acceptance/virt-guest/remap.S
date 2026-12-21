// Calls a page of code until the JIT has compiled it, maps another page at its
// address (as a kernel does: break, TLBI VAE1, make), and calls it again. One
// page returns 1 and the other 2, so the sums say which code ran.
#define CALLS  100000
#define X_VA   0x40100000
#define L1     0x40200000
#define L2_LO  0x40201000
#define L2_HI  0x40202000
#define L3_LO  0x40203000
#define L3_HI  0x40204000   // 0x40000000..0x40200000
#define L3_HI2 0x40205000   // 0x40200000..0x40400000
#define TABLE  3
#define NORMAL 0x703        // AF, inner shareable, attribute 0, page
#define DEVICE 0x407        // AF, attribute 1, page
#define UART   0x09000000

.section .text.boot, "ax"
.global _start
_start:
  ldr x0, =0x40180000
  mov sp, x0
  ldr x0, =L1
  ldr x1, =L2_LO + TABLE
  ldr x2, =L2_HI + TABLE
  stp x1, x2, [x0]
  ldr x0, =L2_LO
  ldr x1, =L3_LO + TABLE
  str x1, [x0, #(UART >> 21) * 8]
  ldr x0, =L3_LO
  ldr x1, =UART + DEVICE
  str x1, [x0]
  ldr x0, =L2_HI
  ldr x1, =L3_HI + TABLE
  ldr x2, =L3_HI2 + TABLE
  stp x1, x2, [x0]
  ldr x0, =L3_HI
  ldr x1, =0x40000000 + NORMAL
  mov x2, #1024
1:
  str x1, [x0], #8
  add x1, x1, #0x1000
  subs x2, x2, #1
  b.ne 1b
  ldr x19, =L3_HI + ((X_VA >> 12) & 511) * 8
  ldr x0, =returns_1 + NORMAL
  str x0, [x19]
  dsb sy

  ldr x0, =0x00ff           // attribute 0 normal write-back, 1 device
  msr mair_el1, x0
  ldr x0, =(25 | 1 << 8 | 1 << 10 | 3 << 12 | 1 << 23 | 2 << 32)
  msr tcr_el1, x0
  ldr x0, =L1
  msr ttbr0_el1, x0
  isb
  tlbi vmalle1
  dsb sy
  isb
  mrs x0, sctlr_el1
  mov x1, #0x1005           // M, C, I
  orr x0, x0, x1
  msr sctlr_el1, x0
  isb

  bl call
  adr x0, before
  bl report

  str xzr, [x19]
  dsb ish
  ldr x1, =X_VA >> 12
  tlbi vae1, x1
  dsb ish
  isb
  ldr x0, =returns_2 + NORMAL
  str x0, [x19]
  dsb ish
  isb

  bl call
  adr x0, after
  bl report
  adr x0, newline
  bl puts
  ldr x0, =0x84000008       // PSCI SYSTEM_OFF
  hvc #0
  b .

.balign 4096
call:                       // x21: the sum of CALLS results
  mov x20, x30
  mov x21, #0
  ldr x22, =CALLS
  ldr x23, =X_VA
1:
  mov x2, #50
  blr x23
  add x21, x21, x0
  subs x22, x22, #1
  b.ne 1b
  ret x20

report:                     // the text at x0 and x21 in five hex digits
  mov x20, x30
  bl puts
  mov x3, #16
1:
  lsr x2, x21, x3
  and x2, x2, #15
  adr x4, digits
  ldrb w2, [x4, x2]
  str w2, [x1]
  subs x3, x3, #4
  b.pl 1b
  ret x20

puts:                       // x1: the UART after it
  ldr x1, =UART
1:
  ldrb w2, [x0], #1
  cbz w2, 2f
  str w2, [x1]
  b 1b
2:
  ret

before:  .asciz "before="
after:   .asciz " after="
newline: .asciz "\n"
digits:  .ascii "0123456789abcdef"

.balign 4096
returns_1:
1:
  subs x2, x2, #1
  b.ne 1b
  mov x0, #1
  ret
.balign 4096
returns_2:
1:
  subs x2, x2, #1
  b.ne 1b
  mov x0, #2
  ret
.balign 4096
