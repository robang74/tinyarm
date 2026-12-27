// The loops of both guests, of guest.zig at EL1 and of linux/guest.c at EL0: their
// registers, code and barriers matter, so no compiler writes them.
.arch armv8.2-a+fp+simd+lse
.text
// x0: a page of code, x1: rounds, x2: the first number, x3: calls per round. Each round
// writes "mov x0, #number; ret" there, maintains it as the architecture asks, and calls
// it. Returns how many calls returned another number.
.global changeAndCall
changeAndCall:
  stp x29, x30, [sp, #-64]!
  stp x19, x20, [sp, #16]
  stp x21, x22, [sp, #32]
  stp x23, x24, [sp, #48]
  mov x19, x0
  mov x20, x1
  and x21, x2, #0xffff
  mov x22, #0
  mov x24, x3
1: mov w3, #0xd2800000
  bfi w3, w21, #5, #16
  str w3, [x19]
  dc cvau, x19
  dsb ish
  ic ivau, x19
  dsb ish
  isb
  mov x23, x24
2: blr x19
  cmp x0, x21
  cinc x22, x22, ne
  subs x23, x23, #1
  b.ne 2b
  add x21, x21, #1
  and x21, x21, #0xffff
  subs x20, x20, #1
  b.ne 1b
  mov x0, x22
  ldp x23, x24, [sp, #48]
  ldp x21, x22, [sp, #32]
  ldp x19, x20, [sp, #16]
  ldp x29, x30, [sp], #64
  ret

// x0: a function, x1: what it returns now, x2: calls. Returns how many returned another.
.global callAndCount
callAndCount:
  stp x29, x30, [sp, #-48]!
  stp x19, x20, [sp, #16]
  stp x21, x22, [sp, #32]
  mov x19, x0
  mov x20, x1
  mov x21, x2
  mov x22, #0
1: blr x19
  cmp x0, x20
  cinc x22, x22, ne
  subs x21, x21, #1
  b.ne 1b
  mov x0, x22
  ldp x21, x22, [sp, #32]
  ldp x19, x20, [sp, #16]
  ldp x29, x30, [sp], #48
  ret

// x0: four counters 64 bytes apart, x1: n. Adds one to each, n times and in four ways:
// LDADD, exclusives, CAS, and exclusives of 16 bytes, which take one from the word behind it.
.global countAtomically
countAtomically:
  add x2, x0, #64
  add x3, x0, #128
  add x4, x0, #192
  mov x5, #1
1: ldaddal x5, x6, [x0]
2: ldaxr x6, [x2]
  add x6, x6, #1
  stlxr w7, x6, [x2]
  cbnz w7, 2b
  ldr x8, [x3]
3: mov x6, x8
  add x9, x8, #1
  casal x8, x9, [x3]
  cmp x8, x6
  b.ne 3b
4: ldaxp x8, x9, [x4]
  add x8, x8, #1
  sub x9, x9, #1
  stlxp w7, x8, x9, [x4]
  cbnz w7, 4b
  subs x1, x1, #1
  b.ne 1b
  ret

// x0: a number. Puts values made of it into all FP registers, another rounding mode than a
// new core's into FPCR, and QC into FPSR. guest.zig, whose compiled code uses none of these,
// leaves them there while it does everything else.
.global fillRegisters
fillRegisters:
  ldr x1, =0x9e3779b97f4a7c15
  mul x1, x1, x0
  ubfx x3, x1, #40, #1
  add x3, x3, #1
  lsl x3, x3, #22                 // FPCR.RMode: 1 or 2
  msr fpcr, x3
  mov w3, #1 << 27
  msr fpsr, x3
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
  add x1, x1, #(\n + 1)
  mvn x2, x1
  fmov d\n, x1
  mov v\n\().d[1], x2
.endr
  ret

// The same number: returns how many of them are others by now.
.global changedRegisters
changedRegisters:
  mov x4, #0
  ldr x1, =0x9e3779b97f4a7c15
  mul x1, x1, x0
  ubfx x3, x1, #40, #1
  add x3, x3, #1
  lsl x3, x3, #22
  mrs x5, fpcr
  cmp x5, x3
  cinc x4, x4, ne
  mrs x5, fpsr
  mov w3, #1 << 27
  cmp x5, x3
  cinc x4, x4, ne
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
  add x1, x1, #(\n + 1)
  mvn x2, x1
  fmov x5, d\n
  cmp x5, x1
  cinc x4, x4, ne
  mov x5, v\n\().d[1]
  cmp x5, x2
  cinc x4, x4, ne
.endr
  mov x0, x4
  ret

// x0: a number, x1: how long. For linux/guest.c, whose compiled code uses the FP registers
// too: fills them and those that calls keep, does nothing else for that long, and returns
// how many are not what they were.
.global holdRegisters
holdRegisters:
  stp x29, x30, [sp, #-176]!
  stp x19, x20, [sp, #16]
  stp x21, x22, [sp, #32]
  stp x23, x24, [sp, #48]
  stp x25, x26, [sp, #64]
  stp x27, x28, [sp, #80]
  stp d8, d9, [sp, #96]
  stp d10, d11, [sp, #112]
  stp d12, d13, [sp, #128]
  stp d14, d15, [sp, #144]
  mrs x7, fpcr
  mrs x8, fpsr
  stp x7, x8, [sp, #160]
  mov x6, x1
  mov x7, x0
  bl fillRegisters
.irp n, 19,20,21,22,23,24,25,26,27,28
  add x\n, x7, #\n
.endr
1: sub x6, x6, #1
  cbnz x6, 1b
  mov x0, x7
  bl changedRegisters
.irp n, 19,20,21,22,23,24,25,26,27,28
  add x1, x7, #\n
  cmp x\n, x1
  cinc x0, x0, ne
.endr
  ldp x7, x8, [sp, #160]
  msr fpcr, x7
  msr fpsr, x8
  ldp d14, d15, [sp, #144]
  ldp d12, d13, [sp, #128]
  ldp d10, d11, [sp, #112]
  ldp d8, d9, [sp, #96]
  ldp x27, x28, [sp, #80]
  ldp x25, x26, [sp, #64]
  ldp x23, x24, [sp, #48]
  ldp x21, x22, [sp, #32]
  ldp x19, x20, [sp, #16]
  ldp x29, x30, [sp], #176
  ret

// x0: a page, x1: the first word, x2: what each next one has more.
.global fillPage
fillPage:
  add x3, x0, #4096
1: str x1, [x0], #8
  add x1, x1, x2
  cmp x0, x3
  b.ne 1b
  ret

// The same page: returns how many of its words are others.
.global wrongWords
wrongWords:
  add x3, x0, #4096
  mov x5, #0
1: ldr x4, [x0], #8
  cmp x4, x1
  cinc x5, x5, ne
  add x1, x1, x2
  cmp x0, x3
  b.ne 1b
  mov x0, x5
  ret
.ltorg
