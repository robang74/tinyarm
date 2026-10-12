// Hardware side of isa-diff: runs each test case's instruction word on the
// host CPU (AArch64 Linux) from a complete register state and records the
// complete resulting state (see isadiff.h and README.md).
//
// A case starts by trapping on a UDF in the runner: the SIGILL handler
// rewrites the signal frame with the case's state (x0-x30, sp, pc, NZCV,
// v0-v31, FPCR) and returns into the tested word. The run ends at the next
// signal (normally SIGILL on the UDF after the word); its handler copies
// the frame into the result and siglongjmps back. Handlers run on an
// alternate stack because the case owns sp. A seccomp filter turns system
// calls made from the code page into SIGSYS, so tested SVCs never reach the
// kernel. A periodic timer ends cases that do not finish (branch to self).
//
// usage: hwrun <cases.bin> <results.bin> [workers] [--twice]
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <setjmp.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>
#include <asm/sigcontext.h>

#include "isadiff.h"

static const struct isadiff_state *states;
static uint32_t nstates;
static uint8_t data_template[ISADIFF_DATA_SIZE];
static uint32_t *code_rw; // writable alias of the code page
static uint8_t *const data_va = (uint8_t *)ISADIFF_DATA_VA;

static sigjmp_buf done_jmp;
static uint64_t runner_tpidr;
static const struct isadiff_state *cur_state;
static struct isadiff_result *cur_result;
static volatile uint64_t case_serial; // bumped per run
static volatile uint64_t in_case; // serial of the running case, 0 outside
static volatile uint64_t tick_seen; // serial the last timer tick saw running

extern void launch_trap(void);
__asm__(".text\n.global launch_trap\n.type launch_trap,%function\nlaunch_trap:\n"
        ".inst 0x0000beef\n" // udf #0xbeef: the handler loads the case
        "ret\n");

static struct _aarch64_ctx *find_ctx(ucontext_t *uc, uint32_t magic) {
    uint8_t *p = (uint8_t *)uc->uc_mcontext.__reserved;
    uint8_t *end = p + sizeof(uc->uc_mcontext.__reserved);
    while (p + sizeof(struct _aarch64_ctx) <= end) {
        struct _aarch64_ctx *h = (struct _aarch64_ctx *)p;
        if (h->magic == 0 || h->size == 0) return NULL;
        if (h->magic == magic) return h;
        if (h->magic == EXTRA_MAGIC) return NULL;
        p += h->size;
    }
    return NULL;
}

static void load_case(ucontext_t *uc) {
    const struct isadiff_state *s = cur_state;
    for (int i = 0; i < 31; i++) uc->uc_mcontext.regs[i] = s->x[i];
    uc->uc_mcontext.sp = s->sp;
    uc->uc_mcontext.pc = ISADIFF_INSN_VA;
    // EL0t, NZCV from the case; DAIF, BTYPE, SSBS, DIT etc. stay as the
    // kernel had them for this process.
    uc->uc_mcontext.pstate = (uc->uc_mcontext.pstate & ~0xf0000c00ull) | (s->nzcv & 0xf0000000ull);
    struct fpsimd_context *fp = (struct fpsimd_context *)find_ctx(uc, FPSIMD_MAGIC);
    if (!fp) abort();
    fp->fpsr = 0;
    fp->fpcr = (uint32_t)s->fpcr;
    memcpy(fp->vregs, s->v, sizeof(s->v));
    in_case = case_serial;
}

static void capture(int sig, siginfo_t *si, ucontext_t *uc, uint64_t tpidr) {
    struct isadiff_result *r = cur_result;
    r->sig = (uint8_t)sig;
    r->code = si ? si->si_code : 0;
    r->pc = uc->uc_mcontext.pc;
    r->addr = (sig == SIGSEGV || sig == SIGBUS) ? (uint64_t)(uintptr_t)si->si_addr : 0;
    for (int i = 0; i < 31; i++) r->x[i] = uc->uc_mcontext.regs[i];
    r->sp = uc->uc_mcontext.sp;
    r->nzcv = uc->uc_mcontext.pstate & 0xf0000000ull;
    r->tpidr = tpidr;
    struct fpsimd_context *fp = (struct fpsimd_context *)find_ctx(uc, FPSIMD_MAGIC);
    if (fp) {
        r->fpsr = fp->fpsr;
        r->fpcr = fp->fpcr;
        memcpy(r->v, fp->vregs, sizeof(r->v));
    }
    struct esr_context *esr = (struct esr_context *)find_ctx(uc, ESR_MAGIC);
    r->esr = esr ? esr->esr : 0;
}

static void on_signal(int sig, siginfo_t *si, void *ctx) {
    // The case may have changed TPIDR_EL0; read it, then restore libc's.
    uint64_t tpidr;
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tpidr));
    __asm__ volatile("msr tpidr_el0, %0" ::"r"(runner_tpidr));
    ucontext_t *uc = ctx;
    if (sig == SIGILL && uc->uc_mcontext.pc == (uint64_t)(uintptr_t)launch_trap) {
        load_case(uc);
        __asm__ volatile("msr tpidr_el0, xzr");
        return;
    }
    if (sig == SIGALRM) {
        uint64_t serial = in_case;
        if (serial == 0 || tick_seen != serial) {
            tick_seen = serial;
            __asm__ volatile("msr tpidr_el0, %0" ::"r"(tpidr));
            return; // let the case run on
        }
        if (uc->uc_mcontext.pc - ISADIFF_CODE_VA >= ISADIFF_CODE_SIZE) {
            __asm__ volatile("msr tpidr_el0, %0" ::"r"(tpidr));
            return; // stuck outside the case (should not happen)
        }
        capture(ISADIFF_SIGTIMEOUT, NULL, uc, tpidr);
    } else {
        if (in_case == 0) {
            // A fault in the runner itself.
            signal(sig, SIG_DFL);
            return;
        }
        capture(sig, si, uc, tpidr);
    }
    in_case = 0;
    siglongjmp(done_jmp, 1);
}

static void install_seccomp(void) {
    const uint32_t hi = (uint32_t)(ISADIFF_CODE_VA >> 32);
    const uint32_t lo = (uint32_t)ISADIFF_CODE_VA;
    struct sock_filter filter[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, instruction_pointer) + 4),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, hi, 0, 3),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, instruction_pointer)),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, ~(uint32_t)(ISADIFF_CODE_SIZE - 1)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, lo, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_TRAP),
    };
    struct sock_fprog prog = {.len = sizeof(filter) / sizeof(filter[0]), .filter = filter};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog)) {
        perror("seccomp");
        exit(1);
    }
}

static void setup_worker(void) {
    int fd = memfd_create("isadiff-code", 0);
    if (fd < 0 || ftruncate(fd, ISADIFF_CODE_SIZE)) {
        perror("memfd");
        exit(1);
    }
    code_rw = mmap(NULL, ISADIFF_CODE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    void *rx = mmap((void *)ISADIFF_CODE_VA, ISADIFF_CODE_SIZE, PROT_READ | PROT_EXEC, MAP_SHARED | MAP_FIXED_NOREPLACE, fd, 0);
    void *data = mmap((void *)ISADIFF_DATA_VA, ISADIFF_DATA_SIZE, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
    if (code_rw == MAP_FAILED || rx != (void *)ISADIFF_CODE_VA || data != (void *)ISADIFF_DATA_VA) {
        perror("mmap layout");
        exit(1);
    }
    memset(code_rw, 0, ISADIFF_CODE_SIZE); // udf #0 everywhere
    for (uint64_t i = 0; i < ISADIFF_DATA_SIZE; i++) data_template[i] = isadiff_data_byte(i);

    static uint8_t altstack[1 << 16] __attribute__((aligned(16)));
    stack_t ss = {.ss_sp = altstack, .ss_size = sizeof(altstack), .ss_flags = 0};
    if (sigaltstack(&ss, NULL)) {
        perror("sigaltstack");
        exit(1);
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = on_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER;
    sigfillset(&sa.sa_mask);
    int sigs[] = {SIGILL, SIGSEGV, SIGBUS, SIGTRAP, SIGSYS, SIGFPE, SIGALRM};
    for (unsigned i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) sigaction(sigs[i], &sa, NULL);
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(runner_tpidr));

    struct itimerval it = {.it_interval = {0, 20000}, .it_value = {0, 20000}};
    setitimer(ITIMER_REAL, &it, NULL);
    install_seccomp();
}

static void flush_code(void) {
    uint64_t rw = (uint64_t)(uintptr_t)&code_rw[0x800 / 4];
    __asm__ volatile("dc cvau, %0\n dsb ish\n ic ivau, %1\n dsb ish\n isb" ::"r"(rw), "r"(ISADIFF_INSN_VA) : "memory");
}

static void run_case(const struct isadiff_case *c, struct isadiff_result *r) {
    memset(r, 0, sizeof(*r));
    r->word = c->word;
    r->state = c->state;
    r->mem_first = r->mem_last = 0xffffffffu;
    if (c->state >= nstates) return;
    if (code_rw[0x800 / 4] != c->word) {
        code_rw[0x800 / 4] = c->word;
        flush_code();
    }
    memcpy(data_va, data_template, ISADIFF_DATA_SIZE);
    cur_state = &states[c->state];
    cur_result = r;
    case_serial++;
    if (sigsetjmp(done_jmp, 1) == 0) {
        launch_trap();
        // launch_trap returns only if the launch itself failed.
        r->sig = 0;
        return;
    }
    r->data_hash = isadiff_hash(data_va, ISADIFF_DATA_SIZE);
    for (uint32_t i = 0; i < ISADIFF_DATA_SIZE; i++) {
        if (data_va[i] != data_template[i]) {
            if (r->mem_first == 0xffffffffu) r->mem_first = i;
            r->mem_last = i;
        }
    }
}

struct shared {
    volatile uint64_t next[512]; // per worker: index of the case in progress
};

static void worker(int id, int nworkers, const struct isadiff_case *cases, uint32_t ncases, struct isadiff_result *out,
                   struct shared *sh, int twice) {
    setup_worker();
    static struct isadiff_result again;
    for (uint64_t i = sh->next[id]; i < ncases; i += (uint64_t)nworkers) {
        sh->next[id] = i;
        run_case(&cases[i], &out[i]);
        if (twice) {
            run_case(&cases[i], &again);
            if (memcmp(&again, &out[i], sizeof(again)) != 0) out[i].flags |= ISADIFF_FLAG_NONDET;
        }
    }
    sh->next[id] = ncases;
    _exit(0);
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <cases.bin> <results.bin> [workers] [--twice]\n", argv[0]);
        return 2;
    }
    int nworkers = argc > 3 ? atoi(argv[3]) : (int)sysconf(_SC_NPROCESSORS_ONLN);
    int twice = argc > 4 && strcmp(argv[4], "--twice") == 0;
    if (nworkers < 1) nworkers = 1;
    if (nworkers > 512) nworkers = 512;

    int in = open(argv[1], O_RDONLY);
    struct stat st;
    if (in < 0 || fstat(in, &st)) {
        perror(argv[1]);
        return 1;
    }
    uint8_t *file = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, in, 0);
    const struct isadiff_header *h = (const void *)file;
    if (file == MAP_FAILED || memcmp(h->magic, ISADIFF_MAGIC, 8) != 0) {
        fprintf(stderr, "%s: not an isa-diff case file\n", argv[1]);
        return 1;
    }
    nstates = h->nstates;
    states = (const void *)(file + 16);
    const struct isadiff_case *cases = (const void *)(file + 16 + (size_t)nstates * sizeof(struct isadiff_state));
    uint32_t ncases = h->ncases;

    int outfd = open(argv[2], O_RDWR | O_CREAT | O_TRUNC, 0644);
    size_t outsize = (size_t)ncases * sizeof(struct isadiff_result);
    if (outfd < 0 || ftruncate(outfd, (off_t)outsize)) {
        perror(argv[2]);
        return 1;
    }
    struct isadiff_result *out = outsize ? mmap(NULL, outsize, PROT_READ | PROT_WRITE, MAP_SHARED, outfd, 0) : NULL;
    struct shared *sh = mmap(NULL, sizeof(struct shared), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    for (int i = 0; i < nworkers; i++) sh->next[i] = (uint64_t)i;

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    pid_t pids[512];
    for (int i = 0; i < nworkers; i++) {
        pids[i] = fork();
        if (pids[i] == 0) worker(i, nworkers, cases, ncases, out, sh, twice);
    }
    int alive = nworkers, crashes = 0;
    while (alive > 0) {
        int status;
        pid_t pid = wait(&status);
        if (pid < 0) break;
        int id = -1;
        for (int i = 0; i < nworkers; i++)
            if (pids[i] == pid) id = i;
        if (id < 0) continue;
        if (WIFEXITED(status) && WEXITSTATUS(status) == 0 && sh->next[id] >= ncases) {
            alive--;
            continue;
        }
        // The worker died on case next[id]: record it and carry on after it.
        uint64_t at = sh->next[id];
        crashes++;
        if (at < ncases) {
            memset(&out[at], 0, sizeof(out[at]));
            out[at].word = cases[at].word;
            out[at].state = cases[at].state;
            out[at].flags = ISADIFF_FLAG_CRASH;
            out[at].code = WIFSIGNALED(status) ? WTERMSIG(status) : -WEXITSTATUS(status);
            sh->next[id] = at + (uint64_t)nworkers;
        }
        pids[id] = fork();
        if (pids[id] == 0) worker(id, nworkers, cases, ncases, out, sh, twice);
    }
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (double)(t1.tv_sec - t0.tv_sec) + (double)(t1.tv_nsec - t0.tv_nsec) / 1e9;
    fprintf(stderr, "hwrun: %u cases, %d workers, %d crashes, %.1fs (%.0f cases/s)\n", ncases, nworkers, crashes, secs,
            secs > 0 ? ncases / secs : 0.0);
    if (out) msync(out, outsize, MS_SYNC);
    return 0;
}
