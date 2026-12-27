#ifndef TINYARM_AARCH64_FAST_LAYOUT_H
#define TINYARM_AARCH64_FAST_LAYOUT_H

/* FastInsn layout (16 bytes) */
#define IR_SIZE     16
#define IR_IMM      0
#define IR_IMM_HI   4
#define IR_OFFSET   8
#define IR_AUX      10
#define IR_FLAGS    11
#define IR_RD       12
#define IR_RN       13
#define IR_RM       14
#define IR_RA       15
#define IR_IMM2     16   /* aliased to ir[1].imm for 2-insn fused handlers */

#define IR_FLAG_INPAGE   0
#define IR_FLAG_WIDE     1
#define IR_FLAG_SUB      2
#define IR_FLAG_IMM      3
#define IR_FLAG_LINK     4

/* Register slot indices inside FastState.x[34] */
#define REG_ZR      31
#define REG_SINK    32
#define REG_SP      33

/* FastState layout (1536 bytes, 16-byte aligned) */
#define FS_X            0
#define FS_FAST_SP      (REG_SP * 8)   /* 264 */
#define FS_V            272            /* 16-byte aligned: 17 * 16 */
#define V_SLOT          17

#define FS_PC           784
#define FS_NZCV         792
#define FS_EL           796
#define FS_DIT          797
#define FS_PAD_STATE    798

#define FS_BUDGET       800
#define FS_EXCEPTION_COST 804
#define FS_CPU_PTR      808
#define FS_MEM_PTR      816

#define FS_TLB_R        824
#define FS_TLB_W        832
#define FS_EXEC_CACHE   840
#define FS_CUR_VA       848
#define FS_CUR_INSNS    856
#define FS_TLB_GEN      864
#define FS_FLAGS        872
#define FS_RAS_SP       880
#define FS_FPCR         884
#define FS_FPSR         888
#define FS_DAIF         892

#define FS_TPIDR_EL0    896
#define FS_TPIDRRO_EL0  904
#define FS_TPIDR_EL1    912
#define FS_SP_EL0       920
#define FS_SCTLR_EL1    928
#define FS_EXCL_HVA     936
#define FS_EXCL_VAL     944
#define FS_EXCL_VALID   952
#define FS_EXCL_SIZE    953

#define FS_RUN_START    960
#define FS_RETIRED      968
#define FS_STOP_PTR     976
#define FS_TLB_REQ_PTR  984
#define FS_TLB_DONE     992
#define FS_IRQ_SIG_PTR  1000
#define FS_ICC_PMR      1008
#define FS_EXACT_REM    1016

#define FS_RAS          1024           /* 16 * 32 = 512 bytes -> ends at 1536 */
#define RAS_MASK        15

#define FS_ELR_EL1      1536
#define FS_SPSR_EL1     1544
#define FS_ESR_EL1      1552
#define FS_FAR_EL1      1560
#define FS_EXCL_VA      1568
#define FS_EXEC_GEN     1576
#define FS_IC_PAGE_PTR  1584

/* FastState.flags bit positions (kept live in x27) */
#define FLAG_EL1        0
#define FLAG_FP_TRAP    1
#define FLAG_SP_ALIGN   2
#define FLAG_FP_SPECIAL 3
#define FLAG_SMP        4
#define FLAG_EXACT      5

/* TLB and Exec Cache sizing */
#define TLB_BITS        16
#define EXEC_BITS       14
#define TLB_EL_STRIDE_LSL12 (1 << (TLB_BITS - 7))

#endif
