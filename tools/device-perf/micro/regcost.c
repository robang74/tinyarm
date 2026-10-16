// regcost: per-instruction cost of register operands in the interpreter.
// Each loop body is 64 instructions of one form (+2 loop instructions).
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
#define REP8(x) x x x x x x x x
#define REP64(x) REP8(REP8(x))
#define LOOP(name, body, ...) static void name(long n) { __asm__ volatile("1:\n" REP64(body) "subs %0, %0, #1\nb.ne 1b\n" : "+r"(n) :: __VA_ARGS__); }
LOOP(nops, "nop\n", "cc")
LOOP(movz, "mov x1, #5\n", "x1", "cc")
LOOP(add1, "add x1, x1, #1\n", "x1", "cc")
LOOP(add3, "add x1, x2, x3\n", "x1", "x2", "x3", "cc")
LOOP(cmpimm, "cmp x2, #7\n", "x2", "cc")
int main(int argc, char **argv) {
  long iters = argc > 1 ? atol(argv[1]) : 400000;
  struct { const char *name; void (*f)(long); } t[] = {{"nop", nops}, {"movz", movz}, {"add1", add1}, {"add3", add3}, {"cmpimm", cmpimm}};
  for (int round = 0; round < 2; round++)
    for (int i = 0; i < 5; i++) {
      double s = now(); t[i].f(iters); double d = now() - s;
      if (round == 1) printf("BENCH_RESULT %s-mips %.0f\n", t[i].name, iters * 66 / d / 1e6);
    }
  return 0;
}
