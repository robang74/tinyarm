// timer-latency: how late nanosleep wakes up in the guest, per requested
// duration, with one sleeping thread and with one per CPU.
//
//   [TIMER_CPU=n] timer-latency [iterations]
//
// Prints "TIMER sleep=<us> threads=<n> median=<us> p90=<us> p99=<us> max=<us>"
// with the oversleep (actual minus requested) in microseconds. Without
// high-resolution timers a sleep rounds up to the next tick (10 ms at
// HZ=100). Build: guest-probes/build-smp-torture.sh.
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static int iterations = 200;

static int64_t now_ns(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static int cmp(const void *a, const void *b) {
	int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
	return x < y ? -1 : x > y;
}

struct job {
	int64_t sleep_ns;
	int64_t *late;
};

static void *sleeper(void *arg) {
	struct job *job = arg;
	struct timespec req = {job->sleep_ns / 1000000000, job->sleep_ns % 1000000000};
	for (int i = 0; i < iterations; i++) {
		int64_t t0 = now_ns();
		nanosleep(&req, 0);
		job->late[i] = now_ns() - t0 - job->sleep_ns;
	}
	return 0;
}

static void measure(int64_t sleep_ns, int threads) {
	pthread_t t[256];
	struct job jobs[256];
	int64_t *all = calloc((size_t)iterations * threads, sizeof(int64_t));
	for (int i = 0; i < threads; i++) {
		jobs[i] = (struct job){sleep_ns, all + (size_t)i * iterations};
		pthread_create(&t[i], 0, sleeper, &jobs[i]);
	}
	for (int i = 0; i < threads; i++) pthread_join(t[i], 0);
	size_t n = (size_t)iterations * threads;
	qsort(all, n, sizeof(int64_t), cmp);
	printf("TIMER sleep=%lld threads=%d median=%.1f p90=%.1f p99=%.1f max=%.1f\n",
	       (long long)(sleep_ns / 1000), threads, all[n / 2] / 1e3, all[n * 9 / 10] / 1e3,
	       all[n * 99 / 100] / 1e3, all[n - 1] / 1e3);
	fflush(stdout);
	free(all);
}

int main(int argc, char **argv) {
	if (argc > 1) iterations = atoi(argv[1]);
	// TIMER_CPU=n: run (and sleep) on CPU n only.
	const char *pin = getenv("TIMER_CPU");
	if (pin) {
		cpu_set_t set;
		CPU_ZERO(&set);
		CPU_SET(atoi(pin), &set);
		if (sched_setaffinity(0, sizeof set, &set) != 0) perror("sched_setaffinity");
	}
	struct timespec res;
	clock_getres(CLOCK_MONOTONIC, &res);
	int cpus = (int)sysconf(_SC_NPROCESSORS_ONLN);
	printf("TIMER_RES ns=%ld cpus=%d\n", res.tv_nsec, cpus);
	const int64_t sleeps[] = {50000, 100000, 1000000, 10000000};
	for (unsigned i = 0; i < sizeof sleeps / sizeof sleeps[0]; i++) {
		measure(sleeps[i], 1);
		if (cpus > 1) measure(sleeps[i], cpus);
	}
	return 0;
}
