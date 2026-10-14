#!/bin/sh
# Guest side: installs the multi-core test and benchmark tools into a sysroot
# on the workspace (needs guest networking: tinyarm -net), and packs it as
# sysroot.tar for hosts that push files (tinyarm-ios device.sh push-file).
#   R=/workspace/sysroot sh smp-sysroot.sh
set -e
R=${R:-/workspace/sysroot}
mkdir -p "$R"
apk add -q --root "$R" --initdb --allow-untrusted --keys-dir /etc/apk/keys \
  --repositories-file /etc/apk/repositories stress-ng sysbench 7zip openssl musl
tar cf "$R.tar" -C "$R" .
ls -la "$R.tar"
