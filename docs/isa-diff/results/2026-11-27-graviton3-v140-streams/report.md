# isa-diff: hardware vs tinyarm

4000000 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 2110416 | 546 |
| lse2-alignment | 47510 | 157 |
| monitor-impdef | 16459 | 409 |
| hw-unstable | 6 | 1 |
| esr | 1 | 1 |
| vreg | 1 | 1 |

Engine divergences (words): 0

## Encodings with unexpected inconsistencies (1)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| LDP_Q_ldstpair_post | ARMv8.0 | vreg | 1 | `0x786f43fc` ldsmaxlh w15, w28, [sp] (s43, spec stream): hw SIGSEGV@850, tinyarm SIGSEGV@850; v2: hw=0x2b2df98dbcb3fd50 tinyarm=0xf9de83684d3217fca1866b50351affa4; fpsr: hw=0x10 tinyarm=0x0 |
