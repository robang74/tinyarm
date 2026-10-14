#!/bin/sh
# Guest side of tinyarm's multi-core benchmarks: each at THREADS (default:
# 1 and nproc), printing "BENCH_RESULT name threads value unit".
#
# Needs gm (the vibeduo image) and the sysroot from guest-probes/smp-sysroot.sh
# (sysbench, 7-Zip, openssl, ImageMagick with OpenMP, vips) at $R; its tools
# run in a chroot of it, so they find their modules.
#   R=/tmp/sysroot THREADS="1 10" D=8 sh smp-bench.sh
R=${R:-/workspace/sysroot}
N=$(nproc)
THREADS=${THREADS:-"1 $N"}
D=${D:-8}
for d in proc dev sys; do mkdir -p "$R/$d"; mountpoint -q "$R/$d" || mount --bind "/$d" "$R/$d"; done
W=$R/work
mkdir -p "$W"
cd "$W"
sr() { chroot "$R" "$@"; }
t() { date +%s.%N; }
# images_per_sec SECONDS COMMAND...: runs COMMAND repeatedly for SECONDS.
images_per_sec() {
  secs=$1; shift
  s=$(t); e=$(echo "$s + $secs" | bc); c=0
  while [ "$(echo "$(t) < $e" | bc)" = 1 ]; do "$@" >/dev/null 2>&1 || { echo "failed: $*" >&2; return 1; }; c=$((c+1)); done
  echo "scale=3; $c / ($(t) - $s)" | bc
}
gm convert -size 1200x900 gradient:navy-orange -swirl 120 -implode 0.3 in.ppm && gm convert -quality 90 in.ppm in.jpg
# A photo-sized image, so one converter has work for many threads.
gm convert in.ppm -resize '2000x1500!' -quality 90 big.jpg
rm -f in.ppm
for n in $THREADS; do
  # GraphicsMagick: n parallel converters (gm itself is single-threaded: no OpenMP).
  start=$(t); end=$(echo "$start + $D" | bc)
  i=0; while [ $i -lt $n ]; do
    ( c=0; while [ "$(echo "$(t) < $end" | bc)" = 1 ]; do gm convert in.jpg -resize 50% -quality 85 out$i.jpg; c=$((c+1)); done; echo $c > cnt$i ) &
    i=$((i+1)); done; wait
  total=0; i=0; while [ $i -lt $n ]; do total=$((total + $(cat cnt$i))); i=$((i+1)); done
  echo "BENCH_RESULT gm-batch $n $(echo "scale=2; $total / ($(t) - $start)" | bc) images/s"
  # One converter, n threads: ImageMagick (OpenMP) and vips (its own pool).
  echo "BENCH_RESULT magick-omp $n $(OMP_NUM_THREADS=$n images_per_sec $D sr magick /work/big.jpg -resize 50% -unsharp 0x1 -quality 85 /work/big-im.jpg) images/s"
  echo "BENCH_RESULT vips $n $(VIPS_CONCURRENCY=$n images_per_sec $D sr vipsthumbnail /work/big.jpg --size 1000 -o /work/big-vips.jpg[Q=85]) images/s"
  # 7-Zip LZMA benchmark (verifies its own decompression): total rating.
  r=$(sr 7zz b 1 -mmt=$n -md=22 2>&1 | grep -E "^Tot:" | awk '{print $4}')
  echo "BENCH_RESULT 7zip $n $r MIPS"
  r=$(sr sysbench cpu --threads=$n --time=$D --cpu-max-prime=10000 run 2>/dev/null | awk '/events per second/ {print $4}')
  echo "BENCH_RESULT sysbench-cpu $n $r events/s"
  r=$(sr openssl speed -multi $n -seconds 3 -bytes 16384 sha256 2>/dev/null | awk '/^sha256/ {sub("k", "", $2); print $2}')
  echo "BENCH_RESULT openssl-sha256 $n $r kB/s"
done
echo BENCH_DONE
