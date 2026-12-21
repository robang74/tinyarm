#!/usr/bin/env bash
# Runs a guest without an OS (virt-guest/guest.zig) on the `virt` machine and
# checks what it reports and what the host finds in its RAM and on its disk:
# images and words in RAM, four cores, both UARTs, the RTC, the virtio
# transports, entropy, a disk, a framebuffer, power-off (docs/VIRT.md).
# Needs zig and python3, no image pack.
#
#   TINYARM_FLAGS="-no-jit"  more flags for tinyarm
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TINYARM_BIN=${TINYARM_BIN:-$TINYARM_DIR/zig-out/bin/tinyarm}
ZIG=${ZIG:-zig}

dir=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-virt.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM

"$ZIG" build-exe "$SCRIPT_DIR/virt-guest/guest.zig" -target aarch64-freestanding-none \
  -mcpu generic+strict_align-neon -O ReleaseSmall -T "$SCRIPT_DIR/virt-guest/guest.ld" \
  -femit-bin="$dir/guest.elf" --cache-dir "$dir/cache"
"$ZIG" objcopy -O binary "$dir/guest.elf" "$dir/guest.bin"
printf 'hello' > "$dir/hello.bin"

python3 - "$dir" "$TINYARM_BIN" ${TINYARM_FLAGS:-} <<'PY'
import binascii, os, re, struct, subprocess, sys, threading, time

dir, binary, *flags = sys.argv[1:]
path = lambda name: os.path.join(dir, name)
with open(path('disk.img'), 'wb') as disk:
    disk.write(b'DISK' + bytes(1020))
with open(path('config'), 'w') as config:
    config.write('''{
    version: 1, machine: "virt", memory_size: 256, cpus: 4, entry: 0x40080000, uarts: 2,
    images: [{ file: "guest.bin", addr: 0x40080000 }, { file: "hello.bin", addr: 0x48000000 }],
    words: [{ addr: 0x49000000, value: 0x1234abcd }],
    displays: [{ addr: 0x4a000000, width: 64, height: 32, stride: 288, frame_addr: 0x4a100000 }],
    drive0: { file: "disk.img", readonly: false, slot: 31 },
    rng: { slot: 30 },
}''')
started = time.time()
vm = subprocess.Popen([binary, *flags, '-config', path('config'), '-ram-file', path('ram')],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE)
guard = threading.Timer(60, vm.kill)
guard.start()
text = {0: '', 1: ''}
asked = False
for line in vm.stdout:
    frame = re.match(rb'\x1eMTMUX1\|D\|(\d+)\|([0-9a-f]*)$', line.strip())
    if not frame:
        continue
    text[int(frame[1])] += binascii.unhexlify(frame[2]).decode()
    if not asked and text[0].endswith('? '):
        asked = True
        vm.stdin.write(b'\x1eMTMUX1|I|0|' + binascii.hexlify(b'yes\r') + b'\n')
        vm.stdin.flush()
status = vm.wait()
guard.cancel()
print(text[0])

failed = []
def check(name, ok):
    print(('ok    ' if ok else 'FAIL  ') + name)
    if not ok:
        failed.append(name)
def field(name):
    found = re.search(name + r'=(\S+(?: \S+)?)', text[0])
    return found[1] if found else ''

check('entered at EL1 with the words and images in RAM', 'el=1 word=0x1234abcd image=hello' in text[0])
check('four cores', field('cores') == '4')
check('the clock', abs(int(field('time') or 0) - started) < 30)
check('virtio devices in their transports', field('virtio') == '0' * 30 + '42')
check('entropy', re.fullmatch(r'64 [0-9a-f]{32}', field('random')) and field('random')[3:] != '0' * 32)
check('disk reads, writes, flushes and refuses', 'disk=DISK' in text[0] and field('status') == '0001')
with open(path('disk.img'), 'rb') as disk:
    check('the write is in the file', disk.read()[512:] == (b'guest data ' * 47)[:512])
check('input reaches the guest', field('answer') == 'yes')
check('the second UART', text[1] == '!')
with open(path('ram'), 'rb') as ram:
    ram.seek(0x0a000000)
    pixels = ram.read(288 * 32)
    ram.seek(0x0a100000)
    frame, = struct.unpack('<I', ram.read(4))
expected = b''.join(b''.join(struct.pack('<I', x * 4 << 16 | y * 8 << 8 | 0x55) for x in range(64)) + bytes(32) for y in range(32))
check('the framebuffer, seen by another process', pixels == expected and frame == 1)
check('power-off ends the VM', status == 0)
print('TINYARM_VIRT_OK' if not failed else 'TINYARM_VIRT_FAIL: ' + ', '.join(failed))
sys.exit(bool(failed))
PY
