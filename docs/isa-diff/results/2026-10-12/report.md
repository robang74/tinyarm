# isa-diff: hardware vs tinyarm

11106475 cases

| category | cases | encodings |
|---|---|---|
| fpsr-only | 445288 | 285 |
| feature-undef | 316336 | 439 |
| unalloc-exec | 163959 | 319 |
| unpredictable | 95141 | 69 |
| feature-exec | 89881 | 143 |
| sysreg-access | 82862 | 4 |
| signal | 69245 | 363 |
| spec-undef-exec | 64958 | 45 |
| vreg | 51498 | 143 |
| sb-violation | 1781 | 28 |
| nzcv | 775 | 12 |
| gpr | 591 | 9 |
| hw-undef | 275 | 2 |
| env-sysreg | 87 | 1 |
| pc | 5 | 3 |
| hw-unstable | 5 | 1 |
| fault | 1 | 1 |

Engine divergences (words): 56

## Encodings with unexpected inconsistencies (1011)

| encoding | feature | category | cases | example |
|---|---|---|---|---|
| MSR_SR_systemmove | ARMv8.0 | sysreg-access | 21018 | `0xd51f03fe` msr s3_7_c0_c3_7, x30 (ptr-rz, spec OK): hw SIGILL@800, tinyarm SIGILL@804;  |
| MRS_RS_systemmove | ARMv8.0 | sysreg-access | 20889 | `0xd53c5942` mrs x2, s3_4_c5_c9_2 (edge, spec OK): hw SIGILL@800, tinyarm SIGILL@804; x2: hw=0x8000000000000000 tinyarm=0x0 |
| MRS_RS_systemmove | ARMv8.0 | gpr | 1 | `0xd53b42a0` mrs x0, dit (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x0: hw=0x1000000 tinyarm=0x0 |
| SYS_CR_systeminstrs | ARMv8.0 | sysreg-access | 20503 | `0xd509875e` sys #1, C8, C7, #2, x30 (fpcr, spec OK): hw SIGILL@800, tinyarm SIGILL@804;  |
| SYS_CR_systeminstrs | ARMv8.0 | signal | 20 | `0xd50b7521` ic ivau, x1 (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804;  |
| SYS_CR_systeminstrs | ARMv8.0 | fault | 1 | `0xd50b7420` dc zva, x0 (fpcr, spec OK): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| SYSL_RC_systeminstrs | ARMv8.0 | sysreg-access | 20452 | `0xd52fbde2` sysl x2, #7, C11, C13, #7 (fpcr, spec OK): hw SIGILL@800, tinyarm SIGILL@804;  |
| UCVTF_asisdshf_C | ARMv8.0 | vreg | 2868 | `0x7f4ae431` ucvtf d17, d1, #54 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v17: hw=0x408fffffffffffff tinyarm=0x4090000000000000; fpsr: hw=0x10 tinyarm=0x0 |
| UCVTF_asimdshf_C | ARMv8.0 | vreg | 2323 | `0x6f27e41f` ucvtf v31.4s, v0.4s, #25 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x33000000428000803eff0000427ffe01 tinyarm=0x33000000428000803eff0000427ffe00; fpsr: hw=0x10 tinyarm=0x0 |
| (unallocated near SUBG_64_addsub_immtags) | None | unalloc-exec | 10690 | `0x51b98fb6` .inst 0x51b98fb6 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x22: hw=0x10000111c7 tinyarm=0xfffff1a4 |
| SCVTF_asisdshf_C | ARMv8.0 | vreg | 1771 | `0x5f4de41e` scvtf d30, d0, #51 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x40afffffffffffff tinyarm=0x40b0000000000000; fpsr: hw=0x10 tinyarm=0x0 |
| SCVTF_asimdshf_C | ARMv8.0 | vreg | 1874 | `0x0f38e45f` scvtf v31.2s, v2.2s, #8 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x4aee6617ca237bc8 tinyarm=0x4aee6618ca237bc8; fpsr: hw=0x10 tinyarm=0x0 |
| (unallocated near LDR_D_loadlit) | None | unalloc-exec | 9714 | `0xdcf10522` .inst 0xdcf10522 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| USHR_asisdshf_R | ARMv8.0 | spec-undef-exec | 9427 | `0x7f3807c9` .inst 0x7f3807c9 ; undefined (ptr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v9: hw=0x3c0080000001fe557bfffc0000003800 tinyarm=0x4fdf8e |
| SSHR_asisdshf_R | ARMv8.0 | spec-undef-exec | 9389 | `0x5f09045e` .inst 0x5f09045e ; undefined (ptr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x6bc1538557e54acc62f5680c4fdf8e1a tinyarm=0x0 |
| FMULX_asimdelem_R_SD | ARMv8.0 | vreg | 2348 | `0x6fa7905e` fmulx v30.4s, v2.4s, v7.s[1] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x80000000800000007fc000007fc00000 tinyarm=0x80000000800000007fffffffffffffff |
| FMLA_asimdelem_R_SD | ARMv8.0 | vreg | 2723 | `0x0fa1127f` fmla v31.2s, v19.2s, v1.s[1] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x55fe558080000000 tinyarm=0x55fe5580805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near ADDG_64_addsub_immtags) | None | unalloc-exec | 7822 | `0x91fd57f7` .inst 0x91fd57f7 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x23: hw=0x10 tinyarm=0x1000f66200 |
| (unallocated near SUBS_32S_addsub_imm) | None | unalloc-exec | 7732 | `0x71a84d74` .inst 0x71a84d74 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x20: hw=0x1000011140 tinyarm=0xfffff60d; nzcv: hw=0x6 tinyarm=0x8 |
| FMUL_asimdelem_R_SD | ARMv8.0 | vreg | 2238 | `0x4f8093c0` fmul v0.4s, v30.4s, v0.s[0] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7fc000007fc000007fc000007fc00000 tinyarm=0x7fff00017fff00017fff00017fff0001 |
| FMLS_asimdelem_R_SD | ARMv8.0 | vreg | 2275 | `0x4fb15021` fmls v1.4s, v1.4s, v17.s[1] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc000007fc000007fc000007fc00000 tinyarm=0xffffffff7fffffff7fffffff7fffffff |
| (unallocated near ADDS_32S_addsub_imm) | None | unalloc-exec | 6810 | `0x31998f48` .inst 0x31998f48 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0x11923; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near EXTR_64_extract) | None | unalloc-exec | 5717 | `0x93e5d3d2` .inst 0x93e5d3d2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x18: hw=0x10000110c0 tinyarm=0x10000113c0000 |
| FCCMPE_D_floatccmp | ARMv8.0 | nzcv | 200 | `0x1e7ee434` fccmpe d1, d30, #0x4, al (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x2; fpsr: hw=0x80 tinyarm=0x0 |
| FCCMPE_S_floatccmp | ARMv8.0 | nzcv | 240 | `0x1e26f434` fccmpe s1, s6, #0x4, nv (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| LDP_32_ldstpair_post | ARMv8.0 | signal | 403 | `0x28c107fe` ldp w30, w1, [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0x2700fdd6; x30: hw=0x5adbee3c6ea46211 tinyarm=0xb36c4922 |
| LDPSW_64_ldstpair_post | ARMv8.0 | signal | 403 | `0x68f6b7fe` ldpsw x30, x13, [sp], #-76 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x13: hw=0x97da2d9339016c8e tinyarm=0x2700fdd6; x30: hw=0x5adbee3c6ea46211 tinyarm=0xffffffffb36c4922 |
| LDP_64_ldstpair_pre | ARMv8.0 | signal | 403 | `0xa9ea83ff` ldp xzr, x0, [sp, #-344]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xa98e53381de2c7ac; sp: hw=0x1000011108 tinyarm=0x1000010fb0 |
| LDP_64_ldstpair_post | ARMv8.0 | signal | 403 | `0xa8f07be1` ldp x1, x30, [sp], #-256 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0x2700fdd6b36c4922; x30: hw=0x5adbee3c6ea46211 tinyarm=0x4f2805fedbb4914a |
| LDP_32_ldstpair_pre | ARMv8.0 | signal | 403 | `0x29d483e1` ldp w1, w0, [sp, #164]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xfbd4b16a; x1: hw=0x78bb26abab368d8a tinyarm=0x47201df6 |
| STLXP_SP32_ldstexclp | ARMv8.0 | signal | 3018 | `0x88319526` stlxp w17, w6, w5, [x9] (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x17: hw=0x0 tinyarm=0x1 |
| SUBG_64_addsub_immtags | FEAT_MTE | feature-exec | 5021 | `0xd19e5bdf` .inst 0xd19e5bdf ; undefined (ptr, spec FEATURE:FEAT_MTE): hw SIGILL@800, tinyarm SIGILL@804; sp: hw=0x1000011200 tinyarm=0x1000010c2a |
| STXP_SP64_ldstexclp | ARMv8.0 | signal | 2777 | `0xc83e0000` stxp w30, x0, x0, [x0] (edge, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x30: hw=0x80000000 tinyarm=0x1 |
| STLXP_SP64_ldstexclp | ARMv8.0 | signal | 2750 | `0xc8208421` stlxp w0, x1, x1, [x1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x1 |
| STXP_SP32_ldstexclp | ARMv8.0 | signal | 2698 | `0x88207c3f` stxp w0, wzr, wzr, [x1] (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x0: hw=0x1000010c40 tinyarm=0x1 |
| ADDG_64_addsub_immtags | FEAT_MTE | feature-exec | 4909 | `0x91a051ab` .inst 0x91a051ab ; undefined (ptr, spec FEATURE:FEAT_MTE): hw SIGILL@800, tinyarm SIGILL@804; x11: hw=0x20 tinyarm=0x81b |
| MSR_SI_pstate | ARMv8.0 | spec-undef-exec | 4720 | `0xd505409f` msr s0_5_c4_c0_4, xzr (fpcr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LDPSW_64_ldstpair_pre | ARMv8.0 | signal | 341 | `0x69d003e2` ldpsw x2, x0, [sp, #128]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xffffffffa7807d56; x2: hw=0x97e37c2ed50d898b tinyarm=0x33ecc9a2 |
| FMULX_asisdelem_R_SD | ARMv8.0 | vreg | 1296 | `0x7f9093c2` fmulx s2, s30, v16.s[0] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0xff7fffff tinyarm=0xff800000; fpsr: hw=0x14 tinyarm=0x0 |
| (unallocated near SUBS_64S_addsub_imm) | None | unalloc-exec | 3962 | `0xf1ebb70c` .inst 0xf1ebb70c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x12: hw=0x1000010f40 tinyarm=0xfff524240; nzcv: hw=0x6 tinyarm=0x2 |
| FMLA_asisdelem_R_SD | ARMv8.0 | vreg | 1377 | `0x5f901820` fmla s0, s1, v16.s[2] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7fc00000 tinyarm=0x7fff0001; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near MOVK_64_movewide) | None | unalloc-exec | 3930 | `0xf3c9ac79` .inst 0xf3c9ac79 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x25: hw=0x3 tinyarm=0x200000 |
| FMSUB_D_floatdp3 | ARMv8.0 | vreg | 1026 | `0x1f40f81e` fmsub d30, d0, d0, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x8000000000000000 tinyarm=0x800000007c00bc00; fpsr: hw=0x88 tinyarm=0x0 |
| FNMADD_D_floatdp3 | ARMv8.0 | vreg | 972 | `0x1f620bd1` fnmadd d17, d30, d2, d2 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v17: hw=0x7fefffffffffffff tinyarm=0x7ff0000000000000; fpsr: hw=0x14 tinyarm=0x0 |
| FNMSUB_D_floatdp3 | ARMv8.0 | vreg | 1080 | `0x1f7efc40` fnmsub d0, d2, d30, d31 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0xffefffffffffffff tinyarm=0xfff0000000000000; fpsr: hw=0x14 tinyarm=0x0 |
| STP_32_ldstpair_post | ARMv8.0 | signal | 468 | `0x288037e0` stp w0, w13, [sp], #0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| STP_64_ldstpair_pre | ARMv8.0 | signal | 468 | `0xa9af0be2` stp x2, x2, [sp, #-272]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010ff8; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xff8,0x1007] |
| STP_64_ldstpair_post | ARMv8.0 | signal | 468 | `0xa8a27fe0` stp x0, xzr, [sp], #-480 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010f28; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| FMADD_D_floatdp3 | ARMv8.0 | vreg | 1200 | `0x1f5f7c40` fmadd d0, d2, d31, d31 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x3842bfacb3f49181 tinyarm=0x3842bfacb3f49182; fpsr: hw=0x10 tinyarm=0x0 |
| STP_32_ldstpair_pre | ARMv8.0 | signal | 432 | `0x29bfffe0` stp w0, wzr, [sp, #-4]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011104; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1104,0x110b] |
| FNMSUB_S_floatdp3 | ARMv8.0 | vreg | 1356 | `0x1f3ef842` fnmsub s2, s2, s30, s30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7fc00000 tinyarm=0xffffffff |
| FMADD_S_floatdp3 | ARMv8.0 | vreg | 1206 | `0x1f1e7c20` fmadd s0, s1, s30, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x0 tinyarm=0x805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| FMUL_asisdelem_R_SD | ARMv8.0 | vreg | 882 | `0x5fdf93c0` fmul d0, d30, v31.d[0] (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0xbf8e85f7018a7507 tinyarm=0xbf8e85f7018a7508; fpsr: hw=0x10 tinyarm=0x0 |
| FMLS_asisdelem_R_SD | ARMv8.0 | vreg | 1118 | `0x5fa0585e` fmls s30, s2, v0.s[3] (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0x7fffffff; fpsr: hw=0x80 tinyarm=0x0 |
| FNMADD_S_floatdp3 | ARMv8.0 | vreg | 1254 | `0x1f3e7c49` fnmadd s9, s2, s30, s31 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v9: hw=0x7f7fffff tinyarm=0x7f800000; fpsr: hw=0x14 tinyarm=0x0 |
| FMSUB_S_floatdp3 | ARMv8.0 | vreg | 1260 | `0x1f02bc5f` fmsub s31, s2, s2, s15 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc00000 tinyarm=0x7fffffff |
| (unallocated near SUB_32_addsub_imm) | None | unalloc-exec | 2901 | `0x51f834bb` .inst 0x51f834bb ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x27: hw=0x20 tinyarm=0xff1f3008 |
| (unallocated near EXTR_32_extract) | None | unalloc-exec | 2892 | `0x338b229c` .inst 0x338b229c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x28: hw=0x1000011340 tinyarm=0x40000000 |
| (unallocated near ADDS_64S_addsub_imm) | None | unalloc-exec | 2862 | `0xb1e8e818` .inst 0xb1e8e818 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x1000a4ac40; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near ADD_64_addsub_ext) | None | unalloc-exec | 2512 | `0x8ba8880f` .inst 0x8ba8880f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x15: hw=0x2 tinyarm=0x1000010d40 |
| LDNP_64_ldstnapair_offs | ARMv8.0 | signal | 403 | `0xa876c3e2` ldnp x2, x16, [sp, #-152] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0x2e09e4dfba95702b; x16: hw=0xd9559dd599434d70 tinyarm=0x76510ce7c2bd9873 |
| LDP_64_ldstpair_off | ARMv8.0 | signal | 403 | `0xa9557fe0` ldp x0, xzr, [sp, #336] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xd4b36e45201ffad1 |
| LDPSW_64_ldstpair_off | ARMv8.0 | signal | 403 | `0x694403ff` ldpsw xzr, x0, [sp, #32] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xffffffffc7a09d76 |
| LDP_Q_ldstpair_off | ARMv8.0 | signal | 403 | `0xad4007f4` ldp q20, q1, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xbf98752e0be4c1ba97702d06e3dcb992; v20: hw=0xcfbf40b8f0cc8de3f90ee1f29ec09609 tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| LDP_D_ldstpair_post | ARMv8.0 | signal | 403 | `0x6cdfebff` ldp d31, d26, [sp], #504 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011300; v26: hw=0x7fffffff000000017fffffff00000001 tinyarm=0x4f2805fedbb4914a |
| LDNP_D_ldstnapair_offs | ARMv8.0 | signal | 403 | `0x6c600bff` ldnp d31, d2, [sp, #-512] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x51361be0c5aa8f54; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x391ee3c8ad72573c |
| LDP_S_ldstpair_pre | ARMv8.0 | signal | 403 | `0x2dff7fe0` ldp s0, s31, [sp, #-8]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011100; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x6b44211a |
| LDP_Q_ldstpair_pre | ARMv8.0 | signal | 403 | `0xaddfbbfe` ldp q30, q14, [sp, #1008]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x10000114f8; v14: hw=0xfff40000000000007e37e43c8800759c tinyarm=0x4b2c01fadfb0954e2304f9d2b7684d26 |
| LDP_S_ldstpair_post | ARMv8.0 | signal | 403 | `0x2cea83fe` ldp s30, s0, [sp], #-172 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001105c; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2700fdd6 |
| LDP_S_ldstpair_off | ARMv8.0 | signal | 403 | `0x2d408be1` ldp s1, s2, [sp, #4] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x2700fdd6; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0xdbb4914a |
| (unallocated near SUBS_64S_addsub_ext) | None | unalloc-exec | 2452 | `0xebbbcdf3` .inst 0xebbbcdf3 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x19: hw=0x1 tinyarm=0xffffffffffffff02; nzcv: hw=0x6 tinyarm=0x8 |
| LDP_Q_ldstpair_post | ARMv8.0 | signal | 403 | `0xaceb7be1` ldp q1, q30, [sp], #-672 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010e68; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| (unallocated near ADDS_64S_addsub_ext) | None | unalloc-exec | 2446 | `0xabaa247c` .inst 0xabaa247c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x28: hw=0x1000011340 tinyarm=0x1d81; nzcv: hw=0x6 tinyarm=0x0 |
| FRSQRTS_asimdsame_only | ARMv8.0 | vreg | 750 | `0x4ea0fd21` frsqrts v1.4s, v9.4s, v0.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc000007fc000003fc000007fc00000 tinyarm=0xffffffff7fffffff3fc000007fff0001; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near BL_only_branch_imm) | None | unalloc-exec | 2429 | `0xd5c0cc0f` .inst 0xd5c0cc0f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SUB_32_addsub_ext) | None | unalloc-exec | 2419 | `0x4bb24c73` .inst 0x4bb24c73 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x19: hw=0x1 tinyarm=0xfff77a01 |
| (unallocated near ADD_32_addsub_ext) | None | unalloc-exec | 2417 | `0x0ba2822a` .inst 0x0ba2822a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x10: hw=0x1000010ec0 tinyarm=0xffffffc0 |
| (unallocated near SUBS_32S_addsub_ext) | None | unalloc-exec | 2409 | `0x6b7cd201` .inst 0x6b7cd201 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x1: hw=0x0 tinyarm=0xffefdc40; nzcv: hw=0x6 tinyarm=0x8 |
| (unallocated near ADDS_32S_addsub_ext) | None | unalloc-exec | 2397 | `0x2bb36118` .inst 0x2bb36118 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x10e41; nzcv: hw=0x6 tinyarm=0x0 |
| FADDP_asimdsame_only | ARMv8.0 | vreg | 948 | `0x6e62d45e` faddp v30.2d, v2.2d, v2.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7ff80000000000007ff8000000000000 tinyarm=0x7fffffffffffffff7fffffffffffffff |
| FRECPS_asimdsame_only | ARMv8.0 | vreg | 786 | `0x0e22ffc8` frecps v8.2s, v30.2s, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v8: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| FMLA_asimdsame_only | ARMv8.0 | vreg | 783 | `0x4e7fcfff` fmla v31.2d, v31.2d, v31.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x6b120cd0daacb2176c0cc135654e1cc9 tinyarm=0x6b120cd0daacb2166c0cc135654e1cc8; fpsr: hw=0x10 tinyarm=0x0 |
| (unallocated near SUB_64_addsub_ext) | None | unalloc-exec | 2373 | `0xcba92712` .inst 0xcba92712 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x18: hw=0x10000110c0 tinyarm=0x100001123a |
| ST2_asisdlsop_HX2_r2h | ARMv8.0 | spec-undef-exec | 2227 | `0x0da05840` st2 {v0.h-v1.h}[3], [x2], x0 (rand, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST2_asisdlsop_HX2_r2h | ARMv8.0 | signal | 120 | `0x4da153e1` st2 {v1.h-v2.h}[6], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| ST3_asisdlsop_HX3_r3h | ARMv8.0 | spec-undef-exec | 2208 | `0x0d826822` st3 {v2.h-v4.h}[1], [x1], x2 (ptr-rz, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST3_asisdlsop_HX3_r3h | ARMv8.0 | signal | 120 | `0x4d8273e0` st3 {v0.h-v2.h}[6], [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110d] |
| FDIV_asimdsame_only | ARMv8.0 | vreg | 672 | `0x6e61ffee` fdiv v14.2d, v31.2d, v1.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v14: hw=0x7ff80000000000007ff0000000000000 tinyarm=0xffffffff800000007ff0000000000000; fpsr: hw=0x2 tinyarm=0x0 |
| FMUL_asimdsame_only | ARMv8.0 | vreg | 714 | `0x2e20dfc1` fmul v1.2s, v30.2s, v0.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x800000007fc00000 tinyarm=0x800000007fff0001 |
| LDP_D_ldstpair_off | ARMv8.0 | signal | 372 | `0x6d408fe0` ldp d0, d3, [sp, #8] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x4f2805fedbb4914a; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0x97702d06e3dcb992 |
| LDP_D_ldstpair_pre | ARMv8.0 | signal | 372 | `0x6ddcfbe3` ldp d3, d30, [sp, #456]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x10000112d0; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0xcebc6bd98775209 |
| LDNP_32_ldstnapair_offs | ARMv8.0 | signal | 372 | `0x285f83ff` ldnp wzr, w0, [sp, #252] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xb06f4a21 |
| LDP_32_ldstpair_off | ARMv8.0 | signal | 372 | `0x296afbe2` ldp w2, w30, [sp, #-172] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0xd6b16c47; x30: hw=0x5adbee3c6ea46211 tinyarm=0x4a2500fb |
| LDNP_Q_ldstnapair_offs | ARMv8.0 | signal | 372 | `0xac42ffe0` ldnp q0, q31, [sp, #80] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xffd8b56e4b2401fad7b06d46231cf9d2; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x2f08e5debb94712a07e0ddb6934c2902 |
| FCMGE_asimdsame_only | ARMv8.0 | vreg | 54 | `0x2e21e7e0` fcmge v0.2s, v31.2s, v1.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0xffffffffffffffff tinyarm=0xffffffff00000000; fpsr: hw=0x80 tinyarm=0x0 |
| FMULX_asimdsame_only | ARMv8.0 | vreg | 732 | `0x4e22dc40` fmulx v0.4s, v2.4s, v2.4s (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7f7fffff4dd543ab7f7fffff6ecaa537 tinyarm=0x7f8000004dd543ac7f8000006ecaa537; fpsr: hw=0x14 tinyarm=0x0 |
| UMINP_asimdsame_only | ARMv8.0 | spec-undef-exec | 2219 | `0x2eedaff6` .inst 0x2eedaff6 ; undefined (ptr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v22: hw=0x3ac7652ccdf8440407295e4299901c04 tinyarm=0x0 |
| UMAXP_asimdsame_only | ARMv8.0 | spec-undef-exec | 2209 | `0x2ee9a422` .inst 0x2ee9a422 ; undefined (fpcr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v2: hw=0x7fffffffffffffff tinyarm=0x0 |
| FCMGT_asimdsame_only | ARMv8.0 | vreg | 60 | `0x6ebfe640` fcmgt v0.4s, v18.4s, v31.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x0 tinyarm=0xffffffff; fpsr: hw=0x81 tinyarm=0x0 |
| FACGE_asimdsame_only | ARMv8.0 | vreg | 66 | `0x6e3fec20` facge v0.4s, v1.4s, v31.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0xffffffff tinyarm=0x0; fpsr: hw=0x81 tinyarm=0x0 |
| FADD_asimdsame_only | ARMv8.0 | vreg | 780 | `0x0e22d7dc` fadd v28.2s, v30.2s, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v28: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| FMLS_asimdsame_only | ARMv8.0 | vreg | 768 | `0x4ee2cea2` fmls v2.2d, v21.2d, v2.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7ff80000000000007ff8000000000000 tinyarm=0xfff80000000000017fffffffffffffff |
| LDNP_S_ldstnapair_offs | ARMv8.0 | signal | 341 | `0x2c40fbfb` ldnp s27, s30, [sp, #4] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v27: hw=0xffffffffffffffff7fffffffffffffff tinyarm=0x2700fdd6; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0xdbb4914a |
| ST1_asisdlsop_HX1_r1h | ARMv8.0 | spec-undef-exec | 1987 | `0x0d80581e` st1 {v30.h}[3], [x0], x0 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST1_asisdlsop_HX1_r1h | ARMv8.0 | signal | 120 | `0x4d8653e0` st1 {v0.h}[6], [sp], x6 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x12b405361332b510; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| LD2_asisdlsop_HX2_r2h | ARMv8.0 | spec-undef-exec | 1971 | `0x4de25bde` ld2 {v30.h-v31.h}[7], [x30], x2 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD2_asisdlsop_HX2_r2h | ARMv8.0 | signal | 120 | `0x4de153fc` ld2 {v28.h-v29.h}[6], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; v28: hw=0x608d9499c98c9e514ce74654439e7fa9 tinyarm=0x608d4922c98c9e514ce74654439e7fa9 |
| LD4_asisdlsop_HX4_r4h | ARMv8.0 | spec-undef-exec | 1970 | `0x4de77801` ld4 {v1.h-v4.h}[7], [x0], x7 (edge, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD4_asisdlsop_HX4_r4h | ARMv8.0 | signal | 120 | `0x4de073eb` ld4 {v11.h-v14.h}[6], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; v11: hw=0x8000000000000000 tinyarm=0x4922000000008000000000000000 |
| ST4_asisdlsop_HX4_r4h | ARMv8.0 | spec-undef-exec | 1970 | `0x4da16bc1` st4 {v1.h-v4.h}[5], [x30], x1 (edge, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST4_asisdlsop_HX4_r4h | ARMv8.0 | signal | 120 | `0x0da263fc` st4 {v28.h-v31.h}[0], [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD1_asisdlsop_HX1_r1h | ARMv8.0 | spec-undef-exec | 1970 | `0x4dc14bd7` ld1 {v23.h}[5], [x30], x1 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD1_asisdlsop_HX1_r1h | ARMv8.0 | signal | 120 | `0x0dde43ff` ld1 {v31.h}[0], [sp], x30 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5adbee4c6ea57319; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x380004000001bc00fe5538003c004922 |
| LD3_asisdlsop_HX3_r3h | ARMv8.0 | spec-undef-exec | 1963 | `0x0dde683d` ld3 {v29.h-v31.h}[1], [x1], x30 (rand, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD3_asisdlsop_HX3_r3h | ARMv8.0 | signal | 120 | `0x4dcd73e2` ld3 {v2.h-v4.h}[6], [sp], x13 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97da2da339027d96; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fff492200000000ffffffff00000001 |
| FACGT_asimdsame_only | ARMv8.0 | vreg | 36 | `0x6ea2ec00` facgt v0.4s, v0.4s, v2.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x0 tinyarm=0xffffffffffffffff0000000000000000; fpsr: hw=0x81 tinyarm=0x0 |
| MSRR_SR_systemmovepr | FEAT_SYSREG128 | feature-exec | 2054 | `0xd555e3e9` .inst 0xd555e3e9 ; undefined (ptr, spec FEATURE:FEAT_SYSREG128): hw SIGILL@800, tinyarm SIGILL@804;  |
| FABD_asimdsame_only | ARMv8.0 | vreg | 594 | `0x6ebfd43e` fabd v30.4s, v1.4s, v31.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc0000055fe800055fe558000000000 tinyarm=0x7fffffff55fe800055fe5580005580fe; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near UBFM_64M_bitfield) | None | unalloc-exec | 2026 | `0xd3f53aa9` .inst 0xd3f53aa9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x9: hw=0x3 tinyarm=0x20000000000000 |
| (unallocated near MOVK_32_movewide) | None | unalloc-exec | 2024 | `0x73aa65ad` .inst 0x73aa65ad ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x13: hw=0x7 tinyarm=0x380 |
| (unallocated near BFM_64M_bitfield) | None | unalloc-exec | 2015 | `0xb3fc07d8` .inst 0xb3fc07d8 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x8000089a0 |
| FSUB_asimdsame_only | ARMv8.0 | vreg | 618 | `0x4ea1d7e2` fsub v2.4s, v31.4s, v1.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7fc0000055fe800055fe558080000000 tinyarm=0xffffffff55fe800055fe5580805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| MRRS_RS_systemmovepr | FEAT_SYSREG128 | feature-exec | 1937 | `0xd57bb522` mrrs x2, x3, s3_3_c11_c5_1 (edge, spec FEATURE:FEAT_SYSREG128): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDNP_32_ldstnapair_offs) | None | unalloc-exec | 1870 | `0x687ebeb9` .inst 0x687ebeb9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDR_64_ldst_pos) | None | unalloc-exec | 1724 | `0xf9f9f34d` .inst 0xf9f9f34d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| UCVTF_S64_float2fix | ARMv8.0 | vreg | 216 | `0x9e033822` ucvtf s2, x1, #50 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x38800009 tinyarm=0x38800008; fpsr: hw=0x10 tinyarm=0x0 |
| SYSP_CR_syspairinstrs | FEAT_SYSINSTR128 | feature-exec | 1465 | `0xd549f020` sysp #1, C15, C0, #1, x0, x1 (ptr, spec FEATURE:FEAT_SYSINSTR128): hw SIGILL@800, tinyarm SIGILL@804;  |
| SCVTF_S64_float2fix | ARMv8.0 | vreg | 216 | `0x9e028420` scvtf s0, x1, #31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x42000009 tinyarm=0x42000008; fpsr: hw=0x10 tinyarm=0x0 |
| (unallocated near MRRS_RS_systemmovepr) | None | unalloc-exec | 1399 | `0xd5f007ed` .inst 0xd5f007ed ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SYSL_RC_systeminstrs) | None | unalloc-exec | 1332 | `0xd56d0b93` .inst 0xd56d0b93 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| STXR_SR64_ldstexclr | ARMv8.0 | signal | 935 | `0xc8017c03` stxr w1, x3, [x0] (edge, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x1: hw=0x8000 tinyarm=0x1 |
| (unallocated near EON_64_log_shift) | None | unalloc-exec | 1291 | `0xcbeb4e89` .inst 0xcbeb4e89 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x9: hw=0x3 tinyarm=0x1000011040 |
| STLXRH_SR32_ldstexclr | ARMv8.0 | signal | 929 | `0x481fea7d` stlxrh wzr, w29, [x19] (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804;  |
| STXR_SR32_ldstexclr | ARMv8.0 | signal | 914 | `0x88091f2b` stxr w9, w11, [x25] (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x9: hw=0x3 tinyarm=0x1 |
| SMAX_64_minmax_imm | FEAT_CSSC | feature-exec | 1266 | `0x91c18806` smax x6, x0, #98 (ptr, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x6: hw=0x1000010dc7 tinyarm=0x1000072c40 |
| UMAX_64U_minmax_imm | FEAT_CSSC | feature-exec | 1265 | `0x91c57820` umax x0, x1, #94 (ptr, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x0: hw=0x1000010c40 tinyarm=0x15e000 |
| STXRH_SR32_ldstexclr | ARMv8.0 | signal | 866 | `0x481e7c02` stxrh w30, w2, [x0] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x7f tinyarm=0x1 |
| SMAX_32_minmax_imm | FEAT_CSSC | feature-exec | 1249 | `0x11c203e0` smax w0, wzr, #-128 (ptr-rz, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x0: hw=0x1000010c40 tinyarm=0x90f80 |
| STLXRB_SR32_ldstexclr | ARMv8.0 | signal | 888 | `0x0800fc41` stlxrb w0, w1, [x2] (rand, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x1 |
| UMIN_32U_minmax_imm | FEAT_CSSC | feature-exec | 1244 | `0x11cf54e1` umin w1, w7, #213 (ptr-rz, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x1: hw=0x0 tinyarm=0x3d5010 |
| (unallocated near EON_32_log_shift) | None | unalloc-exec | 1243 | `0x4bee4be8` .inst 0x4bee4be8 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0xfffcd2e4 |
| (unallocated near BICS_32_log_shift) | None | unalloc-exec | 1239 | `0x6bec4c28` .inst 0x6bec4c28 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0xfff78600; nzcv: hw=0x6 tinyarm=0x8 |
| UMAX_32U_minmax_imm | FEAT_CSSC | feature-exec | 1238 | `0x11c560de` umax w30, w6, #88 (fpcr, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x30: hw=0x7f tinyarm=0x167fff |
| STLXR_SR64_ldstexclr | ARMv8.0 | signal | 843 | `0xc80d812f` stlxr w13, x15, [x9] (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x13: hw=0x7 tinyarm=0x1 |
| (unallocated near UMAX_32U_minmax_imm) | None | unalloc-exec | 1231 | `0x11d56cee` .inst 0x11d56cee ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x14: hw=0x1000010fc7 tinyarm=0x55b010 |
| UMIN_64U_minmax_imm | FEAT_CSSC | feature-exec | 1226 | `0x91cd57c0` umin x0, x30, #85 (edge, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x0: hw=0x0 tinyarm=0x80355000 |
| SMIN_32_minmax_imm | FEAT_CSSC | feature-exec | 1224 | `0x11cbfbc0` smin w0, w30, #-2 (fpcr, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x0: hw=0x7f tinyarm=0x2fe07f |
| SMIN_64_minmax_imm | FEAT_CSSC | feature-exec | 1223 | `0x91caa842` smin x2, x2, #-86 (ptr-rz, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x2: hw=0x1000010cc0 tinyarm=0x10002bacc0 |
| STLXR_SR32_ldstexclr | ARMv8.0 | signal | 857 | `0x8817fc20` stlxr w23, w0, [x1] (ptr-rz, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x23: hw=0x10 tinyarm=0x1 |
| STXRB_SR32_ldstexclr | ARMv8.0 | signal | 882 | `0x08194bae` stxrb w25, w14, [x29] (ptr, spec OK): hw SIGSEGV@800, tinyarm SIGILL@804; x25: hw=0x3 tinyarm=0x1 |
| (unallocated near ADD_32_addsub_shift) | None | unalloc-exec | 1216 | `0x0be2a2f6` .inst 0x0be2a2f6 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x22: hw=0x10000111c7 tinyarm=0xcd0 |
| (unallocated near ADDS_32_addsub_shift) | None | unalloc-exec | 1215 | `0x2bf8e60c` .inst 0x2bf8e60c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x12: hw=0x1000010f40 tinyarm=0x334c0; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near BICS_64_log_shift) | None | unalloc-exec | 1213 | `0xebe2cac2` .inst 0xebe2cac2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x2: hw=0x1000010cc0 tinyarm=0xffffcdec7; nzcv: hw=0x6 tinyarm=0x2 |
| (unallocated near ADDS_64_addsub_shift) | None | unalloc-exec | 1211 | `0xabe3e063` .inst 0xabe3e063 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x3: hw=0x1 tinyarm=0x2; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near UMIN_32U_minmax_imm) | None | unalloc-exec | 1204 | `0x51cea43d` .inst 0x51cea43d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x29: hw=0x7 tinyarm=0xffc57000 |
| (unallocated near SMAX_32_minmax_imm) | None | unalloc-exec | 1201 | `0x11e3e0bd` .inst 0x11e3e0bd ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x29: hw=0x7 tinyarm=0x8f8008 |
| FRECPS_asisdsame_only | ARMv8.0 | vreg | 372 | `0x5e3fffc1` frecps s1, s30, s31 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x4001feff tinyarm=0x4001ff00; fpsr: hw=0x10 tinyarm=0x0 |
| (unallocated near ADD_64_addsub_shift) | None | unalloc-exec | 1178 | `0x8be4c84d` .inst 0x8be4c84d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x13: hw=0x7 tinyarm=0x10000541c0 |
| (unallocated near SMIN_32_minmax_imm) | None | unalloc-exec | 1178 | `0x51cba92b` .inst 0x51cba92b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x11: hw=0x20 tinyarm=0xffd16003 |
| FACGE_asisdsame_only | ARMv8.0 | vreg | 18 | `0x7e3fef22` facge s2, s25, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0xffffffff tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| CMHI_asimdsame_only | ARMv8.0 | spec-undef-exec | 1115 | `0x2efe3440` .inst 0x2efe3440 ; undefined (rand, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xffffffffffffffff |
| CMEQ_asimdsame_only | ARMv8.0 | spec-undef-exec | 1114 | `0x2ee28fc2` .inst 0x2ee28fc2 ; undefined (rand, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x0 |
| ADD_asimdsame_only | ARMv8.0 | spec-undef-exec | 1113 | `0x0ee08442` .inst 0x0ee08442 ; undefined (ptr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v2: hw=0xff0180815500fefe00550180fe5555 tinyarm=0x3de0550180fe5555 |
| CMHS_asimdsame_only | ARMv8.0 | spec-undef-exec | 1112 | `0x2ee03f20` .inst 0x2ee03f20 ; undefined (fpcr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v0: hw=0x18000800000ff00007fff0001 tinyarm=0x0 |
| CMGT_asimdsame_only | ARMv8.0 | spec-undef-exec | 1110 | `0x0efe37df` .inst 0x0efe37df ; undefined (rand, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x0 |
| CMGE_asimdsame_only | ARMv8.0 | spec-undef-exec | 1109 | `0x0ef73c1f` .inst 0x0ef73c1f ; undefined (ptr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v31: hw=0xbf8000007f80000040200000477fe000 tinyarm=0xffffffffffffffff |
| ADDP_asimdsame_only | ARMv8.0 | spec-undef-exec | 1108 | `0x0ee1bc1a` .inst 0x0ee1bc1a ; undefined (edge, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v26: hw=0xffff0001ff00ff00800000000000ff00 tinyarm=0x0 |
| USHL_asimdsame_only | ARMv8.0 | spec-undef-exec | 1107 | `0x2ee04401` .inst 0x2ee04401 ; undefined (ptr-rz, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v1: hw=0xffffffffffffffff tinyarm=0x3fffffffffffffff |
| SUB_asimdsame_only | ARMv8.0 | spec-undef-exec | 1107 | `0x2efe87fe` .inst 0x2efe87fe ; undefined (ptr-rz, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x7f557f81fe007ffffe7f01fe7f7f80ff tinyarm=0x2807e0200817f00 |
| CMTST_asimdsame_only | ARMv8.0 | spec-undef-exec | 1104 | `0x0ee18fff` .inst 0x0ee18fff ; undefined (ptr-rz, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v31: hw=0x7fff80007fff00ff00ff80008000ffff tinyarm=0xffffffffffffffff |
| SSHL_asimdsame_only | ARMv8.0 | spec-undef-exec | 1104 | `0x0ee0449f` .inst 0x0ee0449f ; undefined (ptr-rz, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v31: hw=0x7fff80007fff00ff00ff80008000ffff tinyarm=0xdff8000000000000 |
| LDUMINAL_64_memop | FEAT_LSE | feature-exec | 513 | `0xf8e073c1` lduminal x0, x1, [x30] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| CASALH_C32_comswap | FEAT_LSE | feature-exec | 1039 | `0x48fffc0f` casalh wzr, w15, [x0] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMAXAL_32_memop | FEAT_LSE | feature-exec | 521 | `0xb8ff6041` ldumaxal wzr, w1, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDUMAXL_32_memop | FEAT_LSE | feature-exec | 516 | `0xb86d6041` ldumaxl w13, w1, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| FCMGE_asisdsame_only | ARMv8.0 | vreg | 36 | `0x7e26e7e1` fcmge s1, s31, s6 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0xffffffff tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| CASB_C32_comswap | FEAT_LSE | feature-exec | 1038 | `0x08a17e26` casb w1, w6, [x17] (fpcr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| FABD_asisdsame_only | ARMv8.0 | vreg | 348 | `0x7ee1d44c` fabd d12, d2, d1 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v12: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| LDSMAXA_64_memop | FEAT_LSE | feature-exec | 578 | `0xf8a1433f` ldsmaxa x1, xzr, [x25] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSMINL_32_memop | FEAT_LSE | feature-exec | 576 | `0xb86052a2` ldsminl w0, w2, [x21] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSMINA_64_memop | FEAT_LSE | feature-exec | 513 | `0xf8a1539f` ldsmina x1, xzr, [x28] (edge, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMINL_32_memop | FEAT_LSE | feature-exec | 516 | `0xb87f73c0` lduminl wzr, w0, [x30] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSETL_64_memop | FEAT_LSE | feature-exec | 521 | `0xf87f33df` stsetl xzr, [x30] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSETAL_64_memop | FEAT_LSE | feature-exec | 523 | `0xf8ff3082` ldsetal xzr, x2, [x4] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDCLRA_64_memop | FEAT_LSE | feature-exec | 577 | `0xf8a213a1` ldclra x2, x1, [x29] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASAB_C32_comswap | FEAT_LSE | feature-exec | 1035 | `0x08e07c42` casab w0, w2, [x2] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGILL@804, tinyarm SIGILL@804; x0: hw=0xc7 tinyarm=0x1000010c40; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xcc0,0xcc0] |
| LDUMAXA_64_memop | FEAT_LSE | feature-exec | 514 | `0xf8be63c0` ldumaxa x30, x0, [x30] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSET_64_memop | FEAT_LSE | feature-exec | 519 | `0xf8213040` ldset x1, x0, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMAXA_32_memop | FEAT_LSE | feature-exec | 570 | `0xb8bf6002` ldumaxa wzr, w2, [x0] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDCLRA_32_memop | FEAT_LSE | feature-exec | 521 | `0xb8a11020` ldclra w1, w0, [x1] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSETA_64_memop | FEAT_LSE | feature-exec | 577 | `0xf8a0305f` ldseta x0, xzr, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDEORA_64_memop | FEAT_LSE | feature-exec | 580 | `0xf8b2205e` ldeora x18, x30, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMAX_32_memop | FEAT_LSE | feature-exec | 582 | `0xb83e6020` ldumax w30, w0, [x1] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSMAXAL_32_memop | FEAT_LSE | feature-exec | 586 | `0xb8fa413f` ldsmaxal w26, wzr, [x9] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASLH_C32_comswap | FEAT_LSE | feature-exec | 1032 | `0x48a4fc01` caslh w4, w1, [x0] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGILL@804, tinyarm SIGILL@804; x4: hw=0x7c47 tinyarm=0x1000010d40; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xc40,0xc41] |
| LDSMINL_64_memop | FEAT_LSE | feature-exec | 578 | `0xf86051bf` stsminl x0, [x13] (fpcr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDUMIN_64_memop | FEAT_LSE | feature-exec | 584 | `0xf82272ff` stumin x2, [x23] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CAS_C32_comswap | FEAT_LSE | feature-exec | 1031 | `0x88a27e82` cas w2, w2, [x20] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSMAX_32_memop | FEAT_LSE | feature-exec | 525 | `0xb82143de` ldsmax w1, w30, [x30] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDUMAXL_64_memop | FEAT_LSE | feature-exec | 583 | `0xf87e6061` ldumaxl x30, x1, [x3] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSETA_32_memop | FEAT_LSE | feature-exec | 513 | `0xb8a2329f` ldseta w2, wzr, [x20] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDUMAX_64_memop | FEAT_LSE | feature-exec | 509 | `0xf83f6041` ldumax xzr, x1, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDEOR_32_memop | FEAT_LSE | feature-exec | 585 | `0xb8222160` ldeor w2, w0, [x11] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDCLR_32_memop | FEAT_LSE | feature-exec | 589 | `0xb83913d0` ldclr w25, w16, [x30] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASAL_C32_comswap | FEAT_LSE | feature-exec | 1030 | `0x88e1ffea` casal w1, w10, [sp] (edge, spec FEATURE:FEAT_LSE): hw SIGILL@804, tinyarm SIGILL@804; x1: hw=0x77583d06 tinyarm=0x8000; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xd00,0xd03] |
| CAS_C64_comswap | FEAT_LSE | feature-exec | 1030 | `0xc8af7fd8` cas x15, x24, [x30] (ptr, spec FEATURE:FEAT_LSE): hw SIGILL@804, tinyarm SIGILL@804; x15: hw=0xddba974c2906e3d8 tinyarm=0x2; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x13c0,0x13c7] |
| LDCLRL_32_memop | FEAT_LSE | feature-exec | 578 | `0xb86010a2` ldclrl w0, w2, [x5] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDEORL_32_memop | FEAT_LSE | feature-exec | 524 | `0xb87b205e` ldeorl w27, w30, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSMAXL_32_memop | FEAT_LSE | feature-exec | 584 | `0xb87e42a4` ldsmaxl w30, w4, [x21] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASAL_C64_comswap | FEAT_LSE | feature-exec | 1029 | `0xc8ffffc0` casal xzr, x0, [x30] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDEORL_64_memop | FEAT_LSE | feature-exec | 587 | `0xf86021e0` ldeorl x0, x0, [x15] (edge, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSMAXAL_64_memop | FEAT_LSE | feature-exec | 512 | `0xf8e24101` ldsmaxal x2, x1, [x8] (edge, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| CASAH_C32_comswap | FEAT_LSE | feature-exec | 1029 | `0x48e07fc8` casah w0, w8, [x30] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGILL@804, tinyarm SIGILL@804; x0: hw=0xe3d8 tinyarm=0x1000010c40; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x13c0,0x13c1] |
| LDUMAXAL_64_memop | FEAT_LSE | feature-exec | 570 | `0xf8fe6042` ldumaxal x30, x2, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDCLRAL_64_memop | FEAT_LSE | feature-exec | 515 | `0xf8ff1042` ldclral xzr, x2, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMINL_64_memop | FEAT_LSE | feature-exec | 573 | `0xf86b7001` lduminl x11, x1, [x0] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMINA_32_memop | FEAT_LSE | feature-exec | 572 | `0xb8a17042` ldumina w1, w2, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDCLRL_64_memop | FEAT_LSE | feature-exec | 521 | `0xf861125f` stclrl x1, [x18] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDEOR_64_memop | FEAT_LSE | feature-exec | 519 | `0xf822203e` ldeor x2, x30, [x1] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASL_C32_comswap | FEAT_LSE | feature-exec | 1027 | `0x88befffb` casl w30, w27, [sp] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LDSET_32_memop | FEAT_LSE | feature-exec | 580 | `0xb83f31e0` ldset wzr, w0, [x15] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| CASALB_C32_comswap | FEAT_LSE | feature-exec | 1027 | `0x08e0fc3e` casalb w0, w30, [x1] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSMAX_64_memop | FEAT_LSE | feature-exec | 581 | `0xf83e4046` ldsmax x30, x6, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSETL_32_memop | FEAT_LSE | feature-exec | 583 | `0xb87f323e` ldsetl wzr, w30, [x17] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSMAXL_64_memop | FEAT_LSE | feature-exec | 573 | `0xf87e40be` ldsmaxl x30, x30, [x5] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDCLR_64_memop | FEAT_LSE | feature-exec | 511 | `0xf83e12df` stclr x30, [x22] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSMINAL_32_memop | FEAT_LSE | feature-exec | 505 | `0xb8fe53dc` ldsminal w30, w28, [x30] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| CASA_C32_comswap | FEAT_LSE | feature-exec | 1026 | `0x88e07fc8` casa w0, w8, [x30] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSMAXA_32_memop | FEAT_LSE | feature-exec | 574 | `0xb8a84021` ldsmaxa w8, w1, [x1] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSMINA_32_memop | FEAT_LSE | feature-exec | 574 | `0xb8be5260` ldsmina w30, w0, [x19] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDSETAL_32_memop | FEAT_LSE | feature-exec | 576 | `0xb8fe305f` ldsetal w30, wzr, [x2] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASL_C64_comswap | FEAT_LSE | feature-exec | 1026 | `0xc8befdbe` casl x30, x30, [x13] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| FRSQRTS_asisdsame_only | ARMv8.0 | vreg | 378 | `0x5efefc40` frsqrts d0, d2, d30 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7fefffffffffffff tinyarm=0x7ff0000000000000; fpsr: hw=0x14 tinyarm=0x0 |
| (unallocated near STR_D_ldst_regoff) | None | unalloc-exec | 1025 | `0xfcacb1a1` .inst 0xfcacb1a1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| LDSMINAL_64_memop | FEAT_LSE | feature-exec | 579 | `0xf8ff503f` ldsminal xzr, xzr, [x1] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDEORAL_32_memop | FEAT_LSE | feature-exec | 581 | `0xb8e2203e` ldeoral w2, w30, [x1] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASLB_C32_comswap | FEAT_LSE | feature-exec | 1024 | `0x08b6feee` caslb w22, w14, [x23] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDUMINA_64_memop | FEAT_LSE | feature-exec | 503 | `0xf8a07022` ldumina x0, x2, [x1] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDCLRAL_32_memop | FEAT_LSE | feature-exec | 582 | `0xb8f61020` ldclral w22, w0, [x1] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASA_C64_comswap | FEAT_LSE | feature-exec | 1023 | `0xc8e07c3f` casa x0, xzr, [x1] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| CASH_C32_comswap | FEAT_LSE | feature-exec | 1022 | `0x48a27c42` cash w2, w2, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDSMIN_64_memop | FEAT_LSE | feature-exec | 571 | `0xf83f5001` ldsmin xzr, x1, [x0] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDEORA_32_memop | FEAT_LSE | feature-exec | 566 | `0xb8bf205e` ldeora wzr, w30, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDUMIN_32_memop | FEAT_LSE | feature-exec | 573 | `0xb82273c7` ldumin w2, w7, [x30] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDUMINAL_32_memop | FEAT_LSE | feature-exec | 578 | `0xb8e07068` lduminal w0, w8, [x3] (ptr, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| FMULX_asisdsame_only | ARMv8.0 | vreg | 372 | `0x5e30dfe0` fmulx s0, s31, s16 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x0 tinyarm=0x3fabacfd; fpsr: hw=0x80 tinyarm=0x0 |
| LDSMIN_32_memop | FEAT_LSE | feature-exec | 582 | `0xb83f5022` ldsmin wzr, w2, [x1] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDR_D_ldst_regoff) | None | unalloc-exec | 1018 | `0xdc6ebb99` .inst 0xdc6ebb99 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LDEORAL_64_memop | FEAT_LSE | feature-exec | 564 | `0xf8e1201f` ldeoral x1, xzr, [x0] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| FACGT_asisdsame_only | ARMv8.0 | vreg | 18 | `0x7ea1efeb` facgt s11, s31, s1 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v11: hw=0x0 tinyarm=0xffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near SMIN_64_minmax_imm) | None | unalloc-exec | 1000 | `0xb1c8fd13` .inst 0xb1c8fd13 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x19: hw=0x1 tinyarm=0x100024fe40; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near ADD_32_addsub_imm) | None | unalloc-exec | 997 | `0x11f2757c` .inst 0x11f2757c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x28: hw=0x1000011340 tinyarm=0xc9d020 |
| FCMGT_asisdsame_only | ARMv8.0 | vreg | 12 | `0x7ebfe43f` fcmgt s31, s1, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x0 tinyarm=0xffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near SYSP_CR_syspairinstrs) | None | unalloc-exec | 990 | `0xd5cd85b1` .inst 0xd5cd85b1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near UMAX_64U_minmax_imm) | None | unalloc-exec | 985 | `0x91d460bb` .inst 0x91d460bb ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x27: hw=0x20 tinyarm=0x518008 |
| (unallocated near SMAX_64_minmax_imm) | None | unalloc-exec | 983 | `0x91d1cfe4` .inst 0x91d1cfe4 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x4: hw=0x1000010d40 tinyarm=0x1000484200 |
| LDXP_LP64_ldstexclp | ARMv8.0 | signal | 748 | `0xc87649bd` ldxp x29, x18, [x13] (ptr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| (unallocated near MSR_SR_systemmove) | None | unalloc-exec | 972 | `0xd597c2f3` .inst 0xd597c2f3 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near MSRR_SR_systemmovepr) | None | unalloc-exec | 968 | `0xd5dce2c4` .inst 0xd5dce2c4 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDXRH_LR32_ldstexclr) | None | unalloc-exec | 958 | `0x684e333a` .inst 0x684e333a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near UMIN_64U_minmax_imm) | None | unalloc-exec | 957 | `0x91eeef5d` .inst 0x91eeef5d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x29: hw=0x7 tinyarm=0x1000bcc2c0 |
| (unallocated near MOVZ_32_movewide) | None | unalloc-exec | 949 | `0x53a27e32` .inst 0x53a27e32 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x18: hw=0x10000110c0 tinyarm=0x0 |
| (unallocated near BFM_32M_bitfield) | None | unalloc-exec | 938 | `0x33a5549d` .inst 0x33a5549d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x29: hw=0x7 tinyarm=0x86a0000 |
| (unallocated near SYS_CR_systeminstrs) | None | unalloc-exec | 924 | `0xd503be2a` msr s0_3_c11_c14_1, x10 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near MRS_RS_systemmove) | None | unalloc-exec | 921 | `0xd5b25fff` .inst 0xd5b25fff ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LDAXP_LP64_ldstexclp | ARMv8.0 | signal | 716 | `0xc87ffc5e` ldaxp x30, xzr, [x2] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDAXRH_LR32_ldstexclr) | None | unalloc-exec | 907 | `0x6841ffb2` .inst 0x6841ffb2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FMAXP_asimdsame_only | ARMv8.0 | vreg | 420 | `0x6e22f7e3` fmaxp v3.4s, v31.4s, v2.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v3: hw=0x7fc0000055fe800055fe5580 tinyarm=0xffffffff55fe800055fe5580; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near STLLR_SL32_ldstord) | None | unalloc-exec | 815 | `0x88a5018c` .inst 0x88a5018c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xf40,0xf43] |
| (unallocated near LDLAR_LR64_ldstord) | None | unalloc-exec | 813 | `0xc8f9258b` .inst 0xc8f9258b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xf40,0xf47] |
| (unallocated near LDLAR_LR32_ldstord) | None | unalloc-exec | 808 | `0x88fb6b87` .inst 0x88fb6b87 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1340,0x1343] |
| (unallocated near STLR_SL32_ldstord) | None | unalloc-exec | 808 | `0x88a0cc81` .inst 0x88a0cc81 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xd40,0xd43] |
| (unallocated near STLRH_SL32_ldstord) | None | unalloc-exec | 804 | `0x48b2a016` .inst 0x48b2a016 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xc40,0xc41] |
| (unallocated near STLLRH_SL32_ldstord) | None | unalloc-exec | 801 | `0x48b446ec` .inst 0x48b446ec ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near STLLR_SL64_ldstord) | None | unalloc-exec | 796 | `0xc8b54d0b` .inst 0xc8b54d0b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xe40,0xe47] |
| (unallocated near LDAR_LR64_ldstord) | None | unalloc-exec | 795 | `0xc8f08884` .inst 0xc8f08884 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xd40,0xd47] |
| (unallocated near STLRB_SL32_ldstord) | None | unalloc-exec | 782 | `0x08b9f357` .inst 0x08b9f357 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x12c0,0x12c0] |
| (unallocated near LDARB_LR32_ldstord) | None | unalloc-exec | 774 | `0x08f4f0b1` .inst 0x08f4f0b1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDLARB_LR32_ldstord) | None | unalloc-exec | 774 | `0x08f67124` .inst 0x08f67124 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near STLR_SL64_ldstord) | None | unalloc-exec | 773 | `0xc8bed8ee` .inst 0xc8bed8ee ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near STLLRB_SL32_ldstord) | None | unalloc-exec | 770 | `0x08a464d5` .inst 0x08a464d5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xdc7,0xdc7] |
| (unallocated near LDARH_LR32_ldstord) | None | unalloc-exec | 770 | `0x48fbad5e` .inst 0x48fbad5e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xec0,0xec1] |
| (unallocated near LDLARH_LR32_ldstord) | None | unalloc-exec | 756 | `0x48ee2940` .inst 0x48ee2940 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xec0,0xec1] |
| FMAXNMP_asimdsame_only | ARMv8.0 | vreg | 318 | `0x6e22c401` fmaxnmp v1.4s, v0.4s, v2.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc000000000000000ff0000 tinyarm=0xffffffff0000000100ff0000; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDAR_LR32_ldstord) | None | unalloc-exec | 735 | `0x88fb96f9` .inst 0x88fb96f9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FMIN_asimdsame_only | ARMv8.0 | vreg | 552 | `0x4ebff7de` fmin v30.4s, v30.4s, v31.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x4003800fe557bff8000000080000000 tinyarm=0x4003800fe557bff80000000805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| FMINP_asimdsame_only | ARMv8.0 | vreg | 588 | `0x6ea1f61e` fminp v30.4s, v16.4s, v1.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000000000007fc000007fc00000 tinyarm=0xffffffff000000007fff0000ffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| STLLRB_SL32_ldstord | FEAT_LOR | feature-exec | 695 | `0x08901b79` stllrb w25, [x27] (ptr, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| FMAX_asimdsame_only | ARMv8.0 | vreg | 456 | `0x0e3ff441` fmax v1.2s, v2.2s, v31.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| FCCMP_D_floatccmp | ARMv8.0 | nzcv | 192 | `0x1e61a7cf` fccmp d30, d1, #0xf, ge // ge = tcont (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| FCCMP_S_floatccmp | ARMv8.0 | nzcv | 111 | `0x1e2187e4` fccmp s31, s1, #0x4, hi // hi = pmore (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| LDLARB_LR32_ldstord | FEAT_LOR | feature-exec | 680 | `0x08dd432a` ldlarb w10, [x25] (ptr, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDLAR_LR64_ldstord | FEAT_LOR | feature-exec | 667 | `0xc8df6c5f` ldlar xzr, [x2] (rand, spec FEATURE:FEAT_LOR): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STLLRH_SL32_ldstord | FEAT_LOR | feature-exec | 661 | `0x489e1bb3` stllrh w19, [x29] (ptr, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| STLLR_SL64_ldstord | FEAT_LOR | feature-exec | 657 | `0xc8950b7d` stllr x29, [x27] (ptr, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDLAR_LR32_ldstord | FEAT_LOR | feature-exec | 656 | `0x88c915ea` ldlar w10, [x15] (ptr, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| FCVTN_asimdmisc_N | ARMv8.0 | vreg | 180 | `0x0e21691e` fcvtn v30.4h, v8.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0xfbff7e007e00 tinyarm=0xfc007ff8fffb; fpsr: hw=0x94 tinyarm=0x0 |
| SCVTF_D64_float2fix | ARMv8.0 | vreg | 108 | `0x9e42cda1` scvtf d1, x13, #13 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x4305555555555556 tinyarm=0x4305555555555555; fpsr: hw=0x10 tinyarm=0x0 |
| STLLR_SL32_ldstord | FEAT_LOR | feature-exec | 636 | `0x889d7de1` stllr w1, [x15] (ptr, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST3_asisdlsop_H3_i3h | ARMv8.0 | spec-undef-exec | 606 | `0x4d9f7b35` st3 {v21.h-v23.h}[7], [x25], #6 (edge, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST3_asisdlsop_H3_i3h | ARMv8.0 | signal | 28 | `0x0d9f73e2` st3 {v2.h-v4.h}[2], [sp], #6 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110e; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110d] |
| ST2_asisdlsop_H2_i2h | ARMv8.0 | spec-undef-exec | 605 | `0x4dbf5853` st2 {v19.h-v20.h}[7], [x2], #4 (rand, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST2_asisdlsop_H2_i2h | ARMv8.0 | signal | 28 | `0x0dbf43fe` st2 {v30.h-v31.h}[0], [sp], #4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110c; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| FDIV_D_floatdp2 | ARMv8.0 | vreg | 174 | `0x1e7f18a0` fdiv d0, d5, d31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0xa9e0e0f60ba21ac6 tinyarm=0xa9e0e0f60ba21ac7; fpsr: hw=0x10 tinyarm=0x0 |
| LDADDL_64_memop | FEAT_LSE | feature-exec | 621 | `0xf8740032` ldaddl x20, x18, [x1] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| SWPL_32_memop | FEAT_LSE | feature-exec | 619 | `0xb87e81e1` swpl w30, w1, [x15] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDADD_64_memop | FEAT_LSE | feature-exec | 617 | `0xf83e0042` ldadd x30, x2, [x2] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| SWPAL_32_memop | FEAT_LSE | feature-exec | 616 | `0xb8fe817e` swpal w30, w30, [x11] (ptr-rz, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDADDAL_64_memop | FEAT_LSE | feature-exec | 614 | `0xf8e20000` ldaddal x2, x0, [x0] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDADD_32_memop | FEAT_LSE | feature-exec | 612 | `0xb827023f` stadd w7, [x17] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| UCVTF_D64_float2fix | ARMv8.0 | vreg | 102 | `0x9e43011e` ucvtf d30, x8, #64 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x3fd5555555555556 tinyarm=0x3fd5555555555555; fpsr: hw=0x10 tinyarm=0x0 |
| SWP_64_memop | FEAT_LSE | feature-exec | 612 | `0xf83e80f0` swp x30, x16, [x7] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDADDA_32_memop | FEAT_LSE | feature-exec | 611 | `0xb8a0005f` ldadda w0, wzr, [x2] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| SWPL_64_memop | FEAT_LSE | feature-exec | 603 | `0xf86483c5` swpl x4, x5, [x30] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDLARH_LR32_ldstord | FEAT_LOR | feature-exec | 598 | `0x48db7c2b` ldlarh w11, [x1] (ptr-rz, spec FEATURE:FEAT_LOR): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST64BV0_64_memop | FEAT_LS64_ACCDATA | feature-exec | 594 | `0xf821a3df` st64bv0 x1, xzr, [x30] (fpcr, spec FEATURE:FEAT_LS64_ACCDATA): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| LD1_asisdlsop_H1_i1h | ARMv8.0 | spec-undef-exec | 561 | `0x4ddf5bf7` ld1 {v23.h}[7], [sp], #2 (rand, spec UNDEFINED): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110a; v23: hw=0x7c00fe553800fe553800fc003800bc00 tinyarm=0x4922fe553800fe553800fc003800bc00 |
| LD1_asisdlsop_H1_i1h | ARMv8.0 | signal | 28 | `0x4ddf53ff` ld1 {v31.h}[6], [sp], #2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110a; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x380049220001bc00fe5538003c0003ff |
| LD2_asisdlsop_H2_i2h | ARMv8.0 | spec-undef-exec | 559 | `0x0dff5b01` ld2 {v1.h-v2.h}[3], [x24], #4 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD2_asisdlsop_H2_i2h | ARMv8.0 | signal | 28 | `0x0dff53e2` ld2 {v2.h-v3.h}[2], [sp], #4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110c; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffff00000000ffff492200000001 |
| LD4_asisdlsop_H4_i4h | ARMv8.0 | spec-undef-exec | 558 | `0x4dff7a61` ld4 {v1.h-v4.h}[7], [x19], #8 (ptr-rz, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD4_asisdlsop_H4_i4h | ARMv8.0 | signal | 28 | `0x4dff73e2` ld4 {v2.h-v5.h}[6], [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fff492200000000ffffffff00000001 |
| FMUL_D_floatdp2 | ARMv8.0 | vreg | 162 | `0x1e7f0bdf` fmul d31, d30, d31 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0xbf8e85f7018a7507 tinyarm=0xbf8e85f7018a7508; fpsr: hw=0x10 tinyarm=0x0 |
| FDIV_S_floatdp2 | ARMv8.0 | vreg | 222 | `0x1e281bd3` fdiv s19, s30, s8 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v19: hw=0x7f7fffff tinyarm=0x7f800000; fpsr: hw=0x14 tinyarm=0x0 |
| FADD_D_floatdp2 | ARMv8.0 | vreg | 192 | `0x1e782820` fadd d0, d1, d24 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7ff8000000000000 tinyarm=0x7fff7fffff00ff00 |
| FMINNM_asimdsame_only | ARMv8.0 | vreg | 372 | `0x0ea2c440` fminnm v0.2s, v2.2s, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| FNMUL_D_floatdp2 | ARMv8.0 | vreg | 162 | `0x1e628b7e` fnmul d30, d27, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0xfff8000000000000 tinyarm=0xffffffffffffffff |
| SWPAL_64_memop | FEAT_LSE | feature-exec | 551 | `0xf8ff8013` swpal xzr, x19, [x0] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| SWPA_64_memop | FEAT_LSE | feature-exec | 548 | `0xf8a18056` swpa x1, x22, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDADDAL_32_memop | FEAT_LSE | feature-exec | 548 | `0xb8e20280` ldaddal w2, w0, [x20] (edge, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDADDA_64_memop | FEAT_LSE | feature-exec | 547 | `0xf8a202df` ldadda x2, xzr, [x22] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| SWP_32_memop | FEAT_LSE | feature-exec | 546 | `0xb820803f` swp w0, wzr, [x1] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDADDL_32_memop | FEAT_LSE | feature-exec | 546 | `0xb8730042` ldaddl w19, w2, [x2] (rand, spec FEATURE:FEAT_LSE): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| SWPA_32_memop | FEAT_LSE | feature-exec | 542 | `0xb8a1800c` swpa w1, w12, [x0] (fpcr, spec FEATURE:FEAT_LSE): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| ST1_asisdlsop_H1_i1h | ARMv8.0 | spec-undef-exec | 512 | `0x0d9f4854` st1 {v20.h}[1], [x2], #2 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST1_asisdlsop_H1_i1h | ARMv8.0 | signal | 28 | `0x4d9f53e1` st1 {v1.h}[6], [sp], #2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110a; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| (unallocated near LDRSH_64_ldst_immpost) | None | unalloc-exec | 539 | `0xf89a17bd` .inst 0xf89a17bd ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x29: hw=0x7 tinyarm=0xffffffffffffffa8 |
| (unallocated near LDR_D_ldst_immpre) | None | unalloc-exec | 538 | `0xdc494ea9` .inst 0xdc494ea9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST4_asisdlsop_H4_i4h | ARMv8.0 | spec-undef-exec | 510 | `0x0dbf7802` st4 {v2.h-v5.h}[3], [x0], #8 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST4_asisdlsop_H4_i4h | ARMv8.0 | signal | 28 | `0x4dbf63e1` st4 {v1.h-v4.h}[4], [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD3_asisdlsop_H3_i3h | ARMv8.0 | spec-undef-exec | 509 | `0x4ddf6842` ld3 {v2.h-v4.h}[5], [x2], #6 (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD3_asisdlsop_H3_i3h | ARMv8.0 | signal | 28 | `0x4ddf73e2` ld3 {v2.h-v4.h}[6], [sp], #6 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110e; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fff492200000000ffffffff00000001 |
| FMINNMP_asimdsame_only | ARMv8.0 | vreg | 402 | `0x2ebec45f` fminnmp v31.2s, v2.2s, v30.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x800000007fc00000 tinyarm=0x80000000ffffffff |
| FNMUL_S_floatdp2 | ARMv8.0 | vreg | 204 | `0x1e3e885b` fnmul s27, s2, s30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v27: hw=0xffc00000 tinyarm=0x7fffffff |
| FCVTMS_asimdmisc_R | ARMv8.0 | vreg | 24 | `0x0e21bbfe` fcvtms v30.2s, v31.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fffffff00000000 tinyarm=0x7fffffffffffffff; fpsr: hw=0x81 tinyarm=0x0 |
| FSUB_D_floatdp2 | ARMv8.0 | vreg | 150 | `0x1e613bde` fsub d30, d30, d1 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x8000000000000000 tinyarm=0x800000007c00bc00; fpsr: hw=0x80 tinyarm=0x0 |
| FCVTPU_asimdmisc_R | ARMv8.0 | vreg | 12 | `0x6ea1a80f` fcvtpu v15.4s, v0.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v15: hw=0x100000000 tinyarm=0x1000000000000000100000000; fpsr: hw=0x91 tinyarm=0x0 |
| FCVTPS_asimdmisc_R | ARMv8.0 | vreg | 24 | `0x4ea1a9a1` fcvtps v1.4s, v13.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x0 tinyarm=0x10000000000000000; fpsr: hw=0x80 tinyarm=0x0 |
| FMAXNM_asimdsame_only | ARMv8.0 | vreg | 222 | `0x4e62c7c2` fmaxnm v2.2d, v30.2d, v2.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x4003800fe557bff8000000000000000 tinyarm=0x4003800fe557bff800000007c00bc00; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near STUR_D_ldst_unscaled) | None | unalloc-exec | 511 | `0xdc1b5122` .inst 0xdc1b5122 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FMUL_S_floatdp2 | ARMv8.0 | vreg | 246 | `0x1e220bc1` fmul s1, s30, s2 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0xff7fffff tinyarm=0xff800000; fpsr: hw=0x14 tinyarm=0x0 |
| (unallocated near LDR_Q_loadlit) | None | unalloc-exec | 510 | `0xbce671b9` ldfminnmal s6, s25, [x13] (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near STR_D_ldst_immpre) | None | unalloc-exec | 509 | `0xdc08ce0f` .inst 0xdc08ce0f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDR_64_ldst_immpost) | None | unalloc-exec | 506 | `0xf8d5b545` .inst 0xf8d5b545 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x10: hw=0x1000010ec0 tinyarm=0x1000010e1b |
| (unallocated near CSNEG_64_condsel) | None | unalloc-exec | 505 | `0xfa8a3576` .inst 0xfa8a3576 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x22: hw=0x10000111c7 tinyarm=0xffffffeffffef140 |
| ST64BV_64_memop | FEAT_LS64_V | feature-exec | 504 | `0xf820b002` st64bv x0, x2, [x0] (fpcr, spec FEATURE:FEAT_LS64_V): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CSINC_32_condsel) | None | unalloc-exec | 502 | `0x3a92f7d5` .inst 0x3a92f7d5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x21: hw=0x8 tinyarm=0x113c0 |
| (unallocated near LDTR_64_ldst_unpriv) | None | unalloc-exec | 491 | `0xf8cf3a18` .inst 0xf8cf3a18 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near STZ2G_64Spre_ldsttags) | None | unalloc-exec | 490 | `0xf9e90c7f` .inst 0xf9e90c7f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near STZ2G_64Soffset_ldsttags) | None | unalloc-exec | 490 | `0xf9ff6912` .inst 0xf9ff6912 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LD1_asisdlsop_BX1_r1b | ARMv8.0 | signal | 480 | `0x0dc107fe` ld1 {v30.b}[1], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x43f00000000000007fefffffffff22ff |
| LD4_asisdlsop_BX4_r4b | ARMv8.0 | signal | 480 | `0x4de23bfe` ld4 {v30.b-v1.b}[14], [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f6c7ffe555580808155000155ff7f80 |
| ST1_asisdlsop_BX1_r1b | ARMv8.0 | signal | 480 | `0x0d830ff1` st1 {v17.b}[3], [sp], x3 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x4e2ba7ef9cc02904; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LD3_asisdlsop_BX3_r3b | ARMv8.0 | signal | 480 | `0x0dce2be2` ld3 {v2.b-v4.b}[2], [sp], x14 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5032029b4f1a172c; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffff00000000ffffffff00220001 |
| ST2_asisdlsop_BX2_r2b | ARMv8.0 | signal | 480 | `0x0db10fff` st2 {v31.b-v0.b}[3], [sp], x17 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x8cafb590c02f2cae; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| ST4_asisdlsop_BX4_r4b | ARMv8.0 | signal | 480 | `0x0da02fe2` st4 {v2.b-v5.b}[3], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LD2_asisdlsop_BX2_r2b | ARMv8.0 | signal | 480 | `0x0df717e0` ld2 {v0.b-v1.b}[5], [sp], x23 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5d937e3118668ce4; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe555580808155220155ff7f80 |
| ST3_asisdlsop_BX3_r3b | ARMv8.0 | signal | 480 | `0x4d9837fe` st3 {v30.b-v0.b}[13], [sp], x24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x8411eb585c46ade3; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110a] |
| (unallocated near CSINV_64_condsel) | None | unalloc-exec | 479 | `0xfa81c279` .inst 0xfa81c279 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x25: hw=0x3 tinyarm=0xffffffffffffffff |
| (unallocated near STLUR_D_ldapstl_simd) | None | unalloc-exec | 473 | `0xdc10382f` .inst 0xdc10382f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CSINC_64_condsel) | None | unalloc-exec | 472 | `0xba815797` .inst 0xba815797 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x23: hw=0x10 tinyarm=0x1000011340 |
| (unallocated near STZ2G_64Spost_ldsttags) | None | unalloc-exec | 470 | `0xf9e327a9` .inst 0xf9e327a9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| STP_S_ldstpair_pre | ARMv8.0 | signal | 468 | `0x2db0ffff` stp s31, s31, [sp, #-124]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001108c; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x108c,0x1093] |
| STP_D_ldstpair_pre | ARMv8.0 | signal | 468 | `0x6daafbe2` stp d2, d30, [sp, #-344]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010fb0; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xfb0,0xfbf] |
| STP_Q_ldstpair_post | ARMv8.0 | signal | 468 | `0xacab2fec` stp q12, q11, [sp], #-672 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010e68; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| STP_64_ldstpair_off | ARMv8.0 | signal | 468 | `0xa91543e1` stp x1, x16, [sp, #336] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1258,0x1267] |
| STNP_D_ldstnapair_offs | ARMv8.0 | signal | 468 | `0x6c347fff` stnp d31, d31, [sp, #-192] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1048,0x1057] |
| STP_32_ldstpair_off | ARMv8.0 | signal | 468 | `0x293f7fff` stp wzr, wzr, [sp, #-8] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1100,0x1107] |
| STP_S_ldstpair_post | ARMv8.0 | signal | 468 | `0x2ca07ffe` stp s30, s31, [sp], #-256 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011008; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| STNP_S_ldstnapair_offs | ARMv8.0 | signal | 468 | `0x2c1ffff4` stnp s20, s31, [sp, #252] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1204,0x120b] |
| STP_D_ldstpair_off | ARMv8.0 | signal | 468 | `0x6d2403e1` stp d1, d0, [sp, #-448] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xf48,0xf57] |
| STP_Q_ldstpair_off | ARMv8.0 | signal | 468 | `0xad3f87f9` stp q25, q1, [sp, #-16] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x10f8,0x1117] |
| STNP_64_ldstnapair_offs | ARMv8.0 | signal | 468 | `0xa81203e1` stnp x1, x0, [sp, #288] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1228,0x1237] |
| STP_D_ldstpair_post | ARMv8.0 | signal | 468 | `0x6ca073fe` stp d30, d28, [sp], #-512 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010f08; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| (unallocated near LDUR_D_ldst_unscaled) | None | unalloc-exec | 465 | `0xdc455036` .inst 0xdc455036 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FADD_S_floatdp2 | ARMv8.0 | vreg | 204 | `0x1e26283e` fadd s30, s1, s6 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x0 tinyarm=0xbc00; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDAPUR_D_ldapstl_simd) | None | unalloc-exec | 462 | `0xdc5dfbcb` .inst 0xdc5dfbcb ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FCMEQ_asimdsame_only | ARMv8.0 | vreg | 90 | `0x4e30e441` fcmeq v1.4s, v2.4s, v16.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0xffffffff0000000000000000 tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| ST4_asisdlso_H4_4h | ARMv8.0 | spec-undef-exec | 436 | `0x0d20785f` st4 {v31.h-v2.h}[3], [x2] (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST4_asisdlso_H4_4h | ARMv8.0 | signal | 24 | `0x4d2063e0` st4 {v0.h-v3.h}[4], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD2_asisdlso_H2_2h | ARMv8.0 | spec-undef-exec | 435 | `0x4d60585b` ld2 {v27.h-v28.h}[7], [x2] (edge, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD2_asisdlso_H2_2h | ARMv8.0 | signal | 24 | `0x0d6043fe` ld2 {v30.h-v31.h}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x43f00000000000007fefffffffff4922; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x380004000001bc00fe5538003c00b36c |
| LD1_asisdlso_H1_1h | ARMv8.0 | spec-undef-exec | 434 | `0x4d405841` ld1 {v1.h}[7], [x2] (rand, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD1_asisdlso_H1_1h | ARMv8.0 | signal | 24 | `0x4d4053ff` ld1 {v31.h}[6], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x380049220001bc00fe5538003c0003ff |
| ST2_asisdlso_H2_2h | ARMv8.0 | spec-undef-exec | 433 | `0x4d205bde` st2 {v30.h-v31.h}[7], [x30] (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST2_asisdlso_H2_2h | ARMv8.0 | signal | 24 | `0x0d2043fe` st2 {v30.h-v31.h}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LD3_asisdlso_H3_3h | ARMv8.0 | spec-undef-exec | 433 | `0x4d4069fe` ld3 {v30.h-v0.h}[5], [x15] (rand, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD3_asisdlso_H3_3h | ARMv8.0 | signal | 24 | `0x0d4073e0` ld3 {v0.h-v2.h}[2], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe555580808155492255ff7f80; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff000000ffb36cffffff00 |
| (unallocated near CSINV_32_condsel) | None | unalloc-exec | 457 | `0x7a8fe158` .inst 0x7a8fe158 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x10ec0 |
| ST3_asisdlso_H3_3h | ARMv8.0 | spec-undef-exec | 433 | `0x4d00785f` st3 {v31.h-v1.h}[7], [x2] (fpcr, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST3_asisdlso_H3_3h | ARMv8.0 | signal | 24 | `0x0d0073e1` st3 {v1.h-v3.h}[2], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110d] |
| (unallocated near CSNEG_32_condsel) | None | unalloc-exec | 456 | `0x7a93345c` .inst 0x7a93345c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x28: hw=0x1000011340 tinyarm=0xffffffff |
| (unallocated near CSEL_64_condsel) | None | unalloc-exec | 450 | `0xba83c235` .inst 0xba83c235 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x21: hw=0x8 tinyarm=0x1 |
| LDAXP_LP32_ldstexclp | ARMv8.0 | signal | 217 | `0x887f845e` ldaxp w30, w1, [x2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_32_ldst_immpost | ARMv8.0 | signal | 84 | `0xb81fe7e2` str w2, [sp], #-2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011106; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| FSQRT_asimdmisc_R | ARMv8.0 | vreg | 120 | `0x6ea1f842` fsqrt v2.4s, v2.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| (unallocated near CSEL_32_condsel) | None | unalloc-exec | 444 | `0x3a997318` .inst 0x3a997318 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x11240 |
| (unallocated near LDRSH_64_ldst_immpre) | None | unalloc-exec | 442 | `0xf8964d0d` .inst 0xf8964d0d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0x1000010da4 |
| (unallocated near LDR_64_ldst_immpre) | None | unalloc-exec | 441 | `0xf8c4afdf` .inst 0xf8c4afdf ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x30: hw=0x10000113c0 tinyarm=0x100001140a |
| LDXP_LP32_ldstexclp | ARMv8.0 | signal | 217 | `0x887f7c01` ldxp w1, wzr, [x0] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| FSUB_S_floatdp2 | ARMv8.0 | vreg | 174 | `0x1e21385e` fsub s30, s2, s1 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0xffffffff |
| UCVTF_asimdmisc_R | ARMv8.0 | vreg | 108 | `0x6e61d800` ucvtf v0.2d, v0.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x41f8000800000000436fe0000fffe001 tinyarm=0x41f8000800000000436fe0000fffe000; fpsr: hw=0x10 tinyarm=0x0 |
| STP_Q_ldstpair_pre | ARMv8.0 | signal | 432 | `0xada00bfe` stp q30, q2, [sp, #-1024]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000010d08; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xd08,0xd27] |
| STNP_32_ldstnapair_offs | ARMv8.0 | signal | 432 | `0x281f87fe` stnp w30, w1, [sp, #252] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1204,0x120b] |
| STP_S_ldstpair_off | ARMv8.0 | signal | 432 | `0x2d1fffe2` stp s2, s31, [sp, #252] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1204,0x120b] |
| ST1_asisdlso_H1_1h | ARMv8.0 | spec-undef-exec | 386 | `0x4d005841` st1 {v1.h}[7], [x2] (rand, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| ST1_asisdlso_H1_1h | ARMv8.0 | signal | 24 | `0x4d0043e1` st1 {v1.h}[4], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| LD4_asisdlso_H4_4h | ARMv8.0 | spec-undef-exec | 385 | `0x0d6079c8` ld4 {v8.h-v11.h}[3], [x14] (edge, spec UNDEFINED): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LD4_asisdlso_H4_4h | ARMv8.0 | signal | 24 | `0x4d6063e1` ld4 {v1.h-v4.h}[4], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff492200ff8000ffffff00; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffff0000b36cffffffff00000001 |
| STNP_Q_ldstnapair_offs | ARMv8.0 | signal | 396 | `0xac0d7fe1` stnp q1, q31, [sp, #416] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x12a8,0x12c7] |
| FRSQRTE_asimdmisc_R | ARMv8.0 | vreg | 84 | `0x6ee1dbc0` frsqrte v0.2d, v30.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x5de6800000000000fff0000000000000 tinyarm=0x5de68000000000007ff8000000000000; fpsr: hw=0x82 tinyarm=0x0 |
| STRH_32_ldst_immpre | ARMv8.0 | signal | 84 | `0x781acffd` strh w29, [sp, #-84]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x10000110b4; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x10b4,0x10b5] |
| LDRSB_64_ldst_immpre | ARMv8.0 | signal | 84 | `0x388aaff2` ldrsb x18, [sp, #170]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x18: hw=0xe22ed15bc8ddd8c9 tinyarm=0xffffffffffffffd4; sp: hw=0x1000011108 tinyarm=0x10000111b2 |
| LDRSH_32_ldst_immpost | ARMv8.0 | signal | 84 | `0x78d557f2` ldrsh w18, [sp], #-171 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x18: hw=0xe22ed15bc8ddd8c9 tinyarm=0x4922; sp: hw=0x1000011108 tinyarm=0x100001105d |
| LDR_32_ldst_immpost | ARMv8.0 | signal | 84 | `0xb84017e1` ldr w1, [sp], #1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0xb36c4922; sp: hw=0x1000011108 tinyarm=0x1000011109 |
| LDRSW_64_ldst_immpost | ARMv8.0 | signal | 84 | `0xb89357e2` ldrsw x2, [sp], #-203 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0xffffffffb36c4922; sp: hw=0x1000011108 tinyarm=0x100001103d |
| LDRSB_32_ldst_immpost | ARMv8.0 | signal | 84 | `0x38d007ee` ldrsb w14, [sp], #-256 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x14: hw=0x5032028b4f190624 tinyarm=0x22; sp: hw=0x1000011108 tinyarm=0x1000011008 |
| STRB_32_ldst_immpost | ARMv8.0 | signal | 84 | `0x380007e0` strb w0, [sp], #0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LDR_64_ldst_immpost | ARMv8.0 | signal | 84 | `0xf854b7fe` ldr x30, [sp], #-181 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x2700fdd6b36c4922; sp: hw=0x1000011108 tinyarm=0x1000011053 |
| LDRSB_64_ldst_immpost | ARMv8.0 | signal | 84 | `0x389007ff` ldrsb xzr, [sp], #-256 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011008 |
| LDRSB_32_ldst_immpre | ARMv8.0 | signal | 84 | `0x38d87fe2` ldrsb w2, [sp, #-121]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0xffffffa6; sp: hw=0x1000011108 tinyarm=0x100001108f |
| STR_64_ldst_immpost | ARMv8.0 | signal | 84 | `0xf80aa7e0` str x0, [sp], #170 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x10000111b2; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| STR_64_ldst_immpre | ARMv8.0 | signal | 84 | `0xf80f6fff` str xzr, [sp, #246]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x10000111fe; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x11fe,0x1205] |
| LDR_32_ldst_immpre | ARMv8.0 | signal | 84 | `0xb8555ffe` ldr w30, [sp, #-171]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0xfbd6b16c; sp: hw=0x1000011108 tinyarm=0x100001105d |
| LDRB_32_ldst_immpost | ARMv8.0 | signal | 84 | `0x3852a7e2` ldrb w2, [sp], #-214 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0x22; sp: hw=0x1000011108 tinyarm=0x1000011032 |
| STR_32_ldst_immpre | ARMv8.0 | signal | 84 | `0xb8000fff` str wzr, [sp, #0]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LDRH_32_ldst_immpost | ARMv8.0 | signal | 84 | `0x785477e0` ldrh w0, [sp], #-185 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x4922; sp: hw=0x1000011108 tinyarm=0x100001104f |
| LDRB_32_ldst_immpre | ARMv8.0 | signal | 84 | `0x385feffe` ldrb w30, [sp, #-2]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0xf8; sp: hw=0x1000011108 tinyarm=0x1000011106 |
| LDRSH_64_ldst_immpost | ARMv8.0 | signal | 84 | `0x7898a7fe` ldrsh x30, [sp], #-118 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x4922; sp: hw=0x1000011108 tinyarm=0x1000011092 |
| LDRSH_64_ldst_immpre | ARMv8.0 | signal | 84 | `0x78882ff6` ldrsh x22, [sp, #130]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x22: hw=0x3bee35226f989106 tinyarm=0x33ec; sp: hw=0x1000011108 tinyarm=0x100001118a |
| STRB_32_ldst_immpre | ARMv8.0 | signal | 84 | `0x38155fe4` strb w4, [sp, #-171]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001105d; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x105d,0x105d] |
| LDRH_32_ldst_immpre | ARMv8.0 | signal | 84 | `0x785e3fe1` ldrh w1, [sp, #-29]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0x3712; sp: hw=0x1000011108 tinyarm=0x10000110eb |
| LDRSW_64_ldst_immpre | ARMv8.0 | signal | 84 | `0xb89feffa` ldrsw x26, [sp, #-2]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x26: hw=0x860447df8925bf6f tinyarm=0x49221ff8; sp: hw=0x1000011108 tinyarm=0x1000011106 |
| LDR_64_ldst_immpre | ARMv8.0 | signal | 84 | `0xf8555fe0` ldr x0, [sp, #-171]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x6f4a2500fbd6b16c; sp: hw=0x1000011108 tinyarm=0x100001105d |
| LDRSH_32_ldst_immpre | ARMv8.0 | signal | 84 | `0x78d2ffe2` ldrsh w2, [sp, #-209]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0x33ee; sp: hw=0x1000011108 tinyarm=0x1000011037 |
| STRH_32_ldst_immpost | ARMv8.0 | signal | 84 | `0x781ff7ff` strh wzr, [sp], #-1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011107; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| SCVTF_asimdmisc_R | ARMv8.0 | vreg | 108 | `0x0e21daff` scvtf v31.2s, v23.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0xcbbf403f4eab0103 tinyarm=0xcbbf40404eab0102; fpsr: hw=0x10 tinyarm=0x0 |
| FRINTX_asimdmisc_R | ARMv8.0 | vreg | 48 | `0x6e61984a` frintx v10.2d, v2.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v10: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| FRECPE_asimdmisc_R | ARMv8.0 | vreg | 60 | `0x4ea1d821` frecpe v1.4s, v1.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc00000ff8000007f8000007f800000 tinyarm=0xffffffffff8000007f8000007f800000; fpsr: hw=0x2 tinyarm=0x0 |
| FCVTXN_asimdmisc_N | ARMv8.0 | vreg | 48 | `0x6e61683f` fcvtxn2 v31.4s, v1.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc000000000000055fe5580805580fe tinyarm=0xfffffffc0000000055fe5580805580fe |
| FCVTMS_asisdmisc_R | ARMv8.0 | vreg | 12 | `0x5e61bbdf` fcvtms d31, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x0 tinyarm=0xffffffffffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| LDR_H_ldst_regoff | ARMv8.0 | signal | 288 | `0x7c7f6bfe` ldr h30, [sp, xzr] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x4922 |
| STR_H_ldst_regoff | ARMv8.0 | signal | 288 | `0x7c3febe2` str h2, [sp, xzr, sxtx] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| LDR_Q_ldst_regoff | ARMv8.0 | signal | 288 | `0x3cfe7bfe` ldr q30, [sp, x30, lsl #4] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRH_32_ldst_regoff | ARMv8.0 | signal | 288 | `0x7878cbfe` ldrh w30, [sp, w24, sxtw] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRSH_64_ldst_regoff | ARMv8.0 | signal | 288 | `0x78a2fbe1` ldrsh x1, [sp, x2, sxtx #1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_D_ldst_regoff | ARMv8.0 | signal | 288 | `0xfc227be0` str d0, [sp, x2, lsl #3] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_32_ldst_regoff | ARMv8.0 | signal | 288 | `0xb8215be1` str w1, [sp, w1, uxtw #2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_64_ldst_regoff | ARMv8.0 | signal | 288 | `0xf87e7bfe` ldr x30, [sp, x30, lsl #3] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_64_ldst_regoff | ARMv8.0 | signal | 288 | `0xf821dbe1` str x1, [sp, w1, sxtw #3] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_Q_ldst_regoff | ARMv8.0 | signal | 288 | `0x3cb95bff` str q31, [sp, w25, uxtw #4] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRSW_64_ldst_regoff | ARMv8.0 | signal | 288 | `0xb8a2fbfe` ldrsw x30, [sp, x2, sxtx #2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_S_ldst_regoff | ARMv8.0 | signal | 288 | `0xbc7fdbfe` ldr s30, [sp, wzr, sxtw #2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0xb36c4922 |
| LDR_32_ldst_regoff | ARMv8.0 | signal | 288 | `0xb860dbe2` ldr w2, [sp, w0, sxtw #2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_S_ldst_regoff | ARMv8.0 | signal | 288 | `0xbc21dbe2` str s2, [sp, w1, sxtw #2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STRH_32_ldst_regoff | ARMv8.0 | signal | 288 | `0x78226be3` strh w3, [sp, x2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_D_ldst_regoff | ARMv8.0 | signal | 288 | `0xfc60dbe2` ldr d2, [sp, w0, sxtw #3] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRSH_32_ldst_regoff | ARMv8.0 | signal | 288 | `0x78ff5be8` ldrsh w8, [sp, wzr, uxtw #1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x8: hw=0xdf09a306af714e77 tinyarm=0x4922 |
| LDAPR_32L_memop | FEAT_LRCPC | feature-exec | 163 | `0xb8bfc020` ldapr w0, [x1] (rand, spec FEATURE:FEAT_LRCPC): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| LDAPR_64L_memop | FEAT_LRCPC | feature-exec | 144 | `0xf8b0c233` .inst 0xf8b0c233 ; undefined (ptr, spec FEATURE:FEAT_LRCPC): hw SIGSEGV@800, tinyarm SIGSEGV@800;  |
| (unallocated near STR_S_ldst_regoff) | None | unalloc-exec | 272 | `0xbc2770b5` ldfminnm s7, s21, [x5] (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CCMP_32_condcmp_imm) | None | unalloc-exec | 270 | `0x5a423bc9` .inst 0x5a423bc9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x9 |
| (unallocated near PRFM_P_ldst_regoff) | None | unalloc-exec | 268 | `0xf88aeb71` .inst 0xf88aeb71 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FCMGT_asimdmisc_FZ | ARMv8.0 | vreg | 12 | `0x4ee0c81f` fcmgt v31.2d, v0.2d, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0xffffffffffffffff tinyarm=0xffffffffffffffffffffffffffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDTRSH_64_ldst_unpriv) | None | unalloc-exec | 259 | `0xf8848a29` .inst 0xf8848a29 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CCMP_64_condcmp_imm) | None | unalloc-exec | 250 | `0xda5f4b2d` .inst 0xda5f4b2d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0xd |
| FCMLE_asimdmisc_FZ | ARMv8.0 | vreg | 12 | `0x6ea0d81f` fcmle v31.4s, v0.4s, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0xffffffffffffffff0000000000000000 tinyarm=0xffffffff0000000000000000; fpsr: hw=0x81 tinyarm=0x0 |
| FCMGE_asimdmisc_FZ | ARMv8.0 | vreg | 24 | `0x6ea0c818` fcmge v24.4s, v0.4s, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v24: hw=0xffffffffffffffffffffffff00000000 tinyarm=0xffffffff00000000ffffffff00000000; fpsr: hw=0x81 tinyarm=0x0 |
| LD1_asisdlsep_R3_r3 | ARMv8.0 | signal | 240 | `0x0cd56bff` ld1 {v31.2s-v1.2s}, [sp], x21 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x566f9f35e5e469b0; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x4f2805fedbb4914a |
| ST1_asisdlsep_R2_r2 | ARMv8.0 | signal | 240 | `0x4c82afe0` st1 {v0.2d-v1.2d}, [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| LD2R_asisdlsop_RX2_r | ARMv8.0 | signal | 240 | `0x0dfecbe1` ld2r {v1.2s-v2.2s}, [sp], x30 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5adbee4c6ea57319; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xb36c4922b36c4922 |
| LD1_asisdlsep_R2_r2 | ARMv8.0 | signal | 240 | `0x4cc2a7ef` ld1 {v15.8h-v16.8h}, [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; v15: hw=0xfc00000004007d007d00000080007bff tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| LD3R_asisdlsop_RX3_r | ARMv8.0 | signal | 240 | `0x0dc3efe2` ld3r {v2.1d-v4.1d}, [sp], x3 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x4e2ba7ef9cc02904; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x2700fdd6b36c4922 |
| ST1_asisdlsep_R3_r3 | ARMv8.0 | signal | 240 | `0x4c8167e0` st1 {v0.8h-v2.8h}, [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1137] |
| ST1_asisdlsep_R1_r1 | ARMv8.0 | signal | 240 | `0x0c817fec` st1 {v12.1d}, [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD1_asisdlsep_R4_r4 | ARMv8.0 | signal | 240 | `0x4cde2be3` ld1 {v3.4s-v6.4s}, [sp], x30 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5adbee4c6ea57319; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| ST1_asisdlsep_R4_r4 | ARMv8.0 | signal | 240 | `0x0c8c27f4` st1 {v20.4h-v23.4h}, [sp], x12 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x595a2d125306deb9; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| LD4R_asisdlsop_RX4_r | ARMv8.0 | signal | 240 | `0x4de2ebff` ld4r {v31.4s-v2.4s}, [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2700fdd62700fdd62700fdd62700fdd6 |
| LD1R_asisdlsop_RX1_r | ARMv8.0 | signal | 240 | `0x4dc4c3e9` ld1r {v9.16b}, [sp], x4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0xe8569b23a731029e; v9: hw=0x7fff7fffffffff0000ff000100ff00ff tinyarm=0x22222222222222222222222222222222 |
| LD1_asisdlsep_R1_r1 | ARMv8.0 | signal | 240 | `0x4cc977fe` ld1 {v30.8h}, [sp], x9 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0xa062e06bcbc60535; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| (unallocated near CCMP_64_condcmp_reg) | None | unalloc-exec | 236 | `0xda5f40ef` .inst 0xda5f40ef ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0xf |
| (unallocated near LDR_S_ldst_regoff) | None | unalloc-exec | 235 | `0xbc7a30e4` .inst 0xbc7a30e4 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CCMP_32_condcmp_reg) | None | unalloc-exec | 232 | `0x5a4b7142` .inst 0x5a4b7142 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x2 |
| FMIN_S_floatdp2 | ARMv8.0 | vreg | 162 | `0x1e3f5bc2` fmin s2, s30, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x80000000 tinyarm=0x805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| LDR_D_loadlit | ARMv8.0 | gpr | 193 | `0x5c088988` ldr d8, 0x17394 (ptr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0xe7c0ad96735c39e2; v8: hw=0xe7c0ad96735c39e2 tinyarm=0x17e37e43c8800759c |
| LDR_D_loadlit | ARMv8.0 | vreg | 31 | `0x5cffffdf` ldr d31, 0x6270 (ptr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x0 tinyarm=0xbf8000007f80000040200000477fe000 |
| UCVTF_asisdmisc_R | ARMv8.0 | vreg | 72 | `0x7e61d960` ucvtf d0, d11 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x43cdda52b814a628 tinyarm=0x43cdda52b814a627; fpsr: hw=0x10 tinyarm=0x0 |
| FCMLT_asimdmisc_FZ | ARMv8.0 | vreg | 24 | `0x4ea0e801` fcmlt v1.4s, v0.4s, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x0 tinyarm=0xffffffff0000000000000000; fpsr: hw=0x81 tinyarm=0x0 |
| LDR_S_loadlit | ARMv8.0 | gpr | 190 | `0x1c07d764` ldr s4, 0x11440 (ptr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x4: hw=0x1000010d40 tinyarm=0x94734e25; v4: hw=0x94734e25 tinyarm=0xffffffff000000000000ffff80000000 |
| LDR_S_loadlit | ARMv8.0 | vreg | 31 | `0x1cffffe1` ldr s1, 0x1960 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x0 tinyarm=0xffffffffffffffff |
| (unallocated near CCMN_64_condcmp_imm) | None | unalloc-exec | 217 | `0x9a4fe9ec` .inst 0x9a4fe9ec ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| LDRB_32B_ldst_regoff | ARMv8.0 | signal | 216 | `0x387f4bf4` ldrb w20, [sp, wzr, uxtw] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x20: hw=0x3a3436c05fa7f20a tinyarm=0x22 |
| LDRSB_64B_ldst_regoff | ARMv8.0 | signal | 216 | `0x38bffbfe` ldrsb x30, [sp, xzr, sxtx #0] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x22 |
| STR_B_ldst_regoff | ARMv8.0 | signal | 216 | `0x3c224bec` str b12, [sp, w2, uxtw] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| FMAX_S_floatdp2 | ARMv8.0 | vreg | 150 | `0x1e2849c2` fmax s2, s14, s8 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7fc00000 tinyarm=0xffff7fff |
| LDRSB_32B_ldst_regoff | ARMv8.0 | signal | 216 | `0x38e1ebe2` ldrsb w2, [sp, x1, sxtx] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STRB_32B_ldst_regoff | ARMv8.0 | signal | 216 | `0x38225bfe` strb w30, [sp, w2, uxtw #0] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_B_ldst_regoff | ARMv8.0 | signal | 216 | `0x3c63ebe1` ldr b1, [sp, x3, sxtx] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_Q_loadlit | ARMv8.0 | gpr | 182 | `0x9c080113` ldr q19, 0x19638 (ptr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x19: hw=0x1 tinyarm=0x12fdd8a3; v19: hw=0xdeb9846f4a15f0dba6816c3712fdd8a3 tinyarm=0x7fff80007fffff0080008000ffff |
| LDR_Q_loadlit | ARMv8.0 | vreg | 32 | `0x9cffffe1` ldr q1, 0x9630 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x9cffffe100000000 tinyarm=0xffffffffffffffff |
| ST3_asisdlsep_R3_r | ARMv8.0 | signal | 210 | `0x0c8f4be1` st3 {v1.2s-v3.2s}, [sp], x15 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0xef67183a90831a3a; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| LD4_asisdlsep_R4_r | ARMv8.0 | signal | 210 | `0x0cc007e2` ld4 {v2.4h-v5.4h}, [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0xc1bab992914a4922 |
| ST4_asisdlsep_R4_r | ARMv8.0 | signal | 210 | `0x4c8107ff` st4 {v31.8h-v2.8h}, [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1147] |
| ST2_asisdlsep_R2_r | ARMv8.0 | signal | 210 | `0x0c9e8be0` st2 {v0.2s-v1.2s}, [sp], x30 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5adbee4c6ea57319; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| LD2_asisdlsep_R2_r | ARMv8.0 | signal | 210 | `0x4cd18bf3` ld2 {v19.4s-v20.4s}, [sp], x17 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x8cafb590c02f2cae; v19: hw=0xffffffffffffffff tinyarm=0xbe4c1bae3dcb992dbb4914ab36c4922 |
| LD3_asisdlsep_R3_r | ARMv8.0 | signal | 210 | `0x0cce43e0` ld3 {v0.8b-v2.8b}, [sp], x14 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5032029b4f1a172c; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2ddc4ffe9100b322 |
| (unallocated near LDUR_64_ldst_unscaled) | None | unalloc-exec | 183 | `0xf8ced15a` .inst 0xf8ced15a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| CMGE_asimdmisc_Z | ARMv8.0 | spec-undef-exec | 182 | `0x2ee08a41` .inst 0x2ee08a41 ; undefined (ptr, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v1: hw=0x4007e01800038008000040004007bff tinyarm=0xffffffffffffffff |
| CMEQ_asimdmisc_Z | ARMv8.0 | spec-undef-exec | 182 | `0x0ee0985e` .inst 0x0ee0985e ; undefined (edge, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v30: hw=0x4f000000ffa00000ff7fffff7f800000 tinyarm=0x0 |
| ABS_64_dp_1src | FEAT_CSSC | feature-exec | 181 | `0xdac0203e` abs x30, x1 (rand, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x78bb26abab368d8a |
| CMLT_asimdmisc_Z | ARMv8.0 | spec-undef-exec | 181 | `0x0ee0a853` .inst 0x0ee0a853 ; undefined (ptr-rz, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v19: hw=0x80000001ffc12345000000014affffff tinyarm=0x0 |
| ABS_32_dp_1src | FEAT_CSSC | feature-exec | 181 | `0x5ac023c2` abs w2, w30 (edge, spec FEATURE:FEAT_CSSC): hw SIGILL@800, tinyarm SIGILL@804; x2: hw=0x8000000000000000 tinyarm=0x80000000 |
| CMGT_asimdmisc_Z | ARMv8.0 | spec-undef-exec | 180 | `0x0ee08821` .inst 0x0ee08821 ; undefined (ptr-rz, spec UNDEFINED): hw SIGILL@800, tinyarm SIGILL@804; v1: hw=0xffffffffffffffff tinyarm=0x0 |
| FADDP_asisdpair_only_SD | ARMv8.0 | vreg | 66 | `0x7e30da3e` faddp s30, v17.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0x7fffffff; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near CCMN_64_condcmp_reg) | None | unalloc-exec | 178 | `0x9a58512d` .inst 0x9a58512d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near CASAL_C32_comswap) | None | unalloc-exec | 175 | `0x88f9bcdc` .inst 0x88f9bcdc ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xdc7,0xdca] |
| FCVTMS_32D_float2int | ARMv8.0 | gpr | 5 | `0x1e7003c0` fcvtms w0, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x0: hw=0x0 tinyarm=0xffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| FCVTMS_64D_float2int | ARMv8.0 | gpr | 5 | `0x9e7003de` fcvtms x30, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x0 tinyarm=0xffffffffffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near CAS_C64_comswap) | None | unalloc-exec | 168 | `0xc8b23f1e` .inst 0xc8b23f1e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1240,0x1247] |
| (unallocated near CASAB_C32_comswap) | None | unalloc-exec | 167 | `0x08eb3e1f` .inst 0x08eb3e1f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1040,0x1040] |
| (unallocated near CASAL_C64_comswap) | None | unalloc-exec | 162 | `0xc8f5de11` .inst 0xc8f5de11 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1040,0x1047] |
| SCVTF_asisdmisc_R | ARMv8.0 | vreg | 42 | `0x5e61d861` scvtf d1, d3 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0xc3deb2c2ea31cbed tinyarm=0xc3deb2c2ea31cbee; fpsr: hw=0x10 tinyarm=0x0 |
| (unallocated near CASALH_C32_comswap) | None | unalloc-exec | 162 | `0x48e9f713` .inst 0x48e9f713 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1240,0x1241] |
| (unallocated near CCMN_32_condcmp_reg) | None | unalloc-exec | 161 | `0x1a5aa24e` .inst 0x1a5aa24e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near CAS_C32_comswap) | None | unalloc-exec | 158 | `0x88ad3d5e` .inst 0x88ad3d5e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xec0,0xec3] |
| (unallocated near CASB_C32_comswap) | None | unalloc-exec | 158 | `0x08ae5f7f` .inst 0x08ae5f7f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CASLH_C32_comswap) | None | unalloc-exec | 158 | `0x48a6f944` .inst 0x48a6f944 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xec0,0xec1] |
| (unallocated near CASLB_C32_comswap) | None | unalloc-exec | 157 | `0x08abed37` .inst 0x08abed37 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CASALB_C32_comswap) | None | unalloc-exec | 157 | `0x08eabd21` .inst 0x08eabd21 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FRSQRTE_asisdmisc_R | ARMv8.0 | vreg | 30 | `0x7ee1d840` frsqrte d0, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| (unallocated near CASL_C64_comswap) | None | unalloc-exec | 156 | `0xc8a4f9cf` .inst 0xc8a4f9cf ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0xfc7,0xfce] |
| (unallocated near CASA_C32_comswap) | None | unalloc-exec | 155 | `0x88fd3f83` .inst 0x88fd3f83 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1340,0x1343] |
| (unallocated near CASH_C32_comswap) | None | unalloc-exec | 154 | `0x48b75e89` .inst 0x48b75e89 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1140,0x1141] |
| (unallocated near CCMN_32_condcmp_imm) | None | unalloc-exec | 153 | `0x1a5c8a89` .inst 0x1a5c8a89 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x9 |
| (unallocated near CASA_C64_comswap) | None | unalloc-exec | 150 | `0xc8e25e2c` .inst 0xc8e25e2c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CASAH_C32_comswap) | None | unalloc-exec | 150 | `0x48ec79e7` .inst 0x48ec79e7 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FCVTMS_32S_float2int | ARMv8.0 | gpr | 5 | `0x1e3003fe` fcvtms w30, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x0 tinyarm=0xffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near CASL_C32_comswap) | None | unalloc-exec | 147 | `0x88baf65b` .inst 0x88baf65b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x10c0,0x10c3] |
| FCVTPU_64S_float2int | ARMv8.0 | gpr | 5 | `0x9e2900de` fcvtpu x30, s6 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x0 tinyarm=0x1; fpsr: hw=0x80 tinyarm=0x0 |
| FCVT_HD_floatdp1 | ARMv8.0 | vreg | 48 | `0x1e63c235` fcvt h21, d17 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v21: hw=0x7e00 tinyarm=0x7fff |
| FMIN_D_floatdp2 | ARMv8.0 | vreg | 138 | `0x1e625bc0` fmin d0, d30, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| FSQRT_D_floatdp1 | ARMv8.0 | vreg | 30 | `0x1e61c0c2` fsqrt d2, d6 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x20b6a01674a3b502 tinyarm=0x20b6a01674a3b503; fpsr: hw=0x10 tinyarm=0x0 |
| HVC_EX_exception | ARMv8.0 | hw-undef | 138 | `0xd41d5902` hvc #0xeac8 (ptr-rz, spec OK): hw SIGILL@800, tinyarm SIGILL@804; x0: hw=0x1000010c40 tinyarm=0xffffffffffffffff |
| FMAXNM_D_floatdp2 | ARMv8.0 | vreg | 48 | `0x1e7e6840` fmaxnm d0, d2, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x8000000000000000 tinyarm=0x800000007c00bc00; fpsr: hw=0x80 tinyarm=0x0 |
| STLR_SL32_ldstord | ARMv8.0 | signal | 36 | `0x889ffc4b` stlr w11, [x2] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| SMC_EX_exception | ARMv8.0 | hw-undef | 137 | `0xd4155543` smc #0xaaaa (edge, spec OK): hw SIGILL@800, tinyarm SIGILL@804; x0: hw=0x0 tinyarm=0xffffffffffffffff |
| LDXRH_LR32_ldstexclr | ARMv8.0 | signal | 36 | `0x485f7de0` ldxrh w0, [x15] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDAR_LR64_ldstord | ARMv8.0 | signal | 48 | `0xc8dfffdf` ldar xzr, [x30] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| FCVTMS_64S_float2int | ARMv8.0 | gpr | 5 | `0x9e3003fe` fcvtms x30, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x0 tinyarm=0xffffffffffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| FCMEQ_asisdsame_only | ARMv8.0 | vreg | 48 | `0x5e7ee541` fcmeq d1, d10, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0xffffffffffffffff tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| FCVTXN_asisdmisc_N | ARMv8.0 | vreg | 18 | `0x7e61685e` fcvtxn s30, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0x7fffffff |
| LDXR_LR32_ldstexclr | ARMv8.0 | signal | 30 | `0x885f7c41` ldxr w1, [x2] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDARH_LR32_ldstord | ARMv8.0 | signal | 30 | `0x48dfffde` ldarh w30, [x30] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| FMAXNM_S_floatdp2 | ARMv8.0 | vreg | 54 | `0x1e20685f` fmaxnm s31, s2, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc00000 tinyarm=0xffffffff |
| LDXR_LR64_ldstexclr | ARMv8.0 | signal | 42 | `0xc85f7fe1` ldxr x1, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0x2700fdd6b36c4922 |
| FCMLT_asisdmisc_FZ | ARMv8.0 | vreg | 12 | `0x5ea0ebea` fcmlt s10, s31, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v10: hw=0x0 tinyarm=0xffffffff; fpsr: hw=0x80 tinyarm=0x0 |
| LD1_asisdlsop_SX1_r1s | ARMv8.0 | signal | 120 | `0x4dc293fe` ld1 {v30.s}[3], [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0xb36c4922000000007fefffffffffffff |
| ST4_asisdlsop_SX4_r4s | ARMv8.0 | signal | 120 | `0x0da0b3e1` st4 {v1.s-v4.s}[1], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| FMAX_D_floatdp2 | ARMv8.0 | vreg | 78 | `0x1e7f4841` fmax d1, d2, d31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| FCVT_SD_floatdp1 | ARMv8.0 | vreg | 18 | `0x1e6243c2` fcvt s2, d30 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0xff7fffff tinyarm=0xff800000; fpsr: hw=0x14 tinyarm=0x0 |
| ST2_asisdlsop_SX2_r2s | ARMv8.0 | signal | 120 | `0x0db483e0` st2 {v0.s-v1.s}[0], [sp], x20 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x3a3436d05fa90312; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| FCVT_HS_floatdp1 | ARMv8.0 | vreg | 42 | `0x1e23c33c` fcvt h28, s25 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v28: hw=0x8000 tinyarm=0xffff; fpsr: hw=0x1 tinyarm=0x0 |
| STLR_SL64_ldstord | ARMv8.0 | signal | 42 | `0xc89ffc21` stlr x1, [x1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| ST3_asisdlsop_SX3_r3s | ARMv8.0 | signal | 120 | `0x0d87b3e1` st3 {v1.s-v3.s}[1], [sp], x7 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0xa3f5c90db69bb74c; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1113] |
| ST1_asisdlsop_SX1_r1s | ARMv8.0 | signal | 120 | `0x4d8083fe` st1 {v30.s}[2], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LD4_asisdlsop_SX4_r4s | ARMv8.0 | signal | 120 | `0x4de0b3f8` ld4 {v24.s-v27.s}[3], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; v24: hw=0x5581ffff55ff007ffe00fffe00 tinyarm=0xb36c492281ffff55ff007ffe00fffe00 |
| LD3_asisdlsop_SX3_r3s | ARMv8.0 | signal | 120 | `0x0dc0a3ff` ld3 {v31.s-v1.s}[0], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe55558080815500012700fdd6 |
| LD2_asisdlsop_SX2_r2s | ARMv8.0 | signal | 120 | `0x0de083e0` ld2 {v0.s-v1.s}[0], [sp], x0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x2000022108; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe5555808081550001b36c4922 |
| STLRH_SL32_ldstord | ARMv8.0 | signal | 30 | `0x489fffde` stlrh w30, [x30] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDAXR_LR32_ldstexclr | ARMv8.0 | signal | 30 | `0x885ffd42` ldaxr w2, [x10] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDAXRH_LR32_ldstexclr | ARMv8.0 | signal | 30 | `0x485fff2e` ldaxrh w14, [x25] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDAXR_LR64_ldstexclr | ARMv8.0 | signal | 42 | `0xc85ffe1e` ldaxr x30, [x16] (fpcr, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| FSQRT_S_floatdp1 | ARMv8.0 | vreg | 36 | `0x1e21c1a0` fsqrt s0, s13 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x5e355c8b tinyarm=0x5e355c8c; fpsr: hw=0x10 tinyarm=0x0 |
| FCVTL_asimdmisc_L | ARMv8.0 | vreg | 102 | `0x0e61785f` fcvtl v31.2d, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7ff80000000000007ff8000000000000 tinyarm=0x7fffffffe0000000ffffffffe0000000 |
| ST4_asisdlsop_B4_i4b | ARMv8.0 | signal | 112 | `0x0dbf2bf4` st4 {v20.b-v23.b}[2], [sp], #4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110c; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| ST2_asisdlsop_B2_i2b | ARMv8.0 | signal | 112 | `0x4dbf0fe0` st2 {v0.b-v1.b}[11], [sp], #2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110a; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| LD3_asisdlsop_B3_i3b | ARMv8.0 | signal | 112 | `0x4ddf33fe` ld3 {v30.b-v0.b}[12], [sp], #3 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110b; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807f6c555580808155000155ff7f80 |
| ST1_asisdlsop_B1_i1b | ARMv8.0 | signal | 112 | `0x4d9f1fe0` st1 {v0.b}[15], [sp], #1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011109; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LD4_asisdlsop_B4_i4b | ARMv8.0 | signal | 112 | `0x4dff2bf3` ld4 {v19.b-v22.b}[10], [sp], #4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110c; v19: hw=0xffffffffffffffff tinyarm=0x220000ffffffffffffffff |
| LD2_asisdlsop_B2_i2b | ARMv8.0 | signal | 112 | `0x0dff0be9` ld2 {v9.b-v10.b}[2], [sp], #2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110a; v9: hw=0x7fff7fffffffff0000ff000100ff00ff tinyarm=0x7fff7fffffffff0000ff0001002200ff |
| LD1_asisdlsop_B1_i1b | ARMv8.0 | signal | 112 | `0x0ddf13ff` ld1 {v31.b}[4], [sp], #1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011109; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x380004000001bc00fe5538223c0003ff |
| ST3_asisdlsop_B3_i3b | ARMv8.0 | signal | 112 | `0x4d9f33e1` st3 {v1.b-v3.b}[12], [sp], #3 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110b; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110a] |
| (unallocated near LDUMAXAL_64_memop) | None | unalloc-exec | 111 | `0xf8fe6837` .inst 0xf8fe6837 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FRECPE_asisdmisc_R | ARMv8.0 | vreg | 30 | `0x5ea1d81e` frecpe s30, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0x7fff0001 |
| (unallocated near LDUMINAL_64_memop) | None | unalloc-exec | 108 | `0xf8e87baf` .inst 0xf8e87baf ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LDAR_LR32_ldstord | ARMv8.0 | signal | 24 | `0x88dfffe1` ldar w1, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0xb36c4922 |
| (unallocated near LSRV_32_dp_2src) | None | unalloc-exec | 104 | `0x3acd2742` .inst 0x3acd2742 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x2: hw=0x1000010cc0 tinyarm=0x225 |
| FCMGE_asisdmisc_FZ | ARMv8.0 | vreg | 12 | `0x7ee0cbdf` fcmge d31, d30, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0xffffffffffffffff tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near ASRV_32_dp_2src) | None | unalloc-exec | 101 | `0x3ad2295c` .inst 0x3ad2295c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x28: hw=0x1000011340 tinyarm=0x10ec0 |
| (unallocated near RPRFM_R_ldst_regoff) | None | unalloc-exec | 100 | `0xf8f9e9ba` .inst 0xf8f9e9ba ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST3_asisdlso_B3_3b | ARMv8.0 | signal | 96 | `0x0d0023e1` st3 {v1.b-v3.b}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110a] |
| (unallocated near RORV_32_dp_2src) | None | unalloc-exec | 96 | `0x3ad62f70` .inst 0x3ad62f70 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x16: hw=0x1000011040 tinyarm=0x40000000 |
| ST4_asisdlso_B4_4b | ARMv8.0 | signal | 96 | `0x0d2027ff` st4 {v31.b-v2.b}[1], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LD4_asisdlso_B4_4b | ARMv8.0 | signal | 96 | `0x0d603fe0` ld4 {v0.b-v3.b}[7], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe555580802255000155ff7f80; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff000049ff8000ffffff00 |
| ST2_asisdlso_B2_2b | ARMv8.0 | signal | 96 | `0x4d2003ff` st2 {v31.b-v0.b}[8], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| LD1_asisdlso_B1_1b | ARMv8.0 | signal | 96 | `0x0d401ffe` ld1 {v30.b}[7], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x43f000000000000022efffffffffffff |
| FRINTN_asimdmisc_R | ARMv8.0 | vreg | 42 | `0x4e21883f` frintn v31.4s, v1.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc00000800000000000000000000000 tinyarm=0xffffffff800000000000000000000000 |
| LD3_asisdlso_B3_3b | ARMv8.0 | signal | 96 | `0x0d4037f7` ld3 {v23.b-v25.b}[5], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v23: hw=0x7c00fe553800fe553800fc003800bc00 tinyarm=0x7c00fe553800fe55380022003800bc00; v24: hw=0x5581ffff55ff007ffe00fffe00 tinyarm=0x5581ffff55ff0049fe00fffe00 |
| LD2_asisdlso_B2_2b | ARMv8.0 | signal | 96 | `0x4d600bfe` ld2 {v30.b-v31.b}[10], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x43f00000002200007fefffffffffffff; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x380004000049bc00fe5538003c0003ff |
| ST1_asisdlso_B1_1b | ARMv8.0 | signal | 96 | `0x0d0003e2` st1 {v2.b}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LDR_BL_ldst_regoff | ARMv8.0 | signal | 94 | `0x3c627bef` ldr b15, [sp, x2, lsl #0] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRB_32BL_ldst_regoff | ARMv8.0 | signal | 94 | `0x387f6bff` ldrb wzr, [sp, xzr] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| STRB_32BL_ldst_regoff | ARMv8.0 | signal | 94 | `0x38227be0` strb w0, [sp, x2, lsl #0] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_BL_ldst_regoff | ARMv8.0 | signal | 94 | `0x3c3f6be1` str b1, [sp, xzr] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LDRSB_32BL_ldst_regoff | ARMv8.0 | signal | 94 | `0x38e06bfe` ldrsb w30, [sp, x0] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRSB_64BL_ldst_regoff | ARMv8.0 | signal | 94 | `0x38bf7bee` ldrsb x14, [sp, xzr, lsl #0] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x14: hw=0x5032028b4f190624 tinyarm=0x22 |
| (unallocated near LDSMAXAL_64_memop) | None | unalloc-exec | 93 | `0xf8f44ad2` .inst 0xf8f44ad2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDSMINAL_64_memop) | None | unalloc-exec | 92 | `0xf8ead260` .inst 0xf8ead260 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| STLRB_SL32_ldstord | ARMv8.0 | signal | 6 | `0x089fffe2` stlrb w2, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| (unallocated near ASRV_64_dp_2src) | None | unalloc-exec | 91 | `0xdad82871` .inst 0xdad82871 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x17: hw=0x0 tinyarm=0x1 |
| FMINNM_S_floatdp2 | ARMv8.0 | vreg | 90 | `0x1e3f7802` fminnm s2, s0, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x80000000 tinyarm=0x805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| SCVTF_S64_float2int | ARMv8.0 | vreg | 18 | `0x9e220341` scvtf s1, x26 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x51800008 tinyarm=0x51800009; fpsr: hw=0x10 tinyarm=0x0 |
| LD64B_64L_memop | FEAT_LS64 | feature-exec | 90 | `0xf83fd020` ld64b x0, [x1] (rand, spec FEATURE:FEAT_LS64): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| ST64B_64L_memop | FEAT_LS64 | feature-exec | 90 | `0xf83f9059` st64b x25, [x2] (edge, spec FEATURE:FEAT_LS64): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FCMPE_S_floatcmp | ARMv8.0 | nzcv | 2 | `0x1e3f2030` fcmpe s1, s31 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x2; fpsr: hw=0x80 tinyarm=0x0 |
| LDAXRB_LR32_ldstexclr | ARMv8.0 | signal | 6 | `0x085ffffe` ldaxrb w30, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x22 |
| (unallocated near LSLV_32_dp_2src) | None | unalloc-exec | 86 | `0x5ad122ef` .inst 0x5ad122ef ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x15: hw=0x2 tinyarm=0x10 |
| LDARB_LR32_ldstord | ARMv8.0 | signal | 6 | `0x08dfffe2` ldarb w2, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0x22 |
| STUR_32_ldst_unscaled | ARMv8.0 | signal | 84 | `0xb81c93e2` stur w2, [sp, #-55] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x10d1,0x10d4] |
| LDTRSB_32_ldst_unpriv | ARMv8.0 | signal | 84 | `0x38c5bbff` ldtrsb wzr, [sp, #91] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| STTRH_32_ldst_unpriv | ARMv8.0 | signal | 84 | `0x780ffbfe` sttrh w30, [sp, #255] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1207,0x1208] |
| LDR_B_ldst_immpre | ARMv8.0 | signal | 84 | `0x3c500fe2` ldr b2, [sp, #-256]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011008; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x23 |
| LDRB_32_ldst_pos | ARMv8.0 | signal | 84 | `0x394007ff` ldrb wzr, [sp, #1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| LDR_H_ldst_immpre | ARMv8.0 | signal | 84 | `0x7c401ff7` ldr h23, [sp, #1]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011109; v23: hw=0x7c00fe553800fe553800fc003800bc00 tinyarm=0x6c49 |
| STTR_32_ldst_unpriv | ARMv8.0 | signal | 84 | `0xb802abff` sttr wzr, [sp, #42] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1132,0x1135] |
| LDTRB_32_ldst_unpriv | ARMv8.0 | signal | 84 | `0x384aabe0` ldtrb w0, [sp, #170] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xd4 |
| LDTR_64_ldst_unpriv | ARMv8.0 | signal | 84 | `0xf8512bfc` ldtr x28, [sp, #-238] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x28: hw=0xf30a3ca398200907 tinyarm=0xc0bb96712c07e2dd |
| LDUR_S_ldst_unscaled | ARMv8.0 | signal | 84 | `0xbc5553e0` ldur s0, [sp, #-171] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xfbd6b16c |
| LDUR_Q_ldst_unscaled | ARMv8.0 | signal | 84 | `0x3cd553e1` ldur q1, [sp, #-171] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xb7924d2803fed9b46f4a2500fbd6b16c |
| STR_Q_ldst_pos | ARMv8.0 | signal | 84 | `0x3db2c3fe` str q30, [sp, #51968] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDURSB_32_ldst_unscaled | ARMv8.0 | signal | 84 | `0x38cec3e0` ldursb w0, [sp, #236] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x5e |
| LDTR_32_ldst_unpriv | ARMv8.0 | signal | 84 | `0xb84bbbfc` ldtr w28, [sp, #187] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x28: hw=0xf30a3ca398200907 tinyarm=0xb8954e2b |
| LDURSH_32_ldst_unscaled | ARMv8.0 | signal | 84 | `0x78caa3fd` ldursh w29, [sp, #170] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x29: hw=0x1ac5b2551cd9529b tinyarm=0xfffffbd4 |
| STR_H_ldst_immpost | ARMv8.0 | signal | 84 | `0x7c1ff7e0` str h0, [sp], #-1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011107; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| LDR_S_ldst_immpost | ARMv8.0 | signal | 84 | `0xbc4007e2` ldr s2, [sp], #0 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0xb36c4922 |
| LDTRSH_64_ldst_unpriv | ARMv8.0 | signal | 84 | `0x78963bfe` ldtrsh x30, [sp, #-157] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0xffffffffffffb792 |
| STURH_32_ldst_unscaled | ARMv8.0 | signal | 84 | `0x780713e1` sturh w1, [sp, #113] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1179,0x117a] |
| LDR_64_ldst_pos | ARMv8.0 | signal | 84 | `0xf943f7e1` ldr x1, [sp, #2024] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0xa6816c57321df8a3 |
| LDURSH_64_ldst_unscaled | ARMv8.0 | signal | 84 | `0x789fe3e2` ldursh x2, [sp, #-2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0x1ff8 |
| LDR_S_ldst_immpre | ARMv8.0 | signal | 84 | `0xbc5fffff` ldr s31, [sp, #-1]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011107; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x6c49221f |
| LDURSB_64_ldst_unscaled | ARMv8.0 | signal | 84 | `0x389213e0` ldursb x0, [sp, #-223] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xffffffffffffffe8 |
| STUR_S_ldst_unscaled | ARMv8.0 | signal | 84 | `0xbc1003e1` stur s1, [sp, #-256] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1008,0x100b] |
| STR_D_ldst_pos | ARMv8.0 | signal | 84 | `0xfd064be0` str d0, [sp, #3216] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1d98,0x1d9f] |
| LDR_D_ldst_immpre | ARMv8.0 | signal | 84 | `0xfc41efff` ldr d31, [sp, #30]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011126; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x9d76530ce9c2bf98 |
| STUR_64_ldst_unscaled | ARMv8.0 | signal | 84 | `0xf80cc3fe` stur x30, [sp, #204] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x11d4,0x11db] |
| STRH_32_ldst_pos | ARMv8.0 | signal | 84 | `0x792003fe` strh w30, [sp, #4096] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDRSB_32_ldst_pos | ARMv8.0 | signal | 84 | `0x39f2bfff` ldrsb wzr, [sp, #3247] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| STUR_D_ldst_unscaled | ARMv8.0 | signal | 84 | `0xfc0533ff` stur d31, [sp, #83] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x115b,0x1162] |
| STUR_Q_ldst_unscaled | ARMv8.0 | signal | 84 | `0x3c90e3e2` stur q2, [sp, #-242] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1016,0x1025] |
| LDR_32_ldst_pos | ARMv8.0 | signal | 84 | `0xb95557e2` ldr w2, [sp, #5460] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_Q_ldst_immpre | ARMv8.0 | signal | 84 | `0x3ccfffeb` ldr q11, [sp, #255]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011207; v11: hw=0x8000000000000000 tinyarm=0x2b06fdd8b792492403fed5b06f4a211c |
| STR_Q_ldst_immpost | ARMv8.0 | signal | 84 | `0x3c8017e2` str q2, [sp], #1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011109; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| LDR_Q_ldst_immpost | ARMv8.0 | signal | 84 | `0x3cc077ff` ldr q31, [sp], #7 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110f; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| LDURSW_64_ldst_unscaled | ARMv8.0 | signal | 84 | `0xb88aa3e0` ldursw x0, [sp, #170] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x251efbd4 |
| LDRH_32_ldst_pos | ARMv8.0 | signal | 84 | `0x79692fe1` ldrh w1, [sp, #5270] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_D_ldst_immpost | ARMv8.0 | signal | 84 | `0xfc1fe7fe` str d30, [sp], #-2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011106; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| STURB_32_ldst_unscaled | ARMv8.0 | signal | 84 | `0x380ff3fe` sturb w30, [sp, #255] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1207,0x1207] |
| STR_D_ldst_immpre | ARMv8.0 | signal | 84 | `0xfc166ffe` str d30, [sp, #-154]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001106e; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x106e,0x1075] |
| STR_H_ldst_pos | ARMv8.0 | signal | 84 | `0x7d0003e0` str h0, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1109] |
| STR_32_ldst_pos | ARMv8.0 | signal | 84 | `0xb91ffff5` str w21, [sp, #8188] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_B_ldst_pos | ARMv8.0 | signal | 84 | `0x3d7947ff` ldr b31, [sp, #3665] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0xf7 |
| LDRSH_64_ldst_pos | ARMv8.0 | signal | 84 | `0x799557ff` ldrsh xzr, [sp, #2730] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| LDTRSW_64_ldst_unpriv | ARMv8.0 | signal | 84 | `0xb8903bf4` ldtrsw x20, [sp, #-253] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x20: hw=0x3a3436c05fa7f20a tinyarm=0x1fcd7b2 |
| LDR_H_ldst_immpost | ARMv8.0 | signal | 84 | `0x7c4017ff` ldr h31, [sp], #1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011109; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x4922 |
| LDR_S_ldst_pos | ARMv8.0 | signal | 84 | `0xbd4003e2` ldr s2, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0xb36c4922 |
| STR_S_ldst_immpost | ARMv8.0 | signal | 84 | `0xbc1ff7e2` str s2, [sp], #-1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011107; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LDR_Q_ldst_pos | ARMv8.0 | signal | 84 | `0x3dd2e3fe` ldr q30, [sp, #19328] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_B_ldst_immpost | ARMv8.0 | signal | 84 | `0x3c40f7fe` ldr b30, [sp], #15 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011117; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x22 |
| LDRSB_64_ldst_pos | ARMv8.0 | signal | 84 | `0x39aaabe1` ldrsb x1, [sp, #2730] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0xffffffffffffffde |
| STR_S_ldst_immpre | ARMv8.0 | signal | 84 | `0xbc1fffe1` str s1, [sp, #-1]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011107; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1107,0x110a] |
| LDTRSB_64_ldst_unpriv | ARMv8.0 | signal | 84 | `0x38896bff` ldtrsb xzr, [sp, #150] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| STR_B_ldst_pos | ARMv8.0 | signal | 84 | `0x3d2aabff` str b31, [sp, #2730] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1bb2,0x1bb2] |
| STR_64_ldst_pos | ARMv8.0 | signal | 84 | `0xf90413e0` str x0, [sp, #2080] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1928,0x192f] |
| STTR_64_ldst_unpriv | ARMv8.0 | signal | 84 | `0xf8001bef` sttr x15, [sp, #1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1109,0x1110] |
| LDUR_H_ldst_unscaled | ARMv8.0 | signal | 84 | `0x7c5fe3e1` ldur h1, [sp, #-2] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x1ff8 |
| LDR_D_ldst_pos | ARMv8.0 | signal | 84 | `0xfd44d7e2` ldr d2, [sp, #2472] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x64432e15f0dfba61 |
| STUR_H_ldst_unscaled | ARMv8.0 | signal | 84 | `0x7c0213e1` stur h1, [sp, #33] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1129,0x112a] |
| STUR_B_ldst_unscaled | ARMv8.0 | signal | 84 | `0x3c1553fe` stur b30, [sp, #-171] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x105d,0x105d] |
| LDR_H_ldst_pos | ARMv8.0 | signal | 84 | `0x7d5ffff7` ldr h23, [sp, #4094] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_H_ldst_immpre | ARMv8.0 | signal | 84 | `0x7c0aafe1` str h1, [sp, #170]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x10000111b2; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x11b2,0x11b3] |
| STRB_32_ldst_pos | ARMv8.0 | signal | 84 | `0x390003ff` strb wzr, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LDTRSH_32_ldst_unpriv | ARMv8.0 | signal | 84 | `0x78dffbfe` ldtrsh w30, [sp, #-1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x221f |
| STR_S_ldst_pos | ARMv8.0 | signal | 84 | `0xbd29e7ff` str s31, [sp, #10724] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| LDR_D_ldst_immpost | ARMv8.0 | signal | 84 | `0xfc57c7fe` ldr d30, [sp], #-132 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011084; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x2700fdd6b36c4922 |
| STR_B_ldst_immpre | ARMv8.0 | signal | 84 | `0x3c100fe1` str b1, [sp, #-256]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011008; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1008,0x1008] |
| FRINTZ_asimdmisc_R | ARMv8.0 | vreg | 48 | `0x0ea1985f` frintz v31.2s, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| LDRSH_32_ldst_pos | ARMv8.0 | signal | 84 | `0x79d17be0` ldrsh w0, [sp, #2236] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xffff9d46 |
| LDRSW_64_ldst_pos | ARMv8.0 | signal | 84 | `0xb99fffe0` ldrsw x0, [sp, #8188] (rand, spec OK): hw SIGBUS@800, tinyarm SIGSEGV@800;  |
| STR_Q_ldst_immpre | ARMv8.0 | signal | 84 | `0x3c9feffe` str q30, [sp, #-2]! (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011106; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1106,0x1115] |
| LDXRB_LR32_ldstexclr | ARMv8.0 | signal | 6 | `0x085f7fe0` ldxrb w0, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0x22 |
| CFINV_M_pstate | FEAT_FlagM | feature-exec | 80 | `0xd5004e1f` msr s0_0_c4_c14_0, xzr (rand, spec FEATURE:FEAT_FlagM): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0xd tinyarm=0xf |
| (unallocated near LSRV_64_dp_2src) | None | unalloc-exec | 79 | `0xbac12535` .inst 0xbac12535 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x21: hw=0x8 tinyarm=0x3 |
| FRINTI_asimdmisc_R | ARMv8.0 | vreg | 48 | `0x6ee19800` frinti v0.2d, v0.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x3ff0000000000000 tinyarm=0x3ff00000000000003ff0000000000000; fpsr: hw=0x80 tinyarm=0x0 |
| LDUR_64_ldst_unscaled | ARMv8.0 | signal | 78 | `0xf84013fe` ldur x30, [sp, #1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x30: hw=0x5adbee3c6ea46211 tinyarm=0x4a2700fdd6b36c49 |
| FRINTX_S_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e27401e` frintx s30, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0x7fff0001 |
| STR_B_ldst_immpost | ARMv8.0 | signal | 78 | `0x3c02e7e2` str b2, [sp], #46 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011136; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1108] |
| LDUR_D_ldst_unscaled | ARMv8.0 | signal | 78 | `0xfc5e33ea` ldur d10, [sp, #-29] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v10: hw=0xffff800000000000000000000000 tinyarm=0x15f0ab86615c3712 |
| FRINTM_asimdmisc_R | ARMv8.0 | vreg | 60 | `0x0e219855` frintm v21.2s, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v21: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| LDUR_32_ldst_unscaled | ARMv8.0 | signal | 78 | `0xb85843ff` ldur wzr, [sp, #-124] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804;  |
| LDUR_B_ldst_unscaled | ARMv8.0 | signal | 78 | `0x3c4aa3ff` ldur b31, [sp, #170] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0xd4 |
| STTRB_32_ldst_unpriv | ARMv8.0 | signal | 78 | `0x38001be0` sttrb w0, [sp, #1] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1109,0x1109] |
| (unallocated near LSLV_64_dp_2src) | None | unalloc-exec | 78 | `0x9a4d22ec` .inst 0x9a4d22ec ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| UCVTF_S64_float2int | ARMv8.0 | vreg | 12 | `0x9e2303c0` ucvtf s0, x30 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x51800008 tinyarm=0x51800009; fpsr: hw=0x10 tinyarm=0x0 |
| LDURB_32_ldst_unscaled | ARMv8.0 | signal | 78 | `0x3852e3e1` ldurb w1, [sp, #-210] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x1: hw=0x78bb26abab368d8a tinyarm=0xc9 |
| FRINTA_asimdmisc_R | ARMv8.0 | vreg | 42 | `0x2e21885f` frinta v31.2s, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc000007fc00000 tinyarm=0x7fffffffffffffff |
| LDURH_32_ldst_unscaled | ARMv8.0 | signal | 78 | `0x785553e0` ldurh w0, [sp, #-171] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x0: hw=0x1000011000 tinyarm=0xb16c |
| FRINTP_asimdmisc_R | ARMv8.0 | vreg | 48 | `0x4ea1883b` frintp v27.4s, v1.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v27: hw=0x7fc00000800000000000000000000000 tinyarm=0xffffffff800000000000000000000000 |
| FCMPE_D_floatcmp | ARMv8.0 | nzcv | 2 | `0x1e6123d0` fcmpe d30, d1 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDCLRAL_64_memop) | None | unalloc-exec | 75 | `0xf8fc91f9` .inst 0xf8fc91f9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near RORV_64_dp_2src) | None | unalloc-exec | 75 | `0xdacd2efd` .inst 0xdacd2efd ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x29: hw=0x7 tinyarm=0x2000000000000000 |
| (unallocated near LDEORAL_64_memop) | None | unalloc-exec | 72 | `0xf8df2182` .inst 0xf8df2182 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FMINNM_D_floatdp2 | ARMv8.0 | vreg | 72 | `0x1e7e785f` fminnm d31, d2, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x8000000000000000 tinyarm=0x800000007c00bc00; fpsr: hw=0x80 tinyarm=0x0 |
| LDTRH_32_ldst_unpriv | ARMv8.0 | signal | 72 | `0x78544be2` ldtrh w2, [sp, #-188] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; x2: hw=0x97e37c2ed50d898b tinyarm=0x3c17 |
| FRINTX_D_floatdp1 | ARMv8.0 | vreg | 6 | `0x1e674042` frintx d2, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| (unallocated near DCPS1_DC_exception) | None | unalloc-exec | 70 | `0xd5a323e1` .inst 0xd5a323e1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near DCPS2_DC_exception) | None | unalloc-exec | 69 | `0xd5ac4e42` .inst 0xd5ac4e42 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDSETAL_64_memop) | None | unalloc-exec | 65 | `0xf9fa310f` .inst 0xf9fa310f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST4_asisdlsop_DX4_r4d | ARMv8.0 | signal | 60 | `0x4dbea7fe` st4 {v30.d-v1.d}[1], [sp], x30 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x5adbee4c6ea57319; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| ST3_asisdlsop_DX3_r3d | ARMv8.0 | signal | 60 | `0x0d81a7f9` st3 {v25.d-v27.d}[0], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| ST2_asisdlsop_DX2_r2d | ARMv8.0 | signal | 60 | `0x0da987f6` st2 {v22.d-v23.d}[0], [sp], x9 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0xa062e06bcbc60535; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| ST1_asisdlsop_DX1_r1d | ARMv8.0 | signal | 60 | `0x0d8187e2` st1 {v2.d}[0], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD1_asisdlsop_DX1_r1d | ARMv8.0 | signal | 60 | `0x0dc287e2` ld1 {v2.d}[0], [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffff000000002700fdd6b36c4922 |
| LD3_asisdlsop_DX3_r3d | ARMv8.0 | signal | 60 | `0x0dc1a7fd` ld3 {v29.d-v31.d}[0], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; v29: hw=0x4affffff3eaaaaabbf800000 tinyarm=0x4affffff2700fdd6b36c4922 |
| LD2_asisdlsop_DX2_r2d | ARMv8.0 | signal | 60 | `0x0de187e1` ld2 {v1.d-v2.d}[0], [sp], x1 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x78bb26bbab379e92; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff00002700fdd6b36c4922 |
| LD4_asisdlsop_DX4_r4d | ARMv8.0 | signal | 60 | `0x4de2a7e2` ld4 {v2.d-v5.d}[1], [sp], x2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x97e37c3ed50e9a93; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x2700fdd6b36c4922ffffffff00000001 |
| (unallocated near LDAPR_32L_memop) | None | unalloc-exec | 57 | `0xb8bce32b` .inst 0xb8bce32b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| LD3R_asisdlsop_R3_i | ARMv8.0 | signal | 56 | `0x0ddfeffc` ld3r {v28.1d-v30.1d}, [sp], #24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011120; v28: hw=0x608d9499c98c9e514ce74654439e7fa9 tinyarm=0x2700fdd6b36c4922 |
| LD1_asisdlsep_I3_i3 | ARMv8.0 | signal | 56 | `0x0cdf6ff3` ld1 {v19.1d-v21.1d}, [sp], #24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011120; v19: hw=0xffffffffffffffff tinyarm=0x2700fdd6b36c4922 |
| (unallocated near SWPAL_64_memop) | None | unalloc-exec | 56 | `0xf9e78370` .inst 0xf9e78370 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST1_asisdlsep_I3_i3 | ARMv8.0 | signal | 56 | `0x0c9f67e2` st1 {v2.4h-v4.4h}, [sp], #24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011120; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| LD1_asisdlsep_I4_i4 | ARMv8.0 | signal | 56 | `0x0cdf23e3` ld1 {v3.8b-v6.8b}, [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0x2700fdd6b36c4922 |
| ST1_asisdlsep_I2_i2 | ARMv8.0 | signal | 56 | `0x0c9faffe` st1 {v30.1d-v31.1d}, [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| LD1R_asisdlsop_R1_i | ARMv8.0 | signal | 56 | `0x0ddfc7fe` ld1r {v30.4h}, [sp], #2 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110a; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x4922492249224922 |
| LD1_asisdlsep_I1_i1 | ARMv8.0 | signal | 56 | `0x0cdf7fe0` ld1 {v0.1d}, [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2700fdd6b36c4922 |
| LD4R_asisdlsop_R4_i | ARMv8.0 | signal | 56 | `0x4dffe7ff` ld4r {v31.8h-v2.8h}, [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xb36cb36cb36cb36cb36cb36cb36cb36c |
| ST1_asisdlsep_I1_i1 | ARMv8.0 | signal | 56 | `0x4c9f7fff` st1 {v31.2d}, [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| LD1_asisdlsep_I2_i2 | ARMv8.0 | signal | 56 | `0x4cdfafff` ld1 {v31.2d-v0.2d}, [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xbf98752e0be4c1ba97702d06e3dcb992 |
| ST1_asisdlsep_I4_i4 | ARMv8.0 | signal | 56 | `0x0c9f23ef` st1 {v15.8b-v18.8b}, [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| (unallocated near LDADDAL_64_memop) | None | unalloc-exec | 55 | `0xf8de00f6` .inst 0xf8de00f6 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near DCPS3_DC_exception) | None | unalloc-exec | 55 | `0xd5bc5a43` .inst 0xd5bc5a43 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDAPR_64L_memop) | None | unalloc-exec | 55 | `0xf8b6e161` .inst 0xf8b6e161 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CPYM_CPY_memcms) | None | unalloc-exec | 53 | `0xdc490698` .inst 0xdc490698 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LD3_asisdlsep_I3_i | ARMv8.0 | signal | 49 | `0x4cdf47ff` ld3 {v31.8h-v1.8h}, [sp], #48 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011138; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xa59ec7a0e9c20be42d064f28914ab36c |
| LD2_asisdlsep_I2_i | ARMv8.0 | signal | 49 | `0x4cdf8be1` ld2 {v1.4s-v2.4s}, [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xbe4c1bae3dcb992dbb4914ab36c4922 |
| ST4_asisdlsep_I4_i | ARMv8.0 | signal | 49 | `0x0c9f0be1` st4 {v1.2s-v4.2s}, [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| ST2_asisdlsep_I2_i | ARMv8.0 | signal | 49 | `0x0c9f8be0` st2 {v0.2s-v1.2s}, [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| LD1R_asisdlso_R1 | ARMv8.0 | signal | 48 | `0x0d40c3e2` ld1r {v2.8b}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x2222222222222222 |
| AXFLAG_M_pstate | FEAT_FlagM2 | feature-exec | 48 | `0xd5004b5f` msr s0_0_c4_c11_2, xzr (ptr-rz, spec FEATURE:FEAT_FlagM2): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x4 tinyarm=0xf |
| FMAXP_asisdpair_only_SD | ARMv8.0 | vreg | 30 | `0x7e70f822` fmaxp d2, v1.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x7ff8000000000000 tinyarm=0xffffffff80000000 |
| LD1_asisdlse_R3_3v | ARMv8.0 | signal | 48 | `0x4c4067e1` ld1 {v1.8h-v3.8h}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0xbf98752e0be4c1ba97702d06e3dcb992 |
| LD1_asisdlse_R1_1v | ARMv8.0 | signal | 48 | `0x4c407bff` ld1 {v31.4s}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922 |
| LD1_asisdlse_R2_2v | ARMv8.0 | signal | 48 | `0x0c40affe` ld1 {v30.1d-v31.1d}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x2700fdd6b36c4922; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0x4f2805fedbb4914a |
| ST1_asisdlse_R2_2v | ARMv8.0 | signal | 48 | `0x0c00abe1` st1 {v1.2s-v2.2s}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| ST1_asisdlse_R4_4v | ARMv8.0 | signal | 48 | `0x4c0023ff` st1 {v31.16b-v2.16b}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1147] |
| FCMPE_SZ_floatcmp | ARMv8.0 | nzcv | 6 | `0x1e2523f8` fcmpe s31, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| LD4R_asisdlso_R4 | ARMv8.0 | signal | 48 | `0x0d60efe0` ld4r {v0.1d-v3.1d}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2700fdd6b36c4922; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x4f2805fedbb4914a |
| XAFLAG_M_pstate | FEAT_FlagM2 | feature-exec | 48 | `0xd5004d3f` msr s0_0_c4_c13_1, xzr (edge, spec FEATURE:FEAT_FlagM2): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x8 tinyarm=0x9 |
| LD2R_asisdlso_R2 | ARMv8.0 | signal | 48 | `0x0d60c7e2` ld2r {v2.4h-v3.4h}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x4922492249224922; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0xb36cb36cb36cb36c |
| LD2R_asisdlsop_R2_i | ARMv8.0 | signal | 48 | `0x4dffcbe0` ld2r {v0.4s-v1.4s}, [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0xb36c4922b36c4922b36c4922b36c4922 |
| ST1_asisdlse_R1_1v | ARMv8.0 | signal | 48 | `0x0c007ffe` st1 {v30.1d}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD1_asisdlse_R4_4v | ARMv8.0 | signal | 48 | `0x4c4027fb` ld1 {v27.8h-v30.8h}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v27: hw=0xffffffffffffffff7fffffffffffffff tinyarm=0x4f2805fedbb4914a2700fdd6b36c4922; v28: hw=0x608d9499c98c9e514ce74654439e7fa9 tinyarm=0xbf98752e0be4c1ba97702d06e3dcb992 |
| LD3R_asisdlso_R3 | ARMv8.0 | signal | 48 | `0x4d40efff` ld3r {v31.2d-v1.2d}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x4f2805fedbb4914a4f2805fedbb4914a; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x97702d06e3dcb99297702d06e3dcb992 |
| ST1_asisdlse_R3_3v | ARMv8.0 | signal | 48 | `0x0c006be2` st1 {v2.2s-v4.2s}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| (unallocated near CPYET_CPY_memcms) | None | unalloc-exec | 46 | `0xdc8a3413` .inst 0xdc8a3413 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETPT_SET_memcms) | None | unalloc-exec | 45 | `0xf9d616bd` .inst 0xf9d616bd ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near UDIV_32_dp_2src) | None | unalloc-exec | 44 | `0x3ac9094a` .inst 0x3ac9094a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x10: hw=0x1000010ec0 tinyarm=0x5a40 |
| LD3_asisdlse_R3 | ARMv8.0 | signal | 42 | `0x0c404bf6` ld3 {v22.2s-v24.2s}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v22: hw=0x41effffffff0000041dfffffffe00000 tinyarm=0x4f2805feb36c4922; v23: hw=0x7c00fe553800fe553800fc003800bc00 tinyarm=0xe3dcb9922700fdd6 |
| ST3_asisdlse_R3 | ARMv8.0 | signal | 42 | `0x0c004bff` st3 {v31.2s-v1.2s}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| FCMEQ_asimdmisc_FZ | ARMv8.0 | vreg | 30 | `0x0ea0dbe3` fcmeq v3.2s, v31.2s, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v3: hw=0xffffffff tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| ST3_asisdlsep_I3_i | ARMv8.0 | signal | 42 | `0x0c9f4be2` st3 {v2.2s-v4.2s}, [sp], #24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011120; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| ST2_asisdlse_R2 | ARMv8.0 | signal | 42 | `0x4c008be1` st2 {v1.4s-v2.4s}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| (unallocated near CPYEWTN_CPY_memcms) | None | unalloc-exec | 42 | `0xdc99d75e` .inst 0xdc99d75e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FMINP_asisdpair_only_SD | ARMv8.0 | vreg | 42 | `0x7ef0f83f` fminp d31, v1.2d (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7ff8000000000000 tinyarm=0xffffffff80000000 |
| FMINV_asimdall_only_SD | ARMv8.0 | vreg | 30 | `0x6eb0f801` fminv s1, v0.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc00000 tinyarm=0x7fff0001; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near CPYERN_CPY_memcms) | None | unalloc-exec | 42 | `0xdc83867f` .inst 0xdc83867f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FCMPE_DZ_floatcmp | ARMv8.0 | nzcv | 6 | `0x1e6023d8` fcmpe d30, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| FMAXV_asimdall_only_SD | ARMv8.0 | vreg | 24 | `0x6e30fa5e` fmaxv s30, v18.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7fc00000 tinyarm=0xffffffff |
| LD4_asisdlse_R4 | ARMv8.0 | signal | 42 | `0x4c4007ef` ld4 {v15.8h-v18.8h}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v15: hw=0xfc00000004007d007d00000080007bff tinyarm=0x615a593231eae9c2c1bab992914a4922; v16: hw=0xff007f8181fe800001010081008081ff tinyarm=0xab84837c7b54530c0be4e3dcdbb4b36c |
| LD4_asisdlsep_I4_i | ARMv8.0 | signal | 42 | `0x0cdf03e0` ld4 {v0.8b-v3.8b}, [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2eba0692fe4ad622 |
| LD2_asisdlse_R2 | ARMv8.0 | signal | 42 | `0x4c4083fe` ld2 {v30.16b-v31.16b}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0x982ee4ba7006dc9228feb44a00d66c22; v31: hw=0x380004000001bc00fe5538003c0003ff tinyarm=0xbf750bc1972de3b94f05db9127fdb349 |
| ST4_asisdlse_R4 | ARMv8.0 | signal | 42 | `0x4c0007fc` st4 {v28.8h-v31.8h}, [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1147] |
| (unallocated near CPYPRN_CPY_memcms) | None | unalloc-exec | 41 | `0xdc0f867c` .inst 0xdc0f867c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near ADCS_64_addsub_carry) | None | unalloc-exec | 40 | `0xba98015c` .inst 0xba98015c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x28: hw=0x1000011340 tinyarm=0x1000010ec0 |
| (unallocated near SETGMN_SET_memcms) | None | unalloc-exec | 39 | `0xdcce6428` .inst 0xdcce6428 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETET_SET_memcms) | None | unalloc-exec | 39 | `0xf9d69709` .inst 0xf9d69709 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPRTRN_CPY_memcms) | None | unalloc-exec | 38 | `0xdc0ca63b` .inst 0xdc0ca63b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYETWN_CPY_memcms) | None | unalloc-exec | 38 | `0xdc95749b` .inst 0xdc95749b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMTN_CPY_memcms) | None | unalloc-exec | 38 | `0xdc5cf4c0` .inst 0xdc5cf4c0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPTN_CPY_memcms) | None | unalloc-exec | 37 | `0xdc06f45c` .inst 0xdc06f45c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGEN_SET_memcms) | None | unalloc-exec | 37 | `0xdcdea575` .inst 0xdcdea575 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYETN_CPY_memcms) | None | unalloc-exec | 36 | `0xdc8ff5fa` .inst 0xdc8ff5fa ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FMINNMP_asisdpair_only_SD | ARMv8.0 | vreg | 36 | `0x7eb0cbe2` fminnmp s2, v31.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v2: hw=0x80000000 tinyarm=0x805580fe; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near CPYMWTN_CPY_memcms) | None | unalloc-exec | 36 | `0xdc4bd68c` .inst 0xdc4bd68c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETMT_SET_memcms) | None | unalloc-exec | 36 | `0xf9cb5711` .inst 0xf9cb5711 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETMTN_SET_memcms) | None | unalloc-exec | 35 | `0xf9c977c5` .inst 0xf9c977c5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYEWTRN_CPY_memcms) | None | unalloc-exec | 35 | `0xdc8a97b7` .inst 0xdc8a97b7 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYEWTWN_CPY_memcms) | None | unalloc-exec | 35 | `0xdc9d543b` .inst 0xdc9d543b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMRTRN_CPY_memcms) | None | unalloc-exec | 35 | `0xdc51a46d` .inst 0xdc51a46d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGET_SET_memcms) | None | unalloc-exec | 34 | `0xdcd89661` .inst 0xdcd89661 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMWN_CPY_memcms) | None | unalloc-exec | 34 | `0xdc5b4530` .inst 0xdc5b4530 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETPTN_SET_memcms) | None | unalloc-exec | 34 | `0xf9db3647` .inst 0xf9db3647 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SUBPS_64S_dp_2src) | None | unalloc-exec | 34 | `0xbac30a28` .inst 0xbac30a28 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0x0 |
| (unallocated near SETGETN_SET_memcms) | None | unalloc-exec | 34 | `0xdcd5b6f6` .inst 0xdcd5b6f6 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGMTN_SET_memcms) | None | unalloc-exec | 33 | `0xdccf7550` .inst 0xdccf7550 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGMT_SET_memcms) | None | unalloc-exec | 33 | `0xdcc655e5` .inst 0xdcc655e5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETMN_SET_memcms) | None | unalloc-exec | 32 | `0xf9c26567` .inst 0xf9c26567 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGPT_SET_memcms) | None | unalloc-exec | 32 | `0xdcd61739` .inst 0xdcd61739 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near TCANCEL_EX_exception) | None | unalloc-exec | 32 | `0xd5691740` .inst 0xd5691740 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYP_CPY_memcms) | None | unalloc-exec | 32 | `0xdc1b07b3` .inst 0xdc1b07b3 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CASPA_CP64_comswappr) | None | unalloc-exec | 32 | `0x68727d4d` .inst 0x68727d4d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x13: hw=0x7 tinyarm=0x4ebce95 |
| (unallocated near CPYERTN_CPY_memcms) | None | unalloc-exec | 32 | `0xdc87e791` .inst 0xdc87e791 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMTWN_CPY_memcms) | None | unalloc-exec | 32 | `0xdc5a76b1` .inst 0xdc5a76b1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYERTWN_CPY_memcms) | None | unalloc-exec | 31 | `0xdc856493` .inst 0xdc856493 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYERT_CPY_memcms) | None | unalloc-exec | 31 | `0xdc8624eb` .inst 0xdc8624eb ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near RMIF_only_rmif) | None | unalloc-exec | 31 | `0xba9a07c9` .inst 0xba9a07c9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x9: hw=0x3 tinyarm=0x10000113c0 |
| (unallocated near CPYPWN_CPY_memcms) | None | unalloc-exec | 31 | `0xdc19448d` .inst 0xdc19448d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPWTRN_CPY_memcms) | None | unalloc-exec | 31 | `0xdc079451` .inst 0xdc079451 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPRTN_CPY_memcms) | None | unalloc-exec | 31 | `0xdc01e60d` .inst 0xdc01e60d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMRT_CPY_memcms) | None | unalloc-exec | 31 | `0xdc40273b` .inst 0xdc40273b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPWTN_CPY_memcms) | None | unalloc-exec | 30 | `0xdc18d43b` .inst 0xdc18d43b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FCVT_SH_floatdp1 | ARMv8.0 | vreg | 30 | `0x1ee2400e` fcvt s14, h0 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v14: hw=0xc7ffe000 tinyarm=0xffffe000 |
| TSTART_BR_systemresult | FEAT_TME | feature-exec | 30 | `0xd5233061` tstart x1 (ptr, spec FEATURE:FEAT_TME): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPRTWN_CPY_memcms) | None | unalloc-exec | 30 | `0xdc19658c` .inst 0xdc19658c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| WFET_only_systeminstrswithreg | FEAT_WFxT | feature-exec | 30 | `0xd5031010` wfet x16 (rand, spec FEATURE:FEAT_WFxT): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGP_SET_memcms) | None | unalloc-exec | 30 | `0xdcd2069b` .inst 0xdcd2069b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FCVT_DH_floatdp1 | ARMv8.0 | vreg | 30 | `0x1ee2c3fe` fcvt d30, h31 (ptr-rz, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0xc0fffc0000000000 tinyarm=0xfffffc0000000000 |
| (unallocated near CPYPWT_CPY_memcms) | None | unalloc-exec | 30 | `0xdc0c1440` .inst 0xdc0c1440 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FRECPX_asisdmisc_R | ARMv8.0 | vreg | 18 | `0x5ea1f840` frecpx s0, s2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7fc00000 tinyarm=0xffffffff |
| (unallocated near CPYMN_CPY_memcms) | None | unalloc-exec | 30 | `0xdc4dc5e0` .inst 0xdc4dc5e0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETP_SET_memcms) | None | unalloc-exec | 30 | `0xf9c905a5` .inst 0xf9c905a5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| WFIT_only_systeminstrswithreg | FEAT_WFxT | feature-exec | 30 | `0xd5031021` wfit x1 (rand, spec FEATURE:FEAT_WFxT): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMWTWN_CPY_memcms) | None | unalloc-exec | 30 | `0xdc405412` .inst 0xdc405412 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGPN_SET_memcms) | None | unalloc-exec | 30 | `0xdcce2401` .inst 0xdcce2401 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| TTEST_BR_systemresult | FEAT_TME | feature-exec | 30 | `0xd523317e` ttest x30 (rand, spec FEATURE:FEAT_TME): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMRTWN_CPY_memcms) | None | unalloc-exec | 29 | `0xdc5e65d6` .inst 0xdc5e65d6 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMRN_CPY_memcms) | None | unalloc-exec | 29 | `0xdc448479` .inst 0xdc448479 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYEN_CPY_memcms) | None | unalloc-exec | 29 | `0xdc95c541` .inst 0xdc95c541 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYMWT_CPY_memcms) | None | unalloc-exec | 29 | `0xdc4117bb` .inst 0xdc4117bb ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SDIV_64_dp_2src) | None | unalloc-exec | 29 | `0xbac50d8e` .inst 0xbac50d8e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x14: hw=0x1000010fc7 tinyarm=0x2000021e8 |
| (unallocated near SETM_SET_memcms) | None | unalloc-exec | 29 | `0xf9d2461f` .inst 0xf9d2461f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGE_SET_memcms) | None | unalloc-exec | 29 | `0xdcd685bf` .inst 0xdcd685bf ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LD1_asisdlsop_S1_i1s | ARMv8.0 | signal | 28 | `0x4ddf93fe` ld1 {v30.s}[3], [sp], #4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110c; v30: hw=0x43f00000000000007fefffffffffffff tinyarm=0xb36c4922000000007fefffffffffffff |
| (unallocated near SDIV_32_dp_2src) | None | unalloc-exec | 28 | `0x3ad20cb5` .inst 0x3ad20cb5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x21: hw=0x8 tinyarm=0x0 |
| ST2_asisdlsop_S2_i2s | ARMv8.0 | signal | 28 | `0x0dbf83f8` st2 {v24.s-v25.s}[0], [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| (unallocated near CPYMRTN_CPY_memcms) | None | unalloc-exec | 28 | `0xdc5ae7b8` .inst 0xdc5ae7b8 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST1_asisdlsop_S1_i1s | ARMv8.0 | signal | 28 | `0x4d9f93ff` st1 {v31.s}[3], [sp], #4 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x100001110c; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| LD3_asisdlsop_S3_i3s | ARMv8.0 | signal | 28 | `0x4ddfa3e8` ld3 {v8.s-v10.s}[2], [sp], #12 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011114; v8: hw=0x1ff7f8100ff80fefffefe81fe818055 tinyarm=0x1ff7f81b36c4922fffefe81fe818055 |
| (unallocated near CPYPWTWN_CPY_memcms) | None | unalloc-exec | 28 | `0xdc1e574d` .inst 0xdc1e574d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST3_asisdlsop_S3_i3s | ARMv8.0 | signal | 28 | `0x4d9fb3f2` st3 {v18.s-v20.s}[3], [sp], #12 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011114; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1113] |
| ST4_asisdlsop_S4_i4s | ARMv8.0 | signal | 28 | `0x0dbfb3f4` st4 {v20.s-v23.s}[1], [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| LD4_asisdlsop_S4_i4s | ARMv8.0 | signal | 28 | `0x0dffb3fe` ld4 {v30.s-v1.s}[1], [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe55558080dbb4914a55ff7f80 |
| (unallocated near CASPAL_CP64_comswappr) | None | unalloc-exec | 27 | `0x6867fc13` .inst 0x6867fc13 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x19: hw=0x1 tinyarm=0x6d4a17fc |
| (unallocated near ADCS_32_addsub_carry) | None | unalloc-exec | 27 | `0x3a8e01ed` .inst 0x3a8e01ed ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x13: hw=0x7 tinyarm=0x2 |
| (unallocated near CPYPTRN_CPY_memcms) | None | unalloc-exec | 27 | `0xdc1db718` .inst 0xdc1db718 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYEWT_CPY_memcms) | None | unalloc-exec | 27 | `0xdc9016aa` .inst 0xdc9016aa ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETPN_SET_memcms) | None | unalloc-exec | 26 | `0xf9c62659` .inst 0xf9c62659 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SBCS_32_addsub_carry) | None | unalloc-exec | 26 | `0x7a950362` .inst 0x7a950362 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x2: hw=0x1000010cc0 tinyarm=0x20 |
| (unallocated near CPYMWTRN_CPY_memcms) | None | unalloc-exec | 26 | `0xdc4995ff` .inst 0xdc4995ff ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETETN_SET_memcms) | None | unalloc-exec | 26 | `0xf9cab572` .inst 0xf9cab572 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYPT_CPY_memcms) | None | unalloc-exec | 26 | `0xdc113753` .inst 0xdc113753 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETGPTN_SET_memcms) | None | unalloc-exec | 25 | `0xdcdc3455` .inst 0xdcdc3455 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETE_SET_memcms) | None | unalloc-exec | 25 | `0xf9c2877a` .inst 0xf9c2877a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near UDIV_64_dp_2src) | None | unalloc-exec | 25 | `0x9a5a0a46` .inst 0x9a5a0a46 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| PACIZA_64Z_dp_1src | FEAT_PAuth | feature-exec | 25 | `0xdac123e0` paciza x0 (edge, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x0: hw=0x43000000000000 tinyarm=0x0 |
| PACDZA_64Z_dp_1src | FEAT_PAuth | feature-exec | 25 | `0xdac12be1` pacdza x1 (ptr-rz, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x1: hw=0x2d000000000000 tinyarm=0x0 |
| PACIZB_64Z_dp_1src | FEAT_PAuth | feature-exec | 25 | `0xdac127eb` pacizb x11 (edge, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x11: hw=0x73000000000002 tinyarm=0x0 |
| (unallocated near CPYETRN_CPY_memcms) | None | unalloc-exec | 25 | `0xdc83b66c` .inst 0xdc83b66c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SETEN_SET_memcms) | None | unalloc-exec | 25 | `0xf9c7a4a9` .inst 0xf9c7a4a9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| PACDZB_64Z_dp_1src | FEAT_PAuth | feature-exec | 25 | `0xdac12fe1` pacdzb x1 (rand, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x1: hw=0x789826abab368d8a tinyarm=0x0 |
| (unallocated near SBCS_64_addsub_carry) | None | unalloc-exec | 25 | `0xfa9700f9` .inst 0xfa9700f9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x25: hw=0x3 tinyarm=0x10 |
| (unallocated near CPYE_CPY_memcms) | None | unalloc-exec | 25 | `0xdc8f0793` .inst 0xdc8f0793 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LD2_asisdlso_S2_2s | ARMv8.0 | signal | 24 | `0x0d6093e1` ld2 {v1.s-v2.s}[1], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff0000b36c4922ffffff00; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffff000000002700fdd600000001 |
| FMAXNMP_asisdpair_only_SD | ARMv8.0 | vreg | 6 | `0x7e30c841` fmaxnmp s1, v2.2s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7fc00000 tinyarm=0xffffffff |
| ST1_asisdlso_S1_1s | ARMv8.0 | signal | 24 | `0x4d0083e0` st1 {v0.s}[2], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110b] |
| ST2_asisdlso_S2_2s | ARMv8.0 | signal | 24 | `0x0d2093e2` st2 {v2.s-v3.s}[1], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD4_asisdlso_S4_4s | ARMv8.0 | signal | 24 | `0x0d60a3ff` ld4 {v31.s-v2.s}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe55558080815500012700fdd6; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff000000ff8000dbb4914a |
| ST4_asisdlso_S4_4s | ARMv8.0 | signal | 24 | `0x0d20a3e6` st4 {v6.s-v9.s}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| FRINTP_D_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e64c0df` frintp d31, d6 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x0 tinyarm=0x3ff0000000000000; fpsr: hw=0x80 tinyarm=0x0 |
| LD3_asisdlso_S3_3s | ARMv8.0 | signal | 24 | `0x4d40a3e2` ld3 {v2.s-v4.s}[2], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffffb36c4922ffffffff00000001; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0x7fffffff2700fdd60000000000000000 |
| (unallocated near CPYPTWN_CPY_memcms) | None | unalloc-exec | 24 | `0xdc13741d` .inst 0xdc13741d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| LD1_asisdlso_S1_1s | ARMv8.0 | signal | 24 | `0x4d4083e0` ld1 {v0.s}[2], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffeb36c49228155000155ff7f80 |
| (unallocated near CRC32W_32C_dp_2src) | None | unalloc-exec | 24 | `0x1a414a6c` .inst 0x1a414a6c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0xc |
| LD2_asisdlsop_S2_i2s | ARMv8.0 | signal | 24 | `0x4dff83e2` ld2 {v2.s-v3.s}[2], [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffffb36c4922ffffffff00000001 |
| FMINNMV_asimdall_only_SD | ARMv8.0 | vreg | 12 | `0x6eb0c800` fminnmv s0, v0.4s (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x80000000 tinyarm=0x80008000; fpsr: hw=0x80 tinyarm=0x0 |
| ST3_asisdlso_S3_3s | ARMv8.0 | signal | 24 | `0x0d00a3ee` st3 {v14.s-v16.s}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1113] |
| (unallocated near CPYERTRN_CPY_memcms) | None | unalloc-exec | 23 | `0xdc9da6ee` .inst 0xdc9da6ee ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CRC32CW_32C_dp_2src) | None | unalloc-exec | 23 | `0x1a5c5aeb` .inst 0x1a5c5aeb ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near CPYPRT_CPY_memcms) | None | unalloc-exec | 23 | `0xdc0727fe` .inst 0xdc0727fe ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDSMIN_32_memop) | None | unalloc-exec | 22 | `0xb827d2a0` .inst 0xb827d2a0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CPYPN_CPY_memcms) | None | unalloc-exec | 22 | `0xdc16c57f` .inst 0xdc16c57f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near CPYEWN_CPY_memcms) | None | unalloc-exec | 21 | `0xdc9c47a2` .inst 0xdc9c47a2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| DSB_BOn_barriers | FEAT_XS | feature-exec | 20 | `0xd503363f` dsb nshnxs (ptr, spec FEATURE:FEAT_XS): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SVC_EX_exception) | None | unalloc-exec | 20 | `0xd507eb61` msr s0_7_c14_c11_3, x1 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near ADC_64_addsub_carry) | None | unalloc-exec | 20 | `0x9a5e00e1` .inst 0x9a5e00e1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near SETGM_SET_memcms) | None | unalloc-exec | 20 | `0xdcc0444a` .inst 0xdcc0444a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDSMINAL_32_memop) | None | unalloc-exec | 19 | `0xb8e5d073` .inst 0xb8e5d073 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CRC32B_32C_dp_2src) | None | unalloc-exec | 19 | `0x1a4442e0` .inst 0x1a4442e0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near BRK_EX_exception) | None | unalloc-exec | 19 | `0xd523b000` mrs x0, s0_3_c11_c0_0 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDSMINL_32_memop) | None | unalloc-exec | 19 | `0xb873d12e` .inst 0xb873d12e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CPYMT_CPY_memcms) | None | unalloc-exec | 19 | `0xdc5434b4` .inst 0xdc5434b4 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FRINTP_S_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e24c01f` frintp s31, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc00000 tinyarm=0x7fff0001 |
| FRINTI_S_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e27c015` frinti s21, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v21: hw=0x7fc00000 tinyarm=0x7fff0001 |
| (unallocated near LDUMAXL_32_memop) | None | unalloc-exec | 18 | `0xb860e1bd` .inst 0xb860e1bd ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FRINTA_S_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e264000` frinta s0, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v0: hw=0x7fc00000 tinyarm=0x7fff0001 |
| (unallocated near LDUMAXAL_32_memop) | None | unalloc-exec | 18 | `0xb8efe331` .inst 0xb8efe331 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDEORL_64_memop) | None | unalloc-exec | 18 | `0xf862a32e` .inst 0xf862a32e ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDSETA_32_memop) | None | unalloc-exec | 18 | `0xb8b9b0e2` .inst 0xb8b9b0e2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CPYMTRN_CPY_memcms) | None | unalloc-exec | 18 | `0xdc57b72f` .inst 0xdc57b72f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FRINTI_D_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e67c21e` frinti d30, d16 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v30: hw=0x7ff8000000000000 tinyarm=0xffffffffff007fff |
| FCVT_DS_floatdp1 | ARMv8.0 | vreg | 18 | `0x1e22c001` fcvt d1, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0x7ff8000000000000 tinyarm=0x7fffe00020000000 |
| (unallocated near HLT_EX_exception) | None | unalloc-exec | 18 | `0xd5460b80` .inst 0xd5460b80 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| FRINTM_S_floatdp1 | ARMv8.0 | vreg | 18 | `0x1e254009` frintm s9, s0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v9: hw=0x7fc00000 tinyarm=0x7fff0001 |
| FRINTZ_S_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e25c05f` frintz s31, s2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7fc00000 tinyarm=0xffffffff |
| (unallocated near LDSMINL_64_memop) | None | unalloc-exec | 18 | `0xf878d2a7` .inst 0xf878d2a7 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FRINTM_D_floatdp1 | ARMv8.0 | vreg | 18 | `0x1e65431f` frintm d31, d24 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v31: hw=0x7ff8000000000000 tinyarm=0x7fff7fffff00ff00 |
| FRINTN_S_floatdp1 | ARMv8.0 | vreg | 12 | `0x1e244047` frintn s7, s2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v7: hw=0x7fc00000 tinyarm=0xffffffff |
| (unallocated near LDSMAXL_64_memop) | None | unalloc-exec | 17 | `0xf862c1ed` .inst 0xf862c1ed ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDEORAL_32_memop) | None | unalloc-exec | 17 | `0xb8f4a2f5` .inst 0xb8f4a2f5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDUMAXL_64_memop) | None | unalloc-exec | 17 | `0xf864e36d` .inst 0xf864e36d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near SMC_EX_exception) | None | unalloc-exec | 17 | `0xd5074da3` msr s0_7_c4_c13_5, x3 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near IRG_64I_dp_2src) | None | unalloc-exec | 17 | `0x9a5e11a0` .inst 0x9a5e11a0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near SMAX_64_dp_2src) | None | unalloc-exec | 16 | `0x9a566006` .inst 0x9a566006 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near SMAX_32_dp_2src) | None | unalloc-exec | 16 | `0x1a4b61c1` .inst 0x1a4b61c1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x1 |
| (unallocated near LDSET_32_memop) | None | unalloc-exec | 16 | `0xb823b331` .inst 0xb823b331 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDUMINAL_32_memop) | None | unalloc-exec | 16 | `0xb8e4f360` .inst 0xb8e4f360 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDCLRAL_32_memop) | None | unalloc-exec | 16 | `0xb8e4916a` .inst 0xb8e4916a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDSMAXL_32_memop) | None | unalloc-exec | 15 | `0xb86ec2a0` .inst 0xb86ec2a0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near HVC_EX_exception) | None | unalloc-exec | 15 | `0xd5068fa2` msr s0_6_c8_c15_5, x2 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDUMINA_64_memop) | None | unalloc-exec | 15 | `0xf8b8f176` .inst 0xf8b8f176 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDCLRA_64_memop) | None | unalloc-exec | 15 | `0xf8af9163` .inst 0xf8af9163 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDUMAX_32_memop) | None | unalloc-exec | 15 | `0xb820e224` .inst 0xb820e224 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDSETAL_32_memop) | None | unalloc-exec | 15 | `0xb8e1b1ff` .inst 0xb8e1b1ff ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near ADC_32_addsub_carry) | None | unalloc-exec | 15 | `0x1a580248` .inst 0x1a580248 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near SBC_64_addsub_carry) | None | unalloc-exec | 15 | `0xda4600c2` .inst 0xda4600c2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near LDUMIN_64_memop) | None | unalloc-exec | 15 | `0xf822f2a0` .inst 0xf822f2a0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near CRC32CB_32C_dp_2src) | None | unalloc-exec | 15 | `0x1a5453ae` .inst 0x1a5453ae ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x0 |
| (unallocated near LDCLRL_64_memop) | None | unalloc-exec | 15 | `0xf86490ae` .inst 0xf86490ae ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| ST4_asisdlsop_D4_i4d | ARMv8.0 | signal | 14 | `0x0dbfa7e7` st4 {v7.d-v10.d}[0], [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| (unallocated near SBC_32_addsub_carry) | None | unalloc-exec | 14 | `0x5a5602a6` .inst 0x5a5602a6 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8 |
| LD4_asisdlsop_D4_i4d | ARMv8.0 | signal | 14 | `0x0dffa7fe` ld4 {v30.d-v1.d}[0], [sp], #32 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011128; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe5555808097702d06e3dcb992 |
| LD1_asisdlsop_D1_i1d | ARMv8.0 | signal | 14 | `0x4ddf87e0` ld1 {v0.d}[1], [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x2700fdd6b36c49228155000155ff7f80 |
| LD3_asisdlsop_D3_i3d | ARMv8.0 | signal | 14 | `0x0ddfa7e1` ld3 {v1.d-v3.d}[0], [sp], #24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011120; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff00002700fdd6b36c4922 |
| ST2_asisdlsop_D2_i2d | ARMv8.0 | signal | 14 | `0x4dbf87f5` st2 {v21.d-v22.d}[1], [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| ST3_asisdlsop_D3_i3d | ARMv8.0 | signal | 14 | `0x0d9fa7f3` st3 {v19.d-v21.d}[0], [sp], #24 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011120; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| (unallocated near MSR_SI_pstate) | None | unalloc-exec | 14 | `0xd507417e` msr s0_7_c4_c1_3, x30 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| ST1_asisdlsop_D1_i1d | ARMv8.0 | signal | 14 | `0x0d9f87e1` st1 {v1.d}[0], [sp], #8 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011110; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| LD2_asisdlsop_D2_i2d | ARMv8.0 | signal | 14 | `0x0dff87e3` ld2 {v3.d-v4.d}[0], [sp], #16 (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; sp: hw=0x1000011108 tinyarm=0x1000011118; v3: hw=0x7fffffffffffffff0000000000000000 tinyarm=0x7fffffffffffffff2700fdd6b36c4922 |
| (unallocated near SMIN_32_dp_2src) | None | unalloc-exec | 14 | `0x1a5c6b0b` .inst 0x1a5c6b0b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0xb |
| (unallocated near LDSETA_64_memop) | None | unalloc-exec | 13 | `0xf8a1b23f` .inst 0xf8a1b23f ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDUMAX_64_memop) | None | unalloc-exec | 13 | `0xf829e0e9` .inst 0xf829e0e9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near SMIN_64_dp_2src) | None | unalloc-exec | 13 | `0x9a40688d` .inst 0x9a40688d ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0xd |
| (unallocated near LDUMINL_32_memop) | None | unalloc-exec | 13 | `0xb861f0e3` .inst 0xb861f0e3 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDSMIN_64_memop) | None | unalloc-exec | 12 | `0xf828d0ea` .inst 0xf828d0ea ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FRINTA_D_floatdp1 | ARMv8.0 | vreg | 6 | `0x1e664048` frinta d8, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v8: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| FRINTN_D_floatdp1 | ARMv8.0 | vreg | 6 | `0x1e644059` frintn d25, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v25: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| (unallocated near LDEORA_64_memop) | None | unalloc-exec | 12 | `0xf8bda0f3` .inst 0xf8bda0f3 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| ST2_asisdlso_D2_2d | ARMv8.0 | signal | 12 | `0x0d2087f0` st2 {v16.d-v17.d}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1117] |
| (unallocated near LDSETL_64_memop) | None | unalloc-exec | 12 | `0xf867b261` .inst 0xf867b261 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FCMEQ_asisdmisc_FZ | ARMv8.0 | vreg | 12 | `0x5ea0dbe1` fcmeq s1, s31, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v1: hw=0xffffffff tinyarm=0x0; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDEORL_32_memop) | None | unalloc-exec | 12 | `0xb87aa031` .inst 0xb87aa031 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| ST1_asisdlso_D1_1d | ARMv8.0 | signal | 12 | `0x4d0087fe` st1 {v30.d}[1], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x110f] |
| FRINTZ_D_floatdp1 | ARMv8.0 | vreg | 6 | `0x1e65c04f` frintz d15, d2 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; v15: hw=0x7ff8000000000000 tinyarm=0x7fffffffffffffff |
| LD1_asisdlso_D1_1d | ARMv8.0 | signal | 12 | `0x0d4087e2` ld1 {v2.d}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x7fffffff000000002700fdd6b36c4922 |
| ST4_asisdlso_D4_4d | ARMv8.0 | signal | 12 | `0x4d20a7fe` st4 {v30.d-v1.d}[1], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x1127] |
| ST3_asisdlso_D3_3d | ARMv8.0 | signal | 12 | `0x0d00a7ff` st3 {v31.d-v1.d}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; data: hw=[0xffffffff,0xffffffff] tinyarm=[0x1108,0x111f] |
| LD2_asisdlso_D2_2d | ARMv8.0 | signal | 12 | `0x0d6087e6` ld2 {v6.d-v7.d}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v6: hw=0x41dfffffffe000007ff0000000000001 tinyarm=0x41dfffffffe000002700fdd6b36c4922; v7: hw=0x3c00000080007c003c007e017d000400 tinyarm=0x3c00000080007c004f2805fedbb4914a |
| LD3_asisdlso_D3_3d | ARMv8.0 | signal | 12 | `0x4d40a7e1` ld3 {v1.d-v3.d}[1], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0x2700fdd6b36c492200ff8000ffffff00; v2: hw=0x7fffffff00000000ffffffff00000001 tinyarm=0x4f2805fedbb4914affffffff00000001 |
| LD4_asisdlso_D4_4d | ARMv8.0 | signal | 12 | `0x0d60a7ff` ld4 {v31.d-v2.d}[0], [sp] (rand, spec OK): hw SIGBUS@800, tinyarm SIGILL@804; v0: hw=0x7f807ffe555580808155000155ff7f80 tinyarm=0x7f807ffe555580804f2805fedbb4914a; v1: hw=0xff0000ff000000ff8000ffffff00 tinyarm=0xff0000ff000097702d06e3dcb992 |
| (unallocated near LDSETL_32_memop) | None | unalloc-exec | 12 | `0xb873b162` .inst 0xb873b162 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDUMINL_64_memop) | None | unalloc-exec | 11 | `0xf869f320` .inst 0xf869f320 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FCMP_D_floatcmp | ARMv8.0 | nzcv | 2 | `0x1e7e2020` fcmp d1, d30 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x2; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDCLR_64_memop) | None | unalloc-exec | 11 | `0xf8219376` .inst 0xf8219376 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDEOR_32_memop) | None | unalloc-exec | 11 | `0xb839a2ad` .inst 0xb839a2ad ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FCMP_S_floatcmp | ARMv8.0 | nzcv | 2 | `0x1e2123e0` fcmp s31, s1 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near ABS_64_dp_1src) | None | unalloc-exec | 10 | `0xfac025f8` .inst 0xfac025f8 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x2 |
| (unallocated near LDCLRA_32_memop) | None | unalloc-exec | 10 | `0xb8a29024` .inst 0xb8a29024 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| BR_64_branch_reg | ARMv8.0 | signal | 9 | `0xd61f0020` br x1 (rand, spec OK): hw SIGBUS@d8a, tinyarm SIGSEGV@d8a;  |
| BR_64_branch_reg | ARMv8.0 | pc | 1 | `0xd61f0040` br x2 (edge, spec OK): hw SIGSEGV@0x0, tinyarm SIGSEGV@000;  |
| BLR_64_branch_reg | ARMv8.0 | signal | 8 | `0xd63f0360` blr x27 (rand, spec OK): hw SIGBUS@c66, tinyarm SIGSEGV@c66;  |
| BLR_64_branch_reg | ARMv8.0 | pc | 2 | `0xd63f0040` blr x2 (edge, spec OK): hw SIGSEGV@0x0, tinyarm SIGSEGV@000;  |
| (unallocated near LDUMIN_32_memop) | None | unalloc-exec | 10 | `0xb833f1f4` .inst 0xb833f1f4 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDEORA_32_memop) | None | unalloc-exec | 10 | `0xb8bba3ac` .inst 0xb8bba3ac ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDCLRL_32_memop) | None | unalloc-exec | 10 | `0xb87090ae` .inst 0xb87090ae ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near LDCLR_32_memop) | None | unalloc-exec | 9 | `0xb83293a2` .inst 0xb83293a2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| RET_64R_branch_reg | ARMv8.0 | signal | 7 | `0xd65f02a0` ret x21 (fpcr, spec OK): hw SIGBUS@fff, tinyarm SIGSEGV@fff;  |
| RET_64R_branch_reg | ARMv8.0 | pc | 2 | `0xd65f0040` ret x2 (edge, spec OK): hw SIGSEGV@0x0, tinyarm SIGSEGV@000;  |
| (unallocated near PACGA_64P_dp_2src) | None | unalloc-exec | 8 | `0x9a513107` .inst 0x9a513107 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x7 |
| (unallocated near ABS_32_dp_1src) | None | unalloc-exec | 8 | `0x5ad023be` .inst 0x5ad023be ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x30: hw=0x10000113c0 tinyarm=0x7 |
| (unallocated near LD64B_64L_memop) | None | unalloc-exec | 7 | `0xb83fd036` .inst 0xb83fd036 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| FCMP_DZ_floatcmp | ARMv8.0 | nzcv | 6 | `0x1e6023c8` fcmp d30, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| FCMP_SZ_floatcmp | ARMv8.0 | nzcv | 6 | `0x1e2023e8` fcmp s31, #0.0 (fpcr, spec OK): hw SIGILL@804, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x8; fpsr: hw=0x80 tinyarm=0x0 |
| (unallocated near LDUMINA_32_memop) | None | unalloc-exec | 6 | `0xb8a5f337` .inst 0xb8a5f337 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near FCVT_SD_floatdp1) | None | unalloc-exec | 5 | `0x1e6a4127` .inst 0x1e6a4127 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v7: hw=0xc0200000cf000000c0200000ffc12345 tinyarm=0x7f800000 |
| PACIA1716_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503211f` pacia1716 (fpcr, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x17: hw=0xd3d9ffffffffffff tinyarm=0x7fffffffffffffff |
| PACIAZ_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503231f` paciaz (edge, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x48000080000000 tinyarm=0x80000000 |
| AUTIBZ_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd50323df` autibz (ptr-rz, spec FEATURE:FEAT_PAuth): hw SIGILL@800, tinyarm SIGILL@804;  |
| PACIASP_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503233f` paciasp (ptr, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x3a0010000113c0 tinyarm=0x10000113c0 |
| AUTIBSP_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd50323ff` autibsp (rand, spec FEATURE:FEAT_PAuth): hw SIGILL@800, tinyarm SIGILL@804;  |
| AUTIA1716_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503219f` autia1716 (edge, spec FEATURE:FEAT_PAuth): hw SIGILL@800, tinyarm SIGILL@804;  |
| ERET_64E_branch_reg | ARMv8.0 | spec-undef-exec | 5 | `0xd69f03e0` eret (edge, spec UNDEFINED): hw SIGILL@800, tinyarm SIGSEGV@0x0; nzcv: hw=0x9 tinyarm=0x0 |
| PACIBZ_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503235f` pacibz (rand, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x2690ee3c6ea46211 tinyarm=0x5adbee3c6ea46211 |
| AUTIASP_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd50323bf` autiasp (rand, spec FEATURE:FEAT_PAuth): hw SIGILL@800, tinyarm SIGILL@804;  |
| AUTIAZ_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503239f` autiaz (ptr, spec FEATURE:FEAT_PAuth): hw SIGILL@800, tinyarm SIGILL@804;  |
| TCOMMIT_only_barriers | FEAT_TME | feature-exec | 5 | `0xd503307f` tcommit (ptr, spec FEATURE:FEAT_TME): hw SIGILL@800, tinyarm SIGILL@804;  |
| PACIBSP_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503237f` pacibsp (ptr-rz, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0x770010000113c0 tinyarm=0x10000113c0 |
| PACIB1716_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd503215f` pacib1716 (rand, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x17: hw=0xce88b580c02e1ba6 tinyarm=0x8cafb580c02e1ba6 |
| AUTIB1716_HI_hints | FEAT_PAuth | feature-exec | 5 | `0xd50321df` autib1716 (ptr-rz, spec FEATURE:FEAT_PAuth): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near REV_64_dp_1src) | None | unalloc-exec | 4 | `0xfac02f03` .inst 0xfac02f03 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x3: hw=0x1 tinyarm=0x1000011240 |
| (unallocated near FCVT_HD_floatdp1) | None | unalloc-exec | 4 | `0x1e73c105` .inst 0x1e73c105 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v5: hw=0x80000000000000000000000000000001 tinyarm=0x7c00 |
| (unallocated near CLZ_64_dp_1src) | None | unalloc-exec | 3 | `0xfac013af` .inst 0xfac013af ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x15: hw=0x2 tinyarm=0x3d |
| (unallocated near ST64B_64L_memop) | None | unalloc-exec | 3 | `0xf8bf9122` .inst 0xf8bf9122 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGSEGV@800;  |
| (unallocated near FCCMPE_S_floatccmp) | None | unalloc-exec | 3 | `0x1e36c377` .inst 0x1e36c377 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v23: hw=0x7f7fffff008000003fc000004f000000 tinyarm=0x37affff000000000 |
| (unallocated near FCCMP_S_floatccmp) | None | unalloc-exec | 3 | `0x1e3bc267` .inst 0x1e3bc267 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v7: hw=0xc0200000cf000000c0200000ffc12345 tinyarm=0x8000 |
| (unallocated near FRINTI_D_floatdp1) | None | unalloc-exec | 2 | `0x1e6fc191` .inst 0x1e6fc191 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v17: hw=0xbc00fe553c003c000001fc007d00 tinyarm=0xffff |
| (unallocated near FCCMPE_D_floatccmp) | None | unalloc-exec | 2 | `0x1e7bc1f2` .inst 0x1e7bc1f2 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v18: hw=0x80ff5500fe807ffe008155fffffe8080 tinyarm=0x8000 |
| (unallocated near FCVT_HS_floatdp1) | None | unalloc-exec | 2 | `0x1e33c2f0` .inst 0x1e33c2f0 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v16: hw=0x7fefffffffffffff43e0000000000000 tinyarm=0x7c00 |
| (unallocated near PACIB_64P_dp_1src) | None | unalloc-exec | 2 | `0xfac125d5` .inst 0xfac125d5 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x21: hw=0x8 tinyarm=0x1000010fc7 |
| (unallocated near PACDB_64P_dp_1src) | None | unalloc-exec | 2 | `0xfac12f2b` .inst 0xfac12f2b ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x11: hw=0x20 tinyarm=0x3 |
| (unallocated near CLZ_32_dp_1src) | None | unalloc-exec | 2 | `0x7ac01256` .inst 0x7ac01256 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x22: hw=0x10000111c7 tinyarm=0xf |
| (unallocated near FCCMP_D_floatccmp) | None | unalloc-exec | 2 | `0x1e7fc32a` .inst 0x1e7fc32a ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v10: hw=0xff7ffefe805500fe55818180feff0181 tinyarm=0x7c00 |
| (unallocated near FRINTA_D_floatdp1) | None | unalloc-exec | 1 | `0x1e6e4278` .inst 0x1e6e4278 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v24: hw=0x3ff00000000000003ff8000000000000 tinyarm=0xff800000 |
| (unallocated near PACIZB_64Z_dp_1src) | None | unalloc-exec | 1 | `0xfac125e1` .inst 0xfac125e1 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x1: hw=0x0 tinyarm=0x2 |
| (unallocated near FRINTI_S_floatdp1) | None | unalloc-exec | 1 | `0x1e37c360` .inst 0x1e37c360 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v0: hw=0x7fefffffffffffff3fe0000000000000 tinyarm=0x0 |
| (unallocated near PACDZB_64Z_dp_1src) | None | unalloc-exec | 1 | `0xfac12ef9` .inst 0xfac12ef9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x25: hw=0x3 tinyarm=0x10 |
| (unallocated near PACDA_64P_dp_1src) | None | unalloc-exec | 1 | `0xfac12835` .inst 0xfac12835 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x21: hw=0x8 tinyarm=0x0 |
| (unallocated near RBIT_64_dp_1src) | None | unalloc-exec | 1 | `0xfac00103` .inst 0xfac00103 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x3: hw=0x1 tinyarm=0x270800008000000 |
| (unallocated near FJCVTZS_32D_float2int) | None | unalloc-exec | 1 | `0x1e7e414c` .inst 0x1e7e414c ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; v12: hw=0x100000000ffffffff0000ffff tinyarm=0x7f800000 |
| (unallocated near WFIT_only_systeminstrswithreg) | None | unalloc-exec | 1 | `0xd503106a` msr s0_3_c1_c0_3, x10 (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
| (unallocated near REV32_64_dp_1src) | None | unalloc-exec | 1 | `0xfac009e8` .inst 0xfac009e8 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x8: hw=0x1000010e40 tinyarm=0x2000000 |
| XPACLRI_HI_hints | FEAT_PAuth | feature-exec | 1 | `0xd50320ff` xpaclri (rand, spec FEATURE:FEAT_PAuth): hw SIGILL@804, tinyarm SIGILL@804; x30: hw=0xffffee3c6ea46211 tinyarm=0x5adbee3c6ea46211 |
| (unallocated near PACIA_64P_dp_1src) | None | unalloc-exec | 1 | `0xda4101ef` .inst 0xda4101ef ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; nzcv: hw=0x6 tinyarm=0x2 |
| (unallocated near REV_32_dp_1src) | None | unalloc-exec | 1 | `0x7ac009b8` .inst 0x7ac009b8 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x24: hw=0x1000011240 tinyarm=0x7000000 |
| (unallocated near CLS_32_dp_1src) | None | unalloc-exec | 1 | `0x7ac017ad` .inst 0x7ac017ad ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804; x13: hw=0x7 tinyarm=0x1c |
| (unallocated near PACIZA_64Z_dp_1src) | None | unalloc-exec | 1 | `0xda4123e9` .inst 0xda4123e9 ; undefined (ptr, spec UNALLOCATED): hw SIGILL@800, tinyarm SIGILL@804;  |
