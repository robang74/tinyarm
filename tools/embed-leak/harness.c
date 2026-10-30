// Runs N VMs one after another in this process (as the iOS app does) and
// prints the physical footprint after each: growth is a leak.
#include <stdio.h>
#include <stdlib.h>
#include <mach/mach.h>
#include <unistd.h>
#include "tinyarm.h"

static double footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return info.phys_footprint / 1048576.0;
}

int main(int argc, char **argv) {
    int runs = argc > 2 ? atoi(argv[2]) : 30;
    const char *config = argv[1];
    printf("start %.1f MB\n", footprint_mb());
    for (int i = 1; i <= runs; i++) {
        const char *args[] = {"tinyarm", "-config", config, "-no-stdin", "-entrypoint", "/bin/sh", "--", "-c", "true"};
        const char *env[] = {NULL};
        int status = tinyarm_main(sizeof args / sizeof *args, args, env);
        printf("run %2d status %d footprint %.1f MB\n", i, status, footprint_mb());
        fflush(stdout);
    }
    if (getenv("HARNESS_PAUSE")) { printf("paused %d\n", getpid()); fflush(stdout); sleep(60); }
    return 0;
}
