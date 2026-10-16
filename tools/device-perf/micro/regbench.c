// regbench: guest instruction mixes for tinyarm interpreter costs.
// Prints BENCH_RESULT <name>-mips <guest MIPS>.
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
#define REP8(x) x x x x x x x x
#define REP64(x) REP8(REP8(x))
static void dep(long n) {      // 64 dependent adds + loop overhead (2) per iteration
  __asm__ volatile("mov x0, #0\n1:\n" REP64("add x0, x0, #1\n") "subs %0, %0, #1\nb.ne 1b\n" : "+r"(n) :: "x0", "cc");
}
static void indep(long n) {    // 64 adds over 8 registers
  __asm__ volatile("1:\n" REP8("add x1, x1, #1\nadd x2, x2, #1\nadd x3, x3, #1\nadd x4, x4, #1\nadd x5, x5, #1\nadd x6, x6, #1\nadd x7, x7, #1\nadd x9, x9, #1\n")
                   "subs %0, %0, #1\nb.ne 1b\n" : "+r"(n) :: "x1","x2","x3","x4","x5","x6","x7","x9", "cc");
}
static void loads(long n, long *buf) { // 64 loads + 64 adds, pointer chasing-free
  __asm__ volatile("1:\n" REP8("ldr x1, [%1]\nadd x2, x2, x1\nldr x3, [%1, #8]\nadd x4, x4, x3\nldr x5, [%1, #16]\nadd x6, x6, x5\nldr x7, [%1, #24]\nadd x9, x9, x7\n")
                   "subs %0, %0, #1\nb.ne 1b\n" : "+r"(n) : "r"(buf) : "x1","x2","x3","x4","x5","x6","x7","x9","memory","cc");
}
static void branchy(long n) {  // short blocks: cmp + not-taken b.cond every 3 insns
  __asm__ volatile("mov x1, #0\n1:\n" REP8(REP8("add x1, x1, #1\ncmp x1, #0\nb.eq 2f\n")) "subs %0, %0, #1\nb.ne 1b\n2:\n" : "+r"(n) :: "x1", "cc");
}
int main(int argc, char **argv) {
  long iters = argc > 1 ? atol(argv[1]) : 200000;
  long buf[8] = {1, 2, 3, 4};
  for (int round = 0; round < 2; round++) {
    double t = now(); dep(iters); double d = now() - t;
    printf("BENCH_RESULT dep-mips %.0f\n", iters * 66 / d / 1e6);
    t = now(); indep(iters); d = now() - t;
    printf("BENCH_RESULT indep-mips %.0f\n", iters * 66 / d / 1e6);
    t = now(); loads(iters, buf); d = now() - t;
    printf("BENCH_RESULT loads-mips %.0f\n", iters * 130 / d / 1e6);
    t = now(); branchy(iters); d = now() - t;
    printf("BENCH_RESULT branchy-mips %.0f\n", iters * 194 / d / 1e6);
  }
  return 0;
}
