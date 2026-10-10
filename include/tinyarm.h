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

#ifdef __cplusplus
}
#endif

#endif /* TINYARM_H */
