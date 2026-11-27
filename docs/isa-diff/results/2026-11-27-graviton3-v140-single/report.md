# isa-diff: hardware vs tinyarm

12904138 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 590557 | 308 |
| feature-undef | 231893 | 251 |
| hw-unalloc-exec | 133022 | 1 |
| unpredictable | 68550 | 55 |
| lse2-alignment | 11271 | 157 |
| hw-undef | 4153 | 15 |
| esr | 1809 | 10 |
| sb-violation | 145 | 22 |
| env-sysreg | 67 | 1 |
| hint-nop | 22 | 12 |
| hw-unstable | 6 | 1 |
| missing | 6 | 1 |
| signal | 2 | 1 |

Engine divergences (words): 0

## Encodings with unexpected inconsistencies (18)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| (unallocated near ?) | None | hw-unalloc-exec | 133022 | `0xc54d969a` ld1sw {z26.d}, p5/z, [x20, z13.d] (ptr, spec UNALLOCATED): hw SIGILL@804, tinyarm SIGILL@800; v26: hw=0x0 tinyarm=0x817f7f0181ff7f018180810055000101 |
| FRINT64X_asimdmisc_R | FEAT_FRINTTS | hw-undef | 647 | `0x6e21fbfe` frint64x v30.4s, v31.4s (ptr, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x6bc1538557e54acc62f5680c4fdf8e1a tinyarm=0xbf800000df00000040000000477fe000 |
| FRINT64Z_asimdmisc_R | FEAT_FRINTTS | hw-undef | 640 | `0x4e61f832` frint64z v18.2d, v1.2d (ptr-rz, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v18: hw=0xedfde4163eff8b3fc177f1131e782196 tinyarm=0xc3e0000000000000 |
| FRINT32Z_asimdmisc_R | FEAT_FRINTTS | hw-undef | 628 | `0x4e61e81f` frint32z v31.2d, v0.2d (edge, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v31: hw=0x41effffffff000000000000000000000 tinyarm=0x8000000000000000 |
| FRINT32X_asimdmisc_R | FEAT_FRINTTS | hw-undef | 621 | `0x6e61e800` frint32x v0.2d, v0.2d (rm-tbi, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v0: hw=0xffffffffffffffff tinyarm=0xc1e0000000000000 |
| FRINT64X_S_floatdp1 | FEAT_FRINTTS | hw-undef | 215 | `0x1e29c01e` frint64x s30, s0 (ptr, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x6bc1538557e54acc62f5680c4fdf8e1a tinyarm=0x0 |
| FRINT32X_S_floatdp1 | FEAT_FRINTTS | hw-undef | 214 | `0x1e28c3de` frint32x s30, s30 (rand, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0xcf000000 |
| FRINT64X_D_floatdp1 | FEAT_FRINTTS | hw-undef | 206 | `0x1e69c03e` frint64x d30, d1 (fpcr, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x4003800fe557bff800000007c00bc00 tinyarm=0x0 |
| FRINT32X_D_floatdp1 | FEAT_FRINTTS | hw-undef | 203 | `0x1e68c001` frint32x d1, d0 (fpcr, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v1: hw=0xffffffff800000000000000000000000 tinyarm=0x3ff0000000000000 |
| FRINT32Z_D_floatdp1 | FEAT_FRINTTS | hw-undef | 195 | `0x1e684017` frint32z d23, d0 (ptr, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v23: hw=0x7f7fffff008000003fc000004f000000 tinyarm=0x0 |
| FRINT64Z_S_floatdp1 | FEAT_FRINTTS | hw-undef | 192 | `0x1e2943f2` frint64z s18, s31 (rand, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v18: hw=0xffffffff0000ffff80000000ffffffff tinyarm=0x0 |
| FRINT64Z_D_floatdp1 | FEAT_FRINTTS | hw-undef | 191 | `0x1e6941a5` frint64z d5, d13 (ptr, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v5: hw=0x80000000000000000000000000000001 tinyarm=0xc3e0000000000000 |
| FRINT32Z_S_floatdp1 | FEAT_FRINTTS | hw-undef | 188 | `0x1e28413e` frint32z s30, s9 (ptr-rz, spec OK): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x7f557f81fe007ffffe7f01fe7f7f80ff tinyarm=0x0 |
| MRS_RS_systemmove | ARMv8.0 | missing | 6 | `0xd53b42c0` mrs x0, ssbs (edge, spec OK): hw SIGILL@804, tinyarm SIGILL@800;  |
| SYS_CR_systeminstrs | ARMv8.0 | signal | 2 | `0xd50b7520` ic ivau, x0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGSEGV@800;  |
| SB_only_barriers | FEAT_SB | hw-undef | 6 | `0xd50330ff` sb (edge, spec OK): hw SIGILL@800, tinyarm SIGILL@804;  |
| AXFLAG_M_pstate | FEAT_FlagM2 | hw-undef | 6 | `0xd500405f` axflag (rm-tbi, spec OK): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0xa tinyarm=0x2 |
| XAFLAG_M_pstate | FEAT_FlagM2 | hw-undef | 1 | `0xd500403f` xaflag (ptr, spec OK): hw SIGILL@800, tinyarm SIGILL@804;  |
