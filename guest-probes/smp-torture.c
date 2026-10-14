// smp-torture: correctness checks for tinyarm's multi-core emulation (-smp N).
//
//   smp-torture [threads] [seconds-per-test]
//
// Each test exercises one mechanism and checks a result that a broken
// emulation gets wrong:
//   atomic-add    LSE (or LL/SC, by build) fetch-add from every thread
//   cas-loop      compare-and-swap retry loops
//   cas128        16-byte CAS (CASP, or LDXP/STXP)
//   mutex         pthread mutex (futex) protected counter
//   mp            message passing: data, then a release flag; an acquire
//                 reader must see the data
//   sb            store buffering with full fences: both reads 0 is forbidden
//   tlb           a page dropped (MADV_DONTNEED) by one thread must read as
//                 zero in the others after they see the drop (TLB shootdown)
//   mprotect      a page made read-only must fault in every thread
//   xcode         cross-modifying code: one thread writes a function, another
//                 calls it after __builtin___clear_cache and must get its value
//   fork          fork/exit/wait while other threads write memory (COW)
//
// Prints "PASS name ..." or "FAIL name ..." per test, then "SMP_TORTURE_OK"
// when everything passed. Build: guest-probes/build-smp-torture.sh.
#define _GNU_SOURCE
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int nthreads = 4;
static double seconds = 2.0;
static int failures;

static double now(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void report(const char *name, int ok, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
#include <stdarg.h>
static void report(const char *name, int ok, const char *fmt, ...) {
	va_list ap;
	printf("%s %-10s ", ok ? "PASS" : "FAIL", name);
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	printf("\n");
	fflush(stdout);
	if (!ok) failures++;
}

typedef void *(*worker_fn)(void *);

static void run_threads(int n, worker_fn fn, void *arg) {
	pthread_t t[256];
	for (long i = 0; i < n; i++) pthread_create(&t[i], 0, fn, arg ? arg : (void *)i);
	for (int i = 0; i < n; i++) pthread_join(t[i], 0);
}

// -- counters ----------------------------------------------------------------

#define ITERS 200000
static _Atomic uint64_t counter;
static uint64_t plain_counter;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int start_flag;

static void wait_start(void) {
	while (!atomic_load_explicit(&start_flag, memory_order_acquire)) {}
}

static void *atomic_add_worker(void *arg) {
	(void)arg;
	wait_start();
	for (int i = 0; i < ITERS; i++) atomic_fetch_add_explicit(&counter, 1, memory_order_relaxed);
	return 0;
}

static void *cas_worker(void *arg) {
	(void)arg;
	wait_start();
	for (int i = 0; i < ITERS; i++) {
		uint64_t old = atomic_load_explicit(&counter, memory_order_relaxed);
		while (!atomic_compare_exchange_weak(&counter, &old, old + 1)) {}
	}
	return 0;
}

static void *mutex_worker(void *arg) {
	(void)arg;
	wait_start();
	for (int i = 0; i < ITERS / 4; i++) {
		pthread_mutex_lock(&lock);
		plain_counter++;
		pthread_mutex_unlock(&lock);
	}
	return 0;
}

static unsigned __int128 wide __attribute__((aligned(16)));

static void *cas128_worker(void *arg) {
	(void)arg;
	wait_start();
	for (int i = 0; i < ITERS / 4; i++) {
		unsigned __int128 old = __atomic_load_n(&wide, __ATOMIC_RELAXED);
		for (;;) {
			// Both halves count: a torn update breaks lo == hi.
			uint64_t lo = (uint64_t)old + 1, hi = (uint64_t)(old >> 64) + 1;
			unsigned __int128 next = ((unsigned __int128)hi << 64) | lo;
			if (__atomic_compare_exchange_n(&wide, &old, next, 1, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) break;
		}
	}
	return 0;
}

static void counter_test(const char *name, worker_fn fn, uint64_t per_thread) {
	atomic_store(&counter, 0);
	plain_counter = 0;
	wide = 0;
	atomic_store(&start_flag, 0);
	pthread_t t[256];
	double t0 = now();
	for (long i = 0; i < nthreads; i++) pthread_create(&t[i], 0, fn, 0);
	atomic_store_explicit(&start_flag, 1, memory_order_release);
	for (int i = 0; i < nthreads; i++) pthread_join(t[i], 0);
	double dt = now() - t0;
	uint64_t want = per_thread * nthreads;
	uint64_t got;
	if (fn == mutex_worker) got = plain_counter;
	else if (fn == cas128_worker) {
		uint64_t lo = (uint64_t)wide, hi = (uint64_t)(wide >> 64);
		got = lo == hi ? lo : (uint64_t)-1;
	} else got = atomic_load(&counter);
	report(name, got == want, "got %llu want %llu (%.0f ops/s)", (unsigned long long)got, (unsigned long long)want, want / dt);
}

// -- litmus tests ------------------------------------------------------------

static volatile uint64_t mp_data[64];
static _Atomic uint64_t mp_flag;
static _Atomic int litmus_stop;
static _Atomic uint64_t mp_bad, mp_seen;

static void *mp_writer(void *arg) {
	(void)arg;
	for (uint64_t gen = 1; !atomic_load_explicit(&litmus_stop, memory_order_relaxed); gen++) {
		for (int i = 0; i < 64; i++) mp_data[i] = gen;
		atomic_store_explicit(&mp_flag, gen, memory_order_release);
		// Wait for a reader to catch up now and then, so readers see fresh
		// generations instead of one stale one.
		if ((gen & 63) == 0) while (atomic_load(&mp_seen) + 32 < gen && !atomic_load(&litmus_stop)) {}
	}
	return 0;
}

static void *mp_reader(void *arg) {
	(void)arg;
	uint64_t bad = 0;
	while (!atomic_load_explicit(&litmus_stop, memory_order_relaxed)) {
		uint64_t gen = atomic_load_explicit(&mp_flag, memory_order_acquire);
		for (int i = 0; i < 64; i++)
			if (mp_data[i] < gen) bad++;
		uint64_t seen = atomic_load_explicit(&mp_seen, memory_order_relaxed);
		if (gen > seen) atomic_compare_exchange_weak(&mp_seen, &seen, gen);
	}
	atomic_fetch_add(&mp_bad, bad);
	return 0;
}

static void mp_test(void) {
	atomic_store(&litmus_stop, 0);
	pthread_t w, r[255];
	int readers = nthreads > 1 ? nthreads - 1 : 1;
	pthread_create(&w, 0, mp_writer, 0);
	for (int i = 0; i < readers; i++) pthread_create(&r[i], 0, mp_reader, 0);
	usleep((useconds_t)(seconds * 1e6));
	atomic_store(&litmus_stop, 1);
	pthread_join(w, 0);
	for (int i = 0; i < readers; i++) pthread_join(r[i], 0);
	report("mp", atomic_load(&mp_bad) == 0, "stale reads %llu over %llu generations",
	       (unsigned long long)atomic_load(&mp_bad), (unsigned long long)atomic_load(&mp_flag));
}

// Store buffering: x = 1; fence; r0 = y || y = 1; fence; r1 = x.
// With full fences r0 == r1 == 0 is forbidden.
static _Atomic int sb_x, sb_y;
static _Atomic int sb_round, sb_done[2];
static int sb_r[2];
#define SB_ROUNDS 20000

static void *sb_thread(void *arg) {
	long id = (long)arg;
	for (int round = 1; round <= SB_ROUNDS; round++) {
		while (atomic_load_explicit(&sb_round, memory_order_acquire) != round) {}
		if (id == 0) {
			atomic_store_explicit(&sb_x, 1, memory_order_relaxed);
			atomic_thread_fence(memory_order_seq_cst);
			sb_r[0] = atomic_load_explicit(&sb_y, memory_order_relaxed);
		} else {
			atomic_store_explicit(&sb_y, 1, memory_order_relaxed);
			atomic_thread_fence(memory_order_seq_cst);
			sb_r[1] = atomic_load_explicit(&sb_x, memory_order_relaxed);
		}
		atomic_store_explicit(&sb_done[id], round, memory_order_release);
	}
	return 0;
}

static void sb_test(void) {
	pthread_t t[2];
	for (long i = 0; i < 2; i++) pthread_create(&t[i], 0, sb_thread, (void *)i);
	int both_zero = 0, reordered = 0;
	for (int round = 1; round <= SB_ROUNDS; round++) {
		atomic_store(&sb_x, 0);
		atomic_store(&sb_y, 0);
		atomic_store_explicit(&sb_round, round, memory_order_release);
		while (atomic_load_explicit(&sb_done[0], memory_order_acquire) != round ||
		       atomic_load_explicit(&sb_done[1], memory_order_acquire) != round) {}
		if (sb_r[0] == 0 && sb_r[1] == 0) both_zero++;
		if (sb_r[0] != sb_r[1]) reordered++;
	}
	for (int i = 0; i < 2; i++) pthread_join(t[i], 0);
	report("sb", both_zero == 0, "forbidden r0=r1=0 %d of %d rounds (one-sided %d)", both_zero, SB_ROUNDS, reordered);
}

// -- TLB shootdown -------------------------------------------------------------

static volatile uint64_t *tlb_page;
static _Atomic uint64_t tlb_gen, tlb_dropped_gen;
static _Atomic uint64_t tlb_bad, tlb_checks;

static void *tlb_reader(void *arg) {
	(void)arg;
	uint64_t bad = 0, checks = 0;
	while (!atomic_load_explicit(&litmus_stop, memory_order_relaxed)) {
		// Seeing the drop (acquire) means it, and its TLBI, completed:
		// the page must read as freshly zeroed or as a newer generation.
		uint64_t dropped = atomic_load_explicit(&tlb_dropped_gen, memory_order_acquire);
		uint64_t v = tlb_page[0];
		if (v != 0 && v <= dropped) bad++;
		checks++;
	}
	atomic_fetch_add(&tlb_bad, bad);
	atomic_fetch_add(&tlb_checks, checks);
	return 0;
}

static void tlb_test(void) {
	long ps = sysconf(_SC_PAGESIZE);
	tlb_page = mmap(0, ps, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	atomic_store(&litmus_stop, 0);
	pthread_t r[255];
	int readers = nthreads > 1 ? nthreads - 1 : 1;
	for (int i = 0; i < readers; i++) pthread_create(&r[i], 0, tlb_reader, 0);
	double end = now() + seconds;
	uint64_t gen = 0;
	while (now() < end) {
		gen++;
		tlb_page[0] = gen;
		usleep(50);
		madvise((void *)tlb_page, ps, MADV_DONTNEED);
		atomic_store_explicit(&tlb_dropped_gen, gen, memory_order_release);
		// Make other processes reuse the freed page now and then.
		if ((gen & 15) == 0) {
			void *p = mmap(0, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
			memset(p, 0x5a, 1 << 20);
			munmap(p, 1 << 20);
		}
	}
	atomic_store(&litmus_stop, 1);
	for (int i = 0; i < readers; i++) pthread_join(r[i], 0);
	report("tlb", atomic_load(&tlb_bad) == 0, "stale reads %llu in %llu checks over %llu drops",
	       (unsigned long long)atomic_load(&tlb_bad), (unsigned long long)atomic_load(&tlb_checks), (unsigned long long)gen);
	munmap((void *)tlb_page, ps);
}

static _Thread_local sigjmp_buf *fault_jmp;
static void on_segv(int sig) {
	(void)sig;
	if (fault_jmp) siglongjmp(*fault_jmp, 1);
	_exit(99);
}

static volatile uint64_t *prot_page;
static _Atomic uint64_t prot_phase;
static _Atomic uint64_t prot_writes_after, prot_faults;

static void *prot_writer(void *arg) {
	(void)arg;
	sigjmp_buf jb;
	fault_jmp = &jb;
	uint64_t after = 0, faults = 0;
	while (!atomic_load(&litmus_stop)) {
		uint64_t phase = atomic_load_explicit(&prot_phase, memory_order_acquire);
		if (sigsetjmp(jb, 1) == 0) {
			prot_page[1] = phase;
			atomic_thread_fence(memory_order_seq_cst);
			// Phase odd and unchanged across the store: the page was
			// read-only for all of it, so the store must have faulted.
			if ((phase & 1) && atomic_load(&prot_phase) == phase) after++;
		} else {
			faults++;
		}
	}
	fault_jmp = 0;
	atomic_fetch_add(&prot_writes_after, after);
	atomic_fetch_add(&prot_faults, faults);
	return 0;
}

static void mprotect_test(void) {
	long ps = sysconf(_SC_PAGESIZE);
	signal(SIGSEGV, on_segv);
	prot_page = mmap(0, ps, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	atomic_store(&litmus_stop, 0);
	atomic_store(&prot_phase, 0);
	pthread_t r[255];
	int writers = nthreads > 1 ? nthreads - 1 : 1;
	for (int i = 0; i < writers; i++) pthread_create(&r[i], 0, prot_writer, 0);
	double end = now() + seconds;
	uint64_t phase = 0;
	while (now() < end) {
		mprotect((void *)prot_page, ps, PROT_READ);
		atomic_store_explicit(&prot_phase, ++phase, memory_order_release);
		usleep(200);
		atomic_store_explicit(&prot_phase, ++phase, memory_order_release);
		mprotect((void *)prot_page, ps, PROT_READ | PROT_WRITE);
		usleep(200);
	}
	atomic_store(&litmus_stop, 1);
	for (int i = 0; i < writers; i++) pthread_join(r[i], 0);
	signal(SIGSEGV, SIG_DFL);
	report("mprotect", atomic_load(&prot_writes_after) == 0, "writes to a read-only page %llu, faults %llu over %llu flips",
	       (unsigned long long)atomic_load(&prot_writes_after), (unsigned long long)atomic_load(&prot_faults), (unsigned long long)phase / 2);
	munmap((void *)prot_page, ps);
}

// -- cross-modifying code --------------------------------------------------------

static uint32_t *code;
static _Atomic uint64_t code_gen;
static _Atomic uint64_t code_bad, code_calls;

// movz w0, #imm16 ; ret
static void write_function(uint32_t *at, uint16_t value) {
	at[0] = 0x52800000u | ((uint32_t)value << 5);
	at[1] = 0xd65f03c0u;
}

static void *code_caller(void *arg) {
	(void)arg;
	uint64_t bad = 0, calls = 0;
	while (!atomic_load_explicit(&litmus_stop, memory_order_relaxed)) {
		uint64_t gen = atomic_load_explicit(&code_gen, memory_order_acquire);
		// Real hardware needs an ISB after seeing new code (the writer's
		// IC IVAU + DSB made it visible).
		__asm__ volatile("isb" ::: "memory");
		uint32_t (*fn)(void) = (uint32_t (*)(void))(void *)(code + (gen & 1) * 16);
		uint32_t got = fn();
		// Older code than the generation seen is the failure; a newer
		// rewrite of the same slot can race in.
		uint16_t ahead = (uint16_t)(got - (uint16_t)gen);
		if ((ahead & 1) != 0 || ahead >= 0x8000) bad++;
		calls++;
	}
	atomic_fetch_add(&code_bad, bad);
	atomic_fetch_add(&code_calls, calls);
	return 0;
}

static void xcode_test(void) {
	code = mmap(0, 4096, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (code == MAP_FAILED) {
		report("xcode", 0, "no RWX mapping");
		return;
	}
	write_function(code, 0);
	write_function(code + 16, 1);
	__builtin___clear_cache((char *)code, (char *)code + 128);
	atomic_store(&code_gen, 1);
	atomic_store(&litmus_stop, 0);
	pthread_t r[255];
	int callers = nthreads > 1 ? nthreads - 1 : 1;
	for (int i = 0; i < callers; i++) pthread_create(&r[i], 0, code_caller, 0);
	double end = now() + seconds;
	uint64_t gen = 1;
	while (now() < end) {
		// Rewrite the function callers are not about to use: slot gen+1.
		uint64_t next = gen + 1;
		write_function(code + (next & 1) * 16, (uint16_t)next);
		__builtin___clear_cache((char *)(code + (next & 1) * 16), (char *)(code + (next & 1) * 16 + 2));
		atomic_store_explicit(&code_gen, next, memory_order_release);
		gen = next;
		usleep(20);
	}
	atomic_store(&litmus_stop, 1);
	for (int i = 0; i < callers; i++) pthread_join(r[i], 0);
	report("xcode", atomic_load(&code_bad) == 0, "wrong results %llu in %llu calls over %llu rewrites",
	       (unsigned long long)atomic_load(&code_bad), (unsigned long long)atomic_load(&code_calls), (unsigned long long)gen);
	munmap(code, 4096);
}

// -- fork under load ---------------------------------------------------------------

static volatile uint64_t cow_buf[1 << 16];
static void *cow_writer(void *arg) {
	long id = (long)arg;
	uint64_t i = 0;
	while (!atomic_load_explicit(&litmus_stop, memory_order_relaxed)) {
		cow_buf[(i * 64 + id) & ((1 << 16) - 1)] = i;
		i++;
	}
	return 0;
}

static void fork_test(void) {
	atomic_store(&litmus_stop, 0);
	pthread_t r[255];
	int writers = nthreads > 1 ? nthreads - 1 : 1;
	for (long i = 0; i < writers; i++) pthread_create(&r[i], 0, cow_writer, (void *)i);
	double end = now() + seconds;
	int forks = 0, bad = 0;
	while (now() < end) {
		cow_buf[0] = 0x1234;
		pid_t pid = fork();
		if (pid == 0) {
			// The child's copy must not change under it.
			uint64_t snapshot[512];
			for (int i = 0; i < 512; i++) snapshot[i] = cow_buf[i * 128];
			usleep(100);
			for (int i = 0; i < 512; i++)
				if (cow_buf[i * 128] != snapshot[i]) _exit(1);
			_exit(0);
		}
		int status = 0;
		waitpid(pid, &status, 0);
		if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) bad++;
		forks++;
	}
	atomic_store(&litmus_stop, 1);
	for (int i = 0; i < writers; i++) pthread_join(r[i], 0);
	report("fork", bad == 0 && forks > 0, "children that saw their memory change %d of %d", bad, forks);
}

int main(int argc, char **argv) {
	if (argc > 1) nthreads = atoi(argv[1]);
	if (argc > 2) seconds = atof(argv[2]);
	if (nthreads < 2) nthreads = 2;
	if (nthreads > 256) nthreads = 256;
	printf("smp-torture: %d threads, %.1f s per test, %ld cpus online\n", nthreads, seconds, sysconf(_SC_NPROCESSORS_ONLN));
	counter_test("atomic-add", atomic_add_worker, ITERS);
	counter_test("cas-loop", cas_worker, ITERS);
	counter_test("cas128", cas128_worker, ITERS / 4);
	counter_test("mutex", mutex_worker, ITERS / 4);
	mp_test();
	sb_test();
	tlb_test();
	mprotect_test();
	xcode_test();
	fork_test();
	if (failures == 0) printf("SMP_TORTURE_OK\n");
	else printf("SMP_TORTURE_FAILED %d\n", failures);
	return failures != 0;
}
