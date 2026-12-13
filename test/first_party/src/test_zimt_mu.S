#include "common/encoding.h"

// Zimt and Smvatag (v0.2, DRAFT) on a hart implementing M-mode and U-mode
// without S-mode (zimt_mu.json; riscv-memory-tagging issue #143 / Appendix
// A.6):
// - Memory tagging is not supported in U-mode and cannot be enabled:
//   xMT_MODE is fixed to 00 whenever the effective privilege is U-mode,
//   including M-mode MPRV = 1 accesses with MPP = U.
// - Unlike menvcfg.PMM (Smnpm), menvcfg.MT_MODE and menvmtagexclude1:0
//   apply exclusively to HS/S-mode and do not fall through to U-mode when
//   S-mode is unimplemented. U-mode never uses mvitt.
// - In U-mode on an M+U hart implementing Zimt + Smvatag:
//   * Regular loads and regular stores (scalar integer/FP, LR/SC, AMOs,
//     cbo.zero, vector) are always unchecked and never perform load tag
//     operations or match Sdtrig load triggers at mc_tag_va.
//   * gentag zeroes rd (Zimop fallback).
//   * checktag and settag execute as Zimop no-ops.
//   * addtag copies rs1 into rd (MT implemented on the hart, disabled in
//     the current execution environment).

#define CSR_MMTAGEXCL0       0x7C0
#define CSR_MMTAGEXCL1       0x7C1
#define CSR_MENVMTAGEXCLUDE0 0x7C2
#define CSR_MENVMTAGEXCLUDE1 0x7C3
#define CSR_SENVMTAGEXCLUDE0 0x5C0
#define CSR_SENVMTAGEXCLUDE1 0x5C1
#define CSR_HENVMTAGEXCLUDE0 0x6C0
#define CSR_HENVMTAGEXCLUDE1 0x6C1
#define CSR_MVITT            0x7C4
#define CSR_SVITTS           0x5C2
#define CSR_SVITTU           0x5C3
#define CSR_VSVITTS          0x6C2
#define CSR_VSVITTU          0x6C3

#define STATEEN0_MT          (1 << 53)
#define MT_MODE_SHIFT        34
#define MT_MODE_TAG4         2
#define MT_MODE_TAG7         3
#define PMM_SHIFT            32
#define PMM_PMLEN_7          2
#define UNMAPPED_TAG_TABLE   0x20000000
#define CAUSE_SOFTWARE_CHECK 18
#define SWCHECK_TVAL_MEM_TAG 4
#define SENTINEL             0xa5a5a5a5a5a5a5a5

// mcontrol6 (type 6) load address trigger enabled in U-mode (bit 3) or
// M-mode (bit 6), with breakpoint action.
#define MCONTROL6_U_LOAD     ((6 << 60) | (1 << 3) | 1)
#define MCONTROL6_M_LOAD     ((6 << 60) | (1 << 6) | 1)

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
// Non-Zimt Zimop MOP.RR encodings: MOP.RR.0 with rd != x0, and MOP.RR.1
// with bit 24 = 1 (rs2 >= 16).
.macro mop_rr0 rd, rs1, rs2
    .4byte ((0x41 << 25) | (\rs2 << 20) | (\rs1 << 15) | (0x4 << 12) | (\rd << 7) | 0x73)
.endm
.macro mop_rr1_hi rd, rs1, imm4
    .4byte ((0x43 << 25) | (1 << 24) | (\imm4 << 20) | (\rs1 << 15) | (0x4 << 12) | (\rd << 7) | 0x73)
.endm

.macro expect_illegal_csr csr
    li s2, 0
    la s5, 91f
    csrr t0, \csr
91: li t0, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t0, fail
    li s2, 0
    la s5, 92f
    csrw \csr, zero
92: li t0, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t0, fail
.endm

.macro run_u_sequence label
    li s2, 0
    la s5, 93f
    li t0, MSTATUS_MPP
    csrc mstatus, t0               // MPP = PRV_U (0)
    la t0, \label
    csrw mepc, t0
    mret
93: li t0, CAUSE_USER_ECALL
    bne s2, t0, fail
.endm

.global main
main:
#if __riscv_xlen == 64
    mv s11, ra

    // Pass trivially when Zimt is disabled (e.g. without experimental flag).
    li t0, MT_MODE_TAG4 << MT_MODE_SHIFT
    csrs CSR_MSECCFG, t0
    csrr t1, CSR_MSECCFG
    csrc CSR_MSECCFG, t0
    and t1, t1, t0
    beqz t1, pass

    csrr s10, mtvec
    la t0, trap_mu
    csrw mtvec, t0

    // Enable FP and Vector state for the access tests below (cbo.* bits in
    // menvcfg are enabled in sections 3 and 4).
    li t0, MSTATUS_FS | MSTATUS_VS
    csrs mstatus, t0

    // ------------------------------------------------------------------
    // 1. Verify M+U-only configuration and CSR accessibility:
    //    - misa.S = 0, misa.H = 0, misa.U = 1, and misa.S cannot be set.
    //    - mstateen0.MT is read-only zero.
    //    - S-level and H-level CSRs (senvcfg, henvcfg, hstatus,
    //      menvmtagexclude*, senvmtagexclude*, henvmtagexclude*, svitt*,
    //      vsvitt*) raise illegal-instruction even in M-mode.
    csrr t0, misa
    li t1, (1 << 18) | (1 << 7)
    and t2, t0, t1
    bnez t2, fail
    li t2, (1 << 20)
    and t2, t0, t2
    beqz t2, fail
    csrs misa, t1
    csrr t0, misa
    and t2, t0, t1
    bnez t2, fail

    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0
    csrr t1, CSR_MSTATEEN0
    and t1, t1, t0
    bnez t1, fail

    expect_illegal_csr CSR_SENVCFG
    expect_illegal_csr CSR_HENVCFG
    expect_illegal_csr CSR_HSTATUS
    expect_illegal_csr CSR_MENVMTAGEXCLUDE0
    expect_illegal_csr CSR_MENVMTAGEXCLUDE1
    expect_illegal_csr CSR_SENVMTAGEXCLUDE0
    expect_illegal_csr CSR_SENVMTAGEXCLUDE1
    expect_illegal_csr CSR_HENVMTAGEXCLUDE0
    expect_illegal_csr CSR_HENVMTAGEXCLUDE1
    expect_illegal_csr CSR_SVITTS
    expect_illegal_csr CSR_SVITTU
    expect_illegal_csr CSR_VSVITTS
    expect_illegal_csr CSR_VSVITTU

    // M-level CSRs raise illegal-instruction when accessed from U-mode.
    run_u_sequence u_illegal_csrs

    // ------------------------------------------------------------------
    // 2. Verify M-mode memory tagging (Smvatag) works on this M+U hart.
    //    Point mvitt so that data_mu chunk 0 has mc_tag = 5 (byte 0x55).
    la t0, data_mu
    srli t0, t0, 5
    la t1, tag_mu + 0x1000
    sub s7, t1, t0
    li t2, -4096
    and s7, s7, t2                 // s7 = 4 KiB-aligned mvitt base
    add s8, s7, t0                 // s8 = mc_tag_va of data_mu chunk 0/1
    li t0, 0x55
    sb t0, 0(s8)
    sb t0, 1(s8)                   // chunks 0..3 of data_mu have mc_tag = 5

    la t0, data_mu
    li a4, 0x1122334455667788
    sd a4, 0(t0)

    li t0, ~0x8                    // permit only tag 3 in M-mode
    csrw CSR_MMTAGEXCL0, t0
    li t0, -1
    csrw CSR_MMTAGEXCL1, t0
    csrw CSR_MVITT, s7

    li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT)
    csrs CSR_MSECCFG, t0

    gentag 5                       // t0 <- 3 << 60
    li t1, (3 << 60)
    bne t0, t1, fail

    la t2, data_mu
    li t0, (5 << 60)
    or a0, t2, t0                  // a0 = data_mu tagged with 5 (matches)
    addtag 11, 10, 4               // a1 = data_mu tagged with 9 (mismatches)
    checktag 10, 0
    ld t3, 0(a0)
    bne t3, a4, fail

    li s2, 0
    la s5, 1f
    ld t3, 0(a1)                   // M-mode mismatch -> software check (18, 4)
1:  li t0, CAUSE_SOFTWARE_CHECK
    bne s2, t0, fail
    li t0, SWCHECK_TVAL_MEM_TAG
    bne s3, t0, fail

    li t0, (3 << MT_MODE_SHIFT)
    csrc CSR_MSECCFG, t0

    // ------------------------------------------------------------------
    // 3. U-mode with menvcfg.PMM = PMLEN_7, menvcfg.CBZE = 1, and BOTH
    //    menvcfg.MT_MODE and mseccfg.MT_MODE set to Tag4 (0b10), then Tag7
    //    (0b11):
    //    - Arm a U-mode mcontrol6 load address trigger at s8 (mc_tag_va of
    //      data_mu) to verify U-mode never performs load tag operations.
    //    - Test both mapped mvitt (mc_tag = 5) and unmapped mvitt.
    csrw tselect, zero
    csrw tdata2, s8
    li t0, MCONTROL6_U_LOAD
    csrw tdata1, t0

    // --- 3a. Tag4 in menvcfg.MT_MODE and mseccfg.MT_MODE, mapped mvitt ---
    li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT) | MENVCFG_CBZE | MENVCFG_CBCFE | MENVCFG_CBIE
    csrw CSR_MENVCFG, t0
    csrw CSR_MVITT, s7
    li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT)
    csrs CSR_MSECCFG, t0

    // Positive control: direct U-mode load of s8 (mc_tag_va) fires the
    // U-mode load trigger with CAUSE_BREAKPOINT and mtval == s8.
    li s2, 0
    la s5, 3f
    li t0, MSTATUS_MPP
    csrc mstatus, t0
    la t0, u_trigger_pos
    csrw mepc, t0
    mret
3:  li t0, CAUSE_BREAKPOINT
    bne s2, t0, fail
    bne s3, s8, fail

    run_u_sequence u_check_mt_disabled

    // Disable M-mode MT before M-mode memory checks below.
    li t0, (3 << MT_MODE_SHIFT)
    csrc CSR_MSECCFG, t0

    // Verify settag in U-mode did NOT modify tag_mu, and cbo.zero zeroed cbo_buf.
    lbu t0, 0(s8)
    li t1, 0x55
    bne t0, t1, fail
    la t0, cbo_mu
    ld t1, 0(t0)
    bnez t1, fail
    ld t1, 56(t0)
    bnez t1, fail

    // --- 3b. Tag7 in menvcfg.MT_MODE and mseccfg.MT_MODE, unmapped mvitt ---
    li t0, -1
    la t1, cbo_mu
    sd t0, 0(t1)
    sd t0, 56(t1)
    li t0, UNMAPPED_TAG_TABLE
    csrw CSR_MVITT, t0
    // Update U-mode trigger to Tag7 mc_tag_va = mvitt + (data_mu >> 4).
    la t1, data_mu
    srli t1, t1, 4
    add t1, t0, t1
    csrw tdata2, t1
    li t0, (MT_MODE_TAG7 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT) | MENVCFG_CBZE | MENVCFG_CBCFE | MENVCFG_CBIE
    csrw CSR_MENVCFG, t0
    li t0, (MT_MODE_TAG7 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT)
    csrs CSR_MSECCFG, t0

    run_u_sequence u_check_mt_disabled

    li t0, (3 << MT_MODE_SHIFT)
    csrc CSR_MSECCFG, t0
    la t0, cbo_mu
    ld t1, 0(t0)
    bnez t1, fail
    ld t1, 56(t0)
    bnez t1, fail

    csrw tdata1, zero

    // ------------------------------------------------------------------
    // 4. M-mode MPRV = 1 with MPP = U:
    //    With mseccfg.MT_MODE = Tag4, menvcfg.MT_MODE = Tag4, menvcfg.PMM =
    //    PMLEN_7, an M-mode load trigger at s8 (mc_tag_va), and BOTH mapped
    //    mvitt (mc_tag = 5) and unmapped mvitt (0x20000000), loads/stores
    //    with effective privilege U have xMT_MODE = 00 and are unchecked.
    li t0, -1
    la t1, cbo_mu
    sd t0, 0(t1)
    sd t0, 56(t1)
    la t0, data_mu
    sd a4, 0(t0)

    csrw CSR_MVITT, s7
    csrw tselect, zero
    csrw tdata2, s8
    li t0, MCONTROL6_M_LOAD
    csrw tdata1, t0
    csrsi mstatus, MSTATUS_MIE

    li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT) | MENVCFG_CBZE
    csrw CSR_MENVCFG, t0
    li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT)
    csrs CSR_MSECCFG, t0

    // Set MPP = U (0) and MPRV = 1.
    li t0, MSTATUS_MPP
    csrc mstatus, t0
    li t0, MSTATUS_MPRV
    csrs mstatus, t0

    // Positive control: direct M-mode load of s8 under MPRV = 1, MPP = U
    // fires the M-mode load trigger with CAUSE_BREAKPOINT and mtval == s8.
    li s2, 0
    la s5, 4f
    lbu t3, 0(s8)
    j fail
4:  li t0, CAUSE_BREAKPOINT
    bne s2, t0, fail
    bne s3, s8, fail
    li t0, MSTATUS_MPP
    csrc mstatus, t0
    li t0, MSTATUS_MPRV | MSTATUS_MIE
    csrs mstatus, t0

    la t2, data_mu
    li t0, (9 << 60)               // mismatching tag 9 (vs mc_tag = 5)
    or a1, t2, t0
    ld t3, 0(a1)
    bne t3, a4, fail
    li t4, 0xdeadbeefcafebabe
    sd t4, 8(a1)
    ld t3, 8(a1)
    bne t3, t4, fail
    lr.d t3, (a1)
    bne t3, a4, fail
    sc.d t5, a4, (a1)
    bnez t5, fail
    sc.d t5, a4, (a1)              // failing SC (no reservation) also unchecked
    beqz t5, fail
    li t4, 1
    amoadd.d t3, t4, (a1)
    bne t3, a4, fail
    sd a4, 0(a1)
    la t2, cbo_mu
    or a2, t2, t0
    .4byte (0x0040200f | (12 << 15)) // cbo.zero 0(a2)
    ld t3, 0(a2)
    bnez t3, fail
    vsetivli t3, 2, e64, m1, ta, ma
    vle64.v v8, (a1)
    vse64.v v8, (a1)

    // Repeat with unmapped mvitt while MPRV = 1, MPP = U: still unchecked.
    li t0, UNMAPPED_TAG_TABLE
    csrw CSR_MVITT, t0
    ld t3, 0(a1)
    bne t3, a4, fail
    sd a4, 0(a1)

    // Clear MPRV = 0: M-mode access immediately faults on unmapped mvitt!
    li t0, MSTATUS_MPRV
    csrc mstatus, t0
    csrci mstatus, MSTATUS_MIE
    csrw tdata1, zero

    li s2, 0
    la s5, 2f
    ld t3, 0(a1)
2:  li t0, CAUSE_LOAD_ACCESS
    bne s2, t0, fail

    // Clean up CSRs.
    li t0, (3 << MT_MODE_SHIFT) | (3 << PMM_SHIFT)
    csrc CSR_MSECCFG, t0
    csrw CSR_MENVCFG, zero
    csrw CSR_MMTAGEXCL0, zero
    csrw CSR_MMTAGEXCL1, zero
    csrw CSR_MVITT, zero
    csrw mtvec, s10

pass:
    mv ra, s11
    li a0, 0
    ret

fail:
    li t0, MSTATUS_MPRV | MSTATUS_MIE
    csrc mstatus, t0
    li t0, (3 << MT_MODE_SHIFT) | (3 << PMM_SHIFT)
    csrc CSR_MSECCFG, t0
    csrw CSR_MENVCFG, zero
    csrw tdata1, zero
    csrw mtvec, s10
    mv ra, s11
    li a0, 1
    ret

// ----------------------------------------------------------------------
// U-mode sequences (return to M-mode via ecall; any unexpected trap jumps
// to s5 with s2 != CAUSE_USER_ECALL and fails).
u_trigger_pos:
    lbu t3, 0(s8)
    j u_fail

u_illegal_csrs:
    // Every M/S/H-level Zimt/Svatag/Smvatag CSR raises illegal-instruction
    // in U-mode; trap_mu resumes at mepc + 4 only when s5 == 0 and mepc is
    // within [u_illegal_start, u_illegal_end).
    mv s9, s5
    mv s6, zero
    li s5, 0
u_illegal_start:
    csrr t0, CSR_MSECCFG
    addi s6, s6, -1
    csrr t0, CSR_MENVCFG
    addi s6, s6, -1
    csrr t0, CSR_MMTAGEXCL0
    addi s6, s6, -1
    csrr t0, CSR_MMTAGEXCL1
    addi s6, s6, -1
    csrr t0, CSR_MENVMTAGEXCLUDE0
    addi s6, s6, -1
    csrr t0, CSR_SENVMTAGEXCLUDE0
    addi s6, s6, -1
    csrr t0, CSR_MVITT
    addi s6, s6, -1
    csrr t0, CSR_SVITTU
    addi s6, s6, -1
u_illegal_end:
    mv s5, s9
    bnez s6, u_fail
    ecall

u_check_mt_disabled:
    // 1. gentag zeroes rd across invocations.
    li t0, SENTINEL
    gentag 5
    bnez t0, u_fail
    li a3, -1
    gentag 13
    bnez a3, u_fail

    // 2. addtag copies rs1 to rd unchanged (including upper 7 tag bits).
    la t2, data_mu
    li t0, (0x7d << 57)            // non-zero bits across both Tag4 and Tag7
    or t1, t2, t0
    li t3, SENTINEL
    addtag 28, 6, 5                // t3 <- t1 unchanged
    bne t3, t1, u_fail
    mv t4, t1
    addtag 29, 29, 15              // in-place t4 <- t4 unchanged
    bne t4, t1, u_fail

    // 3. Non-Zimt MOP.RR encodings still zero rd (or no-op when rd == x0).
    li t3, SENTINEL
    mop_rr0 28, 6, 1               // MOP.RR.0 with rd != x0
    bnez t3, u_fail
    li t3, SENTINEL
    mop_rr1_hi 28, 6, 1            // MOP.RR.1 with bit 24 = 1
    bnez t3, u_fail
    li t3, SENTINEL
    .4byte ((0x43 << 25) | (6 << 15) | (0x4 << 12) | (28 << 7) | 0x73) // MOP.RR.1 imm4=0, rs1!=0, rd!=0
    bnez t3, u_fail
    gentag 0                       // MOP.RR.1 imm4=0, rs1=0, rd=0
    addtag 0, 0, 1                 // MOP.RR.1 imm4!=0, rs1=0, rd=0
    settag 0, 0                    // MOP.RR.0 imm4=0, rs1=0, rd=0

    // 4. settag and checktag are Zimop no-ops (never fault, never check,
    //    never modify mvitt tag memory).
    li t0, (0xc << 60)
    or a2, t2, t0
    settag 12, 3
    li t0, (0x9 << 60)             // mismatching against mc_tag = 5
    or a1, t2, t0
    checktag 11, 3

    // 5. Pointer masking (menvcfg.PMM = PMLEN_7) masks upper 7 bits in U-mode,
    //    and all regular loads and stores are unchecked:
    ld t3, 0(a1)
    bne t3, a4, u_fail
    // Misaligned load/store spanning chunks 0 and 1, and sp-relative access:
    ld t3, 12(a1)
    sd t3, 12(a1)
    mv t5, sp
    mv sp, a1
    ld t3, 0(sp)
    mv sp, t5
    bne t3, a4, u_fail
    li t4, 0xfeedface12345678
    sd t4, 16(a1)
    ld t3, 16(a1)
    bne t3, t4, u_fail
    fld ft0, 0(a1)
    fsd ft0, 24(a1)
    ld t3, 24(a1)
    bne t3, a4, u_fail

    lr.d t3, (a1)
    bne t3, a4, u_fail
    sc.d t5, a4, (a1)
    bnez t5, u_fail
    sc.d t5, a4, (a1)              // failing SC without reservation
    beqz t5, u_fail
    li t4, 2
    amoadd.d t3, t4, (a1)
    bne t3, a4, u_fail
    sd a4, 0(a1)

    la t2, cbo_mu
    li t0, (0x9 << 60)
    or a2, t2, t0
    .4byte (0x0040200f | (12 << 15)) // cbo.zero 0(a2)
    .4byte (0x0010200f | (12 << 15)) // cbo.clean 0(a2)
    .4byte (0x0020200f | (12 << 15)) // cbo.flush 0(a2)
    .4byte (0x0000200f | (12 << 15)) // cbo.inval 0(a2)

    vsetivli t3, 4, e64, m1, ta, ma
    vle64.v v8, (a1)
    li t4, 8
    vlse64.v v10, (a1), t4
    vmv.v.i v12, 0
    vluxei64.v v11, (a1), v12
    vle64ff.v v9, (a1)
    csrr t4, vl
    li t5, 4
    bne t4, t5, u_fail
    vse64.v v8, (a1)

    ecall

u_fail:
    // Force a non-ecall trap (illegal instruction) so run_u_sequence fails.
    .4byte 0

.p2align 6
trap_mu:
    csrr s2, mcause
    csrr s3, mtval
    bnez s5, 1f
    // s5 == 0 mode (used only inside [u_illegal_start, u_illegal_end)):
    // expect illegal-instruction, increment s6, and advance mepc + 4.
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    csrr t5, mepc
    la t6, u_illegal_start
    bltu t5, t6, fail
    la t6, u_illegal_end
    bgeu t5, t6, fail
    addi s6, s6, 1
    addi t5, t5, 4
    csrw mepc, t5
    mret
1:  // Jump back to M-mode continuation in s5 with MPP = M.
    li t5, MSTATUS_MPP
    csrs mstatus, t5
    csrw mepc, s5
    mret

#else
    // Zimt is RV64-only; pass trivially on RV32.
    li a0, 0
    ret
#endif

#if __riscv_xlen == 64
.section .data
.p2align 12
tag_mu:
    .fill 8192, 1, 0
.p2align 6
data_mu:
    .fill 64, 1, 0
.p2align 6
cbo_mu:
    .fill 64, 1, 0xff
#endif
