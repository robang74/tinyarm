# Kernel patches

Patches here are applied in name order to the kernel.org release tarball
(`LINUX_VERSION` in `../../../Dockerfile`) before it is configured and built.

All are for the folders shared with the guest (9p, mounted with `cache=none`):

| Patch | What a guest gets from it |
| --- | --- |
| `0001-9p-lookup-keeps-a-watched-inode` | A program that watches files (inotify: Vite, webpack, chokidar, `tsc --watch`) hears what happens in every folder that it watches. Stock Linux says so only of the mount's root and of processes' working directories. |
| `0002-9p-times-to-the-nanosecond` | `cp -p`, `tar -x` and `touch -d` keep fractions of a second. |
| `0003-9p-a-file-that-grew-has-data` | A mapped or watched file that grew on the host shows what was added, not zeros. |
| `0004-9p-a-name-that-is-gone-is-free` | A file or folder deleted on the host can be made again at once, also while a process has it open or stands in it. Stock Linux says "File exists" until its last user is gone. |
| `0005-9p-a-replaced-file-is-the-new-one` | A file that the host replaced (how most programs save) is the new one by its name also while a process has the old one open, and that process sees the old one's size, times and inode number: `tail -F` and log readers follow it. Stock Linux mixes the two until the last user of the old one is gone. |

A change made on the host makes no inotify event by itself in any kernel: the
guest hears of it when something in it touches the file (VibeDuo's guest
service sets the file's times to what they are).

Until the multiport console, an hvc patch raised `HVC_ALLOC_TTY_ADAPTERS` to
16 for 16 single-port consoles; terminals beyond stock Linux's 8 hvc lines now
use the multiport console's ports instead: `ports` in the config.
