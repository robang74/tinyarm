# Sourced by the device-perf scripts.
#   DEVICE            iPhone UDID (xcrun devicectl list devices); required by
#                     the scripts that touch the device
#   TINYARM_IOS       tinyarm-ios harness checkout (default: ../tinyarm-ios)
#   TINYARM_PERF_LAB  results, apps, traces (default: .perf-lab in this repo,
#                     git-ignored)
#   PACK, SMP, PARTS  guest pack, cores and JIT suite parts (vd, 6, vercel)
PERF_TOOLS=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PERF_ROOT=$(CDPATH= cd -- "$PERF_TOOLS/../.." && pwd)
LAB=${TINYARM_PERF_LAB:-$PERF_ROOT/.perf-lab}
H=${TINYARM_IOS:-$PERF_ROOT/../tinyarm-ios}
PACK=${PACK:-vd}
SMP=${SMP:-6}
PARTS=${PARTS:-vercel}
mkdir -p "$LAB/apps" "$LAB/res"
need_device() { : "${DEVICE:?set DEVICE to the iPhone UDID (xcrun devicectl list devices)}"; }
