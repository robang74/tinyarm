#!/bin/sh
# handler-kinds.sh DWARF STRUCT_N...: executors and locals inlined into each threaded handler.
D=$1; shift
for s in "$@"; do
  for t in User General; do
    out=$(xcrun llvm-dwarfdump -c --name="aarch64_cpu.threaded${t}Handler__struct_$s.run" $D 2>/dev/null)
    [ -n "$out" ] || continue
    names=$(echo "$out" | grep -o '"aarch64_cpu\.[A-Za-z_.0-9]*"\|"[a-z_0-9]*"' | tr -d '"' | grep -v -E '^(self|path|kind|decoded|pc_before|cpu|mem|block|index|left|run|terminates|may_invalidate|err|full|value|width|reg|result)$' | grep -v -E 'readReg|writeReg|maskForWidth|executeDecoded|signBit|addressBase|currentSp' | awk '!s[$0]++' | head -6 | tr '\n' ' ')
    echo "$t $s: $names"
  done
done
