#!/bin/sh
# dis.sh ENC...: disassembles AArch64 instruction words.
t=$(mktemp -d); { echo ".text"; for e in "$@"; do echo ".inst $e"; done; } > $t/a.s
xcrun clang -c -target arm64-apple-macos -o $t/a.o $t/a.s && xcrun llvm-objdump -d --no-show-raw-insn --mattr=+v8.5a,+fullfp16,+crypto,+sha3 $t/a.o | grep -E "^\s+[0-9a-f]+:" | sed 's/^ *[0-9a-f]*://'
rm -rf $t
