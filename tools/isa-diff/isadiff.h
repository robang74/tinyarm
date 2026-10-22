// Shared layout of the isa-diff test-case and result files (see docs/isa-diff/README.md).
// The Zig runner (src/tinyarm/isa_diff_runner.zig) mirrors these structs.
#ifndef ISADIFF_H
#define ISADIFF_H
#include <stdint.h>

typedef unsigned __int128 u128;

// Guest virtual layout, identical on hardware and in tinyarm. The tested
// word sits in the middle of a read-only, executable page filled with UDF
// #0, so a run ends with SIGILL at the next instruction (or at a branch
// target inside the page); everything outside the two regions is unmapped.
#define ISADIFF_CODE_VA 0x0000001000000000ull
#define ISADIFF_CODE_SIZE 0x1000ull
#define ISADIFF_INSN_VA (ISADIFF_CODE_VA + 0x800)
#define ISADIFF_DATA_VA 0x0000001000010000ull
#define ISADIFF_DATA_SIZE 0x2000ull
#define ISADIFF_DATA_MID (ISADIFF_DATA_VA + 0x1000)

#define ISADIFF_MAGIC "ISADIFF1"
// Version 2: instruction streams. After the states come the cases
// (struct isadiff_stream), then a u32 word count and the word pool.
#define ISADIFF_MAGIC_STREAMS "ISADIFF2"
#define ISADIFF_MAX_STREAM 256 // words from ISADIFF_INSN_VA, all inside the code page

struct isadiff_header {
    char magic[8];
    uint32_t nstates;
    uint32_t ncases;
};

struct isadiff_state {
    uint64_t x[31];
    uint64_t sp;
    uint64_t nzcv; // bits 31:28
    uint64_t fpcr;
    u128 v[32];
};

struct isadiff_case {
    uint32_t word;
    uint16_t state;
    uint16_t enc; // encoding index in the generator's table, 0xffff: none
};

struct isadiff_stream {
    uint32_t word; // the first word (also in the pool)
    uint16_t state;
    uint16_t nwords;
    uint32_t offset; // index of the first word in the pool
};

// Outcome signals (Linux numbering); 0 means the runner itself failed.
enum {
    ISADIFF_SIGILL = 4,
    ISADIFF_SIGTRAP = 5,
    ISADIFF_SIGBUS = 7,
    ISADIFF_SIGSEGV = 11,
    ISADIFF_SIGTIMEOUT = 14, // SIGALRM: still running after the time budget
    ISADIFF_SIGSYS = 31, // SVC (seccomp trap on hardware)
};

#define ISADIFF_FLAG_NONDET 1 // two hardware runs disagreed
#define ISADIFF_FLAG_CRASH 2 // the runner died on this case

struct isadiff_result {
    uint32_t word;
    uint16_t state;
    uint8_t sig;
    uint8_t flags;
    int32_t code; // si_code
    uint32_t fpsr;
    uint64_t pc; // pc at the signal (faulting insn, or the next one)
    uint64_t addr; // fault address for SIGSEGV/SIGBUS
    uint64_t esr; // ESR reported with the signal (0 if none)
    uint64_t x[31];
    uint64_t sp;
    uint64_t nzcv;
    uint64_t fpcr;
    uint64_t tpidr;
    u128 v[32];
    uint64_t data_hash;
    uint32_t mem_first; // first/last changed byte of the data region, or ~0
    uint32_t mem_last;
};

_Static_assert(sizeof(struct isadiff_state) == 784, "state layout");
_Static_assert(sizeof(struct isadiff_result) == 848, "result layout");
_Static_assert(sizeof(struct isadiff_stream) == 12, "stream layout");

static inline uint8_t isadiff_data_byte(uint64_t i) {
    return (uint8_t)((i * 37 + 11) ^ (i >> 8));
}

static inline uint64_t isadiff_hash(const uint8_t *data, uint64_t len) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (uint64_t i = 0; i < len; i += 8) {
        uint64_t w = 0;
        for (int b = 0; b < 8; b++) w |= (uint64_t)data[i + b] << (8 * b);
        h ^= w;
        h *= 0x100000001b3ull;
        h ^= h >> 29;
    }
    return h;
}

#endif
