// Runs AArch64 instruction words on the host CPU and prints the resulting
// register state. Used by gen.py to produce tinyarm's golden instruction
// tables from real hardware; needs an AArch64 Linux host (or container).
//
// Input, one case per line (all numbers hex, vectors as 32 hex digits, most
// significant first):
//   <word>[,<word>...] <fpcr> <nzcv> <v0> <v1> <v2> <v3> <v16> <v17> <v18> <v19> <x0> <x1> <x2> <mem>
// <mem> is 0 or 1: with 1, x1 points at a 64-byte buffer filled with
// (i * 37 + 11) & 0xff before the words run, and is printed relative to it.
//
// Output, one line per case:
//   OK <v0> <v1> <v2> <v3> <v16> <v17> <v18> <v19> <x0> <x1> <x2> <nzcv> <fpsr> <mem bytes>
// or "UNDEF" when the words raise SIGILL.
#define _GNU_SOURCE
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

typedef unsigned __int128 u128;

struct state {
    u128 v[8]; // v0..v3, v16..v19
    uint64_t x[3]; // x0..x2
    uint64_t fpcr;
    uint64_t nzcv;
    uint64_t fpsr;
};

static sigjmp_buf trap;

static void on_sigill(int sig) {
    (void)sig;
    siglongjmp(trap, 1);
}

static const uint32_t prologue[] = {
    0xaa0003e9, // mov x9, x0
    0x3dc00120, // ldr q0, [x9, #0]
    0x3dc00521, // ldr q1, [x9, #16]
    0x3dc00922, // ldr q2, [x9, #32]
    0x3dc00d23, // ldr q3, [x9, #48]
    0x3dc01130, // ldr q16, [x9, #64]
    0x3dc01531, // ldr q17, [x9, #80]
    0x3dc01932, // ldr q18, [x9, #96]
    0x3dc01d33, // ldr q19, [x9, #112]
    0xf9404120, // ldr x0, [x9, #128]
    0xf9404521, // ldr x1, [x9, #136]
    0xf9404922, // ldr x2, [x9, #144]
    0xf9404d2a, // ldr x10, [x9, #152]
    0xd51b440a, // msr fpcr, x10
    0xf940512a, // ldr x10, [x9, #160]
    0xd51b420a, // msr nzcv, x10
    0xd51b443f, // msr fpsr, xzr
};

static const uint32_t epilogue[] = {
    0x3d800120, // str q0, [x9, #0]
    0x3d800521, // str q1, [x9, #16]
    0x3d800922, // str q2, [x9, #32]
    0x3d800d23, // str q3, [x9, #48]
    0x3d801130, // str q16, [x9, #64]
    0x3d801531, // str q17, [x9, #80]
    0x3d801932, // str q18, [x9, #96]
    0x3d801d33, // str q19, [x9, #112]
    0xf9004120, // str x0, [x9, #128]
    0xf9004521, // str x1, [x9, #136]
    0xf9004922, // str x2, [x9, #144]
    0xd53b420a, // mrs x10, nzcv
    0xf900512a, // str x10, [x9, #160]
    0xd53b442a, // mrs x10, fpsr
    0xf900552a, // str x10, [x9, #168]
    0xd51b441f, // msr fpcr, xzr
    0xd65f03c0, // ret
};

static u128 parse128(const char *s) {
    u128 value = 0;
    for (; *s; s++) {
        int c = *s, d;
        if (c >= '0' && c <= '9') d = c - '0';
        else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
        else break;
        value = (value << 4) | (u128)d;
    }
    return value;
}

static void print128(u128 v) {
    printf(" %016llx%016llx", (unsigned long long)(v >> 64), (unsigned long long)v);
}

int main(void) {
    uint32_t *code = mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (code == MAP_FAILED) {
        perror("mmap");
        return 1;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigill;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGILL, &sa, NULL);

    static char line[4096];
    while (fgets(line, sizeof(line), stdin)) {
        char *fields[16];
        int n = 0;
        for (char *tok = strtok(line, " \n"); tok && n < 16; tok = strtok(NULL, " \n")) fields[n++] = tok;
        if (n != 15) {
            fprintf(stderr, "bad line (%d fields)\n", n);
            return 1;
        }
        size_t len = 0;
        uint32_t words[8];
        for (char *w = strtok(fields[0], ","); w && len < 8; w = strtok(NULL, ",")) words[len++] = (uint32_t)strtoul(w, NULL, 16);

        size_t pos = 0;
        memcpy(code + pos, prologue, sizeof(prologue));
        pos += sizeof(prologue) / 4;
        memcpy(code + pos, words, len * 4);
        pos += len;
        memcpy(code + pos, epilogue, sizeof(epilogue));
        pos += sizeof(epilogue) / 4;
        __builtin___clear_cache((char *)code, (char *)(code + pos));

        static struct state st;
        static uint8_t mem[64] __attribute__((aligned(64)));
        memset(&st, 0, sizeof(st));
        st.fpcr = strtoull(fields[1], NULL, 16);
        st.nzcv = strtoull(fields[2], NULL, 16) << 28;
        for (int i = 0; i < 8; i++) st.v[i] = parse128(fields[3 + i]);
        for (int i = 0; i < 3; i++) st.x[i] = strtoull(fields[11 + i], NULL, 16);
        int use_mem = fields[14][0] == '1';
        for (int i = 0; i < 64; i++) mem[i] = (uint8_t)(i * 37 + 11);
        if (use_mem) st.x[1] += (uint64_t)(uintptr_t)mem;

        if (sigsetjmp(trap, 1)) {
            printf("UNDEF\n");
            fflush(stdout);
            continue;
        }
        ((void (*)(struct state *))code)(&st);
        if (use_mem) st.x[1] -= (uint64_t)(uintptr_t)mem;

        printf("OK");
        for (int i = 0; i < 8; i++) print128(st.v[i]);
        printf(" %016llx %016llx %016llx %x %llx ", (unsigned long long)st.x[0], (unsigned long long)st.x[1], (unsigned long long)st.x[2],
               (unsigned)(st.nzcv >> 28), (unsigned long long)st.fpsr);
        for (int i = 0; i < 64; i++) printf("%02x", mem[i]);
        printf("\n");
        fflush(stdout);
    }
    return 0;
}
