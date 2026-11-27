# isa-diff: hardware vs tinyarm

4000000 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 2166428 | 361 |
| lse2-alignment | 52119 | 26 |
| monitor-impdef | 19328 | 333 |
| hw-unstable | 21 | 1 |
| pc | 3 | 3 |
| signal | 1 | 1 |
| vreg | 1 | 1 |

Engine divergences (words): 7

## Encodings with unexpected inconsistencies (5)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| LD1_asisdlse_R4_4v | ARMv8.0 | vreg | 1 | `0x0d20877e` st2 {v30.d-v31.d}[0], [x27] (s33, spec stream): hw SIGSEGV@830, tinyarm SIGSEGV@830; v13: hw=0x553a1fc4a98e73583de2c7ac91765b00 tinyarm=0xb0957a5f04e9ceb3987d2207ecd1b69b; v14: hw=0x856a4f3419fea3886d52371cc1a68b70 tinyarm=0xe0c5aa8f74593ee3c8ad92775c01e6cb |
| BSL_asimdsame_only | ARMv8.0 | pc | 1 | `0x5ee0c8a7` fcmgt d7, d5, #0.0 (s3, spec stream): hw TIMEOUT@83c, tinyarm TIMEOUT@840;  |
| RSHRN_asimdshf_N | ARMv8.0 | signal | 1 | `0x0c007767` st1 {v7.4h}, [x27] (s35, spec stream): hw SIGSEGV@850, tinyarm TIMEOUT@864; x2: hw=0x4d tinyarm=0xffffffffffffff97; x24: hw=0x1000011285 tinyarm=0x1000011047 |
| SUBS_32S_addsub_imm | ARMv8.0 | pc | 1 | `0x6fb94110` mls v16.4s, v8.4s, v25.s[1] (s39, spec stream): hw TIMEOUT@814, tinyarm TIMEOUT@848; x0: hw=0xffffffe1 tinyarm=0x1000000844; nzcv: hw=0x8 tinyarm=0x3 |
| FCVTNS_32D_float2int | ARMv8.0 | pc | 1 | `0x2ebf13f3` uaddw v19.2d, v31.2d, v31.2s (s43, spec stream): hw TIMEOUT@860, tinyarm TIMEOUT@858; fpsr: hw=0x8000001 tinyarm=0x0 |
