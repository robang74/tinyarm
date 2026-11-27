# isa-diff: hardware vs tinyarm

9216911 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 333872 | 296 |
| hw-unalloc-exec | 146464 | 1 |
| feature-undef | 125708 | 285 |
| unpredictable | 43731 | 55 |
| lse2-alignment | 24749 | 154 |
| sb-violation | 454 | 22 |
| env-sysreg | 49 | 1 |
| hint-nop | 22 | 12 |
| hw-unstable | 12 | 1 |
| esr | 6 | 1 |
| signal | 2 | 1 |

Engine divergences (words): 0

## Encodings with unexpected inconsistencies (2)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| (unallocated near ?) | None | hw-unalloc-exec | 146464 | `0xa4236c0a` ldff1b {z10.h}, p3/z, [x0, x3] (ptr, spec UNALLOCATED): hw SIGILL@804, tinyarm SIGILL@800; v10: hw=0x0 tinyarm=0xff7ffefe805500fe55818180feff0181 |
| SYS_CR_systeminstrs | ARMv8.0 | signal | 2 | `0xd50b7520` ic ivau, x0 (edge, spec OK): hw SIGILL@804, tinyarm SIGSEGV@800;  |
