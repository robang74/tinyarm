#!/bin/busybox sh
# Process 1 of the Linux guest: mounts what guest.c needs and becomes it.
export PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mountpoint -q /dev || mount -t devtmpfs dev /dev
mount -t tmpfs tmpfs /tmp
guest random
mke2fs -q -t ext4 /dev/vdb
mount -t ext4 /dev/vdb /data || echo "WRONG the disk cannot be mounted"
# As the init of layers-converter mounts it.
mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 wasi2 /workspace || echo "WRONG the shared folder cannot be mounted"
exec guest
