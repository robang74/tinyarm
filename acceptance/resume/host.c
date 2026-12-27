/* The host of acceptance/resume.sh: runs one machine with the library, as an app does,
 * saves it while it works and resumes it.
 *
 *   host [-resume FILE] [-save FILE -after MS [-copy DISK=COPY] [-stop]]
 *        [-plan TEXT] [-config FILE] [-limit S] [-arg X]...
 *
 * The guest is guest.zig or the Linux one; what the two and this say to each other is in
 * guest.zig. A machine that is saved goes on afterwards, unless -stop. Every line of the
 * guest is printed with the time; what the host has to say starts with HOST:
 *
 *   HOST saved: MS ms, id HEX, tick MS the file is there, after that tick
 *   HOST WRONG ...                     not all of the RAM is in it, or the guest is silent
 *   HOST clock: guest S s, outside S s between the first tick after the "after" and the last
 *   HOST ended: status N */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/clonefile.h>
#endif
#include "tinyarm.h"

static const char *resume_from, *save_to, *copy_from, *copy_to, *plan = "";
static int after_ms, stop_after;
static double limit = 120, started;
static atomic_int ready, ended, saving;
static _Atomic double heard;
static double first_host, last_host, first_guest, last_guest;
static int told, ticks;
static atomic_int newest_tick;
static pthread_mutex_t printing = PTHREAD_MUTEX_INITIALIZER;

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

__attribute__((format(printf, 1, 2))) static void say(const char *format, ...) {
  va_list arguments;
  va_start(arguments, format);
  pthread_mutex_lock(&printing);
  printf("[%7.3f] ", now() - started);
  vprintf(format, arguments);
  putchar('\n');
  fflush(stdout);
  pthread_mutex_unlock(&printing);
  va_end(arguments);
}

static void tell(const char *line) {
  tinyarm_console_input(0, (const uint8_t *)line, strlen(line));
}

/* The machine is to compare itself with what it was before it was saved. */
static void tell_after(void) {
  told = 1;
  tell("after\n");
}

static void on_line(const char *line) {
  double at = now();
  atomic_store(&heard, at);
  int ms;
  if (sscanf(line, "tick %d", &ms) == 1) {
    atomic_store(&newest_tick, ms);
    if (told) {
      if (!ticks++) first_host = at, first_guest = ms / 1e3;
      last_host = at, last_guest = ms / 1e3;
    }
    if (resume_from && !atomic_load(&ready)) {
      say("%s", line);
      atomic_store(&ready, 1);
      if (!save_to) tell_after();
      return;
    }
    if (ms % 1000 >= 250) return; /* one a second is enough to read */
  }
  say("%s", line);
  if (!strcmp(line, "hello")) {
    char text[200];
    snprintf(text, sizeof text, "plan %s\n", plan);
    tell(text);
  }
  if (!strncmp(line, "READY", 5)) {
    atomic_store(&ready, 1);
    if (!save_to) tell_after();
  }
}

static void on_output(void *context, int channel, const uint8_t *data, size_t length) {
  static char line[4096];
  static size_t used;
  (void)context;
  if (channel != 0) return;
  for (size_t i = 0; i < length; i++) {
    if (data[i] == '\n' || used == sizeof line - 1) {
      while (used && line[used - 1] == '\r') used--;
      line[used] = 0;
      used = 0;
      on_line(line);
    } else {
      line[used++] = (char)data[i];
    }
  }
}

/* The disk as it is now, while the machine is paused. */
static int copy_file(const char *from, const char *to) {
  unlink(to);
#ifdef __APPLE__
  if (clonefile(from, to, 0) == 0) return 0;
#endif
  static char bytes[1 << 20];
  int in = open(from, O_RDONLY), out = open(to, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  ssize_t count = -1;
  while (in >= 0 && out >= 0 && (count = read(in, bytes, sizeof bytes)) > 0) {
    if (write(out, bytes, count) != count) {
      count = -1;
      break;
    }
  }
  if (in >= 0) close(in);
  if (out >= 0 && close(out) != 0) count = -1;
  return count == 0 ? 0 : -1;
}

/* Every page of the machine's RAM is in the file. A save of a resumed machine writes only
 * the pages that changed, so one that it overlooks is an old page here. */
static void compare_ram(const char *path) {
  static uint8_t page[1 << 16];
  const tinyarm_machine *machine = tinyarm_machine_info();
  const uint8_t *ram = (const uint8_t *)(uintptr_t)machine->ram_host;
  uint64_t header[7];
  int file = open(path, O_RDONLY);
  if (file < 0 || pread(file, header, sizeof header, 0) != sizeof header) {
    say("HOST WRONG the session cannot be read: %s", strerror(errno));
    return;
  }
  uint64_t ram_size = header[3], ram_offset = header[4], others = 0, first = 0;
  if (memcmp(header, "TASNAP01", 8) != 0 || ram_size != machine->ram_size) {
    say("HOST WRONG the session's header is not that of this machine");
  } else {
    for (uint64_t at = 0; at < ram_size; at += sizeof page) {
      if (pread(file, page, sizeof page, ram_offset + at) != (ssize_t)sizeof page) memset(page, 0x5a, sizeof page);
      if (!memcmp(page, ram + at, sizeof page)) continue;
      for (uint64_t i = 0; i < sizeof page; i += 4096) {
        if (!memcmp(page + i, ram + at + i, 4096)) continue;
        if (!others++) first = machine->ram_addr + at + i;
      }
    }
    if (others) say("HOST WRONG %llu pages of RAM are not in the session as they were, the first at %llx", (unsigned long long)others, (unsigned long long)first);
  }
  close(file);
}

static double asked;

static void on_saved(void *context, int status) {
  (void)context;
  double took = now() - asked;
  if (status != 0) {
    say("HOST WRONG the machine could not be saved");
  } else {
    uint8_t id[16] = {0};
    int file = open(save_to, O_RDONLY);
    if (file >= 0) {
      if (pread(file, id, sizeof id, 0) != sizeof id) memset(id, 0, sizeof id);
      close(file);
    }
    compare_ram(save_to);
    if (copy_to && copy_file(copy_from, copy_to) != 0) say("HOST WRONG the disk could not be copied: %s", strerror(errno));
    char text[17];
    for (int i = 0; i < 8; i++) snprintf(text + 2 * i, 3, "%02x", id[15 - i]);
    say("HOST saved: %.0f ms, id %s, tick %d", took * 1e3, text, atomic_load(&newest_tick));
  }
  atomic_store(&saving, 0);
  if (!stop_after) tell_after();
}

static void *run_save(void *context) {
  (void)context;
  while (!atomic_load(&ready)) {
    if (atomic_load(&ended)) return 0;
    usleep(1000);
  }
  double until = now() + after_ms / 1e3;
  while (now() < until) usleep(200);
  asked = now();
  atomic_store(&saving, 1);
  if (tinyarm_snapshot_request(save_to, stop_after, on_saved, 0) != 0) say("HOST WRONG the save was not accepted");
  return 0;
}

/* The guest says something four times a second. */
static void *watch(void *context) {
  (void)context;
  double stopped = 0;
  while (!atomic_load(&ended)) {
    usleep(50000);
    double at = now();
    if (stopped) {
      if (at - stopped > 10) {
        say("HOST ended: the engine does not stop either");
        _exit(99);
      }
    } else if (!atomic_load(&saving) && at - atomic_load(&heard) > 20) {
      say("HOST WRONG the guest has said nothing for 20 s");
      stopped = at;
    } else if (at - started > limit) {
      say("HOST WRONG the guest has not come to an end in %.0f s", limit);
      stopped = at;
    } else {
      continue;
    }
    tinyarm_request_stop();
  }
  return 0;
}

int main(int argc, char **argv) {
  const char *arguments[64] = {"tinyarm", "-no-stdin", "-config", "config"};
  int count = 4;
  for (int i = 1; i < argc; i++) {
    const char *name = argv[i], *value = i + 1 < argc ? argv[i + 1] : "";
    if (!strcmp(name, "-stop")) {
      stop_after = 1;
      continue;
    }
    i++;
    if (!strcmp(name, "-resume")) arguments[count++] = "-snapshot", arguments[count++] = resume_from = value;
    else if (!strcmp(name, "-save")) save_to = value;
    else if (!strcmp(name, "-after")) after_ms = atoi(value);
    else if (!strcmp(name, "-plan")) plan = value;
    else if (!strcmp(name, "-config")) arguments[3] = value;
    else if (!strcmp(name, "-limit")) limit = atof(value);
    else if (!strcmp(name, "-arg") && count < 60) arguments[count++] = value;
    else if (!strcmp(name, "-copy") && strchr(value, '=')) {
      char *text = strdup(value), *middle = strchr(text, '=');
      *middle = 0;
      copy_from = text, copy_to = middle + 1;
    } else {
      fprintf(stderr, "host: %s?\n", name);
      return 2;
    }
  }
  started = now();
  atomic_store(&heard, started);
  tinyarm_set_console_output(on_output, 0);
  pthread_t watcher, saver;
  pthread_create(&watcher, 0, watch, 0);
  if (save_to) pthread_create(&saver, 0, run_save, 0);
  int status = tinyarm_main(count, arguments, 0);
  atomic_store(&ended, 1);
  if (save_to) pthread_join(saver, 0);
  pthread_join(watcher, 0);
  if (ticks > 1) say("HOST clock: guest %.2f s, outside %.2f s", last_guest - first_guest, last_host - first_host);
  say("HOST ended: status %d", status);
  return status;
}
