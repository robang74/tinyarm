// Calls a page of code until the JIT has compiled it, maps another page at its
// address (as a kernel does: break, TLBI VAE1, make), and calls it again. One
// page returns 1 and the other 2, so the sums say which code ran. Then the same
// for a page of data that the code reads through a tagged pointer.
#define CALLS  100000
#define X_VA   0x40100000
#define D_VA   0x40101000
#define TAG    0x5a00000000000000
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
  ldr x1, =holds_1 + NORMAL
  stp x0, x1, [x19]
  dsb sy

  ldr x0, =0x00ff           // attribute 0 normal write-back, 1 device
  msr mair_el1, x0
  ldr x0, =(25 | 1 << 8 | 1 << 10 | 3 << 12 | 1 << 23 | 2 << 32 | 1 << 37)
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

  ldr x23, =X_VA
  bl call
  adr x0, before
  bl report
  ldr x0, =returns_2 + NORMAL
  ldr x1, =X_VA >> 12
  bl map
  bl call
  adr x0, after
  bl report

  add x19, x19, #8
  adr x23, reads
  ldr x24, =D_VA + TAG
  bl call
  adr x0, before
  bl report
  ldr x0, =holds_2 + NORMAL
  ldr x1, =D_VA >> 12
  bl map
  bl call
  adr x0, after
  bl report
  adr x0, newline
  bl puts
  ldr x0, =0x84000008       // PSCI SYSTEM_OFF
  hvc #0
  b .

map:                        // the page of x1 (its number) with x0, whose entry is at x19
  str xzr, [x19]
  dsb ish
  tlbi vae1, x1
  dsb ish
  isb
  str x0, [x19]
  dsb ish
  isb
  ret

.balign 4096
call:                       // x21: the sum of CALLS results of the code at x23
  mov x20, x30
  mov x21, #0
  ldr x22, =CALLS
1:
  mov x2, #50
  blr x23
  add x21, x21, x0
  subs x22, x22, #1
  b.ne 1b
  ret x20

reads:
  mov x0, #0
  ldr x0, [x24]
  ret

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

before:  .asciz " before="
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
holds_1: .quad 1
.balign 4096
holds_2: .quad 2
.balign 4096
