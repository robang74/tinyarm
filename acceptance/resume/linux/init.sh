#!/bin/busybox sh
# Process 1 of the Linux guest: mounts what guest.c needs and becomes it.
export PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mountpoint -q /dev || mount -t devtmpfs dev /dev
mount -t tmpfs tmpfs /tmp
# The machine does not know the date. In the first second of 1970 a file is deleted at the time 0,
# which e2fsck takes for an inode that was not deleted properly.
date -s @1766793600 > /dev/null || echo "WRONG the date cannot be set"
guest random
mke2fs -q -t ext4 /dev/vdb
mount -t ext4 /dev/vdb /data || echo "WRONG the disk cannot be mounted"
# As the init of layers-converter mounts it.
mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 wasi2 /workspace || echo "WRONG the shared folder cannot be mounted"
exec guest
