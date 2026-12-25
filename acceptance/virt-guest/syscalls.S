// Goes round a loop at EL0 that sets flags and calls functions through a pointer,
// as shared libraries do. One loops without flags and then makes a system call,
// the other goes there at once. The kernel must find EL0 and the caller's flags in
// SPSR_EL1, and the caller must have its flags back after the ERET. Says how many
// system calls arrived and how many times something was wrong.
#define ROUNDS 100000
#define UART   0x09000000

.section .text.boot, "ax"
.global _start
_start:
  ldr x0, =0x40180000
  mov sp, x0
  adr x0, vectors
  msr vbar_el1, x0
  mov x0, #(3 << 20)        // the JITs run only with the FPU on
  msr cpacr_el1, x0
  msr spsr_el1, xzr
  adr x0, user
  msr elr_el1, x0
  mov x20, #0               // system calls that arrived
  mov x21, #0               // times something was wrong
  isb
  eret

.balign 64
user:
  ldr x19, =ROUNDS
  adr x22, send
  adr x23, call
1:
  and x24, x19, #7
  adr x0, text
  mov x2, #3
  cmp x24, #3
  blr x22
  mrs x25, nzcv
  cmp x24, #3
  bl check
  subs w9, w24, w19
  blr x23
  mrs x25, nzcv
  subs w9, w24, w19
  bl check
  tst x19, #6
  mov x2, #1
  blr x22
  mrs x25, nzcv
  tst x19, #6
  bl check
  sub x19, x19, #1
  cbnz x19, 1b
  svc #1

.balign 64
check:                      // the flags in x25 against those there are
  mrs x26, nzcv
  cmp x25, x26
  cinc x21, x21, ne
  ret

.balign 64
send:                       // x2 bytes from x0, then a system call
  cbz x2, 1f
  ldrb w1, [x0], #1
  sub x2, x2, #1
  b send
1:
  mov x8, #64
  svc #0
  ret

.balign 64
call:
  mov x8, #98
  svc #0
  ret

.balign 2048
vectors:
  .space 0x400
  b handler
  .balign 2048

handler:
  mrs x16, esr_el1
  tst x16, #1
  b.ne done
  add x20, x20, #1
  mrs x16, spsr_el1
  tst x16, #0x0fffffff      // EL0, nothing masked, only flags on top
  b.eq 1f
  add x21, x21, #1
  and x16, x16, #0xf0000000
  msr spsr_el1, x16
1:
  eret

done:
  adr x0, calls
  mov x19, x20
  bl report
  adr x0, wrong
  mov x19, x21
  bl report
  adr x0, newline
  bl puts
  ldr x0, =0x84000008       // PSCI SYSTEM_OFF
  hvc #0
  b .

report:                     // the text at x0 and x19 in five hex digits
  mov x18, x30
  bl puts
  mov x3, #16
1:
  lsr x2, x19, x3
  and x2, x2, #15
  adr x4, digits
  ldrb w2, [x4, x2]
  str w2, [x1]
  subs x3, x3, #4
  b.pl 1b
  ret x18

puts:                       // x1: the UART after it
  ldr x1, =UART
1:
  ldrb w2, [x0], #1
  cbz w2, 2f
  str w2, [x1]
  b 1b
2:
  ret

calls:   .asciz "syscalls="
wrong:   .asciz " wrong="
newline: .asciz "\n"
digits:  .ascii "0123456789abcdef"
text:    .ascii "abc"
