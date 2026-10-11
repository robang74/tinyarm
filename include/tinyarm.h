/* tinyarm: embeddable AArch64 system emulator. */
#ifndef TINYARM_H
#define TINYARM_H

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
 * 0 on a clean power-down, 78 if the VM stopped early, 1 on a host error.
 * Guest console output is written to the process's stdout. Run it on a
 * background thread, and at most one VM per process.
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
 * alike. Networking is not supported with snapshots.
 */
int tinyarm_snapshot_save(const char *config_path, const char *snapshot_path, const char *warmup,
                          const char *const *envp);

#ifdef __cplusplus
}
#endif

#endif /* TINYARM_H */
