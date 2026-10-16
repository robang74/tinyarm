#!/usr/bin/env python3
# kind-effects.py: per decoded kind (executeDecoded switch), whether its
# executor transitively reads self.pc or writes power_down / irq_window /
# cache_epoch / decoded_epoch (debug-only paths excluded).
import re, sys
s = open(sys.argv[1] if len(sys.argv) > 1 else 'src/tinyarm/aarch64_cpu.zig').read()
funcs = {}
for mm in re.finditer(r'\n    (?:pub )?(?:inline )?fn (\w+)\(', s):
    i = mm.start(); j = s.find('\n    }\n', i); funcs[mm.group(1)] = s[i:j]
def strip_debug(b):
    # drop lines of debug-only helpers
    return '\n'.join(l for l in b.split('\n') if 'debug_' not in l)
memo = {}
def effects(name, depth=0, stack=()):
    if name in memo: return memo[name]
    if name not in funcs or name in stack or depth > 12: return set()
    b = funcs[name]
    if 'runtime_debug_trace_enabled) return' in b.split('\n', 3)[1] + b.split('\n', 3)[2]: memo[name] = set(); return set()
    b = strip_debug(b)
    e = set()
    if re.search(r'self\.pc\b(?!\s*=[^=])', b): e.add('reads_pc')
    for f in ('power_down', 'irq_window', 'cache_epoch', 'decoded_epoch'):
        if re.search(r'self\.' + f + r'\s*(=[^=]|\+%=|\+=|\|=)', b): e.add(f)
    for c in set(re.findall(r'self\.(\w+)\(', b)): e |= effects(c, depth + 1, stack + (name,))
    memo[name] = e; return e
n = s.index('inline fn executeDecoded(self: *Cpu, comptime path: MemPath'); m = s.index('\n    }\n', n)
body = s[n:m]
for kinds, expr in re.findall(r'\n\s+(\.[\w, .]+?) => ([^\n]+(?:\n(?!\s+\.\w)[^\n]*)*)', body):
    e = set()
    for c in set(re.findall(r'self\.(\w+)\(', expr)): e |= effects(c)
    if re.search(r'self\.pc\b(?!\s*=[^=])', expr): e.add('reads_pc')
    print(f"{kinds.strip()[:60]:60s} {' '.join(sorted(e))}")
