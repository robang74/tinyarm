#!/usr/bin/env bash
# build.sh TINYARM_DIR OUT_DIR: builds tinyarm (ReleaseFast, Mac) with
# OUT_DIR/synth.zig (from gen.py) and writes the text symbols to
# OUT_DIR/syms.txt for report.py. Works on a copy of TINYARM_DIR in which
# aotEntryHandler calls the region body through a volatile pointer: otherwise
# LLVM inlines small bodies into the entry handlers and they have no symbol
# of their own. One unsharded object (-Daot-shards=0) keeps the bodies in
# region order (aotRegionBody__struct_N, N increasing).
set -euo pipefail
dir=$(cd "$1" && pwd) out=$(cd "$2" && pwd)
src=$out/src
rm -rf "$src" && rsync -a --exclude .zig-cache --exclude zig-out "$dir/" "$src/"
python3 - "$src/src/tinyarm/aarch64_cpu.zig" <<'EOF'
import sys
p = sys.argv[1]; s = open(p).read()
old = '''            _ = index;
            return @call(.always_tail, body, .{ cpu, mem, block, ordinal, left });'''
assert s.count(old) == 1, 'aotEntryHandler changed: update build.sh'
s = s.replace(old, '''            _ = index;
            const target = @as(*const volatile ThreadedHandler, &struct {
                var f: ThreadedHandler = body;
            }.f).*;
            return @call(.always_tail, target, .{ cpu, mem, block, ordinal, left });''')
open(p, 'w').write(s)
EOF
(cd "$src" && zig build -Doptimize=ReleaseFast -Daot-shards=0 -Daot-blocks="$out/synth.zig" --prefix "$out/ta")
nm -n "$out/ta/bin/tinyarm" | awk '$2 ~ /[tT]/' > "$out/syms.txt"
rm -rf "$src"
echo "wrote $out/syms.txt; next: report.py $out"
