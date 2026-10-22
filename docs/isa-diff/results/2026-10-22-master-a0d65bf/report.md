# isa-diff: hardware vs tinyarm

25560360 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 669920 | 296 |
| feature-undef | 375589 | 300 |
| unpredictable | 114443 | 69 |
| lse2-alignment | 69513 | 154 |
| sb-violation | 426 | 22 |
| env-sysreg | 77 | 1 |
| hint-nop | 61 | 13 |
| esr | 21 | 1 |
| missing | 20 | 3 |
| hw-unstable | 20 | 1 |

Engine divergences (words): 0

## Encodings with unexpected inconsistencies (3)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| MRS_RS_systemmove | ARMv8.0 | missing | 10 | `0xd53b9e1e` mrs x30, pmuserenr_el0 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@800; x30: hw=0x0 tinyarm=0x10000113c0 |
| SYS_CR_systeminstrs | ARMv8.0 | missing | 5 | `0xd50b7c21` dc cvap, x1 (edge, spec OK): hw SIGSEGV@800, tinyarm SIGILL@800;  |
| MSR_SR_systemmove | ARMv8.0 | missing | 5 | `0xd51d45c1` msr s3_5_c4_c5_6, x1 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@800;  |
