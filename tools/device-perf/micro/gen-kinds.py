#!/usr/bin/env python3
# gen-kinds.py > kinds.c: the per-form microbenchmark run by kinds-ab.sh.
# Each kernel repeats one instruction form 64 times per loop iteration
# (+2 loop instructions) and prints BENCH_RESULT <form> <guest MIPS>.
# Build for the guest: python3 gen-kinds.py > kinds.c && zig cc -target
# aarch64-linux-musl -O2 -static -o kinds kinds.c; copy kinds to /workspace.
KINDS = [
    ('nop', 'nop'),
    ('ldr64', 'ldr x1, [x9]'),
    ('ldr32', 'ldr w1, [x9]'),
    ('ldrb', 'ldrb w1, [x9]'),
    ('ldr_regoff', 'ldr x1, [x9, x10, lsl #3]'),
    ('ldr_post', 'ldr x1, [x11], #0'),
    ('ldp', 'ldp x1, x2, [x9]'),
    ('str64', 'str x1, [x9]'),
    ('stp', 'stp x1, x2, [x9]'),
    ('add_imm', 'add x1, x1, #1'),
    ('add_imm_w', 'add w1, w1, #1'),
    ('sub_imm', 'sub x1, x1, #1'),
    ('adds_imm', 'adds x1, x1, #1'),
    ('cmp_imm', 'cmp x2, #7'),
    ('cmp_imm_w', 'cmp w2, #7'),
    ('cmn_imm', 'cmn x2, #7'),
    ('cmp_reg', 'cmp x2, x3'),
    ('cmp_reg_w', 'cmp w2, w3'),
    ('mov_reg', 'mov x1, x2'),
    ('mov_reg_w', 'mov w1, w2'),
    ('movz', 'mov x1, #5'),
    ('movk', 'movk x1, #5, lsl #16'),
    ('movn', 'mov x1, #-6'),
    ('add_reg', 'add x1, x2, x3'),
    ('add_lsl', 'add x1, x2, x3, lsl #3'),
    ('add_ext', 'add x1, x2, w3, uxtw'),
    ('sub_reg', 'sub x1, x2, x3'),
    ('and_reg', 'and x1, x2, x3'),
    ('orr_lsl', 'orr x1, x2, x3, lsl #2'),
    ('and_imm', 'and x1, x2, #0xff'),
    ('orr_imm', 'orr x1, x2, #0x100'),
    ('tst_imm', 'tst x2, #0x8'),
    ('ubfx', 'ubfx x1, x2, #3, #5'),
    ('lsl_imm', 'lsl x1, x2, #3'),
    ('lsr_imm', 'lsr x1, x2, #3'),
    ('lsl_imm_w', 'lsl w1, w2, #3'),
    ('sxtw', 'sxtw x1, w2'),
    ('uxtb', 'uxtb w1, w2'),
    ('csel', 'csel x1, x2, x3, eq'),
    ('cset', 'cset x1, eq'),
    ('madd', 'madd x1, x2, x3, x4'),
    ('adr', 'adr x1, .'),
    ('b_next', 'b 1f\n1:'),
    ('beq_next', 'b.eq 1f\n1:'),
    ('bne_next', 'b.ne 1f\n1:'),
    ('cbz_next', 'cbz x9, 1f\n1:'),
    ('tbz_next', 'tbz x2, #3, 1f\n1:'),
]
HEAD = '#include <stdio.h>\n#include <stdlib.h>\n#include <time.h>\nstatic double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }\nstatic long buf[16] = {1, 2, 3, 4};\n'
PRE = r"mov x9, %1\nmov x11, %1\nmov x10, #0\nmov x2, #12\nmov x3, #5\nmov x4, #3\ncmp x2, x3\n2:\n"
CLOBBERS = '"x1","x2","x3","x4","x9","x10","x11","memory","cc"'

def esc(unit):
    return unit.replace("\n", "\\n") + "\\n"

out = [HEAD]
for name, unit in KINDS:
    out.append('static void k_%s(long n) { __asm__ volatile("%s%ssubs %%0, %%0, #1\\nb.ne 2b\\n" : "+r"(n) : "r"(buf) : %s); }\n'
               % (name, PRE, esc(unit) * 64, CLOBBERS))
out.append("int main(int argc, char **argv) {\n  long iters = argc > 1 ? atol(argv[1]) : 100000;\n")
out.append("  struct { const char *name; void (*f)(long); } t[] = {" + ",".join('{"%s", k_%s}' % (n, n) for n, _ in KINDS) + "};\n")
out.append("""  for (int round = 0; round < 2; round++) for (unsigned i = 0; i < sizeof t / sizeof t[0]; i++) {
    double s = now(); t[i].f(iters); double d = now() - s;
    if (round == 1) printf("BENCH_RESULT %s %.0f\\n", t[i].name, iters * 66 / d / 1e6);
  }
  return 0;
}""")
print("".join(out), end="")
