/* tinyarm: embeddable AArch64 system emulator. */
#ifndef TINYARM_H
#define TINYARM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Runs one VM with the same arguments and environment variables as the
 * `tinyarm` command-line tool (see `tinyarm -help`), for example:
 *
 *   const char *argv[] = { "tinyarm", "-config", "/path/to/pack/config",
 *                          "-no-stdin", "-entrypoint", "/bin/sh", "--",
 *                          "-c", "uname -a", NULL };
 *   int status = tinyarm_main(8, argv, NULL);
 *
 * argv[0] is the program name. envp is a NULL-terminated array of
 * "NAME=value" strings (e.g. "TINYARM_DUMP_EXIT=1"), or NULL.
 *
 * Blocks until the guest powers down and returns the CLI exit status:
 * 0 on a clean power-down, 78 if the VM stopped early (also after
 * tinyarm_request_stop), 1 on a host error. Guest console output is written
 * to the process's stdout as MTMUX frames unless a console output sink is set
 * (tinyarm_set_console_output). Run it on a background thread, and at most
 * one VM per process.
 */
int tinyarm_main(int argc, const char *const *argv, const char *const *envp);

/*
 * Snapshots skip the boot: a snapshot holds the whole machine (CPU, devices,
 * guest RAM) stopped where init asks the host for its command, so resuming
 * it runs only the command.
 *
 *   tinyarm_snapshot_save("/path/to/pack/config", "/path/to/vm.snap",
 *                         "node -e 0; bun -e 0", NULL);
 *
 *   const char *argv[] = { "tinyarm", "-config", "/path/to/pack/config",
 *                          "-snapshot", "/path/to/vm.snap", "-no-stdin",
 *                          "-entrypoint", "/bin/sh", "--", "-c", "uname -a",
 *                          NULL };
 *   int status = tinyarm_main(11, argv, NULL);
 *
 * Equivalent to `tinyarm -config <config> -snapshot-save <file>
 * [-snapshot-warmup <command>]`. The optional warm-up command runs in the
 * guest before the save (init then asks for the next command), so the files
 * it touches are already in the guest page cache when a snapshot resumes; it
 * needs a pack whose init supports warm-up rounds. Pass NULL to skip it.
 * Returns 0 once the snapshot is written, like tinyarm_main otherwise.
 *
 * Guest RAM is stored sparsely (only pages the guest used) and mapped
 * copy-on-write on resume, so one snapshot can be resumed any number of
 * times, also by concurrent processes. A snapshot only loads with the same
 * pack (config text and file sizes and mtimes), and into a tinyarm that knows
 * its format (tinyarm_snapshot_loads); otherwise resuming fails with an error.
 * A later version goes on with the snapshots of earlier ones, back to v1.7.10
 * so far; an earlier one refuses those of a format it does not know. Builds
 * with and without JIT, for arm64, x86-64 and the web each have their own
 * formats. Paths the guest has open over 9p are reopened relative
 * to the working directory, so take and resume a snapshot from the same
 * directory layout, with or without ./workspace alike. In a copy of that
 * directory the files must have kept their times (clonefile, cp -Rp), or reading
 * and writing what was open fails with ESTALE.
 *
 * Networking: the NIC is part of the machine, so a snapshot saved with
 * `-net <mode>` resumes only with `-net` (and one saved without, only
 * without). Saving needs no running proxy; on resume the backend connects
 * afresh and init brings eth0 up and runs DHCP after the handshake. To save
 * with networking call tinyarm_main with "-snapshot-save <file> -net <mode>".
 *
 * Writable data drives (see the `readonly` drive option; drives after drive0
 * are writable by default) are not part of the pack identity: their contents
 * and size may change between saving and resuming. Init mounts them only
 * for the command itself, after the handshake where (cold or warm) snapshots
 * are saved, so a resumed guest reads them afresh.
 */
int tinyarm_snapshot_save(const char *config_path, const char *snapshot_path, const char *warmup,
                          const char *const *envp);

/*
 * Whether the snapshot at `path` is of a format that this build loads: 1 yes,
 * 0 no (another version or another kind of build saved it), -1 when it is no
 * snapshot or cannot be read. So a host can tell before it starts a VM whether
 * a saved machine goes on after an update or has to boot. It reads only the
 * file's first bytes and is thread-safe, also while a VM runs. Resuming can
 * still fail with an error after a 1: for a file cut short or another pack.
 *
 * The web build says the same in the custom section `tinyarm.snapshots` of
 * tinyarm.wasm (docs/GUIDE.md, "Snapshots").
 */
int tinyarm_snapshot_loads(const char *path);

/*
 * Channels. The guest's byte streams are numbered channels:
 *
 *   0 .. consoles-1     the single-port virtio consoles, hvc0.. in the guest
 *                       (`consoles` in the config, default 8, at most 16; stock
 *                       Linux has 8 hvc lines)
 *   TINYARM_PORT_CHANNEL(n)
 *                       port n (0 .. ports-1) of the multiport console
 *                       (`ports` in the config, at most 64), /dev/vportXpN in
 *                       the guest, while the host has it open
 *                       (tinyarm_port_open)
 *
 * On stdout (no output sink) every channel's bytes are MTMUX frames,
 * "\x1eMTMUX1|D|<channel>|<hex>\n"; on stdin "\x1eMTMUX1|I|<channel>|<hex>\n"
 * queues input, "\x1eMTMUX1|O|<channel>|<name>\n" opens a port and
 * "\x1eMTMUX1|C|<channel>|\n" closes it.
 */
#define TINYARM_PORT_CHANNEL_BASE 64
#define TINYARM_PORT_CHANNEL(port) (TINYARM_PORT_CHANNEL_BASE + (port))

/*
 * Ports: byte streams added to and removed from the running guest, as many
 * as the config's `ports` (a terminal each, say: the guest runs a shell on a
 * pty and copies its bytes to and from /dev/vportXpN). The guest finds a port
 * by its name, /sys/class/virtio-ports/vportXpN/name.
 *
 * tinyarm_port_open adds port `port` named `name` (at most 64 bytes); the
 * running VM tells the guest once its driver is ready, so a port can be
 * opened before boot finishes. Opening a port the guest already has (a
 * snapshot resumed with it) is a no-op. Input queued for the port waits until
 * a guest program opens it; once that program closes it, input is dropped.
 * tinyarm_port_close removes it from the guest. Both are thread-safe and
 * return 0, or -1 for a port out of range (-2: name too long). The port
 * state is part of a snapshot.
 */
int tinyarm_port_open(int port, const char *name);
int tinyarm_port_close(int port);

/*
 * Console output sink. When set, guest bytes are delivered here (raw bytes,
 * no MTMUX hex framing) instead of being written to stdout. `channel` is a
 * console (0 = hvc0 ..) or a port (TINYARM_PORT_CHANNEL(n)). Called on the
 * VM thread; copy the bytes and return quickly. Set it before each
 * tinyarm_main call: it is cleared when tinyarm_main returns (NULL also
 * restores stdout).
 */
typedef void (*tinyarm_console_output_fn)(void *ctx, int channel,
                                          const uint8_t *data, size_t len);
void tinyarm_set_console_output(tinyarm_console_output_fn fn, void *ctx);

/*
 * Thread-safe: queue bytes for guest `channel` (a console or a port). Returns
 * the number of bytes accepted (less than len when the channel's queue, 256
 * KiB for a console and 64 KiB for a port, is full; retry the rest later).
 * Bytes reach the guest once init has started and the guest reads the
 * channel. Once an input or output sink is in use, process stdin is never
 * read. Queues are cleared when tinyarm_main returns.
 */
size_t tinyarm_console_input(int channel, const uint8_t *data, size_t len);

/*
 * The running machine's RAM and framebuffers, for hosts that draw the guest's
 * screen or share memory with it. TinyARM draws nothing: `displays` repeats
 * what the config says about framebuffers the guest keeps in RAM, and the
 * host reads the pixels in place, at ram_host + (addr - ram_addr).
 *
 * The pointer is valid for the life of the process. Everything but `state`
 * is set before `state` becomes TINYARM_MACHINE_RUNNING (load it with acquire
 * order), which is before the guest's first instruction; before tinyarm_main
 * returns it becomes TINYARM_MACHINE_NONE and the RAM's contents are freed.
 * The guest can end the VM at any moment, also while you draw: the addresses
 * stay readable, as zeros, until the next tinyarm_main call, so check `state`
 * again after drawing and finish before you start another VM. The guest writes
 * while you read, so a frame can be torn unless guest and host agree on a
 * protocol (frame_addr is a word for one).
 */
#define TINYARM_MACHINE_NONE 0
#define TINYARM_MACHINE_RUNNING 1

typedef struct {
  uint64_t addr;       /* guest-physical address of the first pixel */
  uint64_t frame_addr; /* of a word that changes with each frame, or 0 */
  uint32_t width;
  uint32_t height;
  uint32_t stride; /* bytes per row */
  uint32_t format; /* DRM fourcc, e.g. XR24: 0xXXRRGGBB, little-endian */
} tinyarm_display;

/* What a core has done since the machine started, some milliseconds old at most. */
typedef struct {
  uint64_t idle_ns; /* asleep in WFI */
  uint64_t insns;   /* guest instructions */
  uint64_t sleeps;
  uint32_t active;     /* 0 while it sleeps or is off */
  uint32_t jit_blocks; /* web build only, else 0 */
} tinyarm_core;

typedef struct {
  uint32_t magic;   /* "TARM", little-endian */
  uint32_t version; /* 1 */
  uint32_t state;   /* TINYARM_MACHINE_* */
  uint32_t display_count;
  uint64_t ram_addr; /* guest-physical */
  uint64_t ram_size;
  uint64_t ram_host;  /* host address of the RAM */
  uint64_t wake_host; /* web build only (docs/VIRT.md), else 0 */
  uint64_t stop_host; /* likewise */
  tinyarm_display displays[2];
  uint32_t cores_magic; /* "TCPU" while `cores` is kept up to date */
  uint32_t core_count;
  uint64_t host_devices; /* address of the first one's tinyarm_host_device; the others follow */
  uint32_t host_device_count; /* `hostN` in the config, see below */
  uint32_t reserved;
  tinyarm_core cores[16];
} tinyarm_machine;

const tinyarm_machine *tinyarm_machine_info(void);

/*
 * virtio devices that this program serves (`hostN` in the config of the `virt`
 * machine): TinyARM is the transport, the program reads and writes the queues in guest
 * RAM. docs/VIRT.md, "Devices the host serves", says what each field is for. The words
 * the two sides change while the machine runs are read and written atomically: `status`,
 * `kick`, `interrupt`, `resets`, `config_generation`, the queues' `ready`, `config`.
 *
 * A thread of the program goes round like this:
 *
 *   seen = tinyarm_host_device_wait(0, seen, UINT64_MAX);
 *   if (machine->state != TINYARM_MACHINE_RUNNING) end;
 *   if (device->resets != device->reset_seen) {
 *     forget every queue and request;
 *     tinyarm_host_device_reset_done(0, device->resets);
 *   }
 *   for each queue with `ready`: serve what is in the available ring, write the used ring;
 *   if anything was used: tinyarm_host_device_interrupt(0, 1);
 */
typedef struct {
  uint32_t ready;
  uint32_t size;
  uint64_t desc; /* guest-physical, like the next two */
  uint64_t avail;
  uint64_t used;
} tinyarm_host_queue;

typedef struct {
  uint32_t device_id; /* the program stores 0 to take the device away before the guest looks */
  uint32_t status;    /* the virtio status register */
  uint32_t kick;      /* +1 at a queue notify and a change of `status` or `config` */
  uint32_t interrupt; /* 1: used buffers, 2: `config` changed; the guest clears them */
  uint32_t reset_seen;
  uint32_t resets;
  uint64_t driver_features; /* valid once FEATURES_OK (8) is in `status` */
  uint32_t queue_count;
  uint32_t config_generation; /* the program counts it up when it changes `config` */
  uint64_t irq_wake;          /* web build only, else 0 */
  uint8_t config[64];
  tinyarm_host_queue queues[4];
  uint64_t irq_poll; /* web build only, else 0 */
  uint64_t reserved;
} tinyarm_host_device;

/*
 * All three are thread-safe; `index` is the device's place in the config. wait returns
 * the device's `kick` once it is not `seen` or `timeout_ns` have passed, also when the
 * machine ends; it may return sooner. interrupt sets `bits` in `interrupt` and has the guest look at once; -1
 * when no machine with that device runs. reset_done tells the guest, which waits for
 * it, that the program is done with what it had before reset number `resets`.
 */
uint32_t tinyarm_host_device_wait(int index, uint32_t seen, uint64_t timeout_ns);
int tinyarm_host_device_interrupt(int index, uint32_t bits);
void tinyarm_host_device_reset_done(int index, uint32_t resets);

/*
 * Thread-safe: ask the running VM to stop. tinyarm_main (and
 * tinyarm_snapshot_save) return promptly with 78. A no-op when no VM runs.
 * This is a hard stop: ask the guest to power off first to flush its disks.
 */
void tinyarm_request_stop(void);

/*
 * Live snapshots: thread-safe. Ask the running VM to save its whole state
 * (CPU, devices, guest RAM) to `path` at its next safe point, between two
 * guest instructions with every queued device request serviced, so the
 * snapshot agrees with the writable drives' files at that instant.
 *
 * With stop = 0 the VM continues after the save; otherwise tinyarm_main
 * returns 0 right after a successful save (and keeps running if it failed).
 * `done` (may be NULL) is called on the VM thread with status 0 once the file
 * is written and flushed (fsync), or < 0 if the save failed or the VM ended
 * first. The machine stays paused until `done` returns: copy or clone the
 * writable drives there to capture them consistently with the snapshot.
 *
 * Resume the file like any snapshot (`-snapshot <path>`, the same config,
 * the same -net mode). Write to a temporary path and rename it once `done`
 * reports success: a file cut short is rejected on open.
 *
 * Returns 0 when queued, -1 when no VM runs, -2 when a request is already
 * pending, -3 for a NULL, empty or too long path.
 */
typedef void (*tinyarm_snapshot_done_fn)(void *ctx, int status);
int tinyarm_snapshot_request(const char *path, int stop, tinyarm_snapshot_done_fn done, void *ctx);

#ifdef __cplusplus
}
#endif

#endif /* TINYARM_H */
