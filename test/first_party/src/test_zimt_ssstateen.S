#include "common/encoding.h"

// Zimt and Svatag (v0.2, DRAFT) with Ssstateen implemented and Smstateen
// NOT implemented (zimt_ssstateen.json; riscv-memory-tagging issue #141):
// - mstateen0 does not exist (access raises illegal-instruction even in M),
//   so S/HS/U/HU modes are never blocked by mstateen0.MT.
// - hstateen0.MT gates V = 1 (VS and VU):
//   * With hstateen0.MT = 0: HS/U gentag, checktag, settag and checked ld,
//     HS/HU checked HLV, and VS gentag (reads HS-level henvmtagexclude*)
//     all succeed; VS checktag/settag/checked ld and VU gentag/checktag/
//     settag/checked ld (plus VS CSR accesses to senvmtagexclude* and
//     svitts/svittu) raise virtual-instruction (22).
//   * With hstateen0.MT = 1: VS and VU succeed as well.

#define CSR_MENVMTAGEXCLUDE0 0x7C2
#define CSR_SENVMTAGEXCLUDE0 0x5C0
#define CSR_SVITTS           0x5C2
#define CSR_SVITTU           0x5C3
#define CSR_HENVMTAGEXCLUDE0 0x6C0
#define CSR_VSVITTS          0x6C2
#define CSR_VSVITTU          0x6C3
#define STATEEN0_MT          (1 << 53)
#define MT_MODE_SHIFT        34
#define MT_MODE_TAG4         2
#define PMM_SHIFT            32
#define PMM_PMLEN_7          2
#define ENVCFG_MT_PMM        ((MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT))
#define HSTATUS_HU_BIT       (1 << 9)
#define HSTATUS_HUPMM        (PMM_PMLEN_7 << 48)
#define HSTATUS_VUMT         (MT_MODE_TAG4 << 50)
#define SENTINEL             0x0123456789abcdef

#define HS_MODE PRV_S, 0
#define U_MODE  PRV_U, 0
#define VS_MODE PRV_S, 1
#define VU_MODE PRV_U, 1

.macro gentag rd
    .4byte ((0x43 << 25) | (0x4 << 12) | (\rd << 7) | 0x73)
.endm
.macro addtag rd, rs1, imm4
    .4byte ((0x43 << 25) | (\imm4 << 20) | (\rs1 << 15) | (0x4 << 12) | (\rd << 7) | 0x73)
.endm
.macro checktag rs1, imm4
    .4byte ((0x43 << 25) | (\imm4 << 20) | (\rs1 << 15) | (0x4 << 12) | 0x73)
.endm
.macro settag rs1, imm4
    .4byte ((0x41 << 25) | (\imm4 << 20) | (\rs1 << 15) | (0x4 << 12) | 0x73)
.endm

.macro check_mode mpp, mpv, label, cause
    li s2, 0
    la s5, 91f
    li t0, MSTATUS_MPP | MSTATUS_MPV
    csrc mstatus, t0
    li t0, ((\mpp) << 11) | ((\mpv) * MSTATUS_MPV)
    csrs mstatus, t0
    la t0, \label
    csrw mepc, t0
    mret
91:
    li t0, \cause
    bne s2, t0, fail
.endm

.global main
main:
#if __riscv_xlen == 64
    mv s11, ra

    // Pass trivially without Zimt (e.g. experimental extensions disabled).
    li t0, MT_MODE_TAG4 << MT_MODE_SHIFT
    csrs CSR_MSECCFG, t0
    csrr t1, CSR_MSECCFG
    csrc CSR_MSECCFG, t0
    and t1, t1, t0
    beqz t1, pass_early

    csrr s10, mtvec
    la t0, trap_ss
    csrw mtvec, t0
    csrw vsatp, zero
    csrw hgatp, zero
    csrw hstatus, zero

    // 1. mstateen0 is unimplemented: M-mode csrr mstateen0 raises illegal.
    li s2, 0
    la s5, 1f
    csrr t0, CSR_MSTATEEN0
1:  li t0, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t0, fail

    // Prepare valid tag table s7 for data_ss (tag 5) and unmapped 0x40000000.
    la t0, data_ss
    srli t0, t0, 5
    la t1, tag_ss + 0x1000
    sub s7, t1, t0
    li t2, -4096
    and s7, s7, t2
    add t1, s7, t0
    li t0, 0x55
    sb t0, 0(t1)
    la t0, data_ss
    li a4, 0x1122334455667788
    sd a4, 0(t0)
    li t1, (5 << 60)
    or a1, t0, t1

    li t0, ~0x4
    csrw CSR_MENVMTAGEXCLUDE0, t0
    li t0, ~0x8
    csrw CSR_SENVMTAGEXCLUDE0, t0
    li t0, ~0x10
    csrw CSR_HENVMTAGEXCLUDE0, t0

    li t0, ENVCFG_MT_PMM
    csrw CSR_MENVCFG, t0
    csrw CSR_SENVCFG, t0
    csrw CSR_HENVCFG, t0
    csrw CSR_SVITTS, s7
    csrw CSR_SVITTU, s7

    // 2. hstateen0.MT = 0 (without Smstateen):
    csrw CSR_HSTATEEN0, zero
    li t0, 0x40000000
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0

    // HS and U modes are unrestricted:
    li s3, SENTINEL
    check_mode HS_MODE, op_gentag, 0
    li t0, (2 << 60)
    bne s3, t0, fail
    li s3, SENTINEL
    check_mode U_MODE, op_gentag, 0
    li t0, (3 << 60)
    bne s3, t0, fail
    check_mode HS_MODE, op_checktag, 0
    check_mode U_MODE, op_checktag, 0
    li s3, SENTINEL
    check_mode HS_MODE, op_ld, 0
    bne s3, a4, fail
    li s3, SENTINEL
    check_mode U_MODE, op_ld, 0
    bne s3, a4, fail

    // HS and HU checked HLV succeed (V = 0):
    csrw CSR_VSVITTS, s7
    csrw CSR_VSVITTU, s7
    li t0, HSTATUS_HU_BIT | HSTATUS_HUPMM | HSTATUS_VUMT
    csrw hstatus, t0
    li s3, SENTINEL
    check_mode HS_MODE, op_hlv, 0
    bne s3, a4, fail
    li s3, SENTINEL
    check_mode U_MODE, op_hlv, 0
    bne s3, a4, fail
    csrw hstatus, zero

    // V = 1 with hstateen0.MT = 0:
    li t0, 0x40000000
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0
    li s3, SENTINEL
    check_mode VS_MODE, op_gentag, 0
    li t0, (4 << 60)
    bne s3, t0, fail
    check_mode VS_MODE, op_csrr_svitts, CAUSE_VIRTUAL_INSTRUCTION
    check_mode VS_MODE, op_checktag, CAUSE_VIRTUAL_INSTRUCTION
    check_mode VS_MODE, op_settag, CAUSE_VIRTUAL_INSTRUCTION
    li s3, SENTINEL
    check_mode VS_MODE, op_ld, CAUSE_VIRTUAL_INSTRUCTION
    li t0, SENTINEL
    bne s3, t0, fail
    check_mode VU_MODE, op_gentag, CAUSE_VIRTUAL_INSTRUCTION
    check_mode VU_MODE, op_checktag, CAUSE_VIRTUAL_INSTRUCTION
    check_mode VU_MODE, op_settag, CAUSE_VIRTUAL_INSTRUCTION
    li s3, SENTINEL
    check_mode VU_MODE, op_ld, CAUSE_VIRTUAL_INSTRUCTION
    li t0, SENTINEL
    bne s3, t0, fail
    li s3, SENTINEL
    check_mode VU_MODE, op_addtag, 0
    li t0, (6 << 60)
    xor t0, t0, a1
    li t1, (5 << 60)
    xor t0, t0, t1
    bne s3, t0, fail

    // 3. hstateen0.MT = 1: VS and VU succeed (including settag and sd)!
    li t0, STATEEN0_MT
    csrw CSR_HSTATEEN0, t0
    csrr t1, CSR_HSTATEEN0
    bne t0, t1, fail
    csrw CSR_VSVITTS, s7
    csrw CSR_VSVITTU, s7
    check_mode VS_MODE, op_csrr_svitts, 0
    bne s3, s7, fail
    check_mode VS_MODE, op_settag, 0
    check_mode VS_MODE, op_checktag, 0
    li s4, 0x1122334455667788
    check_mode VS_MODE, op_sd, 0
    li s3, SENTINEL
    check_mode VS_MODE, op_ld, 0
    bne s3, a4, fail
    li s3, SENTINEL
    check_mode VU_MODE, op_gentag, 0
    li t0, (3 << 60)
    bne s3, t0, fail
    check_mode VU_MODE, op_settag, 0
    check_mode VU_MODE, op_checktag, 0
    check_mode VU_MODE, op_sd, 0
    li s3, SENTINEL
    check_mode VU_MODE, op_ld, 0
    bne s3, a4, fail

    csrw CSR_HSTATEEN0, zero
    csrw CSR_MENVCFG, zero
    csrw CSR_SENVCFG, zero
    csrw CSR_HENVCFG, zero
    csrw mtvec, s10
pass_early:
    mv ra, s11
    li a0, 0
    ret
fail:
    csrw CSR_HSTATEEN0, zero
    csrw CSR_MENVCFG, zero
    csrw CSR_SENVCFG, zero
    csrw CSR_HENVCFG, zero
    csrw mtvec, s10
    mv ra, s11
    li a0, 1
    ret

op_gentag:
    gentag 19
    ebreak
op_addtag:
    addtag 19, 11, 1
    ebreak
op_checktag:
    checktag 11, 0
    ebreak
op_settag:
    settag 11, 0
    ebreak
op_ld:
    ld s3, 0(a1)
    ebreak
op_sd:
    sd s4, 0(a1)
    ebreak
op_hlv:
    hlv.d s3, (a1)
    ebreak
op_csrr_svitts:
    csrr s3, CSR_SVITTS
    ebreak

.p2align 6
trap_ss:
    csrr t0, mcause
    li t1, CAUSE_BREAKPOINT
    beq t0, t1, 1f
    li t1, CAUSE_ILLEGAL_INSTRUCTION
    beq t0, t1, 2f
    li t1, CAUSE_VIRTUAL_INSTRUCTION
    bne t0, t1, 3f
2:
    bnez s2, 3f
    mv s2, t0
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    mret
1:
    li t0, MSTATUS_MPP
    csrs mstatus, t0
    li t0, MSTATUS_MPV
    csrc mstatus, t0
    csrw mepc, s5
    mret
3:
    li t0, MSTATUS_MPP
    csrs mstatus, t0
    li t0, MSTATUS_MPV
    csrc mstatus, t0
    la t0, fail
    csrw mepc, t0
    mret

.section .data
.p2align 12
data_ss:
    .fill 4096, 1, 0
tag_ss:
    .fill 8192, 1, 0
#else
    li a0, 0
    ret
#endif
