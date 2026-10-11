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
 * times, also by concurrent processes. A snapshot only loads into the same
 * tinyarm build and the same pack (config text and file sizes and mtimes);
 * otherwise resuming fails with an error. Paths the guest has open over 9p
 * are reopened relative to the working directory, so take and resume a
 * snapshot from the same directory layout, with or without ./workspace
 * alike.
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
 * Console output sink. When set, guest console bytes are delivered here (raw
 * bytes, no MTMUX hex framing) instead of being written to stdout. `channel`
 * is the virtio console (0 = hvc0 .. 15 = hvc15). Called on the VM thread;
 * copy the bytes and return quickly. Set it before each tinyarm_main call:
 * it is cleared when tinyarm_main returns (NULL also restores stdout).
 */
typedef void (*tinyarm_console_output_fn)(void *ctx, int channel,
                                          const uint8_t *data, size_t len);
void tinyarm_set_console_output(tinyarm_console_output_fn fn, void *ctx);

/*
 * Thread-safe: queue bytes for guest console `channel` (0..15). Returns the
 * number of bytes accepted (less than len when the channel's 256 KiB queue is
 * full; retry the rest later). Bytes reach the guest once init has started
 * and the guest reads the channel. Once an input or output sink is in use,
 * process stdin is never read. Queues are cleared when tinyarm_main returns.
 */
size_t tinyarm_console_input(int channel, const uint8_t *data, size_t len);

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
