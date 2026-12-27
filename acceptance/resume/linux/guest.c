/* The Linux guest of acceptance/resume.sh: init (init.sh) ends as this program. All the
 * time it does what a resume can get wrong for a kernel and its programs. A thread for each
 * core does what guest.zig does without an OS: it changes code and calls it, moves pages of
 * a file in its memory, counts with atomics, keeps values in every register, sleeps for a
 * short time, rewrites its memory. Beside them other threads start commands, write to a
 * database on the disk (SQLite, WAL) and to files of the shared folder. Whatever is not as
 * it was left is reported in a line that starts with WRONG.
 *
 * What it says to the host, and the host to it, is in guest.zig, with one line more:
 *
 *   FACT open-for-writing goes on|ESTALE|...   a file of the shared folder that was open
 *                                              for writing when the machine was saved */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/random.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "sqlite3.h"

enum { MAX_CORES = 4, PAGE = 4096, PAGES = 256, COLD = 16 << 20, ROWS = 2000, RUN_MS = 5000 };

/* work.S */
uint64_t changeAndCall(void *page, uint64_t rounds, uint64_t first, uint64_t calls);
uint64_t callAndCount(void *function, uint64_t value, uint64_t calls);
void countAtomically(void *counters, uint64_t times);
uint64_t holdRegisters(uint64_t number, uint64_t how_long);
void fillPage(void *page, uint64_t first, uint64_t step);
uint64_t wrongWords(void *page, uint64_t first, uint64_t step);

static int console, core_count;
static atomic_int stop;
static char plan[MAX_CORES + 1] = "++++";

/* -- What went wrong ------------------------------------------------------- */

static struct complaint {
  const char *format;
  char text[300];
} complaints[64];
static int complained, printed;
static pthread_mutex_t complaining = PTHREAD_MUTEX_INITIALIZER;

/* From any thread; the main one prints it, the first of each kind. */
__attribute__((format(printf, 1, 2))) static void wrong(const char *format, ...) {
  va_list arguments;
  va_start(arguments, format);
  pthread_mutex_lock(&complaining);
  int i = 0;
  while (i < complained && complaints[i].format != format) i++;
  if (i == complained && i < 64) {
    vsnprintf(complaints[i].text, sizeof complaints[i].text, format, arguments);
    complaints[i].format = format;
    complained++;
  }
  pthread_mutex_unlock(&complaining);
  va_end(arguments);
}

__attribute__((format(printf, 1, 2))) static void say(const char *format, ...) {
  char line[400];
  va_list arguments;
  va_start(arguments, format);
  int length = vsnprintf(line, sizeof line - 1, format, arguments);
  va_end(arguments);
  if (length > (int)sizeof line - 2) length = sizeof line - 2;
  line[length++] = '\n';
  for (int done = 0, count; done < length; done += count) {
    count = write(console, line + done, length - done);
    if (count <= 0) return;
  }
}

static void say_wrongs(void) {
  pthread_mutex_lock(&complaining);
  while (printed < complained) say("WRONG %s", complaints[printed++].text);
  pthread_mutex_unlock(&complaining);
}

static void power_off(void) {
  say_wrongs();
  tcdrain(console);
  reboot(RB_POWER_OFF);
}

/* -- Time ------------------------------------------------------------------ */

static uint64_t counter(void) {
  uint64_t value;
  __asm__ volatile("isb\nmrs %0, cntvct_el0\nisb" : "=r"(value));
  return value;
}

static uint64_t nanoseconds(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000000000ull + t.tv_nsec;
}

static uint64_t milliseconds(void) {
  return nanoseconds() / 1000000;
}

/* -- The cores ------------------------------------------------------------- */

static struct worker {
  _Alignas(128) _Atomic uint64_t rounds;
  _Atomic uint64_t seen;
  uint64_t adds, moves, code, random;
  uint32_t versions[PAGES];
} workers[MAX_CORES];
static _Alignas(128) uint64_t counters[4][8];
static _Alignas(128) _Atomic uint64_t generation = 1;
static _Alignas(128) _Atomic uint64_t newest_counter, newest_time;
static uint32_t *common_code;
static char *common_window;
static int common_frames;

static void pin(int core) {
  cpu_set_t cores;
  CPU_ZERO(&cores);
  CPU_SET(core, &cores);
  sched_setaffinity(0, sizeof cores, &cores); /* fails while the core is off: any other does */
}

static void *memory(size_t size, int protection) {
  void *at = mmap(0, size, protection, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (at == MAP_FAILED) wrong("no memory: %s", strerror(errno));
  return at;
}

/* A file of three pages in memory, each full of its number + 1. */
static int three_frames(void) {
  char page[PAGE];
  int file = memfd_create("frames", 0);
  for (int i = 0; i < 3; i++) {
    memset(page, i + 1, sizeof page);
    if (write(file, page, sizeof page) != sizeof page) wrong("no page for the windows: %s", strerror(errno));
  }
  return file;
}

static void *map_frame(void *at, int file, uint64_t frame) {
  void *there = mmap(at, PAGE, PROT_READ, MAP_SHARED | (at ? MAP_FIXED : 0), file, frame * PAGE);
  if (there == MAP_FAILED) wrong("a page cannot be mapped: %s", strerror(errno));
  return there;
}

static int window_is(const volatile char *window, uint64_t frame) {
  for (int i = 0; i < PAGE; i += 512) {
    if (window[i] != (char)(frame + 1)) return 0;
  }
  return 1;
}

/* The first thread changes the code and the mapping that all use, once all have seen the
 * last change. Nobody uses them from then until the new generation is there. */
static void lead(void) {
  uint64_t last = generation, next = last + 1;
  for (int i = 0; i < core_count; i++) {
    if (atomic_load(&workers[i].seen) != last) return;
  }
  common_code[0] = 0xd2800000u | (next & 0xffff) << 5; /* mov x0, #next */
  __asm__ volatile("dc cvau, %0\ndsb ish\nic ivau, %0\ndsb ish\nisb" ::"r"(common_code) : "memory");
  map_frame(common_window, common_frames, next % 3);
  atomic_store(&generation, next);
}

static void follow(int core) {
  uint64_t newest = atomic_load(&generation);
  if (newest == workers[core].seen) return;
  __asm__ volatile("isb");
  uint64_t old = callAndCount(common_code, newest & 0xffff, 100);
  if (old) wrong("%llu of 100 calls ran old code after another core changed it (core %d)", (unsigned long long)old, core);
  if (!window_is(common_window, newest % 3)) wrong("an old mapping was used after another core's mmap (core %d)", core);
  atomic_store(&workers[core].seen, newest);
}

static void newer(_Atomic uint64_t *newest, uint64_t at) {
  uint64_t last = atomic_load(newest);
  while (last < at && !atomic_compare_exchange_weak(newest, &last, at)) {}
}

static void check_clocks(int core) {
  uint64_t last = atomic_load(&newest_counter), at = counter();
  if (at < last) wrong("the counter stepped back by %llu (core %d)", (unsigned long long)(last - at), core);
  newer(&newest_counter, at);
  last = atomic_load(&newest_time), at = nanoseconds();
  if (at < last) wrong("CLOCK_MONOTONIC stepped back by %llu ns (core %d)", (unsigned long long)(last - at), core);
  newer(&newest_time, at);
}

static uint64_t next_random(struct worker *self) {
  self->random = self->random * 0x5851f42d4c957f2d + 0x14057b7ef767814f;
  return self->random >> 33;
}

static void page_contents(int core, int index, uint32_t version, uint64_t *first, uint64_t *step) {
  *step = version % 4 ? (uint64_t)version << 32 | 0x10001 : 0; /* a page of zeros is a hole in the file */
  *first = *step * (core * PAGES + index + 1);
}

static void check_page(int core, char *pages, int index) {
  uint64_t first, step;
  page_contents(core, index, workers[core].versions[index], &first, &step);
  uint64_t words = wrongWords(pages + index * PAGE, first, step);
  if (words) wrong("%llu words of a page of memory are not what was written (core %d)", (unsigned long long)words, core);
}

static void *work(void *argument) {
  int core = (int)(intptr_t)argument;
  struct worker *self = &workers[core];
  uint32_t *code = memory(16 * PAGE, PROT_READ | PROT_WRITE | PROT_EXEC);
  char *pages = memory(PAGES * PAGE, PROT_READ | PROT_WRITE);
  for (int i = 0; i < 16; i++) code[i * PAGE / 4 + 1] = 0xd65f03c0; /* ret */
  int frames = three_frames();
  char *window = map_frame(0, frames, 0);
  self->random = core + 1;
  while (!atomic_load(&stop)) {
    pin(core);
    int changes = (self->rounds / 4 + core) % 2 == 0; /* as in guest.zig */
    if (changes) {
      self->code++;
      uint64_t old = changeAndCall(code + self->code % 16 * PAGE / 4, 5, self->code * 5 + core * 1000, 300);
      if (old) wrong("%llu calls ran old code after this thread's own IC IVAU (core %d)", (unsigned long long)old, core);
    }
    countAtomically(counters, 50);
    self->adds += 50;
    uint64_t lost = holdRegisters(self->rounds * MAX_CORES + core + 1, 3000);
    if (lost) wrong("%llu registers lost their values (core %d)", (unsigned long long)lost, core);
    check_clocks(core);
    if (!window_is(window, self->moves % 3)) wrong("a mapping is not what it was (core %d)", core);
    if (changes) {
      self->moves++;
      map_frame(window, frames, self->moves % 3);
      if (!window_is(window, self->moves % 3)) wrong("an old mapping was used after this thread's own mmap (core %d)", core);
    }
    if (core == 0) lead();
    follow(core);
    int index = next_random(self) % PAGES;
    check_page(core, pages, index);
    uint64_t first, step;
    page_contents(core, index, ++self->versions[index], &first, &step);
    fillPage(pages + index * PAGE, first, step);
    if (self->rounds % 4 == 0) {
      uint64_t from = nanoseconds();
      nanosleep(&(struct timespec){.tv_nsec = 500000}, 0);
      uint64_t slept = nanoseconds() - from;
      if (slept < 500000 || slept > 5000000000) wrong("a sleep of 0.5 ms took %llu ns (core %d)", (unsigned long long)slept, core);
    }
    atomic_fetch_add(&self->rounds, 1);
  }
  for (int i = 0; i < PAGES; i++) check_page(core, pages, i);
  return 0;
}

/* -- Commands -------------------------------------------------------------- */

static _Atomic uint64_t commands, transactions, lines;

/* Runs it with sh; what it says is in `said`. Returns its status. */
static int run(const char *command, char *said, size_t size) {
  int ends[2];
  if (pipe2(ends, O_CLOEXEC) != 0) return -1;
  pid_t child = fork();
  if (child == 0) {
    dup2(ends[1], 1);
    dup2(ends[1], 2);
    execl("/bin/sh", "sh", "-c", command, (char *)0);
    _exit(127);
  }
  close(ends[1]);
  size_t used = 0;
  char rest[256];
  while (1) {
    int kept = used < size - 1;
    ssize_t count = read(ends[0], kept ? said + used : rest, kept ? size - 1 - used : sizeof rest);
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) break;
    if (kept) used += count;
  }
  said[used] = 0;
  close(ends[0]);
  int status = -1;
  if (child < 0 || waitpid(child, &status, 0) != child) return -1;
  while (used && said[used - 1] == '\n') said[--used] = 0;
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1000 + WTERMSIG(status);
}

static void write_to(const char *path, const char *text) {
  int file = open(path, O_WRONLY | O_CLOEXEC);
  if (file < 0 || write(file, text, strlen(text)) < 0) wrong("%s does not take %s: %s", path, text, strerror(errno));
  if (file >= 0) close(file);
}

static void *run_commands(void *unused) {
  char first[200] = "", said[200];
  while (!atomic_load(&stop)) {
    int status = run("head -c 200000 /bin/busybox | md5sum", said, sizeof said);
    if (!first[0]) strcpy(first, said);
    if (status != 0 || strlen(said) < 32 || strcmp(first, said)) wrong("a command ended with %d and said \"%s\", not \"%s\"", status, said, first);
    if (atomic_fetch_add(&commands, 1) % 4 == 3) write_to("/proc/sys/vm/drop_caches", "3");
  }
  return unused;
}

static _Atomic uint64_t answered_after;

/* A command that is typed right after the resume. */
static void *run_first_command(void *unused) {
  char said[200];
  uint64_t from = milliseconds();
  int status = run("ls /bin >/dev/null; echo $((6 * 7))", said, sizeof said);
  if (status != 0 || strcmp(said, "42")) wrong("the first new command ended with %d and said \"%s\"", status, said);
  atomic_store(&answered_after, milliseconds() - from + 1);
  return unused;
}

/* -- The database ---------------------------------------------------------- */

static sqlite3 *database;
static uint32_t row_versions[ROWS];

static void check_sql(int result, const char *what) {
  if (result != SQLITE_OK && result != SQLITE_DONE && result != SQLITE_ROW) wrong("sqlite: %s: %s", what, sqlite3_errmsg(database));
}

static void sql(const char *text) {
  check_sql(sqlite3_exec(database, text, 0, 0, 0), text);
}

static int row_contents(int id, uint32_t version, unsigned char *bytes) {
  int size = 100 + (id * 37 + version * 101) % 1400;
  for (int i = 0; i < size; i++) bytes[i] = id + version * 7 + i;
  return size;
}

static void check_row(sqlite3_stmt *select, int id) {
  unsigned char bytes[1500];
  int size = row_contents(id, row_versions[id], bytes);
  sqlite3_bind_int(select, 1, id);
  int result = sqlite3_step(select);
  check_sql(result, "select");
  if (result != SQLITE_ROW) {
    if (row_versions[id]) wrong("sqlite: row %d is gone", id);
  } else if ((uint32_t)sqlite3_column_int(select, 0) != row_versions[id]) {
    wrong("sqlite: row %d has version %d, not %u", id, sqlite3_column_int(select, 0), row_versions[id]);
  } else if (sqlite3_column_bytes(select, 1) != size || memcmp(sqlite3_column_blob(select, 1), bytes, size)) {
    wrong("sqlite: row %d has other bytes than were written", id);
  }
  sqlite3_reset(select);
}

static void *write_rows(void *unused) {
  check_sql(sqlite3_open("/data/rows.db", &database), "open");
  sqlite3_busy_timeout(database, 5000);
  sql("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA cache_size=100;");
  sql("CREATE TABLE rows (id INTEGER PRIMARY KEY, version INTEGER, bytes BLOB); CREATE INDEX versions ON rows (version);");
  sqlite3_stmt *insert, *select;
  check_sql(sqlite3_prepare_v2(database, "INSERT OR REPLACE INTO rows VALUES (?, ?, ?)", -1, &insert, 0), "prepare");
  check_sql(sqlite3_prepare_v2(database, "SELECT version, bytes FROM rows WHERE id = ?", -1, &select, 0), "prepare");
  struct worker random = {.random = 99};
  while (!atomic_load(&stop)) {
    unsigned char bytes[1500];
    sql("BEGIN");
    for (int i = 0; i < 4; i++) {
      int id = next_random(&random) % ROWS;
      int size = row_contents(id, ++row_versions[id], bytes);
      sqlite3_bind_int(insert, 1, id);
      sqlite3_bind_int(insert, 2, row_versions[id]);
      sqlite3_bind_blob(insert, 3, bytes, size, SQLITE_TRANSIENT);
      check_sql(sqlite3_step(insert), "insert");
      sqlite3_reset(insert);
    }
    sql("COMMIT");
    for (int i = 0; i < 4; i++) check_row(select, next_random(&random) % ROWS);
    atomic_fetch_add(&transactions, 1);
  }
  for (int id = 0; id < ROWS; id++) check_row(select, id);
  sqlite3_finalize(insert);
  sqlite3_finalize(select);
  sqlite3_stmt *check;
  check_sql(sqlite3_prepare_v2(database, "PRAGMA integrity_check", -1, &check, 0), "prepare");
  if (sqlite3_step(check) != SQLITE_ROW || strcmp((const char *)sqlite3_column_text(check, 0), "ok")) {
    wrong("sqlite's integrity_check: %s", (const char *)sqlite3_column_text(check, 0));
  }
  sqlite3_finalize(check);
  if (sqlite3_close(database) != SQLITE_OK) wrong("sqlite: the database cannot be closed: %s", sqlite3_errmsg(database));
  return unused;
}

/* -- The shared folder ----------------------------------------------------- */

static const char appended[] = "/workspace/appended.txt", constant[] = "/workspace/constant";
static atomic_int asked_for_file, file_answer = -1;

static int open_appended(void) {
  int file = open(appended, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
  if (file < 0) wrong("%s cannot be opened: %s", appended, strerror(errno));
  return file;
}

/* One file stays open for writing and gets a line all the time, one for reading. */
static void *use_share(void *unused) {
  uint32_t words[PAGE / 4], is[PAGE / 4];
  int out = open(constant, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
  for (uint32_t page = 0; page < 16; page++) {
    for (uint32_t i = 0; i < PAGE / 4; i++) words[i] = page * PAGE + i;
    if (write(out, words, sizeof words) != sizeof words) wrong("%s cannot be written: %s", constant, strerror(errno));
  }
  close(out);
  int in = open(constant, O_RDONLY | O_CLOEXEC), file = open_appended(), failed = 0;
  while (1) {
    uint64_t number = atomic_load(&lines);
    char line[40];
    int length = snprintf(line, sizeof line, "line %llu\n", (unsigned long long)number);
    int asked = atomic_load(&asked_for_file), last = atomic_load(&stop);
    if (failed) {
      if (!asked && last) break;
    } else if (write(file, line, length) != length) {
      failed = errno;
    } else {
      atomic_fetch_add(&lines, 1);
    }
    if (asked && file_answer < 0) {
      if (failed) { /* What an app does then: it opens the file again. */
        close(file);
        file = open_appended();
      }
      atomic_store(&file_answer, failed);
      failed = 0;
    } else if (asked && failed) {
      wrong("%s, opened after the resume, cannot be written: %s", appended, strerror(failed));
      break;
    }
    uint32_t page = number % 16;
    for (uint32_t i = 0; i < PAGE / 4; i++) words[i] = page * PAGE + i;
    if (pread(in, is, sizeof is, page * PAGE) != sizeof is) wrong("a file of the shared folder that was open for reading: %s", strerror(errno));
    else if (memcmp(is, words, sizeof is)) wrong("a file of the shared folder has other bytes than were written");
    if (last) break;
    usleep(20000);
  }
  close(in);
  if (fsync(file) != 0 || close(file) != 0) wrong("%s cannot be closed: %s", appended, strerror(errno));
  return unused;
}

/* -- The kernel ------------------------------------------------------------ */

static void read_text(const char *path, char *text, size_t size) {
  int file = open(path, O_RDONLY | O_CLOEXEC);
  ssize_t count = file < 0 ? 0 : read(file, text, size - 1);
  if (file >= 0) close(file);
  text[count > 0 ? count : 0] = 0;
  text[strcspn(text, "\n")] = 0;
}

static int is_on(int core) {
  char path[80], text[8];
  snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/online", core);
  read_text(path, text, sizeof text);
  return text[0] == '1';
}

static void turn(int core, int on) {
  char path[80];
  snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/online", core);
  uint64_t from = milliseconds();
  write_to(path, on ? "1" : "0");
  if (is_on(core) != on) wrong("core %d cannot be turned %s", core, on ? "on" : "off");
  if (milliseconds() - from > 10000) wrong("core %d took %llu ms to turn %s", core, (unsigned long long)(milliseconds() - from), on ? "on" : "off");
}

/* What the kernel says when it finds itself or the machine broken. */
static void check_kernel(void) {
  static const char *const bad[] = {"SANITY CHECK", "Unsupported CPU feature", "BUG:", "BUG at", "Oops", "WARNING:", "detected stall", "lockup",
    "blocked for more than", "Unable to handle", "I/O error", "EXT4-fs error", "EXT4-fs warning", "Bad page", "clocksource: Long readout",
    "timekeeping watchdog", "segfault", "unhandled"};
  char record[8192], tainted[40];
  int file = open("/dev/kmsg", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
  while (1) {
    ssize_t count = read(file, record, sizeof record - 1);
    if (count < 0 && errno == EPIPE) continue;
    if (count <= 0) break;
    record[count] = 0;
    char *text = strchr(record, ';');
    if (!text) continue;
    text[strcspn(text, "\n")] = 0;
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
      if (strstr(text, bad[i])) wrong("the kernel says: %.200s", text + 1);
    }
  }
  close(file);
  read_text("/proc/sys/kernel/tainted", tainted, sizeof tainted);
  if (strcmp(tainted, "0")) wrong("the kernel is tainted: %s", tainted);
}

/* -- The main thread ------------------------------------------------------- */

static char typed[200];

/* Everything that waits, waits in here: it says the time and what is wrong. */
static void turn_around(void) {
  static uint64_t next_tick, since[MAX_CORES + 3], last[MAX_CORES + 3];
  uint64_t at = milliseconds();
  if (at >= next_tick) {
    say("tick %llu", (unsigned long long)at);
    next_tick = at + 250;
  }
  say_wrongs();
  for (int i = 0; i < core_count + 3 && workers[0].rounds; i++) {
    static const char *const names[] = {"the commands", "the database", "the shared folder"};
    static _Atomic uint64_t *const counts[] = {&commands, &transactions, &lines};
    uint64_t now = i < 3 ? *counts[i] : workers[i - 3].rounds;
    if (now != last[i] || !since[i]) {
      last[i] = now;
      since[i] = at;
    } else if (at - since[i] > 15000 && !(i == 2 && !asked_for_file)) {
      if (i < 3) wrong("%s: nothing goes on any more", names[i]);
      else wrong("the thread of core %d stands still", i - 3);
      power_off();
    }
  }
  struct pollfd input = {.fd = console, .events = POLLIN};
  if (poll(&input, 1, 20) == 1) {
    size_t used = strlen(typed);
    ssize_t count = read(console, typed + used, sizeof typed - 1 - used);
    if (count > 0) typed[used + count] = 0;
  }
}

static void wait_for(const char *command, char *rest) {
  while (1) {
    char *end = strchr(typed, '\n');
    if (!end) {
      turn_around();
      continue;
    }
    *end = 0;
    int found = !strncmp(typed, command, strlen(command));
    if (found && rest) snprintf(rest, MAX_CORES + 1, "%s", typed + strlen(command));
    memmove(typed, end + 1, strlen(end + 1) + 1);
    if (found) return;
  }
}

static void go_on_for(uint64_t ms) {
  uint64_t until = milliseconds() + ms;
  while (milliseconds() < until) turn_around();
}

static void read_registers(uint64_t *values) {
  __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(values[0]));
  __asm__ volatile("mrs %0, ctr_el0" : "=r"(values[1]));
  __asm__ volatile("mrs %0, dczid_el0" : "=r"(values[2]));
}

/* The kernel would collect its first random numbers for 5 s, and mke2fs and SQLite wait for
 * them. Nothing here needs good ones. */
static int seed_random(void) {
  struct {
    int bits, size;
    char bytes[32];
  } seed = {256, 32, "no secret is made of this"};
  return ioctl(open("/dev/random", O_RDWR), RNDADDENTROPY, &seed) != 0;
}

int main(int count, char **arguments) {
  if (count > 1 && !strcmp(arguments[1], "random")) return seed_random();
  console = open("/dev/hvc0", O_RDWR | O_NOCTTY | O_CLOEXEC);
  struct termios settings;
  tcgetattr(console, &settings);
  cfmakeraw(&settings);
  tcsetattr(console, TCSANOW, &settings);
  core_count = sysconf(_SC_NPROCESSORS_CONF);
  if (core_count > MAX_CORES) core_count = MAX_CORES;
  if (write(console, "==========", 10) != 10) return 1;
  while (!strchr(typed, '\n')) {
    size_t used = strlen(typed);
    ssize_t count = read(console, typed + used, sizeof typed - 1 - used);
    if (count > 0) typed[used + count] = 0;
  }
  typed[0] = 0;
  say("hello");
  wait_for("plan ", plan);

  uint64_t *cold = memory(COLD, PROT_READ | PROT_WRITE);
  for (size_t i = 0; i < COLD / 8; i++) cold[i] = i * 0x9e3779b97f4a7c15;
  common_code = memory(PAGE, PROT_READ | PROT_WRITE | PROT_EXEC);
  common_code[0] = 0xd2800000u | 1 << 5;
  common_code[1] = 0xd65f03c0;
  __builtin___clear_cache((char *)common_code, (char *)(common_code + 2));
  common_frames = three_frames();
  common_window = map_frame(0, common_frames, 1);
  pthread_t threads[MAX_CORES + 3], first_command;
  for (int i = 0; i < core_count; i++) pthread_create(&threads[i], 0, work, (void *)(intptr_t)i);
  pthread_create(&threads[core_count], 0, run_commands, 0);
  pthread_create(&threads[core_count + 1], 0, write_rows, 0);
  pthread_create(&threads[core_count + 2], 0, use_share, 0);
  while (commands < 2 || transactions < 3 || lines < 3) turn_around();
  for (int core = 1; core < core_count; core++) {
    if (plan[core - 1] == '-') turn(core, 0);
  }
  uint64_t registers[3], values[3];
  read_registers(registers);
  go_on_for(100);
  say("READY %d cores", core_count);

  wait_for("after", 0);
  say("after");
  pthread_create(&first_command, 0, run_first_command, 0);
  atomic_store(&asked_for_file, 1);
  read_registers(values);
  for (int i = 0; i < 3; i++) {
    if (values[i] != registers[i]) wrong("%s is %llx and was %llx", (const char *[]){"cntfrq_el0", "ctr_el0", "dczid_el0"}[i], (unsigned long long)values[i], (unsigned long long)registers[i]);
  }
  uint64_t from = milliseconds();
  while (!answered_after || file_answer < 0) {
    turn_around();
    if (milliseconds() - from < 10000) continue;
    wrong("%s has no answer 10 s after the resume", answered_after ? "a file of the shared folder" : "a new command");
    power_off();
  }
  pthread_join(first_command, 0);
  say("FACT open-for-writing %s", file_answer == 0 ? "goes on" : file_answer == ESTALE ? "ESTALE" : strerror(file_answer));
  say("the first new command took %llu ms", (unsigned long long)answered_after - 1);
  for (int core = 1; core < core_count; core++) {
    int on = plan[core - 1] != '-';
    if (is_on(core) != on) wrong("core %d is %s and was %s", core, on ? "off" : "on", on ? "on" : "off");
    if (!on) turn(core, 1);
  }
  go_on_for(RUN_MS);
  if (core_count > 1) { /* The kernel compares a core that comes on with the first one. */
    turn(core_count - 1, 0);
    go_on_for(200);
    turn(core_count - 1, 1);
    go_on_for(500);
  }
  say("%llu rounds, %llu commands, %llu transactions, %llu lines", (unsigned long long)workers[0].rounds, (unsigned long long)commands,
      (unsigned long long)transactions, (unsigned long long)lines);

  atomic_store(&stop, 1);
  for (int i = 0; i < core_count + 3; i++) pthread_join(threads[i], 0);
  say("all threads have come to their end");
  uint64_t adds = 0, others = 0;
  for (int i = 0; i < core_count; i++) adds += workers[i].adds;
  for (int i = 0; i < 4; i++) {
    if (counters[i][0] != adds) wrong("atomic count %d is %llu and not %llu", i, (unsigned long long)counters[i][0], (unsigned long long)adds);
  }
  if (counters[3][1] != -adds) wrong("the second word of the atomic pairs is %llx", (unsigned long long)counters[3][1]);
  for (size_t i = 0; i < COLD / 8; i++) others += cold[i] != i * 0x9e3779b97f4a7c15;
  if (others) wrong("%llu words of memory that nobody touched are others", (unsigned long long)others);
  char said[300];
  int status = run("i=0; while read a n; do [ \"$a $n\" = \"line $i\" ] || { echo \"$a $n, not line $i\"; exit 1; }; i=$((i + 1)); done < /workspace/appended.txt; echo $i", said, sizeof said);
  if (status != 0 || strtoull(said, 0, 10) != lines) wrong("the file with %llu lines: %s", (unsigned long long)lines, said);
  sync();
  if (umount("/data") != 0) wrong("the disk cannot be unmounted: %s", strerror(errno));
  write_to("/proc/sys/vm/drop_caches", "3"); /* what is on the disk, not what the kernel knows of it */
  status = run("e2fsck -fn /dev/vdb >/tmp/found 2>/dev/null; status=$?; grep -v ^Pass /tmp/found | tr -s '\\n' ' '; exit $status", said, sizeof said);
  if (status != 0) wrong("e2fsck -fn /dev/vdb ended with %d: %.200s", status, said);
  check_kernel();
  int right = !complained;
  say_wrongs();
  if (right) say("DONE");
  power_off();
}
