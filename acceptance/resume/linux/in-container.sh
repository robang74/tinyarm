#!/bin/bash
# The part of build-pack.sh that runs in the container (ubuntu:26.04 on arm64). /resume is
# this folder's parent, /assets layers-converter's assets, /sources keeps the downloads.
# Dates, names and identifiers are fixed, so the same compiler makes the same bytes.
set -euo pipefail
shopt -s inherit_errexit # a source that cannot be fetched, or is another one, ends it
export DEBIAN_FRONTEND=noninteractive SOURCE_DATE_EPOCH=1766793600 TZ=UTC LC_ALL=C
export KBUILD_BUILD_TIMESTAMP="@$SOURCE_DATE_EPOCH" KBUILD_BUILD_USER=resume KBUILD_BUILD_HOST=resume KBUILD_BUILD_VERSION=1

step() { echo "$SECONDS s: $*"; }

step tools
{ apt-get update && apt-get install -y gcc libc6-dev linux-libc-dev make bison flex bc gperf libelf-dev patch curl bzip2 xz-utils unzip; } > /tmp/apt.log 2>&1 ||
  { tail -20 /tmp/apt.log; exit 1; }

# source_file SHA256 ADDRESS: the file in /sources, checked. Its name is all that this may print:
# Ubuntu's sha256sum names a file that is not there even with --status.
source_file() {
  local file=/sources/${2##*/}
  if ! echo "$1  $file" | sha256sum -c --status > /dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$file.part" "$2"
    echo "$1  $file.part" | sha256sum -c --quiet >&2
    mv "$file.part" "$file"
  fi
  echo "$file"
}
step sources
# Kernel, busybox and e2fsprogs: the versions of layers-converter/Dockerfile.
linux=$(source_file 59e4a4492710120c2bbbb4308a230137d40e5c3addfda656ef443153f02c5db6 https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4.tar.xz)
busybox=$(source_file 3311dff32e746499f4df0d5df04d7eb396382d7e108bb9250e7b519b837043a4 https://busybox.net/downloads/busybox-1.37.0.tar.bz2)
e2fsprogs=$(source_file 08242e64ca0e8194d9c1caad49762b19209a06318199b63ce74ae4ef2d74e63c https://mirrors.edge.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.2/e2fsprogs-1.47.2.tar.xz)
sqlite=$(source_file c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782 https://sqlite.org/2026/sqlite-amalgamation-3550000.zip)

mkdir -p /build /root/fs/bin /root/fs/{proc,sys,dev,tmp,data,workspace} /pack
cd /build
tar -xf "$linux"; tar -xf "$busybox"; tar -xf "$e2fsprogs"; unzip -q "$sqlite"

step busybox
cd /build/busybox-1.37.0
make defconfig > /dev/null
# Without what does not compile with today's headers, as in layers-converter/Dockerfile.
sed -i -e 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' \
  -e 's/^\(CONFIG_SHA1_HWACCEL\|CONFIG_SHA256_HWACCEL\|CONFIG_TC\|CONFIG_FEATURE_TC_INGRESS\)=y/# \1 is not set/' .config
make -s -j"$JOBS" busybox > /tmp/log 2>&1 || { tail -30 /tmp/log; exit 1; }
cp busybox /root/fs/bin/
for name in $(./busybox --list); do [ "$name" = busybox ] || ln -s busybox "/root/fs/bin/$name"; done

step e2fsprogs
cd /build/e2fsprogs-1.47.2
{ ./configure --disable-nls --disable-fuse2fs --disable-uuidd --without-libarchive LDFLAGS=-static && make -j"$JOBS" libs && make -C misc mke2fs && make -C e2fsck e2fsck; } > /tmp/log 2>&1 ||
  { tail -30 /tmp/log; exit 1; }
rm -f /root/fs/bin/mke2fs /root/fs/bin/e2fsck
cp misc/mke2fs e2fsck/e2fsck /root/fs/bin/

step guest
gcc -static -O2 -Wall -Wextra -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION -I/build/sqlite-amalgamation-3550000 \
  -o /root/fs/bin/guest /resume/linux/guest.c /resume/work.S /build/sqlite-amalgamation-3550000/sqlite3.c -lpthread -lm
strip /root/fs/bin/{guest,mke2fs,e2fsck}
install -m 755 /resume/linux/init.sh /root/fs/init

step "disk image"
find /root/fs -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
size=$(($(du -sk /root/fs | cut -f1) + 1536))
rm -f /pack/rootfs.img
/build/e2fsprogs-1.47.2/misc/mke2fs -q -t ext4 -b 4096 -O ^has_journal,^resize_inode -m 0 -N 1024 -E root_owner=0:0,hash_seed=7a6b1f0e-4c1d-4f55-9a53-1d3f1f2b6c01 \
  -U 7a6b1f0e-4c1d-4f55-9a53-1d3f1f2b6c02 -d /root/fs /pack/rootfs.img "${size}k"

step kernel
cd /build/linux-7.4
for patch in /assets/patches/linux/*.patch; do patch -p1 --forward --quiet < "$patch"; done
cp /assets/config/tinyarm/linux_arm64_config .config
scripts/config --set-str LOCALVERSION -resume --disable LOCALVERSION_AUTO
make -s olddefconfig
make -s -j"$JOBS" Image > /tmp/log 2>&1 || { tail -30 /tmp/log; exit 1; }
cp arch/arm64/boot/Image /pack/Image

step pack
{
  echo "linux 7.4 (layers-converter/assets), busybox 1.37.0, e2fsprogs 1.47.2, sqlite 3.55.0"
  gcc --version | head -1
} > /pack/versions
tar --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner -C /pack -c Image rootfs.img versions | xz -9e -T1 > "/out/$PACK.part"
chown "$OWNER" "/out/$PACK.part"
mv "/out/$PACK.part" "/out/$PACK"
ls -l /pack
step done
