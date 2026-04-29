#include <fcntl.h>
#include <unistd.h>

__attribute__((constructor)) static void print_maps(void) {
    int fd = open("/proc/self/maps", O_RDONLY);
    char buf[4096];
    ssize_t n;

    write(2, "=== tinyarm preload maps begin ===\n", 35);
    while (fd >= 0 && (n = read(fd, buf, sizeof(buf))) > 0) {
        write(2, buf, (size_t)n);
    }
    if (fd >= 0) close(fd);
    write(2, "=== tinyarm preload maps end ===\n", 33);
}
