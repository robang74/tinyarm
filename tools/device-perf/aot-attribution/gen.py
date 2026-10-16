#!/usr/bin/env python3
"""gen.py REGIONS.zig OUT_DIR: synthetic AOT regions for code-size attribution.

Classifies every guest instruction of REGIONS (an aot-regions output, e.g.
vibeduo's native/tinyarm/aot/regions.zig) into a form (mnemonic and operand
shape, via llvm-mc), and writes to OUT_DIR:
  form-occ.txt  el, static occurrences, form
  meta.txt      one line per synthetic region: el, word, repeats, form
  synth.zig     two NOP regions (the baseline), then one region per sample:
                up to 2 sample words per form, each repeated 8 times (once
                for branches and system instructions)
Then: build.sh TINYARM_DIR OUT_DIR, report.py OUT_DIR.
LLVM_MC: llvm-mc with AArch64 (default: Homebrew's)."""
import collections, os, re, subprocess, sys

regions_path, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
llvm_mc = os.environ.get('LLVM_MC', '/opt/homebrew/opt/llvm/bin/llvm-mc')
K = 8
TERMINATORS = ('b', 'bl', 'br', 'blr', 'ret', 'cbz', 'cbnz', 'tbz', 'tbnz', 'b.cc', 'svc', 'hvc', 'smc', 'eret', 'brk',
               'wfi', 'wfe', 'msr', 'sys', 'tlbi', 'dc', 'ic', 'isb', 'dsb', 'dmb', 'mrs', 'hint', 'yield', 'sev', 'sevl',
               'clrex', 'retaa', 'retab', 'braa', 'blraa', 'udf', 'hlt')

src = open(regions_path).read()
occ = collections.Counter()
for el, words in re.findall(r'\.el = (\d), \.words = &\.\{([^}]*)\}', src):
    for w in words.split(','):
        if w.strip(): occ[(int(el), int(w, 16))] += 1

words = sorted({w for _, w in occ})
inp = '\n'.join(' '.join('0x%02x' % ((w >> (8 * i)) & 0xff) for i in range(4)) for w in words)
r = subprocess.run([llvm_mc, '--disassemble', '-triple=aarch64', '--show-encoding',
                    '-mattr=+v8.5a,+lse,+crc,+rcpc,+dotprod,+aes,+sha2,+sha3,+fullfp16'],
                   input=inp, capture_output=True, text=True)
mn = {}
for line in r.stdout.split('\n'):
    m = re.match(r'\s*(\S.*?)\s*// encoding: \[(.*)\]', line)
    if m:
        b = [int(x, 16) for x in m.group(2).split(',')]
        mn[b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24] = m.group(1)

def form(text):
    op = text.split()[0]; rest = text[len(op):]
    rest = re.sub(r'#-?0x[0-9a-f]+|#-?\d+(\.\d+)?', '#', rest)
    rest = re.sub(r'\b[xw](\d+|zr)\b', 'r', rest)
    rest = re.sub(r'\b[qdsbhv]\d+(\.\w+)?(\[\d+\])?', 'v', rest)
    rest = re.sub(r'\bsp\b', 'SP', rest)
    rest = re.sub(r'\b(eq|ne|hs|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le|al|nv)\b', 'cc', rest)
    if op.startswith('b.'): op = 'b.cc'
    return op + ' ' + re.sub(r'\s+', ' ', rest.strip())

forms = collections.defaultdict(list)
for (el, w), c in occ.items(): forms[(el, form(mn.get(w, '?unknown')))].append((c, w))

with open(os.path.join(out, 'form-occ.txt'), 'w') as o:
    for (el, f), lst in sorted(forms.items(), key=lambda kv: -sum(c for c, _ in kv[1])):
        o.write('%d\t%d\t%s\n' % (el, sum(c for c, _ in lst), f))

nop = ', '.join(['0xd503201f'] * K)
meta = []
with open(os.path.join(out, 'synth.zig'), 'w') as o:
    o.write('pub const Region = struct {\n    el: u2,\n    words: []const u32,\n    entries: []const u16 = &.{0},\n};\n\n')
    o.write('pub const regions = [_]Region{\n')
    o.write('    .{ .el = 0, .words = &.{ %s } },\n    .{ .el = 1, .words = &.{ %s } },\n' % (nop, nop))
    for (el, f), lst in forms.items():
        for _, w in sorted(lst, reverse=True)[:2]:
            k = 1 if f.split()[0] in TERMINATORS else K
            o.write('    .{ .el = %d, .words = &.{ %s } },\n' % (el, ', '.join(['0x%08x' % w] * k)))
            meta.append('%d %08x %d %s' % (el, w, k, f))
    o.write('};\n')
open(os.path.join(out, 'meta.txt'), 'w').write('\n'.join(meta) + '\n')
print('%d instructions, %d forms, %d sample regions in %s' % (sum(occ.values()), len(forms), len(meta), out))
