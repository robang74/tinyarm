#!/usr/bin/env bash
# Runs a guest without an OS (virt-guest/guest.zig) on the `virt` machine and
# checks what it reports and what the host finds in its RAM and on its disk:
# images and words in RAM, four cores, both UARTs, the RTC, the virtio
# transports, entropy, disks, a framebuffer, power-off (docs/VIRT.md). Others are
# for what the JITs take shortcuts in: remap.S changes pages of code and data that
# are in use, loops.zig has the copy and fill loops that the web build shortens,
# crossing.zig loads and stores of up to 64 bytes across pages, spaces.zig goes
# round more address spaces than are kept, on one core and on two, syscalls.S
# makes system calls while flags are in use, code.zig runs code that a disk, a
# second mapping and another core change, also on the machine with a device tree, and
# lost.zig asks things of cores that take one exception after another.
# host.zig has a virtio device that the host serves: with the library in zig-out/lib,
# virt-host.c does that. With the web build in zig-out/web and node, runs all of them
# on it too (virt-web.mjs, virt-host.mjs). Needs zig and python3, no image pack.
#
#   virt-bare-metal.sh [ZIG]
#
#   TINYARM_FLAGS="-no-jit"  more flags for tinyarm
#   TINYARM_VIRT_WEB=1       fail when the web build cannot be checked
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TINYARM_BIN=${TINYARM_BIN:-$TINYARM_DIR/zig-out/bin/tinyarm}
ZIG=${1:-${ZIG:-zig}}

dir=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-virt.XXXXXX")
trap 'rm -rf "$dir"' EXIT HUP INT TERM

# guest NAME [LINKER SCRIPT]: NAME.zig as NAME.bin
guest() {
  "$ZIG" build-exe "$SCRIPT_DIR/virt-guest/$1.zig" -target aarch64-freestanding-none \
    -mcpu generic+strict_align-neon -O ReleaseSmall -T "$SCRIPT_DIR/virt-guest/${2:-guest.ld}" \
    -femit-bin="$dir/$1.elf" --cache-dir "$dir/cache"
  "$ZIG" objcopy -O binary "$dir/$1.elf" "$dir/$1.bin"
}
guest guest
guest host
guest loops
guest crossing
guest code
guest lost
guest spaces spaces.ld
printf 'hello' > "$dir/hello.bin"
if [ -f "$TINYARM_DIR/zig-out/lib/libtinyarm.a" ]; then
  "$ZIG" cc -O2 -I"$TINYARM_DIR/include" -o "$dir/virt-host" "$SCRIPT_DIR/virt-host.c" \
    "$TINYARM_DIR/zig-out/lib/libtinyarm.a" -lpthread
else
  echo "no library in zig-out/lib (zig build lib): a device that a program serves is not checked"
fi
for name in remap syscalls; do
  "$ZIG" cc -target aarch64-freestanding-none -nostdlib -Wl,-T,"$SCRIPT_DIR/virt-guest/guest.ld" \
    "$SCRIPT_DIR/virt-guest/$name.S" -o "$dir/$name.elf"
  "$ZIG" objcopy -O binary "$dir/$name.elf" "$dir/$name.bin"
done

python3 - "$dir" "$TINYARM_BIN" ${TINYARM_FLAGS:-} <<'PY'
import binascii, os, re, struct, subprocess, sys, threading, time

dir, binary, *flags = sys.argv[1:]
path = lambda name: os.path.join(dir, name)
with open(path('disk.img'), 'wb') as disk:
    disk.write(b'DISK' + bytes(1020))
with open(path('readonly.img'), 'wb') as disk:
    disk.write(bytes(512))
with open(path('code.img'), 'wb') as disk:
    disk.write(bytes(1024))
with open(path('config'), 'w') as config:
    config.write('''{
    version: 1, machine: "virt", memory_size: 256, cpus: 4, entry: 0x40080000, uarts: 2,
    images: [{ file: "guest.bin", addr: 0x40080000 }, { file: "hello.bin", addr: 0x48000000 }],
    words: [{ addr: 0x49000000, value: 0x1234abcd }],
    displays: [{ addr: 0x4a000000, width: 64, height: 32, stride: 288, frame_addr: 0x4a100000 }],
    drive0: { file: "disk.img", readonly: false, slot: 31 },
    drive1: { file: "readonly.img", readonly: true, slot: 28 },
    rng: { slot: 30 },
}''')
for name, guest, memory, cpus in (('remap', 'remap', 64, 1), ('syscalls', 'syscalls', 64, 1), ('loops', 'loops', 128, 1), ('crossing', 'crossing', 128, 1),
                                  ('spaces1', 'spaces', 128, 1), ('spaces2', 'spaces', 128, 2), ('lost', 'lost', 128, 4)):
    with open(path(name + '-config'), 'w') as config:
        config.write(f'''{{
    version: 1, machine: "virt", memory_size: {memory}, cpus: {cpus}, entry: 0x40080000,
    images: [{{ file: "{guest}.bin", addr: 0x40080000 }}],
}}''')
drive = 'file: "code.img", readonly: false'
for cpus in 1, 2:
    with open(path(f'code{cpus}-config'), 'w') as config:
        config.write(f'''{{
    version: 1, machine: "virt", memory_size: 128, cpus: {cpus}, entry: 0x40080000,
    images: [{{ file: "code.bin", addr: 0x40080000 }}],
    drive0: {{ {drive}, slot: 31 }},
}}''')
for cpus in 2, 4:
    with open(path(f'host{cpus}-config'), 'w') as config:
        config.write(f'''{{
    version: 1, machine: "virt", memory_size: 256, cpus: {cpus}, entry: 0x40080000,
    images: [{{ file: "host.bin", addr: 0x40080000 }}],
    host0: {{ device_id: 42, features: "0x8", queues: 2, queue_size: 8, config: [7], slot: 5 }},
}}''')
with open(path('code-linux-config'), 'w') as config:
    config.write(f'{{ version: 1, machine: "aarch64", memory_size: 128, kernel: "code.bin", consoles: 1, drive0: {{ {drive} }} }}')
started = time.time()
vm = subprocess.Popen([binary, *flags, '-config', path('config'), '-ram-file', path('ram')],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE)
guard = threading.Timer(240, vm.kill)
guard.daemon = True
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
print(re.sub(r'\.{9,}', lambda dots: f'({len(dots[0])} dots)', text[0]))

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
check('virtio devices in their transports', field('virtio') == '0' * 28 + '2042')
check('entropy', re.fullmatch(r'64 [0-9a-f]{32}', field('random')) and field('random')[3:] != '0' * 32)
check('disk reads, writes, flushes and refuses', 'disk=DISK' in text[0] and field('status') == '0001')
check('a read-only disk refuses writes and goes on', field('readonly') == '10')
with open(path('disk.img'), 'rb') as disk:
    check('the write is in the file', disk.read()[512:] == (b'guest data ' * 47)[:512])
check('output is not lost when the guest does not look for room', re.search(r'^\.+$', text[0], re.M)[0] == '.' * 60_000)
check('input wakes the guest', field('answer') == 'yes')
check('the second UART', text[1] == '!')
with open(path('ram'), 'rb') as ram:
    ram.seek(0x0a000000)
    pixels = ram.read(288 * 32)
    ram.seek(0x0a100000)
    frame, = struct.unpack('<I', ram.read(4))
expected = b''.join(b''.join(struct.pack('<I', x * 4 << 16 | y * 8 << 8 | 0x55) for x in range(64)) + bytes(32) for y in range(32))
check('the framebuffer, seen by another process', pixels == expected and frame == 1)
check('power-off ends the VM', status == 0)
def output(config):
    ran = subprocess.run([binary, *flags, '-config', path(config)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, timeout=240)
    return b''.join(binascii.unhexlify(part) for part in re.findall(rb'\|D\|0\|([0-9a-f]*)', ran.stdout)).decode()
check('hot pages of code and data are followed when they are remapped', output('remap-config') == ' before=186a0 after=30d40 before=186a0 after=30d40\n')
syscalls = output('syscalls-config')
check(f'system calls find and leave the flags ({syscalls.strip()})', syscalls == 'syscalls=493e0 wrong=00000\n')
loops = output('loops-config')
check(f'copy and fill loops ({loops.strip()} went wrong)', loops == 'pairs64=0 pairs32=0 copy=0 fill=0 interrupts=many flags=0\n')
crossing = output('crossing-config')
check(f'loads and stores across pages ({crossing.strip()})', crossing == 'loops=28c crossings=many faults=some wrong=0\n')
for machine, config, others in (('one core', 'code1', ''), ('two cores', 'code2', ' other=0'), ('one core, device tree', 'code-linux', '')):
    code = output(f'{config}-config')
    check(f'code that changes runs after its IC IVAU, {machine} ({code.strip()} went wrong)', code == f'disk=0 loop=0 mapping=0{others}\n')
for cores in 1, 2:
    spaces = output(f'spaces{cores}-config')
    check(f'address spaces that come back ({spaces.strip()})', spaces == f'cores={cores} faults=some wrong=0\n')
lost = output('lost-config')
check(f'cores that are lost, or change code all the time, answer the others ({lost.strip()})', lost == 'changes=done answers=soon\n')
if os.path.exists(path('virt-host')):
    served = '''device=42 version=2 shm=none size=8 third=0
unknown feature=refused
config=7->42 generation=next asked=0
echo=level answers=20000 wrong=0 interrupts=few cores=one
echo=edge answers=2000 wrong=0 interrupts=few cores=one
echo=moving answers=20000 wrong=0 interrupts=few cores=both
reset: waited, status=0, written afterwards=0
echo=level answers=100 wrong=0 interrupts=few cores=one
status=0
'''
    for cores in 2, 4:
        ran = subprocess.run([path('virt-host'), *flags, '-config', path(f'host{cores}-config')], stdout=subprocess.PIPE, timeout=240)
        lines = ran.stdout.decode().splitlines(True)
        times = [line for line in lines if ' us' in line]
        print(''.join(times), end='')
        said = ''.join(line for line in lines if line not in times)
        check(f'a device that a program serves, {cores} cores', said == served and len(times) == 13)
        if said != served:
            print(said)
print('TINYARM_VIRT_OK' if not failed else 'TINYARM_VIRT_FAIL: ' + ', '.join(failed))
sys.exit(bool(failed))
PY

if [ -f "$TINYARM_DIR/zig-out/web/tinyarm.wasm" ] && command -v node >/dev/null; then
  node "$SCRIPT_DIR/virt-web.mjs" "$dir" "$TINYARM_DIR/zig-out/web" ${TINYARM_FLAGS:-}
else
  echo "no web build in zig-out/web (zig build web) or no node: not checked in the web build"
  [ -z "${TINYARM_VIRT_WEB:-}" ]
fi
