# isa-diff: hardware vs tinyarm

11357092 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 479729 | 296 |
| feature-undef | 197859 | 285 |
| hw-unalloc-exec | 132179 | 1 |
| unpredictable | 70433 | 55 |
| lse2-alignment | 41274 | 154 |
| sb-violation | 520 | 22 |
| env-sysreg | 55 | 1 |
| hint-nop | 22 | 12 |
| hw-unstable | 12 | 1 |
| esr | 9 | 1 |
| signal | 2 | 1 |

Engine divergences (words): 0

## Encodings with unexpected inconsistencies (2)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| (unallocated near ?) | None | hw-unalloc-exec | 132179 | `0xe5328831` st1w {z17.d}, p2, [x1, z18.d, uxtw #2] (ptr, spec UNALLOCATED): hw SIGILL@804, tinyarm SIGILL@800;  |
| SYS_CR_systeminstrs | ARMv8.0 | signal | 2 | `0xd50b7520` ic ivau, x0 (edge, spec OK): hw SIGILL@804, tinyarm SIGSEGV@800;  |
