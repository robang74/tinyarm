#!/bin/sh
# stress-ng correctness pass: every stressor with --verify where it has one.
R=${R:-/workspace/sysroot}
export LD_LIBRARY_PATH=$R/usr/lib:$R/lib
SNG="$R/usr/bin/stress-ng"
N=${N:-$(nproc)}
T=${T:-8}
cd /tmp
fails=0
for s in "cpu $N --cpu-method all" "atomic $N" "futex $N" "mutex $N" "spinmem $N" "membarrier $N" "icache $N" "tlb-shootdown $N" "mmap $N" "vm $N --vm-bytes 32m" "fork $N" "pthread $N" "context $N" "matrix $N" "hash $N" "qsort $N" "tsearch $N" "memthrash $N" "cache $N" "lockbus $N" "sem $N" "cpu-online 1 --cpu-online-all"; do
  name=${s%% *}
  out=$($SNG --$s --verify --timeout $T --metrics-brief 2>&1)
  rc=$?
  line=$(echo "$out" | grep -E "^stress-ng: (metrc|info).*\b$name\b" | grep -vE "dispatching|setting|cache allocate" | tail -1)
  if [ $rc -eq 0 ]; then echo "STRESS_PASS $name $line"; else fails=$((fails+1)); echo "STRESS_FAIL $name rc=$rc"; echo "$out" | grep -E "fail|error|FAIL" | head -5; fi
done
echo "STRESS_DONE fails=$fails"
