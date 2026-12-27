#!/bin/sh
# This machine as a Zig target without its CPU's own features: an engine that is kept
# may run on another machine of the same kind.
arch=$(uname -m)
[ "$arch" = arm64 ] && arch=aarch64
case $(uname -s) in
  Darwin) echo "$arch-macos" ;;
  Linux) echo "$arch-linux-gnu" ;;
  *) echo "no engine for $(uname -s)" >&2; exit 1 ;;
esac
