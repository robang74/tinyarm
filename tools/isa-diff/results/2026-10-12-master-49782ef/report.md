# isa-diff: hardware vs tinyarm

25583645 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 672766 | 296 |
| feature-undef | 369321 | 300 |
| unpredictable | 114593 | 69 |
| lse2-alignment | 68678 | 154 |
| sb-violation | 431 | 22 |
| env-sysreg | 89 | 1 |
| hint-nop | 61 | 13 |
| missing | 21 | 3 |
| hw-unstable | 16 | 1 |
| esr | 8 | 1 |

Engine divergences (words): 0

## Encodings with unexpected inconsistencies (3)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| MRS_RS_systemmove | ARMv8.0 | missing | 10 | `0xd53b9e00` mrs x0, pmuserenr_el0 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@800; x0: hw=0x0 tinyarm=0x1000010c40 |
| MSR_SR_systemmove | ARMv8.0 | missing | 10 | `0xd51d45c2` msr s3_5_c4_c5_6, x2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@800;  |
| SYS_CR_systeminstrs | ARMv8.0 | missing | 1 | `0xd50b7c39` dc cvap, x25 (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@800;  |
