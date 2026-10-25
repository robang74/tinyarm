# Kernel patches

Patches here are applied in name order to the kernel.org release tarball
(`LINUX_VERSION` in `../../../Dockerfile`) before it is configured and built.

There are none: the kernel is stock. (Until the multiport console, an hvc
patch raised `HVC_ALLOC_TTY_ADAPTERS` to 16 for 16 single-port consoles;
terminals beyond stock Linux's 8 hvc lines now use the multiport console's
ports instead: `ports` in the config.)
