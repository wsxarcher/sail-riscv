#include "common/encoding.h"

// Zimt and Svatag (v0.2, DRAFT): Smstateen and Ssstateen gate the S-level and
// H-level memory tagging CSRs. "CSR access to senvmtagexclude0,
// senvmtagexclude1, henvmtagexclude0, and henvmtagexclude1 [svittu, svitts,
// vsvitts, and vsvittu] from modes less privileged than M causes illegal
// instruction exception if Smstateen is implemented and mstateen0.MT=0", and
// the access to the S-level ones from VS-mode "causes virtual instruction
// exception if Ssstateen is implemented, hstateen0.MT=0, and mstateen0.MT=1 or
// Smstateen is not implemented". The H-level ones raise a virtual instruction
// exception from VS-mode and VU-mode whenever HS-mode may access them, so
// with mstateen0.MT = 1, and so do the S-level ones from VU-mode.
//
// 1. mstateen0.MT is writable; hstateen0.MT is writable while mstateen0.MT =
//    1, and reads 0 while it is 0.
// 2. Each gated CSR, read and written from M, HS, U, VS and VU-mode, with
//    mstateen0.MT = 0 (and hstateen0.MT written 1 before, and 0 before),
//    with mstateen0.MT = 1 and hstateen0.MT = 0, and with both 1. A read that
//    does not trap returns the value of its CSR (in VS-mode, svitts and
//    svittu return vsvitts and vsvittu), one that traps leaves its register;
//    the writes write the value that the mode reads, so that the CSRs keep
//    their values.
// 3. The writes that do not trap reach their CSR (from HS-mode each of the
//    eight; from VS-mode, svitts and svittu reach vsvitts and vsvittu, and
//    senvmtagexclude0/1, which have no VS-level copy, themselves); those that
//    trap change nothing (also from U-mode, VU-mode, and VS-mode to the
//    H-level CSRs with both bits set).
// 4. The M-level CSRs are not gated.
// 5. Non-CSR instructions that implicitly read gated Zimt/Svatag CSRs
//    (gentag, checktag, settag, and checked regular loads/stores; issue
//    #141) raise illegal- or virtual-instruction exceptions when blocked.
// senvmtagexclude1 and henvmtagexclude1 hold what M-mode reads back (they
// are hardwired to zero without 7-bit tags).
//
// NOTE: the CSR addresses and the position of the MT bit (53) are
// PLACEHOLDERS; the draft specification has not allocated them yet (see
// model/extensions/Zimt/zimt_regs.sail and Stateen/stateen_regs.sail).

#define CSR_MMTAGEXCLUDE0    0x7C0
#define CSR_MENVMTAGEXCLUDE0 0x7C2
#define CSR_MVITT            0x7C4
#define CSR_SENVMTAGEXCLUDE0 0x5C0
#define CSR_SENVMTAGEXCLUDE1 0x5C1
#define CSR_SVITTS           0x5C2
#define CSR_SVITTU           0x5C3
#define CSR_HENVMTAGEXCLUDE0 0x6C0
#define CSR_HENVMTAGEXCLUDE1 0x6C1
#define CSR_VSVITTS          0x6C2
#define CSR_VSVITTU          0x6C3
#define STATEEN0_MT          (1 << 53)
#define STATEEN0H_MT         (1 << (53 - 32))
#define MT_MODE_SHIFT        34
#define MT_MODE_TAG4         2
#define MT_MODE_TAG7         3
#define PMM_SHIFT            32
#define PMM_PMLEN_7          2
#define ENVCFG_CMO           0xF0
#define ENVCFG_MT_PMM        ((MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT) | ENVCFG_CMO)
#define HSTATUS_SPVP_BIT     (1 << 8)
#define HSTATUS_HU_BIT       (1 << 9)
#define HSTATUS_MTAG_I       (1 << 10)
#define HSTATUS_HUPMM        (PMM_PMLEN_7 << 48)
#define HSTATUS_VUMT         (MT_MODE_TAG4 << 50)
#define MSTATUS_MPP_S        (1 << 11)
#define MSTATUS_GVA_BIT      (1 << 38)
#define MSTATUS_MTAG_I       (1 << 40)
#define MCONTROL6_ALL_LDST   ((6 << 60) | (1 << 24) | (1 << 23) | (1 << 4) | (1 << 3) | 3)

#define CAUSE_ILLEGAL        CAUSE_ILLEGAL_INSTRUCTION
#define CAUSE_VIRTUAL        CAUSE_VIRTUAL_INSTRUCTION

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
.macro cbo_inval rs1
    .4byte ((0 << 20) | (\rs1 << 15) | (2 << 12) | 0x0F)
.endm
.macro cbo_clean rs1
    .4byte ((1 << 20) | (\rs1 << 15) | (2 << 12) | 0x0F)
.endm
.macro cbo_flush rs1
    .4byte ((2 << 20) | (\rs1 << 15) | (2 << 12) | 0x0F)
.endm
.macro cbo_zero rs1
    .4byte ((4 << 20) | (\rs1 << 15) | (2 << 12) | 0x0F)
.endm
.macro prefetch_r off, rs1
    .4byte ((((\off) & 0xFE0) << 20) | (1 << 20) | (\rs1 << 15) | (6 << 12) | 0x13)
.endm

// What a read that traps leaves in its register (s3).
#define SENTINEL             0x0123456789abcdef

#define M_MODE      PRV_M, 0
#define HS_MODE     PRV_S, 0
#define U_MODE      PRV_U, 0
#define HU_MODE_ARG PRV_U, 0
#define VS_MODE     PRV_S, 1
#define VU_MODE     PRV_U, 1

// Run the code at label in privilege mpp with V = mpv; its ebreak returns to
// M-mode here. record_trap records the cause of an illegal or virtual
// instruction exception in s2 (0: none), and skips the instruction. Neither
// touches s3, which the reads write, or s4, which the writes write.
.macro in_mode mpp, mpv, label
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
.endm

// Run the code at label in privilege mpp with V = mpv: it must raise
// exception cause (0: none).
.macro check_csr mpp, mpv, label, cause
    in_mode \mpp, \mpv, \label
    li t0, \cause
    bne s2, t0, fail
.endm

.macro check_hs label, cause
    check_csr HS_MODE, \label, \cause
.endm
.macro check_u label, cause
    check_csr U_MODE, \label, \cause
.endm
.macro check_vs label, cause
    check_csr VS_MODE, \label, \cause
.endm
.macro check_vu label, cause
    check_csr VU_MODE, \label, \cause
.endm

// Read the CSR at label (read_s<n> or read_h<n>) into s3: entry n of table
// without an exception, SENTINEL with one. Then write entry n of table to it
// from the code at wlabel (write_s<n> or write_h<n>).
.macro check_rw mpp, mpv, label, wlabel, cause, table, n
    li s3, SENTINEL
    check_csr \mpp, \mpv, \label, \cause
    .if \cause
    li t0, SENTINEL
    .else
    la t0, \table
    ld t0, (8 * \n)(t0)
    .endif
    bne s3, t0, fail
    la t0, \table
    ld s4, (8 * \n)(t0)
    check_csr \mpp, \mpv, \wlabel, \cause
.endm

// Read and write each CSR of level (s or h) in privilege mpp with V = mpv,
// with the values of table.
.macro check_level mpp, mpv, level, cause, table
    check_rw \mpp, \mpv, read_\level\()0, write_\level\()0, \cause, \table, 0
    check_rw \mpp, \mpv, read_\level\()1, write_\level\()1, \cause, \table, 1
    check_rw \mpp, \mpv, read_\level\()2, write_\level\()2, \cause, \table, 2
    check_rw \mpp, \mpv, read_\level\()3, write_\level\()3, \cause, \table, 3
.endm

// Both levels from each mode.
.macro check_modes hs_s, hs_h, vs_s, vs_h, vu
    check_level M_MODE, s, 0, known_s
    check_level M_MODE, h, 0, known_h
    check_level HS_MODE, s, \hs_s, known_s
    check_level HS_MODE, h, \hs_h, known_h
    check_level U_MODE, s, CAUSE_ILLEGAL, known_s
    check_level U_MODE, h, CAUSE_ILLEGAL, known_h
    check_level VS_MODE, s, \vs_s, known_vs
    check_level VS_MODE, h, \vs_h, known_h
    check_level VU_MODE, s, \vu, known_vs
    check_level VU_MODE, h, \vu, known_h
.endm

// Write the value in t2 to csr from privilege mpp with V = mpv.
.macro write_from mpp, mpv, csr, cause
    check_csr \mpp, \mpv, write_csr_\csr, \cause
.endm

// Fail unless csr holds value; expect_high: value as kept by a high
// exclusion mask (s6: its writable bits).
.macro expect csr, value
    csrr t0, \csr
    li t1, \value
    bne t0, t1, fail
.endm
.macro expect_high csr, value
    csrr t0, \csr
    li t1, \value
    and t1, t1, s6
    bne t0, t1, fail
.endm

// Write value to csr from M-mode, and record what M-mode reads back in entry
// n of table.
.macro set_known csr, value, table, n
    li t0, \value
    csrw \csr, t0
    csrr t0, \csr
    la t1, \table
    sd t0, (8 * \n)(t1)
.endm

.global main
main:
#if __riscv_xlen == 64
    mv s11, ra

    // Without Zimt (e.g. experimental extensions disabled) mseccfg.MT_MODE
    // reads back 0: pass trivially. With Zimt, mstateen0.MT must be
    // writable, as the configuration makes it.
    li t0, MT_MODE_TAG4 << MT_MODE_SHIFT
    csrs CSR_MSECCFG, t0
    csrr t1, CSR_MSECCFG
    csrc CSR_MSECCFG, t0
    and t1, t1, t0
    beqz t1, pass_early
    li s9, STATEEN0_MT
    csrs CSR_MSTATEEN0, s9
    csrr t0, CSR_MSTATEEN0
    and t0, t0, s9
    beqz t0, fail_early
    csrr s10, mtvec
    la t0, record_trap
    csrw mtvec, t0
    csrw vsatp, zero
    csrw hgatp, zero
    csrw hstatus, zero

    // s6: the writable bits of the high exclusion masks.
    li t0, -1
    csrw CSR_SENVMTAGEXCLUDE1, t0
    csrr s6, CSR_SENVMTAGEXCLUDE1
    // Recognizable values, kept by the writes that trap.
    set_known CSR_SENVMTAGEXCLUDE0, 0x1, known_s, 0
    set_known CSR_SENVMTAGEXCLUDE1, 0x00000f00000000f0, known_s, 1
    set_known CSR_SVITTS, 0x81000000, known_s, 2
    set_known CSR_SVITTU, 0x82000000, known_s, 3
    set_known CSR_HENVMTAGEXCLUDE0, 0x2, known_h, 0
    set_known CSR_HENVMTAGEXCLUDE1, 0x00003c0000000c00, known_h, 1
    set_known CSR_VSVITTS, 0x83000000, known_h, 2
    set_known CSR_VSVITTU, 0x84000000, known_h, 3
    // VS-mode reads senvmtagexclude0/1 themselves, and vsvitts and vsvittu
    // through svitts and svittu.
    la t0, known_s
    la t1, known_vs
    ld t2, 0(t0)
    sd t2, 0(t1)
    ld t2, 8(t0)
    sd t2, 8(t1)
    la t0, known_h
    ld t2, 16(t0)
    sd t2, 16(t1)
    ld t2, 24(t0)
    sd t2, 24(t1)

    // ------------------------------------------------------------------
    // 1. mstateen0.MT is writable; hstateen0.MT reads 0 while mstateen0.MT
    //    = 0, and is writable while it is 1.
    csrw CSR_MSTATEEN0, zero
    csrr t0, CSR_MSTATEEN0
    bnez t0, fail
    csrw CSR_HSTATEEN0, s9
    csrr t0, CSR_HSTATEEN0
    bnez t0, fail
    csrw CSR_MSTATEEN0, s9
    csrr t0, CSR_MSTATEEN0
    bne t0, s9, fail
    csrw CSR_HSTATEEN0, s9
    csrr t0, CSR_HSTATEEN0
    bne t0, s9, fail
    csrw CSR_MSTATEEN0, zero
    csrr t0, CSR_HSTATEEN0
    bnez t0, fail
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, zero
    csrr t0, CSR_HSTATEEN0
    bnez t0, fail

    // ------------------------------------------------------------------
    // 2. a. mstateen0.MT = 0, after hstateen0.MT = 1: illegal instruction
    //       below M-mode,
    csrw CSR_HSTATEEN0, s9
    csrw CSR_MSTATEEN0, zero
    check_modes CAUSE_ILLEGAL, CAUSE_ILLEGAL, CAUSE_ILLEGAL, CAUSE_ILLEGAL, CAUSE_ILLEGAL
    //    b. and after hstateen0.MT = 0, in VS-mode and VU-mode too,
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, zero
    csrw CSR_MSTATEEN0, zero
    check_modes CAUSE_ILLEGAL, CAUSE_ILLEGAL, CAUSE_ILLEGAL, CAUSE_ILLEGAL, CAUSE_ILLEGAL
    //    c. mstateen0.MT = 1, hstateen0.MT = 0: HS-mode accesses them, VS-mode
    //       and VU-mode raise virtual instruction,
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, zero
    check_modes 0, 0, CAUSE_VIRTUAL, CAUSE_VIRTUAL, CAUSE_VIRTUAL
    //    d. mstateen0.MT = 1, hstateen0.MT = 1: VS-mode accesses the S-level
    //       ones too.
    csrw CSR_HSTATEEN0, s9
    check_modes 0, 0, 0, CAUSE_VIRTUAL, CAUSE_VIRTUAL

    // The writes of 2 wrote the values that their mode reads, so the CSRs
    // keep the known ones.
    expect CSR_SVITTS, 0x81000000
    expect CSR_VSVITTU, 0x84000000

    // ------------------------------------------------------------------
    // 3. a. The writes reach their CSR (mstateen0.MT = hstateen0.MT = 1),
    li t2, 0x91000000
    write_from VS_MODE, CSR_SVITTS, 0
    expect CSR_VSVITTS, 0x91000000
    expect CSR_SVITTS, 0x81000000
    li t2, 0x92000000
    write_from VS_MODE, CSR_SVITTU, 0
    expect CSR_VSVITTU, 0x92000000
    expect CSR_SVITTU, 0x82000000
    li t2, 0x30
    write_from VS_MODE, CSR_SENVMTAGEXCLUDE0, 0
    expect CSR_SENVMTAGEXCLUDE0, 0x30
    li t2, 0x0000500000000050
    write_from VS_MODE, CSR_SENVMTAGEXCLUDE1, 0
    expect_high CSR_SENVMTAGEXCLUDE1, 0x0000500000000050
    li t2, 0xa1000000
    write_from HS_MODE, CSR_SVITTS, 0
    expect CSR_SVITTS, 0xa1000000
    li t2, 0xa2000000
    write_from HS_MODE, CSR_SVITTU, 0
    expect CSR_SVITTU, 0xa2000000
    li t2, 0xa3000000
    write_from HS_MODE, CSR_VSVITTS, 0
    expect CSR_VSVITTS, 0xa3000000
    li t2, 0xa4000000
    write_from HS_MODE, CSR_VSVITTU, 0
    expect CSR_VSVITTU, 0xa4000000
    li t2, 0x40
    write_from HS_MODE, CSR_SENVMTAGEXCLUDE0, 0
    expect CSR_SENVMTAGEXCLUDE0, 0x40
    li t2, 0x0000600000000060
    write_from HS_MODE, CSR_SENVMTAGEXCLUDE1, 0
    expect_high CSR_SENVMTAGEXCLUDE1, 0x0000600000000060
    li t2, 0x50
    write_from HS_MODE, CSR_HENVMTAGEXCLUDE0, 0
    expect CSR_HENVMTAGEXCLUDE0, 0x50
    li t2, 0x0000700000000070
    write_from HS_MODE, CSR_HENVMTAGEXCLUDE1, 0
    expect_high CSR_HENVMTAGEXCLUDE1, 0x0000700000000070
    //    b. a write that traps changes nothing: from VS-mode to the H-level
    //       CSRs, and from VU-mode and U-mode (virtual and illegal
    //       instruction),
    li t2, 0xb0000000
    write_from VS_MODE, CSR_VSVITTS, CAUSE_VIRTUAL
    write_from VS_MODE, CSR_HENVMTAGEXCLUDE1, CAUSE_VIRTUAL
    write_from VU_MODE, CSR_SVITTS, CAUSE_VIRTUAL
    write_from VU_MODE, CSR_SENVMTAGEXCLUDE1, CAUSE_VIRTUAL
    write_from VU_MODE, CSR_VSVITTU, CAUSE_VIRTUAL
    write_from U_MODE, CSR_SVITTU, CAUSE_ILLEGAL
    write_from U_MODE, CSR_SENVMTAGEXCLUDE0, CAUSE_ILLEGAL
    write_from U_MODE, CSR_HENVMTAGEXCLUDE1, CAUSE_ILLEGAL
    expect CSR_VSVITTS, 0xa3000000
    expect CSR_SVITTS, 0xa1000000
    expect CSR_VSVITTU, 0xa4000000
    expect CSR_SVITTU, 0xa2000000
    expect CSR_SENVMTAGEXCLUDE0, 0x40
    expect_high CSR_SENVMTAGEXCLUDE1, 0x0000600000000060
    expect_high CSR_HENVMTAGEXCLUDE1, 0x0000700000000070
    //       from VS-mode with hstateen0.MT = 0 (virtual instruction),
    csrw CSR_HSTATEEN0, zero
    li t2, 0xb1000000
    write_from VS_MODE, CSR_SVITTS, CAUSE_VIRTUAL
    write_from VS_MODE, CSR_VSVITTU, CAUSE_VIRTUAL
    expect CSR_VSVITTS, 0xa3000000
    expect CSR_SVITTS, 0xa1000000
    expect CSR_VSVITTU, 0xa4000000
    li t2, 0x60
    write_from VS_MODE, CSR_SENVMTAGEXCLUDE0, CAUSE_VIRTUAL
    write_from VS_MODE, CSR_SENVMTAGEXCLUDE1, CAUSE_VIRTUAL
    expect CSR_SENVMTAGEXCLUDE0, 0x40
    expect_high CSR_SENVMTAGEXCLUDE1, 0x0000600000000060
    //       and from HS-mode and VS-mode with mstateen0.MT = 0 (illegal
    //       instruction).
    csrw CSR_MSTATEEN0, zero
    li t2, 0xb2000000
    write_from HS_MODE, CSR_SVITTU, CAUSE_ILLEGAL
    write_from HS_MODE, CSR_VSVITTS, CAUSE_ILLEGAL
    write_from VS_MODE, CSR_SVITTS, CAUSE_ILLEGAL
    expect CSR_SVITTU, 0xa2000000
    expect CSR_VSVITTS, 0xa3000000
    expect CSR_SVITTS, 0xa1000000
    li t2, 0x70
    write_from HS_MODE, CSR_SENVMTAGEXCLUDE0, CAUSE_ILLEGAL
    write_from HS_MODE, CSR_SENVMTAGEXCLUDE1, CAUSE_ILLEGAL
    write_from HS_MODE, CSR_HENVMTAGEXCLUDE0, CAUSE_ILLEGAL
    write_from HS_MODE, CSR_HENVMTAGEXCLUDE1, CAUSE_ILLEGAL
    expect CSR_SENVMTAGEXCLUDE0, 0x40
    expect_high CSR_SENVMTAGEXCLUDE1, 0x0000600000000060
    expect CSR_HENVMTAGEXCLUDE0, 0x50
    expect_high CSR_HENVMTAGEXCLUDE1, 0x0000700000000070

    // ------------------------------------------------------------------
    // 4. The M-level CSRs: M-mode accesses them whatever mstateen0.MT (0
    //    here), HS-mode never.
    li t2, 0x80
    write_from M_MODE, CSR_MENVMTAGEXCLUDE0, 0
    expect CSR_MENVMTAGEXCLUDE0, 0x80
    li t2, 0xc1000000
    write_from M_MODE, CSR_MVITT, 0
    expect CSR_MVITT, 0xc1000000
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, s9
    li t2, 0x90
    write_from HS_MODE, CSR_MENVMTAGEXCLUDE0, CAUSE_ILLEGAL
    write_from HS_MODE, CSR_MVITT, CAUSE_ILLEGAL
    expect CSR_MENVMTAGEXCLUDE0, 0x80
    expect CSR_MVITT, 0xc1000000

    // ------------------------------------------------------------------
    // 5. Non-CSR instructions that implicitly read Zimt/Svatag CSRs
    //    (riscv-memory-tagging issue #141): gentag, checktag, settag, and
    //    checked regular loads/stores under Bare first-stage translation.
    la t0, record_trap_insn
    csrw mtvec, t0
    li t0, MSTATUS_FS | MSTATUS_VS
    csrs mstatus, t0
    csrs CSR_VSSTATUS, t0

    // Valid tag table for data_buf (tags initialized to 5), plus an
    // unmapped tag table base (UNMAPPED_VITT = 0x40000000) to verify that
    // stateen traps never access tag memory or expose mc_tag_va in mtval.
    la t0, data_buf
    srli t0, t0, 5
    la t1, tag_buf + 0x1000
    sub s7, t1, t0
    li t2, -4096
    and s7, s7, t2         // 4 KiB-aligned VITT base placing data_buf's tags in tag_buf
    add t1, s7, t0         // exact tag byte of data_buf
    li t0, 0x55
    sb t0, 0(t1)
    sb t0, 1(t1)
    sb t0, 2(t1)
    sb t0, 3(t1)
    la t0, data_buf
    li t1, 0x1122334455667788
    sd t1, 0(t0)
    sd t1, 8(t0)
    li t1, (5 << 60)
    or a1, t0, t1          // a1 = data_buf tagged with 5 (matches tag_buf)

    // Single-permitted-tag masks for gentag verification when allowed:
    // M -> tag 1, S/HS -> tag 2, U/VU -> tag 3, VS -> tag 4.
    li t0, ~0x2
    csrw CSR_MMTAGEXCLUDE0, t0
    li t0, ~0x4
    csrw CSR_MENVMTAGEXCLUDE0, t0
    li t0, ~0x8
    csrw CSR_SENVMTAGEXCLUDE0, t0
    li t0, ~0x10
    csrw CSR_HENVMTAGEXCLUDE0, t0

    // 5a. xMT_MODE == 00 (memory tagging disabled): gentag, addtag,
    //     checktag, settag, and regular loads/stores never trap even when
    //     mstateen0.MT = 0 and hstateen0.MT = 0 and VITT CSRs are unmapped.
    csrw CSR_MSTATEEN0, zero
    csrw CSR_HSTATEEN0, zero
    li t0, 0x40000000
    csrw CSR_SVITTS, t0
    csrw CSR_SVITTU, t0
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0
    li t0, (PMM_PMLEN_7 << PMM_SHIFT) | ENVCFG_CMO
    csrw CSR_MENVCFG, t0
    csrw CSR_SENVCFG, t0
    csrw CSR_HENVCFG, t0
    .irp chk_m, check_hs, check_u, check_vs, check_vu
        li s3, SENTINEL
        \chk_m insn_gentag, 0
        bnez s3, fail
        li s3, SENTINEL
        \chk_m insn_addtag, 0
        bne s3, a1, fail
        \chk_m insn_checktag, 0
        \chk_m insn_settag, 0
        li s3, SENTINEL
        \chk_m insn_ld, 0
        li t0, 0x1122334455667788
        bne s3, t0, fail
    .endr

    // 5b. Enable MT (Tag4, PMLEN=7) across HS, U, VS, VU, and HU HLV
    //     (enable MSECCFG.MT_MODE only around the M-mode checks so the
    //     M-mode trap handler runs with M-mode tagging off).
    li t0, ENVCFG_MT_PMM
    csrw CSR_MENVCFG, t0
    csrw CSR_SENVCFG, t0
    csrw CSR_HENVCFG, t0
    csrw CSR_MVITT, s7

    // Keep *vitt* pointing to unmapped 0x40000000 while testing trapping
    // modes so any leaked mc_tag_va or accidental tag access would fault
    // with CAUSE_LOAD_ACCESS/CAUSE_STORE_ACCESS or expose 0x40000000+.

    // State (mstateen0.MT = 0, after hstateen0.MT = 1 and after = 0):
    .irp h_init, 1, 0
        csrw CSR_MSTATEEN0, s9
        .if \h_init
        csrw CSR_HSTATEEN0, s9
        .else
        csrw CSR_HSTATEEN0, zero
        .endif
        csrw CSR_MSTATEEN0, zero

        // M-mode gentag, checktag, settag, ld, MPRV=1 (MPP=S, U, VS, VU)
        // and M-mode HLV/HSV: never restricted by mstateen0.MT = 0.
        csrw CSR_SVITTS, s7
        csrw CSR_SVITTU, s7
        csrw CSR_VSVITTS, s7
        csrw CSR_VSVITTU, s7
        li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT)
        csrs CSR_MSECCFG, t0
        gentag 19          // s3 = tag 1
        li t0, (1 << 60)
        bne s3, t0, fail
        checktag 11, 0     // a1
        ld s3, 0(a1)
        li t0, (3 << MT_MODE_SHIFT) | (3 << PMM_SHIFT)
        csrc CSR_MSECCFG, t0
        li t0, 0x1122334455667788
        bne s3, t0, fail
        // M-mode MPRV=1 to S, U, VS, VU:
        .irp mprv_bits, (MSTATUS_MPRV | MSTATUS_MPP_S), (MSTATUS_MPRV), (MSTATUS_MPRV | MSTATUS_MPP_S | MSTATUS_MPV), (MSTATUS_MPRV | MSTATUS_MPV)
            li t0, MSTATUS_MPP | MSTATUS_MPV | MSTATUS_MPRV
            csrc mstatus, t0
            li t0, \mprv_bits
            csrs mstatus, t0
            li s3, SENTINEL
            ld s3, 0(a1)
            li t0, MSTATUS_MPRV | MSTATUS_MPV
            csrc mstatus, t0
            li t0, 0x1122334455667788
            bne s3, t0, fail
        .endr
        // M-mode HLV (SPVP=0 and SPVP=1):
        csrw hstatus, zero
        hlv.d s3, (a1)
        li t0, 0x1122334455667788
        bne s3, t0, fail
        li t0, HSTATUS_SPVP_BIT
        csrw hstatus, t0
        hlv.d s3, (a1)
        li t0, 0x1122334455667788
        bne s3, t0, fail

        // Point S/H VITT CSRs to unmapped 0x40000000 for less-privileged tests:
        li t0, 0x40000000
        csrw CSR_SVITTS, t0
        csrw CSR_SVITTU, t0
        csrw CSR_VSVITTS, t0
        csrw CSR_VSVITTU, t0

        // addtag never traps in any mode:
        .irp chk_m, check_hs, check_u, check_vs, check_vu
            li s3, SENTINEL
            \chk_m insn_addtag, 0
            li t0, (6 << 60)
            xor t0, t0, a1
            li t1, (5 << 60)
            xor t0, t0, t1
            bne s3, t0, fail
        .endr

        // gentag with mstateen0.MT = 0:
        //   HS-mode reads menvmtagexclude* -> succeeds (tag 2)!
        //   U, VS, VU -> CAUSE_ILLEGAL, s3 untouched!
        li s3, SENTINEL
        check_hs insn_gentag, 0
        li t0, (2 << 60)
        bne s3, t0, fail
        .irp chk_m, check_u, check_vs, check_vu
            li s3, SENTINEL
            \chk_m insn_gentag, CAUSE_ILLEGAL
            li t0, SENTINEL
            bne s3, t0, fail
        .endr

        // checktag, settag, and checked loads/stores with mstateen0.MT = 0:
        //   HS, U, VS, VU -> CAUSE_ILLEGAL, no memory/tag change, GVA = 0,
        //   mtinst = 0, mtval != mc_tag_va, vstart = 0, vl preserved.
        .irp chk_m, check_hs, check_u, check_vs, check_vu
            .irp op_lbl, insn_checktag, insn_settag, insn_ld, insn_sd, insn_cld, insn_csd, insn_fld, insn_fsd, insn_lr, insn_sc_fail, insn_amo, insn_cbo_zero, insn_vle, insn_vse, insn_vleff, insn_vlse, insn_vluxei, insn_vlseg2, insn_vl1r, insn_vs1r, insn_vlm, insn_vsm
                li s3, SENTINEL
                li s4, 0xdeadbeefdeadbeef
                vsetivli zero, 2, e64, m1, ta, ma
                \chk_m \op_lbl, CAUSE_ILLEGAL
                li t0, SENTINEL
                bne s3, t0, fail
                bnez a6, fail              // mtinst == 0
                li t0, MSTATUS_GVA_BIT
                and t0, s8, t0
                bnez t0, fail              // GVA == 0
                srli t0, a7, 28
                li t1, 4                   // 0x40000000 >> 28 == 4
                beq t0, t1, fail           // mtval never exposes mc_tag_va
                csrr t0, vstart
                bnez t0, fail              // vstart == 0
                csrr t0, vl
                li t1, 2
                bne t0, t1, fail           // vl preserved
            .endr
        .endr
        // Verify data_buf was untouched by all trapping stores/AMOs/cbo.zero:
        la t0, data_buf
        ld t1, 0(t0)
        li t2, 0x1122334455667788
        bne t1, t2, fail

        // Checked HLV/HSV in HS-mode and HU-mode (SPVP=0 and SPVP=1) with
        // mstateen0.MT = 0 -> CAUSE_ILLEGAL (GVA = 0, mtinst = 0, mtval !=
        // mc_tag_va); HLVX (with hstatus.MTAG_I = 0 and tagged pointer) and
        // HLV with hstatus.MTAG_I = 1 -> unchecked, no trap; MTAG_I bits
        // preserved across stateen traps (mtinst == 0)!
        li t0, HSTATUS_HU_BIT | HSTATUS_HUPMM | HSTATUS_VUMT
        csrw hstatus, t0
        li t0, MSTATUS_MTAG_I
        csrs mstatus, t0
        .irp chk_m, check_hs, check_u
            .irp op_lbl, insn_hlv, insn_hsv
                li s3, SENTINEL
                \chk_m \op_lbl, CAUSE_ILLEGAL
                li t0, SENTINEL
                bne s3, t0, fail
                bnez a6, fail
                li t0, MSTATUS_GVA_BIT
                and t0, s8, t0
                bnez t0, fail
                srli t0, a7, 28
                li t1, 4
                beq t0, t1, fail
            .endr
        .endr
        csrr t0, mstatus
        li t1, MSTATUS_MTAG_I
        and t0, t0, t1
        beqz t0, fail              // mstatus.MTAG_I preserved across trap
        csrc mstatus, t1
        // HLVX tested BEFORE setting hstatus.MTAG_I (MTAG_I == 0):
        check_hs insn_hlvx, 0
        check_u  insn_hlvx, 0
        li t0, HSTATUS_SPVP_BIT
        csrs hstatus, t0
        check_hs insn_hlv, CAUSE_ILLEGAL
        check_u  insn_hlv, CAUSE_ILLEGAL
        li t0, HSTATUS_MTAG_I
        csrs hstatus, t0
        li s3, SENTINEL
        check_hs insn_hlv, 0
        li t0, 0x1122334455667788
        bne s3, t0, fail
        li s3, SENTINEL
        check_u  insn_hlv, 0
        li t0, 0x1122334455667788
        bne s3, t0, fail
        csrw hstatus, zero

        // Unchecked accesses under Bare (sp-based, CMOs, prefetch, vl=0,
        // masked-off vector load) never trap even with mstateen0.MT = 0:
        .irp chk_m, check_hs, check_u, check_vs, check_vu
            li s3, SENTINEL
            \chk_m insn_ld_sp, 0
            li t0, 0x1122334455667788
            bne s3, t0, fail
            \chk_m insn_cmo_pref, 0
            \chk_m insn_vle_vl0, 0
            \chk_m insn_vle_masked_off, 0
        .endr
    .endr

    // 5c. State (mstateen0.MT = 1, hstateen0.MT = 0):
    //     - HS-mode and U-mode succeed on gentag, checktag, settag, checked ld/sd.
    //     - HS-mode and HU-mode checked HLV/HSV succeed (V = 0: hstateen0
    //       does not apply!).
    //     - VS-mode gentag succeeds (reads henvmtagexclude*, HS-level state)!
    //     - VS-mode checktag, settag, and checked loads/stores raise
    //       CAUSE_VIRTUAL (22), GVA = 0, mtinst = 0, mtval != mc_tag_va.
    //     - VU-mode gentag, checktag, settag, and checked loads/stores raise
    //       CAUSE_VIRTUAL (22), GVA = 0, mtinst = 0, mtval != mc_tag_va.
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, zero
    csrw CSR_SVITTS, s7
    csrw CSR_SVITTU, s7
    li t0, 0x40000000
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0

    // HS-mode and U-mode succeed:
    li s3, SENTINEL
    check_hs insn_gentag, 0
    li t0, (2 << 60)
    bne s3, t0, fail
    li s3, SENTINEL
    check_u insn_gentag, 0
    li t0, (3 << 60)
    bne s3, t0, fail
    .irp chk_m, check_hs, check_u
        \chk_m insn_checktag, 0
        \chk_m insn_settag, 0
        li s4, 0x1122334455667788
        \chk_m insn_sd, 0
        li s3, SENTINEL
        \chk_m insn_ld, 0
        li t0, 0x1122334455667788
        bne s3, t0, fail
    .endr

    // HS-mode and HU-mode checked HLV/HSV succeed when mstateen0.MT = 1,
    // hstateen0.MT = 0 (map vsvitts/vsvittu to valid s7):
    csrw CSR_VSVITTS, s7
    csrw CSR_VSVITTU, s7
    li t0, HSTATUS_HU_BIT | HSTATUS_HUPMM | HSTATUS_VUMT
    csrw hstatus, t0
    li s3, SENTINEL
    check_hs insn_hlv, 0
    li t0, 0x1122334455667788
    bne s3, t0, fail
    li s3, SENTINEL
    check_u  insn_hlv, 0
    li t0, 0x1122334455667788
    bne s3, t0, fail
    li s4, 0x1122334455667788
    check_hs insn_hsv, 0
    check_u  insn_hsv, 0
    li t0, HSTATUS_SPVP_BIT
    csrs hstatus, t0
    li s3, SENTINEL
    check_hs insn_hlv, 0
    li t0, 0x1122334455667788
    bne s3, t0, fail
    li s3, SENTINEL
    check_u  insn_hlv, 0
    li t0, 0x1122334455667788
    bne s3, t0, fail
    csrw hstatus, zero

    // Point VSVITTS/VSVITTU back to unmapped 0x40000000 for VS/VU virtual
    // instruction checks:
    li t0, 0x40000000
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0

    // VS-mode gentag succeeds (tag 4 from henvmtagexclude0), VU-mode gentag
    // raises CAUSE_VIRTUAL:
    li s3, SENTINEL
    check_vs insn_gentag, 0
    li t0, (4 << 60)
    bne s3, t0, fail
    li s3, SENTINEL
    check_vu insn_gentag, CAUSE_VIRTUAL
    li t0, SENTINEL
    bne s3, t0, fail

    // VS-mode and VU-mode checktag, settag, and checked loads/stores raise
    // CAUSE_VIRTUAL (22):
    .irp chk_m, check_vs, check_vu
        .irp op_lbl, insn_checktag, insn_settag, insn_ld, insn_sd, insn_cld, insn_csd, insn_fld, insn_fsd, insn_lr, insn_sc_fail, insn_amo, insn_cbo_zero, insn_vle, insn_vse, insn_vleff, insn_vlse, insn_vluxei, insn_vlseg2, insn_vl1r, insn_vs1r, insn_vlm, insn_vsm
            li s3, SENTINEL
            li s4, 0xdeadbeefdeadbeef
            vsetivli zero, 2, e64, m1, ta, ma
            \chk_m \op_lbl, CAUSE_VIRTUAL
            li t0, SENTINEL
            bne s3, t0, fail
            bnez a6, fail
            li t0, MSTATUS_GVA_BIT
            and t0, s8, t0
            bnez t0, fail
            srli t0, a7, 28
            li t1, 4
            beq t0, t1, fail
            csrr t0, vstart
            bnez t0, fail
            csrr t0, vl
            li t1, 2
            bne t0, t1, fail
        .endr
        // Unchecked sp-based / CMO / prefetch / vl=0 still succeed at V=1:
        li s3, SENTINEL
        \chk_m insn_ld_sp, 0
        li t0, 0x1122334455667788
        bne s3, t0, fail
        \chk_m insn_cmo_pref, 0
        \chk_m insn_vle_vl0, 0
    .endr

    // 5d. Priority over Sdtrig mcontrol6 before-access address triggers
    //     under Bare: stateen illegal/virtual-instruction (Table 17) beats
    //     load/store address breakpoint (cause 3).
    csrw tselect, zero
    la t0, data_buf
    csrw tdata2, t0
    li t0, MCONTROL6_ALL_LDST
    csrw tdata1, t0
    // Confirm trigger is supported and fires when stateen allows MT:
    csrr t1, tdata1
    beqz t1, 2f
    csrw CSR_VSVITTS, s7
    csrw CSR_HSTATEEN0, s9
    check_csr VS_MODE, insn_ld, CAUSE_BREAKPOINT
    // Now block via hstateen0.MT = 0 -> CAUSE_VIRTUAL beats breakpoint:
    csrw CSR_HSTATEEN0, zero
    check_csr VS_MODE, insn_ld, CAUSE_VIRTUAL
    check_csr VU_MODE, insn_sd, CAUSE_VIRTUAL
    // Block via mstateen0.MT = 0 -> CAUSE_ILLEGAL beats breakpoint:
    csrw CSR_MSTATEEN0, zero
    check_csr HS_MODE, insn_ld, CAUSE_ILLEGAL
    check_csr U_MODE, insn_sd, CAUSE_ILLEGAL
    check_csr VS_MODE, insn_ld, CAUSE_ILLEGAL
    csrw tdata1, zero
2:
    // 5e. Two-stage with vsatp = Bare and hgatp = Sv39x4 (all G-stage PTEs
    //     zero/unmapped except code/data gigapage): with hstateen0.MT = 0,
    //     VS/VU checked access raises CAUSE_VIRTUAL (mtval2 = 0, GVA = 0),
    //     never walking G-stage for mc_tag_va (no load guest-page fault).
    la t0, g_root_stateen
    li t1, ((0x80000000 >> 12) << 10) | PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D
    sd t1, 16(t0)          // GPA 0x80000000..0xBFFFFFFF mapped
    srli t0, t0, 12
    li t1, (8 << 60)       // HGATP_MODE_SV39X4
    or t0, t0, t1
    csrw hgatp, t0
    hfence.gvma
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, zero
    li t0, 0x40000000      // unmapped GPA -> would raise load guest-page fault if walked
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0
    check_csr VS_MODE, insn_ld, CAUSE_VIRTUAL
    bnez a5, fail          // mtval2 == 0
    check_csr VU_MODE, insn_ld, CAUSE_VIRTUAL
    bnez a5, fail
    csrw hgatp, zero
    hfence.gvma

    // 5f. Tag7 (MT_MODE = 0b11), when supported (s6 != 0): verify high
    //     exclusion mask and 8-bit tag checks also trap when MT = 0 and
    //     succeed when MT = 1.
    beqz s6, 3f
    li t0, (MT_MODE_TAG7 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT)
    csrw CSR_SENVCFG, t0
    csrw CSR_MSTATEEN0, s9
    csrw CSR_HSTATEEN0, zero
    li s3, SENTINEL
    check_csr VU_MODE, insn_gentag, CAUSE_VIRTUAL
    li t0, SENTINEL
    bne s3, t0, fail
    check_csr VU_MODE, insn_checktag, CAUSE_VIRTUAL
    li s3, SENTINEL
    check_csr VU_MODE, insn_ld, CAUSE_VIRTUAL
    li t0, SENTINEL
    bne s3, t0, fail
    csrw CSR_MSTATEEN0, zero
    li s3, SENTINEL
    check_csr U_MODE, insn_gentag, CAUSE_ILLEGAL
    li t0, SENTINEL
    bne s3, t0, fail
    check_csr U_MODE, insn_settag, CAUSE_ILLEGAL
3:
    // Clean up CSRs modified in section 5.
    li t0, (3 << MT_MODE_SHIFT) | (3 << PMM_SHIFT)
    csrc CSR_MSECCFG, t0
    csrw CSR_MENVCFG, zero
    csrw CSR_SENVCFG, zero
    csrw CSR_HENVCFG, zero
    csrw CSR_HSTATEEN0, zero
    li t0, MSTATUS_FS | MSTATUS_VS
    csrc CSR_VSSTATUS, t0
    csrc mstatus, t0

    csrw mtvec, s10
pass:
    csrw CSR_MSTATEEN0, zero
pass_early:
    mv ra, s11
    li a0, 0
    ret
fail:
    li t0, (3 << MT_MODE_SHIFT) | (3 << PMM_SHIFT)
    csrc CSR_MSECCFG, t0
    csrw mtvec, s10
fail_early:
    csrw CSR_MSTATEEN0, zero
    mv ra, s11
    li a0, 1
    ret

// The code that in_mode runs: an access, then an ebreak back to M-mode.
.irp n, 0, 1, 2, 3
read_s\n:
    csrr s3, 0x5C0 + \n
    ebreak
write_s\n:
    csrw 0x5C0 + \n, s4
    ebreak
read_h\n:
    csrr s3, 0x6C0 + \n
    ebreak
write_h\n:
    csrw 0x6C0 + \n, s4
    ebreak
.endr
.irp csr, CSR_SVITTS, CSR_SVITTU, CSR_VSVITTS, CSR_VSVITTU, CSR_SENVMTAGEXCLUDE0, CSR_SENVMTAGEXCLUDE1, CSR_HENVMTAGEXCLUDE0, CSR_HENVMTAGEXCLUDE1, CSR_MENVMTAGEXCLUDE0, CSR_MVITT
write_csr_\csr:
    csrw \csr, t2
    ebreak
.endr

// Section 5 instruction snippets executed via check_csr (a1 = tagged
// data_buf pointer, s3 = destination canary, s4 = store payload).
insn_gentag:
    gentag 19              // s3
    ebreak
insn_addtag:
    addtag 19, 11, 1       // addtag s3, a1, 1
    ebreak
insn_checktag:
    checktag 11, 0         // checktag a1, 0
    ebreak
insn_settag:
    settag 11, 0           // settag a1, 0
    ebreak
insn_ld:
    ld s3, 0(a1)
    ebreak
insn_sd:
    sd s4, 0(a1)
    ebreak
.option push
.option rvc
insn_cld:
    mv a3, s3
    c.ld a3, 0(a1)         // 16-bit compressed checked load
    mv s3, a3
    ebreak
insn_csd:
    mv a2, s4
    c.sd a2, 0(a1)         // 16-bit compressed checked store
    ebreak
.option pop
insn_fld:
    fmv.d.x fa0, s3
    fld fa0, 0(a1)
    fmv.x.d s3, fa0
    ebreak
insn_fsd:
    fmv.d.x fa0, s4
    fsd fa0, 0(a1)
    ebreak
insn_lr:
    lr.d s3, (a1)
    ebreak
insn_sc_fail:
    sc.d s3, s4, (a1)      // no reservation; s3 stays SENTINEL on trap
    ebreak
insn_amo:
    amoadd.d s3, s4, (a1)
    ebreak
insn_cbo_zero:
    cbo_zero 11            // a1
    ebreak
insn_vle:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.x v8, s3
    vle64.v v8, (a1)
    vmv.x.s s3, v8
    ebreak
insn_vse:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.x v8, s4
    vse64.v v8, (a1)
    ebreak
insn_vleff:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.x v8, s3
    vle64ff.v v8, (a1)
    vmv.x.s s3, v8
    ebreak
insn_vlse:
    vsetivli t3, 2, e64, m1, ta, ma
    li a2, 8
    vmv.v.x v8, s3
    vlse64.v v8, (a1), a2
    vmv.x.s s3, v8
    ebreak
insn_vluxei:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.i v10, 0
    vmv.v.x v8, s3
    vluxei64.v v8, (a1), v10
    vmv.x.s s3, v8
    ebreak
insn_vlseg2:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.x v8, s3
    vlseg2e64.v v8, (a1)
    vmv.x.s s3, v8
    ebreak
insn_vl1r:
    vmv.v.x v8, s3
    vl1re64.v v8, (a1)
    vmv.x.s s3, v8
    ebreak
insn_vs1r:
    vmv.v.x v8, s4
    vs1r.v v8, (a1)
    ebreak
insn_vlm:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.x v8, s3
    vlm.v v8, (a1)
    vmv.x.s s3, v8
    ebreak
insn_vsm:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.x v8, s4
    vsm.v v8, (a1)
    ebreak
insn_hlv:
    hlv.d s3, (a1)
    ebreak
insn_hsv:
    hsv.d s4, (a1)
    ebreak
insn_hlvx:
    // HLVX.* is exempt from pointer masking as well as memory tagging;
    // run with hstatus.MTAG_I = 0, mstateen0.MT = 0, and unmapped vsvittu.
    la t3, insn_ebreak_only
    hlvx.wu t4, (t3)
    ebreak
.p2align 2
insn_ebreak_only:
    .4byte 0x00100073
insn_ld_sp:
    mv a2, sp
    mv sp, a1
    ld s3, 0(sp)
    mv sp, a2
    ebreak
insn_cmo_pref:
    cbo_clean 11
    cbo_flush 11
    cbo_inval 11
    prefetch_r 0, 11
    ebreak
insn_vle_vl0:
    vsetivli zero, 0, e64, m1, ta, ma
    vle64.v v8, (a1)
    ebreak
insn_vle_masked_off:
    vsetivli t3, 2, e64, m1, ta, ma
    vmv.v.i v0, 0
    vle64.v v8, (a1), v0.t
    ebreak

// Trap handler for section 5: handles 16-bit and 32-bit trapping
// instructions, distinguishes ebreak from hardware address triggers by
// checking whether the instruction at mepc is ebreak / c.ebreak, and
// records mcause in s2, mstatus in s8, mtinst in a6, mtval in a7, and
// mtval2 in a5.
.p2align 6
record_trap_insn:
    csrr t0, mcause
    li t1, CAUSE_BREAKPOINT
    bne t0, t1, 2f
    // Distinguish ebreak (end of snippet) from an mcontrol6 breakpoint.
    csrr t1, mepc
    lhu t1, 0(t1)
    li t3, 0x9002          // c.ebreak
    beq t1, t3, 1f
    li t3, 0x0073          // low half of ebreak (0x00100073)
    bne t1, t3, 2f
    csrr t1, mepc
    lwu t1, 0(t1)
    li t3, 0x00100073
    beq t1, t3, 1f
2:
    li t1, CAUSE_ILLEGAL
    beq t0, t1, 4f
    li t1, CAUSE_VIRTUAL
    beq t0, t1, 4f
    li t1, CAUSE_BREAKPOINT
    bne t0, t1, 3f
4:
    bnez s2, 3f
    mv s2, t0
    csrr s8, mstatus
    csrr a6, CSR_MTINST
    csrr a7, mtval
    csrr a5, CSR_MTVAL2
    // Advance mepc by 2 bytes for RVC or 4 bytes for 32-bit instructions;
    // on a breakpoint in insn_ld, return straight to M-mode so the trigger
    // does not fire repeatedly.
    li t1, CAUSE_BREAKPOINT
    beq t0, t1, 1f
    csrr t0, mepc
    lhu t1, 0(t0)
    andi t1, t1, 3
    li t3, 3
    addi t0, t0, 2
    bne t1, t3, 5f
    addi t0, t0, 2
5:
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

// Trap handler: record an illegal or virtual instruction exception in s2
// and skip the instruction, in the same mode; return to M-mode at s5 after
// an ebreak; fail on any other trap.
.p2align 6
record_trap:
    csrr t0, mcause
    li t1, CAUSE_BREAKPOINT
    beq t0, t1, 1f
    li t1, CAUSE_ILLEGAL
    beq t0, t1, 2f
    li t1, CAUSE_VIRTUAL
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
// An unexpected trap, in any mode: fail in M-mode.
3:
    li t0, MSTATUS_MPP
    csrs mstatus, t0
    li t0, MSTATUS_MPV
    csrc mstatus, t0
    la t0, fail
    csrw mepc, t0
    mret
#else
    // Zimt is RV64-only: on RV32 the MT bit (bit 53, bit 21 of mstateen0h
    // and hstateen0h) is read-only zero (with Smstateen and, for
    // hstateen0h, H, which the first-party configurations have).
    li t0, STATEEN0H_MT
    csrs CSR_MSTATEEN0H, t0
    csrr t1, CSR_MSTATEEN0H
    and t1, t1, t0
    bnez t1, 1f
    csrs CSR_HSTATEEN0H, t0
    csrr t1, CSR_HSTATEEN0H
    and t1, t1, t0
    bnez t1, 1f
    li a0, 0
    ret
1:
    li a0, 1
    ret
#endif

#if __riscv_xlen == 64
.section .data
// The values of the CSRs that the setup writes, as M-mode reads them back:
// senvmtagexclude0/1, svitts and svittu (known_s); henvmtagexclude0/1,
// vsvitts and vsvittu (known_h); and those that VS-mode reads through the
// S-level addresses: senvmtagexclude0/1, vsvitts and vsvittu (known_vs).
.p2align 3
known_s:
    .dword 0, 0, 0, 0
known_h:
    .dword 0, 0, 0, 0
known_vs:
    .dword 0, 0, 0, 0
.p2align 12
data_buf:
    .fill 4096, 1, 0
tag_buf:
    .fill 8192, 1, 0
.p2align 14
g_root_stateen:
    .fill 16384, 1, 0
#endif
