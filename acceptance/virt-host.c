/* A program that serves a virtio device of the machine it runs (include/tinyarm.h), for
 * virt-guest/host.zig, which says what is asked of it. virt-bare-metal.sh builds and runs
 * it with the library; virt-host.mjs is the same for the web build.
 *
 *   virt-host -config FILE [tinyarm option]...
 *
 * Prints what the guest prints, and how long interrupts take to get to it. */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "tinyarm.h"

#define PINGS 400

static const char *measures[] = {
    "a core that sleeps",         "a loop",           "calls",
    "new code",                   "a core that masks interrupts", "core 1 asleep",
    "core 1 asleep, core 0 at work", "core 1 at work", "both in a loop",
};
static atomic_int ended;

static uint64_t now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000000000ull + t.tv_nsec;
}

static uint32_t load(const uint32_t *word) { return __atomic_load_n(word, __ATOMIC_SEQ_CST); }
static void store(uint32_t *word, uint32_t value) { __atomic_store_n(word, value, __ATOMIC_SEQ_CST); }

static uint8_t *ram(uint64_t addr) {
  const tinyarm_machine *machine = tinyarm_machine_info();
  return (uint8_t *)(uintptr_t)machine->ram_host + (addr - machine->ram_addr);
}

static int compare(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x > y) - (x < y);
}

/* What the guest shares besides the queues: Control in host.zig. */
enum { ASKED, DONE, TAKEN };

/* Interrupts the guest again and again, and waits for its handler each time. */
static void measure(tinyarm_host_device *device, uint32_t number) {
  static double times[PINGS];
  uint32_t *control = (uint32_t *)ram(0x4a000000);
  int count = 0;
  for (; count < PINGS; count++) {
    struct timespec pause = {0, 100000 + count % 7 * 250000};
    nanosleep(&pause, 0);
    uint32_t taken = load(&control[TAKEN]);
    uint64_t began = now();
    tinyarm_host_device_interrupt(0, 1);
    while (load(&control[TAKEN]) == taken) {
      if (now() - began > 5000000000ull) {
        printf("interrupt lost: %s\n", measures[number - 1]);
        fflush(stdout);
        exit(1);
      }
    }
    times[count] = (now() - began) / 1e3;
    while (load(&device->interrupt)) {}
  }
  qsort(times, count, sizeof times[0], compare);
  printf("host's interrupt to handler, %s: middle %.0f us, 99%% %.0f us, slowest %.0f us\n", measures[number - 1],
         times[count / 2], times[count * 99 / 100], times[count - 1]);
  fflush(stdout);
  store(&control[DONE], number);
  tinyarm_host_device_interrupt(0, 1);
}

typedef struct { uint64_t addr; uint32_t len; uint16_t flags, next; } descriptor;

static uint16_t seen[2];
/* The answer that the second queue's request waits for. */
static uint8_t *late;
static uint32_t late_len;

/* Answers what is in queue `index`; the second one's request is left open. */
static int serve(tinyarm_host_device *device, uint32_t index) {
  tinyarm_host_queue *queue = &device->queues[index];
  int served = 0;
  while (load(&queue->ready)) {
    uint16_t *available = (uint16_t *)ram(queue->avail), *used = (uint16_t *)ram(queue->used);
    if (__atomic_load_n(&available[1], __ATOMIC_SEQ_CST) == seen[index]) break;
    uint16_t head = available[2 + seen[index]++ % queue->size];
    descriptor *out = (descriptor *)ram(queue->desc) + head, *in = (descriptor *)ram(queue->desc) + out->next;
    if (index == 1) {
      late = ram(in->addr);
      late_len = in->len;
      memset(late, 0xee, late_len);
      continue;
    }
    for (uint32_t i = 0; i < out->len; i++) ram(in->addr)[i] = ~ram(out->addr)[i];
    uint32_t *element = (uint32_t *)(used + 2) + 2 * (used[1] % queue->size);
    element[0] = head;
    element[1] = in->len;
    __atomic_store_n(&used[1], used[1] + 1, __ATOMIC_SEQ_CST);
    served = 1;
  }
  return served;
}

static void *serve_device(void *context) {
  (void)context;
  const tinyarm_machine *machine = tinyarm_machine_info();
  while (load(&machine->state) != TINYARM_MACHINE_RUNNING) {
    if (atomic_load(&ended)) return 0;
    struct timespec pause = {0, 1000000};
    nanosleep(&pause, 0);
  }
  tinyarm_host_device *device = (tinyarm_host_device *)(uintptr_t)machine->host_devices;
  uint32_t kick = 0;
  while (load(&machine->state) == TINYARM_MACHINE_RUNNING) {
    uint32_t resets = load(&device->resets);
    if (resets != device->reset_seen) {
      /* Slowly, with an answer on its way. */
      for (uint64_t began = now(); late && now() - began < 10000000;) memset(late, 0xee, late_len);
      late = 0;
      memset(seen, 0, sizeof seen);
      tinyarm_host_device_reset_done(0, resets);
      continue;
    }
    int served = 0;
    for (uint32_t index = 0; index < device->queue_count; index++) served |= serve(device, index);
    if (served) tinyarm_host_device_interrupt(0, 1);
    uint32_t *config = (uint32_t *)device->config, question = load(&config[2]);
    if (question) {
      store(&config[0], question * 3);
      store(&device->config_generation, device->config_generation + 1);
      store(&config[2], 0);
      tinyarm_host_device_interrupt(0, 2);
    }
    uint32_t *control = (uint32_t *)ram(0x4a000000), asked = load(&control[ASKED]);
    if (asked != load(&control[DONE])) measure(device, asked);
    kick = tinyarm_host_device_wait(0, kick, UINT64_MAX);
  }
  return 0;
}

static void on_output(void *context, int channel, const uint8_t *data, size_t length) {
  (void)context;
  if (channel == 0) fwrite(data, 1, length, stdout);
  fflush(stdout);
}

int main(int argc, char **argv) {
  const char *arguments[32] = {"tinyarm", "-no-stdin"};
  int count = 2;
  for (int i = 1; i < argc && count < 32; i++) arguments[count++] = argv[i];
  tinyarm_set_console_output(on_output, 0);
  pthread_t server;
  pthread_create(&server, 0, serve_device, 0);
  int status = tinyarm_main(count, arguments, 0);
  atomic_store(&ended, 1);
  pthread_join(server, 0);
  if (tinyarm_host_device_interrupt(0, 1) != -1) printf("a machine that is gone takes interrupts\n");
  printf("status=%d\n", status);
  return status;
}
