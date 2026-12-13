#include "common/encoding.h"

// Self-checking test for the implicit tag checks of the Zimt memory
// tagging extension (v0.2, DRAFT) with first-stage paging: PTE.MTAG,
// tagged-data and tagcheck-exempt code pages, the straddle rules,
// supervisor accesses to user pages, mstatus.MTAG_I and hstatus.MTAG_I,
// HLV*/HSV*/HLVX*, and the AMOs, LR/SC, cbo.zero and vector accesses
// (an AMO over two pages, which is never split, is not checked), and the
// protection of tag storage (Svatag): the access faults of regular
// accesses and settag in the VITT range of their privilege (section 16),
// and Svukte, which Svatag depends on: the tag accesses of U and VU-mode
// are Svukte-qualified, so with senvcfg.UKTE (hstatus.HUKTE for HLV* in
// HU-mode) a tag table in the upper half raises page faults (section 17),
// and the [mh]stateen0.MT gating of non-CSR instructions under paging
// (section 18).
//
// Runs in M-mode, and in S, U, HS, HU and VS-mode for what MPRV cannot
// do (instruction fetches, HLV* in HS/HU-mode). Memory tagging uses
// 4-bit tags with pointer masking (PMLEN = 7) for S, U, VS and VU-mode
// (menvcfg, senvcfg, henvcfg, hstatus.HUPMM). satp, and vsatp with
// hgatp = Bare, use the same Sv39 tables: the gigapage 0x80000000 (the
// test image) mapped to itself, and the 4 KiB pages of test_pages below
// from VA 0xC0000000, again from VA 0xC6200000 for the tag table of
// U-mode and VU-mode, whose VITT range must not hold the test pages.
// Memory tags are 0 except where a test sets them,
// so pointer tag 0 matches and pointer tag 5 mismatches.
//
// NOTE: the CSR addresses of the tag table bases and the position of
// PTE.MTAG (bit 58) are PLACEHOLDERS; the draft specification has not
// allocated them yet (see model/extensions/Zimt/zimt_regs.sail and
// model/sys/vmem_pte.sail).

#define CSR_SENVMTAGEXCLUDE0 0x5C0
#define CSR_HENVMTAGEXCLUDE0 0x6C0
#define CSR_SVITTS       0x5C2
#define CSR_SVITTU       0x5C3
#define CSR_VSVITTS      0x6C2
#define CSR_VSVITTU      0x6C3
#define STATEEN0_MT      (1 << 53)

// [mhs]envcfg.MT_MODE: bits 35:34; [mhs]envcfg.PMM: bits 33:32.
#define MT_MODE_SHIFT    34
#define MT_MODE_TAG4     2
#define PMM_SHIFT        32
#define PMM_PMLEN_7      2
#define ENVCFG_MT_PMM    ((MT_MODE_TAG4 << MT_MODE_SHIFT) | (PMM_PMLEN_7 << PMM_SHIFT))
#define ENVCFG_MT        (3 << MT_MODE_SHIFT)
#define HSTATUS_VUMT     (MT_MODE_TAG4 << 50)
#define HSTATUS_HUPMM    (PMM_PMLEN_7 << 48)
#define HSTATUS_MTAG_I   (1 << 10)
#define MSTATUS_MTAG_I   (1 << 40)
#define MSTATUS_MPP_S    (1 << 11)

#define PTE_MTAG         (1 << 58)
#define PTE_LEAF         (PTE_V | PTE_A | PTE_D)
#define DATA_S           (PTE_LEAF | PTE_R | PTE_W)
#define DATA_U           (DATA_S | PTE_U)
#define CODE_S           (PTE_LEAF | PTE_R | PTE_X)
#define CODE_U           (CODE_S | PTE_U)

#define CAUSE_SOFTWARE_CHECK 18
#define SWCHECK_TVAL_MEM_TAG 4
// An AMO or LR/SC over two pages, which is never split, fails the
// misaligned atomicity granule (MAG) check of its first page: with this
// config a store/AMO access fault for the AMO ("amo": "AccessFault"),
// while the LR raises its misaligned load access fault before its
// translation ("lrsc": {"Some": "AccessFault"}). test_zimt_vitt_amo.S
// runs this test with misaligned exceptions instead (zimt_vitt_amo.json).
#ifndef CAUSE_AMO_CROSS
#define CAUSE_AMO_CROSS  CAUSE_STORE_ACCESS
#define CAUSE_LR_CROSS   CAUSE_LOAD_ACCESS
#endif

// Test pages, from VA 0xC0000000 (index 3 of the root table).
#define TVA              0xC0000000
#define VA_A             (TVA + 0x0000)  // S tagged-data page
#define VA_B             (TVA + 0x1000)  // S data page without MTAG
#define VA_D             (TVA + 0x2000)  // U tagged-data page
#define VA_A2            (TVA + 0x3000)  // S tagged-data page
#define VA_C             (TVA + 0x4000)  // S RWX page with MTAG: not a tagged-data page
#define VA_TS            (TVA + 0x5000)  // S-mode tag table page
#define VA_TU            (TVA + 0x6000)  // U-mode tag table page
#define VA_UXC           (TVA + 0x7000)  // code_page, user and tagcheck-exempt
#define VA_XC            (TVA + 0x8000)  // code_page, tagcheck-exempt
#define VA_NC            (TVA + 0x9000)  // code_page, normal
#define VA_SX            (TVA + 0xA000)  // straddle_p0, exempt
#define VA_SN            (TVA + 0xB000)  // straddle_p1, normal
#define VA_SXX           (TVA + 0xC000)  // straddle_p0, exempt
#define VA_SXX1          (TVA + 0xD000)  // straddle_p1, exempt
#define VA_UC            (TVA + 0xE000)  // code_page, user
#define VA_UNM           (TVA + 0xF000)  // not mapped
#define VA_N             (TVA + 0x10000) // page_b: S data page without MTAG, before VA_T
#define VA_T             (TVA + 0x11000) // page_a2: S tagged-data page
// The tag byte of VA v (4-bit tags) is at VITT + (v >> 5), here
// VA_TS or VA_TU_ALIAS + ((v - TVA) >> 5). VA_TU_ALIAS is VA_TU in an
// alias of the test pages (l1_table[ALIAS_L1] -> l0_table), so that the
// VITT range of U-mode and VU-mode (svittu or vsvittu and the 2^33 bytes
// after it, Svatag) is above the test pages; that of S-mode and VS-mode
// (svitts or vsvitts + 0x07FFFFFE00000000 and the 2^33 bytes after it)
// is not canonical.
#define ALIAS_L1         0x31
#define ALIAS            (ALIAS_L1 << 21)
#define VA_TU_ALIAS      (VA_TU + ALIAS)
#define VITT_S           (VA_TS - (TVA >> 5))
#define VITT_U           (VA_TU_ALIAS - (TVA >> 5))
#define TAG_OFF(v)       (((v) - TVA) >> 5)
// Section 9: the tag of the last chunk of the address space
// (0x0FFFFFFFFFFFFFFF) in the last byte of tag_s (at VA_TS), so that of
// chunk 0 at this non-canonical address.
#define VITT_WRAP        0xF8000000C0006000
// Sections 11 and 12: root[4] points VA_IMP to a VS-stage level-1 table at
// the guest physical address IMP_L1, which the G stage does not map, at
// its entry 5; vsvitts = VITT_IMP puts the tag of VA_A at VA_IMP.
#define IMP_L1           0x40000000
#define VA_IMP           0x100A00000
#define IMP_HTVAL        ((IMP_L1 + 5 * 8) >> 2)
#define VITT_IMP         (VA_IMP - (TVA >> 5))
#define TINST_VS_PTE_READ 0x3000  // 64-bit read for VS-stage address translation

// Entry points of code_page.
#define CODE_LD          0x00  // ld t4, 0(t1)
#define CODE_CHECKTAG    0x08  // checktag t1, 0
#define CODE_HLV         0x10  // hlv.d t4, (t1)
#define CODE_JR          0x18  // jr t1
#define CODE_SD          0x20  // sd t4, 0(t1)
#define CODE_SETTAG      0x28  // settag t1, 0
#define CODE_SETTAG1     0x30  // settag t1, 1
#define CODE_SETTAG15    0x38  // settag t1, 15
#define CODE_CBO_ZERO    0x40  // cbo.zero (t1)
#define CODE_CMO_PREF    0x48  // cbo.clean/flush/inval + prefetch.i/r/w (t1)
#define CODE_CBO_CLEAN   0x64  // cbo.clean (t1)
#define CODE_CBO_INVAL   0x6C  // cbo.inval (t1)
#define CODE_GENTAG      0x74  // gentag t4
#define CODE_ADDTAG      0x7C  // addtag t4, t1, 1
#define CODE_LDSP        0x84  // ld t4, 0(sp) with sp = t1
#define CODE_VLEFF       0x98  // vle64ff.v v8, (t1)
#define CODE_VLSEG2FF    0xA0  // vlseg2e64ff.v v8, (t1)

// Section 16: the VITT range of a privilege with Sv39 and 4-bit tags is
// 2^38 >> 5 = 2^33 bytes, from svittu (vsvittu) for U-mode (VU-mode),
// and from svitts (vsvitts) + ((2^64 - 2^38) >> 5) for S-mode (VS-mode);
// with 8-bit tags 2^34 bytes, from svittu.
#define VITT_S_OFF       0x07FFFFFE00000000
// Section 16: with svittu = TVA, the tag of this chunk is at VA_TU_ALIAS
// (TVA + (0xC40C0000 >> 5))
#define VITT_TAGGED_CHUNK 0xC40C0000
// Section 16: rd of the faulting loads and AMOs keeps this canary.
#define RD_CANARY        0xA5A5A5A5A5A5A5A5
#define CSR_MVITT        0x7C4
#define VITT_SIZE        0x200000000
#define VITT_SIZE7       0x400000000
// Section 17: root[ROOT_UP] maps the test pages again in the upper half
// (UPPER + TVA), and svittu (vsvittu) = VITT_U_UP puts the tag of VA v
// of the test pages in the upper alias of tag_u, that of VA_D + 0x40 at
// TAG_UP_TVAL. senvcfg.UKTE and hstatus.HUKTE are the Svukte enables.
#define UPPER            0xFFFFFFC000000000
#define ROOT_UP          259
#define VITT_U_UP        (VITT_U + UPPER)
#define TAG_UP_TVAL      (VA_TU_ALIAS + UPPER + TAG_OFF(VA_D + 0x40))
#define ENVCFG_UKTE      (1 << 8)
#define HSTATUS_HUKTE    (1 << 24)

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
.macro prefetch_i off, rs1
  .4byte ((((\off) & 0xFE0) << 20) | (0 << 20) | (\rs1 << 15) | (6 << 12) | 0x13)
.endm
.macro prefetch_r off, rs1
  .4byte ((((\off) & 0xFE0) << 20) | (1 << 20) | (\rs1 << 15) | (6 << 12) | 0x13)
.endm
.macro prefetch_w off, rs1
  .4byte ((((\off) & 0xFE0) << 20) | (3 << 20) | (\rs1 << 15) | (6 << 12) | 0x13)
.endm

// reg = va with pointer tag `tag`
.macro ptr reg, va, tag
    li \reg, \va
    li t5, \tag
    slli t5, t5, 60
    or \reg, \reg, t5
.endm

// Map test page index `idx` to physical address `t0` with PTE flags.
.macro map_page idx, flags
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    li t2, \flags
    or t0, t0, t2
    la t2, l0_table
    sd t0, (\idx * 8)(t2)
.endm

// Set the 4-bit memory tag of the chunk of `va` in the tag page `page`.
.macro set_tag page, va, tag
    la t0, \page
    li t2, TAG_OFF(\va)
    add t0, t0, t2
    lbu t2, 0(t0)
    .if ((\va >> 4) & 1)
    andi t2, t2, 0x0F
    ori t2, t2, (\tag << 4)
    .else
    andi t2, t2, 0xF0
    ori t2, t2, \tag
    .endif
    sb t2, 0(t0)
.endm

// Each trap sets MPP = M, and its mret then MPP = U, so these select the
// effective privilege again before each access.
.macro mprv mpp
    li t5, MSTATUS_MPP | MSTATUS_MPV
    csrc mstatus, t5
    li t5, MSTATUS_MPRV | \mpp
    csrs mstatus, t5
.endm
.macro mprv_off
    li t5, MSTATUS_MPRV
    csrc mstatus, t5
.endm

// Run code at virtual address `entry` in the mode that `mpp`/`mpv` (MPP
// and MPV bits) select, with t1 as its argument, until its ecall.
.macro run entry, mpp
    la s10, 1f
    li t5, MSTATUS_MPP | MSTATUS_MPV | MSTATUS_MPRV
    csrc mstatus, t5
    li t5, \mpp
    csrs mstatus, t5
    li t5, \entry
    csrw mepc, t5
    mret
1:
.endm

.macro expect_none
    bnez s2, fail
.endm
.macro expect_trap cause, tval
    li t5, \cause
    bne s2, t5, fail
    li t5, \tval
    bne s3, t5, fail
.endm
// An access fault of the protection of tag storage (section 16): mtval2
// is 0.
.macro expect_access cause, tval
    expect_trap \cause, \tval
    bnez s8, fail
.endm
// Section 16j: with svittu = u (a range that ends at VA_UXC), a load in
// VA_TU raises the access fault and one in VA_UXC none; with svitts = s
// (a range from VA_TS), a load there raises it.
.macro vitt_levels u, s
    li t0, \u
    csrw CSR_SVITTU, t0
    ptr t1, (VA_TU + 0xFF8), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TU + 0xFF8)
    ptr t1, VA_UXC, 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, \s
    csrw CSR_SVITTS, t0
    ptr t1, VA_TS, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_TS
.endm
.macro expect_canary reg
    li t5, RD_CANARY
    bne \reg, t5, fail
.endm
// Section 17: the 4-bit memory tag of the chunk of `va` in tag_u is `tag`.
.macro expect_tag_u va, tag
    la t0, tag_u
    lbu t2, TAG_OFF(\va)(t0)
    .if ((\va >> 4) & 1)
    srli t2, t2, 4
    .endif
    andi t2, t2, 0xF
    li t5, \tag
    bne t2, t5, fail
.endm
.macro expect_swcheck gva
    expect_trap CAUSE_SOFTWARE_CHECK, SWCHECK_TVAL_MEM_TAG
    li t5, \gva
    bne s5, t5, fail
.endm
// A guest-page fault (cause) at tval in an implicit access of a VS-stage
// walk, taken to M-mode: mtinst = the pseudoinstruction, mtval2 =
// IMP_HTVAL, GVA = 1, and mstatus.MTAG_I = mtag_i (the deposit).
.macro expect_implicit cause, tval, mtag_i
    expect_trap \cause, \tval
    li t5, TINST_VS_PTE_READ
    bne s4, t5, fail
    li t5, IMP_HTVAL
    bne s8, t5, fail
    li t5, 1
    bne s5, t5, fail
    srli t5, s6, 40
    andi t5, t5, 1
    li t6, \mtag_i
    bne t5, t6, fail
.endm
// The same, taken to HS-mode: htinst, htval, hstatus.GVA = 1 and
// hstatus.MTAG_I = mtag_i.
.macro expect_implicit_hs cause, tval, mtag_i
    expect_trap \cause, \tval
    li t5, TINST_VS_PTE_READ
    bne s4, t5, fail
    li t5, IMP_HTVAL
    bne s8, t5, fail
    srli t5, s7, 6
    andi t5, t5, 1
    li t6, 1
    bne t5, t6, fail
    srli t5, s7, 10
    andi t5, t5, 1
    li t6, \mtag_i
    bne t5, t6, fail
.endm

.global main
main:
#if __riscv_xlen == 64
    .option push
    .option norvc
    mv s11, ra
    la t0, m_trap
    csrw mtvec, t0

    // ------------------------------------------------------------------
    // 1. Setup. If MT_MODE reads back 0, Zimt is not present (e.g.
    //    experimental extensions disabled): pass trivially.
    li t0, ENVCFG_MT_PMM
    csrs CSR_MENVCFG, t0
    csrr t1, CSR_MENVCFG
    srli t1, t1, MT_MODE_SHIFT
    andi t1, t1, 3
    li t2, MT_MODE_TAG4
    bne t1, t2, pass
    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0
    csrs CSR_HSTATEEN0, t0
    li t0, ENVCFG_MT_PMM
    csrs CSR_SENVCFG, t0
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    li t0, VITT_U
    csrw CSR_SVITTU, t0

    //    Page tables: root[2] maps the test image, root[3] -> l1_table,
    //    l1_table[0] and l1_table[ALIAS_L1] -> l0_table, which maps the
    //    test pages.
    la t1, root_table
    li t0, 0x80000000
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_LEAF | PTE_R | PTE_W | PTE_X
    sd t0, 16(t1)
    la t0, l1_table
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    sd t0, 24(t1)
    la t1, l1_table
    la t0, l0_table
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    sd t0, 0(t1)
    sd t0, (ALIAS_L1 * 8)(t1)
    la t0, page_a
    map_page 0, DATA_S | PTE_MTAG
    la t0, page_b
    map_page 1, DATA_S
    la t0, page_d
    map_page 2, DATA_U | PTE_MTAG
    la t0, page_a2
    map_page 3, DATA_S | PTE_MTAG
    la t0, page_c
    map_page 4, DATA_S | PTE_X | PTE_MTAG
    la t0, tag_s
    map_page 5, DATA_S
    la t0, tag_u
    map_page 6, DATA_U
    la t0, code_page
    map_page 7, CODE_U | PTE_MTAG
    la t0, code_page
    map_page 8, CODE_S | PTE_MTAG
    la t0, code_page
    map_page 9, CODE_S
    la t0, straddle_p0
    map_page 10, CODE_S | PTE_MTAG
    la t0, straddle_p1
    map_page 11, CODE_S
    la t0, straddle_p0
    map_page 12, CODE_S | PTE_MTAG
    la t0, straddle_p1
    map_page 13, CODE_S | PTE_MTAG
    la t0, code_page
    map_page 14, CODE_U
    la t0, page_b
    map_page 16, DATA_S
    la t0, page_a2
    map_page 17, DATA_S | PTE_MTAG
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw satp, t0
    sfence.vma

    // ------------------------------------------------------------------
    // 2. Loads and stores at effective privilege S (MPRV, MPP = S):
    //    a. in a tagged-data page (MTAG = 1, X = 0): a matching pointer
    //       passes, a mismatching one raises a software-check exception
    //       (mtval = 4, GVA = 0),
    ptr t1, VA_A, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    ptr t1, VA_A, 5
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    //    b. a mismatching store leaves memory unchanged,
    li t4, -1
    li s2, 0
    mprv MSTATUS_MPP_S
    sd t4, 8(t1)
    mprv_off
    expect_swcheck 0
    la t0, page_a
    ld t4, 8(t0)
    bnez t4, fail
    //    c. a page without MTAG, and an RWX page with MTAG (not a
    //       tagged-data page), are not checked,
    ptr t1, VA_B, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    ptr t1, VA_C, 5
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    //    d. stack pointer based accesses are not checked,
    mv s9, sp
    ptr sp, VA_A, 5
    mprv MSTATUS_MPP_S
    ld t4, 0(sp)
    mprv_off
    mv sp, s9
    expect_none
    //    e. an access straddling a tagged-data page and a page without
    //       MTAG is checked in both: the last chunk of A matches, the
    //       first chunk of B does not, then does,
    set_tag tag_s, (VA_A + 0xFF0), 5
    ptr t1, (VA_A + 0xFFC), 5
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    set_tag tag_s, VA_B, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    //    f. a fault of a tag load reports the tag address, with mtinst =
    //       0; a page fault of the access itself comes first, and reports
    //       its address,
    li t0, VA_UNM - (TVA >> 5)
    csrw CSR_SVITTS, t0
    ptr t1, VA_A, 5
    li s4, -1
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    bnez s4, fail
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    ptr t1, VA_UNM, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    sd t4, 0(t1)
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, VA_UNM
    //    g. without memory tagging, MTAG is ignored.
    li t0, ENVCFG_MT
    csrc CSR_MENVCFG, t0
    ptr t1, VA_A, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, ENVCFG_MT_PMM
    csrs CSR_MENVCFG, t0

    // ------------------------------------------------------------------
    // 3. Supervisor accesses to user pages are not checked, and the MTAG
    //    bits of user pages are ignored for them (SUM = 1):
    li t0, MSTATUS_SUM
    csrs mstatus, t0
    //    a. a user tagged-data page: unchecked at effective privilege S,
    //       checked at U (with the U-mode tag table),
    ptr t1, VA_D, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    //    b. user tagged-data page D then supervisor tagged-data page A2:
    //       the chunk in A2 is checked, the one in D is not,
    ptr t1, (VA_D + 0xFFC), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    set_tag tag_s, VA_A2, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    //    c. supervisor page B without MTAG then user tagged-data page D:
    //       neither counts as a tagged-data page, so neither is checked.
    ptr t1, (VA_B + 0xFFC), 5
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, MSTATUS_SUM
    csrc mstatus, t0

    // ------------------------------------------------------------------
    // 4. mstatus.MTAG_I:
    //    a. it is writable, and not part of sstatus,
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    csrr t1, mstatus
    and t1, t1, t0
    beqz t1, fail
    csrr t1, sstatus
    and t1, t1, t0
    bnez t1, fail
    //    b. with MPRV = 1, MTAG_I = 1 makes loads and stores unchecked,
    ptr t1, VA_A, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    //    c. a trap that writes a nonzero mtinst (the transformed load of a
    //       load page fault) deposits the MTAG bit of the code page of the
    //       trapping instruction: 1 from a tagcheck-exempt code page, 0
    //       from another one,
    li t1, VA_UNM
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    beqz s4, fail
    li t0, MSTATUS_MTAG_I
    and t1, s6, t0
    beqz t1, fail
    li t1, VA_UNM
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    li t0, MSTATUS_MTAG_I
    and t1, s6, t0
    bnez t1, fail
    //    d. one that writes mtinst = 0 (ecall) leaves it unchanged.
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    ptr t1, VA_B, 0
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    csrr t1, mstatus
    li t0, MSTATUS_MTAG_I
    and t1, t1, t0
    beqz t1, fail
    csrc mstatus, t0

    // ------------------------------------------------------------------
    // 5. Tagcheck-exempt code pages (MTAG = 1, X = 1), in S-mode:
    //    a. a load from one is not checked, from another one it is,
    ptr t1, VA_A, 5
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S
    expect_none
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_swcheck 0
    //    b. checktag checks from one too,
    li s2, 0
    run (VA_XC + CODE_CHECKTAG), MSTATUS_MPP_S
    expect_swcheck 0
    //    c. an instruction straddling an exempt and a normal code page is
    //       fetched from a normal one, so it is checked; between two
    //       exempt code pages it is not.
    li s2, 0
    run (VA_SX + 0xFFE), MSTATUS_MPP_S
    expect_swcheck 0
    li s2, 0
    run (VA_SXX + 0xFFE), MSTATUS_MPP_S
    expect_none

    // ------------------------------------------------------------------
    // 6. MTAG is reserved in non-leaf PTEs and G-stage PTEs:
    //    a. a non-leaf PTE with MTAG gives a page fault,
    la t2, root_table
    ld t3, 24(t2)
    li t0, PTE_MTAG
    or t0, t0, t3
    sd t0, 24(t2)
    sfence.vma
    ptr t1, VA_A, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_A
    sd t3, 24(t2)
    sfence.vma
    //    b. a G-stage leaf with MTAG gives a guest-page fault (effective
    //       privilege VS with vsatp = Bare and hgatp = Sv39x4 mapping the
    //       test image; henvcfg.MT_MODE is 0 still).
    la t1, g_table
    li t0, 0x80000000
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_LEAF | PTE_R | PTE_W | PTE_X | PTE_U
    li t2, PTE_MTAG
    or t0, t0, t2
    sd t0, 16(t1)
    srli t1, t1, RISCV_PGSHIFT
    li t0, (HGATP64_MODE & ~(HGATP64_MODE << 1)) * HGATP_MODE_SV39X4
    or t0, t0, t1
    csrw hgatp, t0
    csrw vsatp, zero
    hfence.gvma
    la t1, page_b
    srli t3, t1, 2
    li s2, 0
    mprv MSTATUS_MPP_S | MSTATUS_MPV
    ld t4, 0(t1)
    mprv_off
    li t5, CAUSE_LOAD_GUEST_PAGE_FAULT
    bne s2, t5, fail
    bne s3, t1, fail
    bne s8, t3, fail
    csrw hgatp, zero
    hfence.gvma

    // ------------------------------------------------------------------
    // 7. HLV*/HSV*, with vsatp using the same tables (hgatp = Bare) and
    //    henvcfg, hstatus.VUMT_MODE and senvcfg for the MT_MODE. The tag
    //    table of the other guest mode has the pointer tag (5) of the
    //    accesses at their chunk, so that only the tag table of their
    //    guest mode gives the expected outcome:
    set_tag tag_u, VA_A, 5
    set_tag tag_s, VA_D, 5
    li t0, ENVCFG_MT_PMM
    csrs CSR_HENVCFG, t0
    li t0, HSTATUS_HUPMM
    csrs hstatus, t0
    li t0, VITT_S
    csrw CSR_VSVITTS, t0
    li t0, VITT_U
    csrw CSR_VSVITTU, t0
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw vsatp, t0
    hfence.vvma
    //    a. in M-mode with SPVP = 1 (henvcfg): a VS tagged-data page is
    //       checked, and a mismatch sets GVA; a page without MTAG is not,
    li t0, HSTATUS_SPVP
    csrs hstatus, t0
    ptr t1, VA_A, 0
    li s2, 0
    hlv.d t4, (t1)
    expect_none
    ptr t1, VA_A, 5
    li s8, -1
    hlv.d t4, (t1)
    expect_swcheck 1
    bnez s8, fail
    li t4, -1
    li s2, 0
    hsv.d t4, (t1)
    expect_swcheck 1
    la t0, page_a
    ld t4, 0(t0)
    bnez t4, fail
    ptr t1, VA_B, 5
    li s2, 0
    hlv.d t4, (t1)
    expect_none
    //    b. hstatus.MTAG_I is writable, and makes HLV*/HSV* unchecked,
    li t0, HSTATUS_MTAG_I
    csrs hstatus, t0
    csrr t1, hstatus
    and t1, t1, t0
    beqz t1, fail
    ptr t1, VA_A, 5
    hlv.d t4, (t1)
    hsv.d t4, (t1)
    expect_none
    li t0, HSTATUS_MTAG_I
    csrc hstatus, t0
    //    c. in M-mode with SPVP = 0: senvcfg, not hstatus.VUMT_MODE,
    li t0, HSTATUS_SPVP
    csrc hstatus, t0
    ptr t1, VA_D, 5
    hlv.d t4, (t1)
    expect_swcheck 1
    li t0, ENVCFG_MT
    csrc CSR_SENVCFG, t0
    li t0, HSTATUS_VUMT
    csrs hstatus, t0
    li s2, 0
    hlv.d t4, (t1)
    expect_none
    //    d. in HU-mode with SPVP = 0: hstatus.VUMT_MODE, not senvcfg,
    li t0, HSTATUS_HU
    csrs hstatus, t0
    run (VA_UC + CODE_HLV), 0
    expect_swcheck 1
    li t0, HSTATUS_VUMT
    csrc hstatus, t0
    li t0, ENVCFG_MT_PMM
    csrs CSR_SENVCFG, t0
    li s2, 0
    run (VA_UC + CODE_HLV), 0
    expect_none
    //    e. in HU-mode with SPVP = 1: henvcfg,
    li t0, HSTATUS_SPVP
    csrs hstatus, t0
    ptr t1, VA_A, 5
    run (VA_UC + CODE_HLV), 0
    expect_swcheck 1
    //    f. in HS-mode with SPVP = 0: senvcfg, not hstatus.VUMT_MODE,
    li t0, HSTATUS_SPVP
    csrc hstatus, t0
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_NC + CODE_HLV), MSTATUS_MPP_S
    expect_swcheck 1
    li t0, ENVCFG_MT
    csrc CSR_SENVCFG, t0
    li t0, HSTATUS_VUMT
    csrs hstatus, t0
    li s2, 0
    run (VA_NC + CODE_HLV), MSTATUS_MPP_S
    expect_none
    li t0, ENVCFG_MT_PMM
    csrs CSR_SENVCFG, t0
    //    g. not from a tagcheck-exempt code page,
    li t0, HSTATUS_SPVP
    csrs hstatus, t0
    ptr t1, VA_A, 5
    run (VA_XC + CODE_HLV), MSTATUS_MPP_S
    expect_none
    set_tag tag_u, VA_A, 0
    set_tag tag_s, VA_D, 0
    //    h. HLVX* is never checked: with vsatp = Bare every page is a
    //       tagged-data page, so HLV* is checked; vsvitts puts the tag byte
    //       of the first chunk of code_page (tag 5) in tag_s.
    csrw vsatp, zero
    hfence.vvma
    la t0, tag_s
    li t1, 4096
    add t0, t0, t1
    la t2, code_page
    srli t2, t2, 5
    sub t0, t0, t2
    csrw CSR_VSVITTS, t0
    csrr t0, CSR_VSVITTS
    add t0, t0, t2
    li t1, 5
    sb t1, 0(t0)
    la t1, code_page
    li s2, 0
    hlv.wu t4, (t1)
    expect_swcheck 1
    li s2, 0
    hlvx.wu t4, (t1)
    expect_none
    li t1, 0
    sb t1, 0(t0)
    li t0, VITT_S
    csrw CSR_VSVITTS, t0

    // ------------------------------------------------------------------
    // 8. A trap to HS-mode that writes a nonzero htinst (the transformed
    //    load of a load page fault in VS-mode) deposits the VS-stage MTAG
    //    bit of the code page of the trapping instruction in
    //    hstatus.MTAG_I: 1 from a tagcheck-exempt code page, 0 from
    //    another one.
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw vsatp, t0
    hfence.vvma
    la t0, hs_trap
    csrw stvec, t0
    li t0, (1 << CAUSE_LOAD_PAGE_FAULT)
    csrs medeleg, t0
    li t1, VA_UNM
    li s7, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    li t0, CAUSE_LOAD_PAGE_FAULT
    bne s2, t0, fail
    li t0, HSTATUS_MTAG_I
    and t1, s7, t0
    beqz t1, fail
    li t1, VA_UNM
    li s7, -1
    run (VA_NC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    li t0, HSTATUS_MTAG_I
    and t1, s7, t0
    bnez t1, fail
    li t0, (1 << CAUSE_LOAD_PAGE_FAULT)
    csrc medeleg, t0

    // ------------------------------------------------------------------
    // 9. An access over the last page of the address space (a
    //    tagged-data page) and page 0 is checked in the last chunk
    //    (0x0FFFFFFFFFFFFFFF), whose tag VITT_WRAP puts in the last byte
    //    of tag_s, and then in chunk 0, as chunk indexes wrap around like
    //    addresses: its tag address, VITT_WRAP, is not canonical, so a
    //    load page fault, also for a store. root[0] maps the gigapage of
    //    the test image at VA 0, root[511] -> l1_top, whose last entry
    //    maps its first megapage with MTAG at VA 0xFFFFFFFFFFE00000.
    li t0, MSTATUS_MTAG_I | MSTATUS_SUM
    csrc mstatus, t0
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw satp, t0
    la t1, root_table
    li t0, 0x80000000
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, DATA_S
    sd t0, 0(t1)
    la t0, l1_top
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    li t2, 511 * 8
    add t2, t1, t2
    sd t0, 0(t2)
    la t1, l1_top
    li t0, 0x80000000
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    li t2, DATA_S | PTE_MTAG
    or t0, t0, t2
    li t2, 511 * 8
    add t2, t1, t2
    sd t0, 0(t2)
    sfence.vma
    la t0, tag_s
    li t1, 0xFFF
    add t0, t0, t1
    li t1, 0x50
    sb t1, 0(t0)
    li t0, VITT_WRAP
    csrw CSR_SVITTS, t0
    ptr t1, 0x01FFFFFFFFFFFFFC, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VITT_WRAP
    li s2, 0
    mprv MSTATUS_MPP_S
    sd t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VITT_WRAP

    // ------------------------------------------------------------------
    // 10. A load from a tagcheck-exempt code page is not checked in
    //     U-mode, VS-mode (with vsatp) and VU-mode either, and from a code
    //     page without PTE.MTAG it is: of the user tagged-data page VA_D
    //     from U-mode and VU-mode (svittu, vsvittu: tag_u), of the
    //     tagged-data page VA_A from VS-mode (vsvitts: tag_s), with pointer
    //     tag 5.
    li t0, HSTATUS_MTAG_I
    csrc hstatus, t0
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_UXC + CODE_LD), 0
    expect_none
    run (VA_UC + CODE_LD), 0
    expect_swcheck 0
    ptr t1, VA_A, 5
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_none
    run (VA_NC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_swcheck 0
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_UXC + CODE_LD), MSTATUS_MPV
    expect_none
    run (VA_UC + CODE_LD), MSTATUS_MPV
    expect_swcheck 0

    // ------------------------------------------------------------------
    // 11. A fetch guest-page fault of an implicit access of the VS-stage
    //     walk writes the pseudoinstruction to htinst and the guest
    //     physical address of the PTE >> 2 to htval, and deposits in
    //     hstatus.MTAG_I the MTAG bit of the code page of the trapping
    //     instruction: 0, as its fetch failed, also right after a jump from
    //     a tagcheck-exempt code page. The G stage maps the test image to
    //     itself, and root[4] points VA_IMP to a VS-stage table at a guest
    //     physical address (IMP_L1) that it does not map.
    la t1, g_table
    li t0, 0x80000000
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_LEAF | PTE_R | PTE_W | PTE_X | PTE_U
    sd t0, 16(t1)
    srli t1, t1, RISCV_PGSHIFT
    li t0, (HGATP64_MODE & ~(HGATP64_MODE << 1)) * HGATP_MODE_SV39X4
    or t0, t0, t1
    csrw hgatp, t0
    la t1, root_table
    li t0, IMP_L1
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    sd t0, 32(t1)
    hfence.gvma
    hfence.vvma
    la t0, hs_trap
    csrw stvec, t0
    li t0, (1 << CAUSE_FETCH_GUEST_PAGE_FAULT)
    csrs medeleg, t0
    li t0, HSTATUS_MTAG_I
    csrs hstatus, t0
    li t1, VA_IMP
    li s2, 0
    li s7, -1
    run (VA_XC + CODE_JR), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit_hs CAUSE_FETCH_GUEST_PAGE_FAULT, VA_IMP, 0
    li t0, (1 << CAUSE_FETCH_GUEST_PAGE_FAULT)
    csrc medeleg, t0

    // ------------------------------------------------------------------
    // 12. The same for a load, a store, the tag accesses of checktag,
    //     settag and an implicit check (vsvitts = VITT_IMP puts the tag of
    //     VA_A at VA_IMP), and an HLV in HS-mode: the trap deposits the
    //     MTAG bit of the trapping instruction's code page in
    //     mstatus.MTAG_I (taken to M-mode) or in hstatus.MTAG_I (taken to
    //     HS-mode, 0 from V = 0): 1 from a tagcheck-exempt code page, 0
    //     from another one, so for the tag load of an implicit check.
    //   a. Taken to M-mode, from VS-mode,
    li t0, HSTATUS_SPVP
    csrs hstatus, t0
    li t0, HSTATUS_MTAG_I
    csrc hstatus, t0
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    li t1, VA_IMP
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 1
    li t1, VA_IMP
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 0
    li t1, VA_IMP
    li s2, 0
    run (VA_XC + CODE_SD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_STORE_GUEST_PAGE_FAULT, VA_IMP, 1
    li t0, VITT_IMP
    csrw CSR_VSVITTS, t0
    li t1, VA_A
    li s2, 0
    run (VA_NC + CODE_CHECKTAG), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 0
    li t1, VA_A
    li s2, 0
    run (VA_XC + CODE_CHECKTAG), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 1
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    li t1, VA_A
    li s2, 0
    run (VA_XC + CODE_SETTAG), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_STORE_GUEST_PAGE_FAULT, VA_IMP, 1
    ptr t1, VA_A, 5
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 0
    li t0, VITT_S
    csrw CSR_VSVITTS, t0
    //   b. taken to M-mode, from HS-mode (HLV, tagcheck-exempt code page),
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    li t1, VA_IMP
    li s2, 0
    run (VA_XC + CODE_HLV), MSTATUS_MPP_S
    expect_implicit CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 1
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    //   c. taken to HS-mode.
    li t0, (1 << CAUSE_LOAD_GUEST_PAGE_FAULT) | (1 << CAUSE_STORE_GUEST_PAGE_FAULT)
    csrs medeleg, t0
    li t1, VA_IMP
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit_hs CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 1
    li t1, VA_IMP
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_implicit_hs CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 0
    li t0, HSTATUS_MTAG_I
    csrs hstatus, t0
    li t1, VA_IMP
    li s2, 0
    run (VA_XC + CODE_HLV), MSTATUS_MPP_S
    expect_implicit_hs CAUSE_LOAD_GUEST_PAGE_FAULT, VA_IMP, 0
    li t0, (1 << CAUSE_LOAD_GUEST_PAGE_FAULT) | (1 << CAUSE_STORE_GUEST_PAGE_FAULT)
    csrc medeleg, t0
    la t1, root_table
    sd zero, 32(t1)
    csrw hgatp, zero
    hfence.gvma
    hfence.vvma

    // ------------------------------------------------------------------
    // 13. A load and a store over a page without MTAG and a tagged-data
    //     page, with the chunk in the first page mismatching, are checked
    //     there too (the straddle rule): a software-check exception, no
    //     byte stored; then matching.
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    set_tag tag_s, VA_T, 5
    ptr t1, (VA_N + 0xFFC), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    li t4, -1
    li s2, 0
    mprv MSTATUS_MPP_S
    sd t4, 0(t1)
    mprv_off
    expect_swcheck 0
    la t0, page_b
    li t2, 0xFFC
    add t0, t0, t2
    lwu t4, 0(t0)
    bnez t4, fail
    la t0, page_a2
    lwu t4, 0(t0)
    bnez t4, fail
    set_tag tag_s, (VA_N + 0xFF0), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    set_tag tag_s, (VA_N + 0xFF0), 0
    set_tag tag_s, VA_T, 0

    // ------------------------------------------------------------------
    // 14. AMOs, LR/SC, cbo.zero and vector loads and stores at effective
    //     privilege S: through a mismatching pointer, in a tagged-data
    //     page each raises a software-check exception and is not
    //     performed; in a page without MTAG none is checked.
    li t0, MSTATUS_VS
    csrs mstatus, t0
    vsetivli t0, 2, e64, m1, ta, ma
    la t0, page_a
    li t4, -1
    sd t4, 0(t0)
    ptr t1, VA_A, 5
    li t2, 7
    li s2, 0
    mprv MSTATUS_MPP_S
    amoadd.d t4, t2, (t1)
    mprv_off
    expect_swcheck 0
    li s2, 0
    mprv MSTATUS_MPP_S
    lr.d t4, (t1)
    mprv_off
    expect_swcheck 0
    li s2, 0
    mprv MSTATUS_MPP_S
    sc.d t4, t2, (t1)
    mprv_off
    expect_swcheck 0
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_swcheck 0
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64.v v2, (t1)
    mprv_off
    expect_swcheck 0
    vmv.v.i v2, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    vse64.v v2, (t1)
    mprv_off
    expect_swcheck 0
    la t0, page_a
    ld t4, 0(t0)
    li t5, -1
    bne t4, t5, fail
    sd zero, 0(t0)
    ptr t1, VA_B, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    amoadd.d t4, t2, (t1)
    lr.d t4, (t1)
    sc.d t4, t2, (t1)
    cbo_zero 6
    vle64.v v2, (t1)
    vse64.v v2, (t1)
    mprv_off
    expect_none

    //     cbo.zero under Sv39 (issue #132): checks all 4 chunks of the
    //     64-byte cache block regardless of which chunk rs1 addresses,
    //     respects MTAG_I, SUM supervisor->user exemption, tagcheck-exempt
    //     code pages, data store/AMO page-fault priority (reporting the
    //     pointer-masked rs1), and load page faults on mc_tag_va.
    la t0, page_a
    li t4, -1
    .irp i, 0, 8, 16, 24, 32, 40, 48, 56
    sd t4, \i(t0)
    .endr
    //     chunk 0 mismatches (tag 0) while chunks 1-3 match (tag 5) and
    //     rs1 points into chunk 2; then chunk 3 mismatches while chunks
    //     0-2 match and rs1 points into chunk 1; then all 4 match:
    set_tag tag_s, (VA_A + 0x10), 5
    set_tag tag_s, (VA_A + 0x20), 5
    set_tag tag_s, (VA_A + 0x30), 5
    ptr t1, (VA_A + 36), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_swcheck 0
    set_tag tag_s, VA_A, 5
    set_tag tag_s, (VA_A + 0x30), 0
    ptr t1, (VA_A + 20), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_swcheck 0
    la t0, page_a
    .irp i, 0, 8, 16, 24, 32, 40, 48, 56
    ld t4, \i(t0)
    li t5, -1
    bne t4, t5, fail
    .endr
    set_tag tag_s, (VA_A + 0x30), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_none
    la t0, page_a
    .irp i, 0, 8, 16, 24, 32, 40, 48, 56
    ld t4, \i(t0)
    bnez t4, fail
    .endr
    set_tag tag_s, VA_A, 0
    set_tag tag_s, (VA_A + 0x10), 0
    set_tag tag_s, (VA_A + 0x20), 0
    set_tag tag_s, (VA_A + 0x30), 0
    //     mstatus.MTAG_I = 1 with MPRV = 1 suppresses the tag check:
    la t0, page_a
    li t4, -1
    sd t4, 0(t0)
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    ptr t1, (VA_A + 20), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    csrc mstatus, t0
    expect_none
    la t0, page_a
    ld t4, 0(t0)
    bnez t4, fail
    //     supervisor cbo.zero to user tagged-data page VA_D (SUM = 1) is
    //     unchecked:
    la t0, page_d
    li t4, -1
    sd t4, 0(t0)
    li t0, MSTATUS_SUM
    csrs mstatus, t0
    ptr t1, (VA_D + 20), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    csrc mstatus, t0
    expect_none
    la t0, page_d
    ld t4, 0(t0)
    bnez t4, fail
    //     in S-mode (menvcfg.CBZE = 1), cbo.zero on VA_XC (exempt code
    //     page) is unchecked, while on VA_NC (normal code page) it checks:
    li t0, MENVCFG_CBZE
    csrs CSR_MENVCFG, t0
    la t0, page_a
    li t4, -1
    sd t4, 0(t0)
    ptr t1, (VA_A + 20), 5
    li s2, 0
    run (VA_XC + CODE_CBO_ZERO), MSTATUS_MPP_S
    expect_none
    la t0, page_a
    ld t4, 0(t0)
    bnez t4, fail
    li t4, -1
    sd t4, 0(t0)
    ptr t1, (VA_A + 20), 5
    li s2, 0
    run (VA_NC + CODE_CBO_ZERO), MSTATUS_MPP_S
    expect_swcheck 0
    la t0, page_a
    ld t4, 0(t0)
    li t5, -1
    bne t4, t5, fail
    li t0, MENVCFG_CBZE
    csrc CSR_MENVCFG, t0
    //     on a read-only tagged-data page, the store/AMO page fault
    //     (xtval = pointer-masked rs1) has priority over the tag check:
    la t0, page_a
    map_page 0, (PTE_LEAF | PTE_R | PTE_MTAG)
    sfence.vma
    ptr t1, (VA_A + 20), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_A + 20)
    la t0, page_a
    map_page 0, (DATA_S | PTE_MTAG)
    sfence.vma
    //     when the tag byte of VA_A is in unmapped VA_UNM, cbo.zero raises
    //     a load page fault at VA_UNM with mtinst = 0 and GVA = 0:
    li t0, (VA_UNM - (VA_A >> 5))
    csrw CSR_SVITTS, t0
    ptr t1, (VA_A + 36), 0
    li s2, 0
    li s4, -1
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    bnez s4, fail
    bnez s5, fail
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    la t0, page_a
    sd zero, 0(t0)

    //     Fault-only-first vector loads under Sv39 (issue #134): on a
    //     tagged-data page, element 0 tag mismatch or load-tag page fault
    //     traps with vl unmodified, while element i > 0 tag mismatch or
    //     load-tag page fault suppresses the trap and trims vl = i.
    la t0, page_a
    li t2, 0x1111111111111111
    sd t2, 0(t0)
    li t2, 0x2222222222222222
    sd t2, 8(t0)
    set_tag tag_s, VA_A, 5
    set_tag tag_s, (VA_A + 0x10), 0
    vsetivli t0, 4, e64, m1, tu, mu
    vmv.v.i v2, -1
    ptr t1, VA_A, 6
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64ff.v v2, (t1)
    mprv_off
    expect_swcheck 0
    csrr t4, vl
    li t5, 4
    bne t4, t5, fail
    csrr t4, vstart
    bnez t4, fail
    vmv.x.s t4, v2
    li t5, -1
    bne t4, t5, fail
    ptr t1, VA_A, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64ff.v v2, (t1)
    mprv_off
    expect_none
    csrr t4, vl
    li t5, 2
    bne t4, t5, fail
    vmv.x.s t4, v2
    li t5, 0x1111111111111111
    bne t4, t5, fail
    vsetivli t0, 4, e64, m1, tu, mu
    vslidedown.vi v4, v2, 2
    vmv.x.s t4, v4
    li t5, -1
    bne t4, t5, fail
    //     Element 0 load-tag page fault traps (vl unmodified); element 1
    //     load-tag page fault (0xC001FFF8 -> tag 0xC0021FFF mapped,
    //     0xC0020000 -> tag 0xC0022000 unmapped) trims vl to 1:
    vmv.v.i v2, -1
    li t0, (VA_UNM - (VA_A >> 5))
    csrw CSR_SVITTS, t0
    ptr t1, VA_A, 5
    li s2, 0
    li s4, -1
    mprv MSTATUS_MPP_S
    vle64ff.v v2, (t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    bnez s4, fail
    bnez s5, fail
    csrr t4, vl
    li t5, 4
    bne t4, t5, fail
    csrr t4, vstart
    bnez t4, fail
    vmv.x.s t4, v2
    li t5, -1
    bne t4, t5, fail
    la t0, page_a
    map_page 0x1F, (DATA_S | PTE_MTAG)
    la t0, page_a2
    map_page 0x20, (DATA_S | PTE_MTAG)
    la t0, tag_s
    map_page 0x21, DATA_S
    sfence.vma
    la t0, tag_s
    li t2, 0xFFF
    add t0, t0, t2
    li t2, 0x55
    sb t2, 0(t0)
    la t0, page_a
    li t2, 0xFF8
    add t0, t0, t2
    li t3, 0x3333333333333333
    sd t3, 0(t0)
    li t0, 0xBA021000
    csrw CSR_SVITTS, t0
    vsetivli t0, 2, e64, m1, tu, mu
    vmv.v.i v2, -1
    ptr t1, 0xC001FFF8, 5
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64.v v2, (t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, 0xC0022000
    csrr t4, vstart
    li t5, 1
    bne t4, t5, fail
    csrw vstart, zero
    vmv.v.i v2, -1
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64ff.v v2, (t1)
    mprv_off
    expect_none
    csrr t4, vl
    li t5, 1
    bne t4, t5, fail
    vmv.x.s t4, v2
    bne t4, t3, fail
    la t2, l0_table
    sd zero, (0x1F * 8)(t2)
    sd zero, (0x20 * 8)(t2)
    sd zero, (0x21 * 8)(t2)
    la t0, tag_s
    li t2, 0xFFF
    add t0, t0, t2
    sb zero, 0(t0)
    set_tag tag_s, VA_A, 0
    la t0, page_a
    sd zero, 0(t0)
    sd zero, 8(t0)
    li t2, 0xFF8
    add t0, t0, t2
    sd zero, 0(t0)
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    sfence.vma

    //     Zicbom (cbo.clean, cbo.flush, cbo.inval) and Zicbop
    //     (prefetch.i/r/w) under Sv39 (issue #136): never tag-checked and
    //     perform no load tag operation, while pointer masking still masks
    //     rs1. Offset +84 puts blocks +64, +128 (prefetch +64) and +0
    //     (prefetch -32) all inside the target 4 KiB tagged-data page.
    //     At effective privilege S on tagged-data page VA_A (mc_tag = 0)
    //     through a mismatching tagged pointer, and with svitts pointing
    //     the tag byte to unmapped VA_UNM (VA_XC exercises prefetch.i on
    //     an executable page with MTAG = 1):
    ptr t1, (VA_A + 84), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    cbo_flush 6
    cbo_inval 6
    prefetch_i 0, 6
    prefetch_r 64, 6
    prefetch_w -32, 6
    mprv_off
    expect_none
    ptr t1, (VA_XC + 84), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    prefetch_i 0, 6
    mprv_off
    expect_none
    li t0, (VA_UNM - (VA_A >> 5))
    csrw CSR_SVITTS, t0
    ptr t1, (VA_A + 84), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    cbo_flush 6
    cbo_inval 6
    prefetch_i 0, 6
    prefetch_r 64, 6
    prefetch_w -32, 6
    mprv_off
    expect_none
    //     Pointer masking still applies to rs1: on unmapped VA_UNM + 84
    //     with pointer tag 5, Zicbom reports the pointer-masked VA in
    //     xtval (Zicbop suppresses faults); PMLEN = 16 masks bits 63:48;
    //     PMM = 0 or mstatus.MXR = 1 leaves rs1 unmasked, faulting on the
    //     non-canonical address in rs1.
    ptr t1, (VA_UNM + 84), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_UNM + 84)
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_flush 6
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_UNM + 84)
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_inval 6
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_UNM + 84)
    li s2, 0
    mprv MSTATUS_MPP_S
    prefetch_i 0, 6
    prefetch_r 0, 6
    prefetch_w 0, 6
    mprv_off
    expect_none
    li t0, (3 << PMM_SHIFT)
    csrs CSR_MENVCFG, t0
    li t1, (VA_A + 84)
    li t2, 0xABCD
    slli t2, t2, 48
    or t1, t1, t2
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    mprv_off
    expect_none
    li t0, (3 << PMM_SHIFT)
    csrc CSR_MENVCFG, t0
    ptr t1, (VA_A + 84), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    mprv_off
    li t5, CAUSE_STORE_PAGE_FAULT
    bne s2, t5, fail
    bne s3, t1, fail
    li t0, (PMM_PMLEN_7 << PMM_SHIFT)
    csrs CSR_MENVCFG, t0
    li t0, MSTATUS_MXR
    csrs mstatus, t0
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    mprv_off
    csrc mstatus, t0
    li t5, CAUSE_STORE_PAGE_FAULT
    bne s2, t5, fail
    bne s3, t1, fail
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    //     A faulting Zicbom writing nonzero mtinst deposits the code-page
    //     MTAG bit in mstatus.MTAG_I (1 from VA_XC, 0 from VA_NC):
    li t0, MENVCFG_CBCFE
    csrs CSR_MENVCFG, t0
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    ptr t1, (VA_UNM + 84), 5
    li s2, 0
    run (VA_XC + CODE_CBO_CLEAN), MSTATUS_MPP_S
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_UNM + 84)
    beqz s4, fail
    li t0, MSTATUS_MTAG_I
    and t2, s6, t0
    beqz t2, fail
    ptr t1, (VA_UNM + 84), 5
    li s2, 0
    run (VA_NC + CODE_CBO_CLEAN), MSTATUS_MPP_S
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_UNM + 84)
    beqz s4, fail
    li t0, MSTATUS_MTAG_I
    and t2, s6, t0
    bnez t2, fail
    csrc mstatus, t0
    li t0, MENVCFG_CBCFE
    csrc CSR_MENVCFG, t0
    //     Direct execution in S, U, VS and VU-mode on non-exempt code
    //     pages (VA_NC, VA_UC) with mismatching tagged pointers to tagged-
    //     data pages (VA_A, VA_D) and unmapped tag tables, for CBIE = 0b11
    //     (inval), CBIE = 0b01 (flush), and CBIE = 0b00 (illegal/virtual
    //     instruction with no tag access):
    csrr a4, CSR_HENVCFG
    csrr a5, vsatp
    csrr a6, CSR_VSVITTS
    csrr a7, CSR_VSVITTU
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t2, SATP_MODE_SV39
    slli t2, t2, 60
    or t0, t0, t2
    csrw vsatp, t0
    hfence.vvma
    li t0, ENVCFG_MT_PMM | HENVCFG_CBCFE | HENVCFG_CBIE
    csrs CSR_HENVCFG, t0
    li t0, MENVCFG_CBCFE | MENVCFG_CBIE
    csrs CSR_MENVCFG, t0
    csrs CSR_SENVCFG, t0
    li t0, (VA_UNM - (TVA >> 5))
    csrw CSR_SVITTS, t0
    csrw CSR_SVITTU, t0
    csrw CSR_VSVITTS, t0
    csrw CSR_VSVITTU, t0
    ptr t1, (VA_A + 84), 5
    li s2, 0
    run (VA_NC + CODE_CMO_PREF), MSTATUS_MPP_S
    expect_none
    run (VA_NC + CODE_CMO_PREF), MSTATUS_MPP_S | MSTATUS_MPV
    expect_none
    ptr t1, (VA_D + 84), 5
    run (VA_UC + CODE_CMO_PREF), 0
    expect_none
    run (VA_UC + CODE_CMO_PREF), MSTATUS_MPV
    expect_none
    //     CBIE = 0b01 (cbo.inval executes flush):
    li t0, 0x20
    csrc CSR_MENVCFG, t0
    csrc CSR_SENVCFG, t0
    csrc CSR_HENVCFG, t0
    ptr t1, (VA_A + 84), 5
    run (VA_NC + CODE_CMO_PREF), MSTATUS_MPP_S
    expect_none
    run (VA_NC + CODE_CMO_PREF), MSTATUS_MPP_S | MSTATUS_MPV
    expect_none
    ptr t1, (VA_D + 84), 5
    run (VA_UC + CODE_CMO_PREF), 0
    expect_none
    run (VA_UC + CODE_CMO_PREF), MSTATUS_MPV
    expect_none
    //     CBIE = 0b00: virtual-instruction in VS-mode when henvcfg.CBIE = 0
    //     and menvcfg.CBIE != 0; illegal-instruction when menvcfg.CBIE = 0:
    li t0, HENVCFG_CBIE
    csrc CSR_HENVCFG, t0
    ptr t1, (VA_A + 84), 5
    li s2, 0
    run (VA_NC + CODE_CBO_INVAL), MSTATUS_MPP_S | MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    li t0, MENVCFG_CBIE
    csrc CSR_MENVCFG, t0
    li s2, 0
    run (VA_NC + CODE_CBO_INVAL), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    li t0, MENVCFG_CBCFE | MENVCFG_CBIE
    csrc CSR_MENVCFG, t0
    csrc CSR_SENVCFG, t0
    csrw CSR_HENVCFG, a4
    csrw vsatp, a5
    hfence.vvma
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    li t0, VITT_U
    csrw CSR_SVITTU, t0
    csrw CSR_VSVITTS, a6
    csrw CSR_VSVITTU, a7

    // ------------------------------------------------------------------
    // 15. LR/SC and AMOs are never split: an AMO over the page without
    //     MTAG and the tagged-data page translates its first page only
    //     and raises the exception of its misaligned atomicity granule
    //     check, as it is outside its 16-byte granule (CAUSE_AMO_CROSS).
    //     It is not checked, though the first chunk of the next page has
    //     a mismatching tag, and stores no byte.
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    set_tag tag_s, (VA_N + 0xFF0), 5
    set_tag tag_s, VA_T, 0
    la t0, page_b
    li t2, 0xFF8
    add t0, t0, t2
    sd zero, 0(t0)
    la t0, page_a2
    sd zero, 0(t0)
    ptr t1, (VA_N + 0xFFC), 5
    li t2, 7
    li s2, 0
    mprv MSTATUS_MPP_S
    amoadd.d t4, t2, (t1)
    mprv_off
    expect_trap CAUSE_AMO_CROSS, (VA_N + 0xFFC)
    la t0, page_b
    li t2, 0xFF8
    add t0, t0, t2
    ld t4, 0(t0)
    bnez t4, fail
    la t0, page_a2
    ld t4, 0(t0)
    bnez t4, fail
    set_tag tag_s, (VA_N + 0xFF0), 0

    // ------------------------------------------------------------------
    // 16. Protection of tag storage (Svatag): a regular access that
    //     overlaps the VITT range of its effective privilege raises the
    //     access fault of its kind with the address of the access (of its
    //     part in the range, for a load over two pages), after its page
    //     faults and its tag check; settag raises a store/AMO access fault
    //     with the address in rs1 if its chunks overlap the range of the
    //     current privilege. The range applies to the pointer-masked
    //     address, which xtval holds: the first accesses of the S and U
    //     ranges, cbo.zero, settag and HLV*/HSV* use pointer tag 5.
    //     Instruction fetches and HLVX*, which pointer masking does not
    //     apply to, are not regular accesses. All traps go to M-mode here.
    csrw medeleg, zero
    li t2, 7
    //  a. Effective privilege S, with the range from VA_TS (VA_C before it
    //     is not a tagged-data page): a load, a store, LR, SC (also with a
    //     reservation), an AMO and cbo.zero there, also through sp and
    //     with mstatus.MTAG_I; a load over VA_C and VA_TS faults at
    //     VA_TS, and one in VA_C does not.
    //     An AMO and an LR over VA_C and VA_TS translate VA_C only and
    //     access no byte (section 15): they raise the exception of their
    //     misaligned atomicity granule check (or the LR its misaligned
    //     exception), not the access fault of the range; with the range
    //     ending at VA_TS (VA_C its last page), the access fault of the
    //     range, at VA_C + 0xFFC.
    li t0, (VA_TS - VITT_S_OFF)
    csrw CSR_SVITTS, t0
    ptr t1, VA_TS, 5
    li t4, RD_CANARY
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    expect_canary t4
    //     The faulting stores, SC, AMO and cbo.zero leave memory (read at
    //     its physical address) unchanged.
    la a4, tag_s
    ld a5, 8(a4)
    not t4, a5
    li s2, 0
    mprv MSTATUS_MPP_S
    sd t4, 8(t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, (VA_TS + 8)
    ld t4, 8(a4)
    bne t4, a5, fail
    li t4, RD_CANARY
    li s2, 0
    mprv MSTATUS_MPP_S
    lr.d t4, (t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    expect_canary t4
    li s2, 0
    mprv MSTATUS_MPP_S
    sc.d t4, t2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, VA_TS
    //     ...also with a reservation, from an LR of the same physical
    //     address through the identity map of the test image, below the
    //     range: memory and rd keep their values
    la a4, tag_s
    ld a5, 0(a4)
    li s2, 0
    mprv MSTATUS_MPP_S
    lr.d t4, (a4)
    mprv_off
    expect_none
    bne t4, a5, fail
    li s2, 0
    mprv MSTATUS_MPP_S
    sc.d t4, t2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, VA_TS
    bne t4, a5, fail
    ld t4, 0(a4)
    bne t4, a5, fail
    li t4, RD_CANARY
    li s2, 0
    mprv MSTATUS_MPP_S
    amoadd.d t4, t2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, VA_TS
    expect_canary t4
    ld t4, 0(a4)
    bne t4, a5, fail
    ld a5, 0x48(a4)
    li t3, 0x5A5A5A5A5A5A5A5A
    sd t3, 0x48(a4)
    ptr t1, (VA_TS + 0x48), 5
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_zero 6
    mprv_off
    expect_access CAUSE_STORE_ACCESS, (VA_TS + 0x48)
    ld t4, 0x48(a4)
    bne t4, t3, fail
    sd a5, 0x48(a4)
    //     Zicbom and Zicbop are not regular loads or stores (issue #136),
    //     so they are not subject to VITT-range protection either:
    li s2, 0
    mprv MSTATUS_MPP_S
    cbo_clean 6
    cbo_flush 6
    cbo_inval 6
    prefetch_i 0, 6
    prefetch_r 32, 6
    prefetch_w -32, 6
    mprv_off
    expect_none
    mv s9, sp
    li sp, (VA_TS + 0x10)
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(sp)
    mprv_off
    mv sp, s9
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x10)
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x48)
    ptr t1, (VA_C + 0xFF8), 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    ptr t1, (VA_C + 0xFFC), 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    li s2, 0
    mprv MSTATUS_MPP_S
    amoadd.d t4, t2, (t1)
    mprv_off
    expect_trap CAUSE_AMO_CROSS, (VA_C + 0xFFC)
    li s2, 0
    mprv MSTATUS_MPP_S
    lr.d t4, (t1)
    mprv_off
    expect_trap CAUSE_LR_CROSS, (VA_C + 0xFFC)
    li t0, (VA_TS - VITT_SIZE - VITT_S_OFF)
    csrw CSR_SVITTS, t0
    //     This range wraps around the end of the address space: a load in
    //     VA_C raises the access fault, and one in VA_TS none.
    ptr t3, (VA_C + 0xFF8), 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t3)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_C + 0xFF8)
    ptr t3, (VA_TS + 0x10), 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t3)
    mprv_off
    expect_none
    li s2, 0
    mprv MSTATUS_MPP_S
    amoadd.d t4, t2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, (VA_C + 0xFFC)
    li s2, 0
    mprv MSTATUS_MPP_S
    lr.d t4, (t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_C + 0xFFC)
    li t0, (VA_TS - VITT_S_OFF)
    csrw CSR_SVITTS, t0
    //     32-bit LR, SC and AMO, a floating-point load and a compressed load
    //     through sp; a load of S-mode itself and one from a tagcheck-exempt
    //     code page; settag of 16 chunks, of which only the last one is in
    //     the range.
    ptr t1, (VA_TS + 0x20), 5
    li t4, RD_CANARY
    li s2, 0
    mprv MSTATUS_MPP_S
    lr.w t4, (t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x20)
    expect_canary t4
    li s2, 0
    mprv MSTATUS_MPP_S
    sc.w t4, t2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, (VA_TS + 0x20)
    li s2, 0
    mprv MSTATUS_MPP_S
    amoswap.w t4, t2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, (VA_TS + 0x20)
    expect_canary t4
    li t0, MSTATUS_FS
    csrs mstatus, t0
    li s2, 0
    mprv MSTATUS_MPP_S
    fld f0, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x20)
    mv s9, sp
    li sp, (VA_TS + 0x10)
    li s2, 0
    mprv MSTATUS_MPP_S
    .option push
    .option rvc
    c.ldsp t4, 8(sp)
    c.nop
    .option pop
    mprv_off
    mv sp, s9
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x18)
    expect_canary t4
    ptr t1, VA_TS, 5
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    //     A nonzero mtinst (a transformed instruction) deposits the MTAG bit
    //     of that code page in mstatus.MTAG_I.
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    ptr t1, (VA_TS - 0xF0), 5
    li s2, 0
    run (VA_NC + CODE_SETTAG15), MSTATUS_MPP_S
    expect_access CAUSE_STORE_ACCESS, (VA_TS - 0xF0)
    //  b. The tag check of a tagged-data page in the range comes first: the
    //     tag address of VA_T is not canonical (a load page fault on it),
    //     and with mstatus.MTAG_I the access fault. A page fault of the
    //     access comes first.
    ptr t1, VA_T, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, (VA_TS - VITT_S_OFF + (VA_T >> 5))
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    expect_access CAUSE_LOAD_ACCESS, VA_T
    ptr t1, VA_UNM, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    //  c. No VITT range without memory tagging, nor with Bare translation
    //     (implementation-defined): an unchecked load (MTAG_I) of the
    //     physical address that the range would hold with Sv39.
    li t0, ENVCFG_MT
    csrc CSR_MENVCFG, t0
    ptr t1, VA_TS, 0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, ENVCFG_MT_PMM
    csrs CSR_MENVCFG, t0
    la t1, tag_s
    li t0, VITT_S_OFF
    sub t0, t1, t0
    csrw CSR_SVITTS, t0
    csrr t3, satp
    csrw satp, zero
    sfence.vma
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    li s2, 0
    mprv MSTATUS_MPP_S
    ld t4, 0(t1)
    mprv_off
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    csrw satp, t3
    sfence.vma
    expect_none
    //  d. Effective privilege U, with the range from VA_UXC: a load there,
    //     and one over VA_TU and VA_UXC at VA_UXC, but not in VA_TU before
    //     it; an unmapped page in the range: a load page fault. With the
    //     range ending at VA_UXC (from VA_UXC - 2^33, which wraps around
    //     the end of the address space): in VA_TU, and over VA_TU and
    //     VA_UXC at VA_TU + 0xFFC, but not in VA_UXC. With 8-bit tags the
    //     range is 2^34 bytes.
    li t0, VA_UXC
    csrw CSR_SVITTU, t0
    ptr t1, VA_UXC, 5
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_UXC
    li s2, 0
    run (VA_UC + CODE_LD), 0
    expect_access CAUSE_LOAD_ACCESS, VA_UXC
    ptr t1, (VA_TU + 0xFFC), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_UXC
    ptr t1, (VA_TU + 0xFF8), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_none
    ptr t1, VA_UNM, 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    li t0, (VA_UXC - VITT_SIZE)
    csrw CSR_SVITTU, t0
    ptr t1, (VA_TU + 0xFF8), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TU + 0xFF8)
    ptr t1, (VA_TU + 0xFFC), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TU + 0xFFC)
    ptr t1, VA_UXC, 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, (VA_UXC - VITT_SIZE7)
    csrw CSR_SVITTU, t0
    ptr t1, (VA_TU + 0xFF8), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_none
    li t0, ENVCFG_MT
    csrs CSR_SENVCFG, t0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TU + 0xFF8)
    li t0, ENVCFG_MT
    csrc CSR_SENVCFG, t0
    li t0, ENVCFG_MT_PMM
    csrs CSR_SENVCFG, t0
    //     A tag check that passes in the range comes before the access
    //     fault: svittu = VA_TU - (TVA >> 5), without the alias, puts the
    //     range over the test pages and the tags of VA_D in tag_u (VA_TU).
    //     A load of the U tagged-data page VA_D with the matching pointer
    //     tag raises the load access fault, with a mismatching one the
    //     software-check exception.
    li t0, (VA_TU - (TVA >> 5))
    csrw CSR_SVITTU, t0
    set_tag tag_u, (VA_D + 0x30), 0
    ptr t1, (VA_D + 0x30), 0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_D + 0x30)
    ptr t1, (VA_D + 0x30), 5
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_swcheck 0
    //  e. settag in U-mode, with the range from VA_UXC: a chunk there, or
    //     chunks from VA_TU + 0xFF0 into VA_UXC, raise a store/AMO access
    //     fault with the pointer-masked address in rs1; one chunk at VA_TU
    //     + 0xFF0 does not (its tag store, at an unmapped address, raises a
    //     store page fault). With the range ending at VA_UXC, chunks from
    //     its last one, at VA_TU + 0xFF0, out of it into VA_UXC raise it
    //     too. The settag is fetched from VA_UC, in the first range.
    li t0, VA_UXC
    csrw CSR_SVITTU, t0
    ptr t1, (VA_UXC + 0x18), 5
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    expect_access CAUSE_STORE_ACCESS, (VA_UXC + 0x18)
    ptr t1, (VA_TU + 0xFF8), 5
    li s2, 0
    run (VA_UC + CODE_SETTAG1), 0
    expect_access CAUSE_STORE_ACCESS, (VA_TU + 0xFF8)
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_UXC + ((VA_TU + 0xFF8) >> 5))
    li t0, (VA_UXC - VITT_SIZE)
    csrw CSR_SVITTU, t0
    li s2, 0
    run (VA_UC + CODE_SETTAG1), 0
    expect_access CAUSE_STORE_ACCESS, (VA_TU + 0xFF8)
    //     With svittu = TVA, the tag of the chunk at VITT_TAGGED_CHUNK, in
    //     the range, is the first byte of VA_TU_ALIAS (tag_u), which is
    //     mapped: the access fault, and no tag store.
    li t0, TVA
    csrw CSR_SVITTU, t0
    la a4, tag_u
    lbu a5, 0(a4)
    ptr t1, VITT_TAGGED_CHUNK, 5
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    expect_access CAUSE_STORE_ACCESS, VITT_TAGGED_CHUNK
    lbu t4, 0(a4)
    bne t4, a5, fail
    //     With 8-bit tags, whose range is 2^34 bytes: from VA_UXC - 2^34, a
    //     chunk at VA_TU + 0xFF0 is in it.
    li t0, ENVCFG_MT
    csrs CSR_SENVCFG, t0
    li t0, (VA_UXC - VITT_SIZE7)
    csrw CSR_SVITTU, t0
    li t1, (VA_TU + 0xFF0) | (0x5A << 57)
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    expect_access CAUSE_STORE_ACCESS, (VA_TU + 0xFF0)
    li t0, ENVCFG_MT
    csrc CSR_SENVCFG, t0
    li t0, ENVCFG_MT_PMM
    csrs CSR_SENVCFG, t0
    li t0, VA_UXC
    csrw CSR_SVITTU, t0
    //  f. HLV*/HSV* (vsatp with the same tables, hgatp = Bare): with SPVP =
    //     0 (VU-mode) the range from vsvittu = VA_UXC, with SPVP = 1
    //     (VS-mode) from vsvitts + 0x07FFFFFE00000000 = VA_TS; GVA = 1.
    //     HLVX* is not a regular access. A load in VS-mode too.
    csrw hgatp, zero
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw vsatp, t0
    hfence.gvma
    hfence.vvma
    li t0, ENVCFG_MT_PMM
    csrs CSR_HENVCFG, t0
    li t0, VA_UXC
    csrw CSR_VSVITTU, t0
    li t0, (VA_TS - VITT_S_OFF)
    csrw CSR_VSVITTS, t0
    li t0, HSTATUS_SPVP | HSTATUS_HU | HSTATUS_MTAG_I
    csrc hstatus, t0
    ptr t1, VA_UXC, 5
    li s2, 0
    hlv.d t4, (t1)
    expect_access CAUSE_LOAD_ACCESS, VA_UXC
    li t5, 1
    bne s5, t5, fail
    ptr t1, VA_UXC, 0
    li s2, 0
    hlvx.wu t4, (t1)
    expect_none
    li t0, HSTATUS_SPVP
    csrs hstatus, t0
    ptr t1, VA_TS, 5
    li s2, 0
    hsv.d t4, (t1)
    expect_access CAUSE_STORE_ACCESS, VA_TS
    li t5, 1
    bne s5, t5, fail
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S | MSTATUS_MPV
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    li t5, 1
    bne s5, t5, fail
    //     settag in VS-mode and VU-mode, with GVA = 1, and a load in VU-mode.
    ptr t1, (VA_TS + 0x20), 5
    li s2, 0
    run (VA_NC + CODE_SETTAG), MSTATUS_MPP_S | MSTATUS_MPV
    expect_access CAUSE_STORE_ACCESS, (VA_TS + 0x20)
    li t5, 1
    bne s5, t5, fail
    ptr t1, (VA_UXC + 0x20), 5
    li s2, 0
    run (VA_UC + CODE_SETTAG), MSTATUS_MPV
    expect_access CAUSE_STORE_ACCESS, (VA_UXC + 0x20)
    li t5, 1
    bne s5, t5, fail
    li s2, 0
    run (VA_UC + CODE_LD), MSTATUS_MPV
    expect_access CAUSE_LOAD_ACCESS, (VA_UXC + 0x20)
    li t5, 1
    bne s5, t5, fail
    //  g. Vector accesses at effective privilege S, with the range from
    //     VA_TS, of two 64-bit elements from VA_C + 0xFF8: element 1 raises
    //     the access fault (vstart = 1), after a store has stored element
    //     0; a fault-only-first load trims vl to 1 instead.
    li t0, (VA_TS - VITT_S_OFF)
    csrw CSR_SVITTS, t0
    li t0, MSTATUS_VS
    csrs mstatus, t0
    vsetivli t0, 2, e64, m1, ta, ma
    li t4, -1
    vmv.v.x v2, t4
    la t3, page_c
    li t0, 0xFF8
    add t3, t3, t0
    sd zero, 0(t3)
    ptr t1, (VA_C + 0xFF8), 0
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64.v v3, (t1)
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, VA_TS
    csrr t0, vstart
    li t5, 1
    bne t0, t5, fail
    csrw vstart, zero
    li s2, 0
    mprv MSTATUS_MPP_S
    vse64.v v2, (t1)
    mprv_off
    expect_access CAUSE_STORE_ACCESS, VA_TS
    csrr t0, vstart
    li t5, 1
    bne t0, t5, fail
    csrw vstart, zero
    ld t4, 0(t3)
    li t5, -1
    bne t4, t5, fail
    sd zero, 0(t3)
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64ff.v v3, (t1)
    mprv_off
    expect_none
    csrr t0, vl
    li t5, 1
    bne t0, t5, fail
    //     With element 1 (in the range) masked off, no exception; strided
    //     (stride 0x18) and indexed (offsets 0 and 0x18) loads fault at
    //     their element 1, VA_TS + 0x10.
    vsetivli t0, 2, e64, m1, ta, ma
    vmv.v.i v0, 1
    li s2, 0
    mprv MSTATUS_MPP_S
    vle64.v v3, (t1), v0.t
    mprv_off
    expect_none
    li t2, 0x18
    li s2, 0
    mprv MSTATUS_MPP_S
    vlse64.v v3, (t1), t2
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x10)
    csrw vstart, zero
    vid.v v4
    vmul.vx v4, v4, t2
    li s2, 0
    mprv MSTATUS_MPP_S
    vluxei64.v v3, (t1), v4
    mprv_off
    expect_access CAUSE_LOAD_ACCESS, (VA_TS + 0x10)
    csrw vstart, zero
    //  h. settag in M-mode with mstatus.MPRV = 1 and MPP = S uses the VITT
    //     range of M-mode, none, and not that of S-mode: with the S range
    //     from TVA and mvitt putting the tag of VA_A at VA_UNM, settag of
    //     VA_A raises the store page fault of its tag store, which S-mode
    //     translates.
    li t0, (TVA - VITT_S_OFF)
    csrw CSR_SVITTS, t0
    li t0, (VA_UNM - (TVA >> 5))
    csrw CSR_MVITT, t0
    ptr t1, VA_A, 5
    li t0, (MT_MODE_TAG4 << MT_MODE_SHIFT)
    li s2, 0
    mprv MSTATUS_MPP_S
    csrs mseccfg, t0
    settag 6, 0
    csrc mseccfg, t0
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, VA_UNM
    csrw CSR_MVITT, zero
    //  i. With the G stage only (vsatp Bare), VS-mode has no VITT range:
    //     with vsvitts putting the range that VS-mode would have with Sv39
    //     at tag_s, a load of tag_s with MPRV and MPV = 1 (and
    //     mstatus.MTAG_I, unchecked) is performed; with two-stage
    //     translation (the VS stage with the same tables, which map the
    //     test image to itself) it raises the access fault, with GVA = 1.
    la t1, g_table
    li t0, 0x80000000
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_LEAF | PTE_R | PTE_W | PTE_X | PTE_U
    sd t0, 16(t1)
    srli t1, t1, RISCV_PGSHIFT
    li t0, (HGATP64_MODE & ~(HGATP64_MODE << 1)) * HGATP_MODE_SV39X4
    or t0, t0, t1
    csrw hgatp, t0
    csrw vsatp, zero
    hfence.gvma
    hfence.vvma
    la t1, tag_s
    li t0, VITT_S_OFF
    sub t0, t1, t0
    csrw CSR_VSVITTS, t0
    ld a5, 0(t1)
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    li s2, 0
    mprv MSTATUS_MPP_S | MSTATUS_MPV
    ld t4, 0(t1)
    mprv_off
    expect_none
    bne t4, a5, fail
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t3, SATP_MODE_SV39
    slli t3, t3, 60
    or t0, t0, t3
    csrw vsatp, t0
    hfence.vvma
    li t4, RD_CANARY
    li s2, 0
    mprv MSTATUS_MPP_S | MSTATUS_MPV
    ld t4, 0(t1)
    mprv_off
    li t5, CAUSE_LOAD_ACCESS
    bne s2, t5, fail
    bne s3, t1, fail
    bnez s8, fail
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    csrw vsatp, zero
    csrw hgatp, zero
    la t1, g_table
    sd zero, 16(t1)
    hfence.gvma
    hfence.vvma
    csrw CSR_VSVITTS, zero
    //  j. With Sv48 and Sv57 (root tables whose entry 0 points to the
    //     next level, down to the Sv39 root table, so the test pages keep
    //     their addresses) the VITT ranges are 2^42 and 2^51 bytes, and
    //     that of S-mode starts at svitts + ((2^64 - 2^47) >> 5) and
    //     svitts + ((2^64 - 2^56) >> 5): with svittu = VA_UXC - the size,
    //     a load in VA_TU raises the access fault and one in VA_UXC none
    //     (with the size of Sv39 neither would); with svitts putting the S
    //     range at VA_TS, a load there raises it.
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    la t1, root48
    sd t0, 0(t1)
    srli t0, t1, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    la t1, root57
    sd t0, 0(t1)
    csrr a6, satp
    la t0, root48
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV48
    slli t1, t1, 60
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    vitt_levels (VA_UXC - (1 << 42)), (VA_TS - 0x07FFFC0000000000)
    la t0, root57
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV57
    slli t1, t1, 60
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    vitt_levels (VA_UXC - (1 << 51)), (VA_TS - 0x07F8000000000000)
    csrw satp, a6
    sfence.vma
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    li t0, VITT_U
    csrw CSR_SVITTU, t0

    // ------------------------------------------------------------------
    // 17. Svatag depends on Svukte, and thus assumes an even split of the
    //     address space: U and VU-mode have the lower half, S, HS and
    //     VS-mode the upper half (the VITT ranges of section 16). The tag
    //     accesses of the U and VU-mode loads, stores, checktag and settag
    //     are explicit accesses, which Svukte qualifies: with senvcfg.UKTE
    //     (hstatus.HUKTE for HLV*/HSV* in HU-mode), one in the upper half
    //     raises the page fault of its kind (load for a tag load, store/AMO
    //     for settag) with the tag address, so the tag table of U-mode must
    //     be in the lower half; without it, it is performed. root[259] maps
    //     the test pages again in the upper half (UPPER + TVA), and
    //     svittu = VITT_U_UP puts the tags of VA_D in the upper alias of
    //     tag_u. All traps go to M-mode (section 16).
    la t1, root_table
    li t2, ROOT_UP * 8
    add t1, t1, t2
    la t0, l1_table
    srli t0, t0, RISCV_PGSHIFT
    slli t0, t0, PTE_PPN_SHIFT
    ori t0, t0, PTE_V
    sd t0, 0(t1)
    sfence.vma
    li t0, VITT_U_UP
    csrw CSR_SVITTU, t0
    set_tag tag_u, (VA_D + 0x40), 3
    la t0, page_d
    ld a5, 0x40(t0)
    //  a. U-mode: without UKTE, checktag, a load and settag (of tag 7) are
    //     performed; with it, they raise the load and the store/AMO page
    //     fault at the tag address, and settag stores no tag; with svittu in
    //     the lower half the load is performed.
    li t0, ENVCFG_UKTE
    csrc CSR_SENVCFG, t0
    ptr t1, (VA_D + 0x40), 3
    li s2, 0
    run (VA_UC + CODE_CHECKTAG), 0
    expect_none
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), 0
    expect_none
    bne t4, a5, fail
    ptr t1, (VA_D + 0x40), 7
    run (VA_UC + CODE_SETTAG), 0
    expect_none
    expect_tag_u (VA_D + 0x40), 7
    li t0, ENVCFG_UKTE
    csrs CSR_SENVCFG, t0
    run (VA_UC + CODE_CHECKTAG), 0
    expect_trap CAUSE_LOAD_PAGE_FAULT, TAG_UP_TVAL
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), 0
    expect_trap CAUSE_LOAD_PAGE_FAULT, TAG_UP_TVAL
    expect_canary t4
    ptr t1, (VA_D + 0x40), 3
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    expect_trap CAUSE_STORE_PAGE_FAULT, TAG_UP_TVAL
    expect_tag_u (VA_D + 0x40), 7
    li t0, VITT_U
    csrw CSR_SVITTU, t0
    ptr t1, (VA_D + 0x40), 7
    li s2, 0
    run (VA_UC + CODE_LD), 0
    expect_none
    bne t4, a5, fail
    //     A load of the upper alias of VA_D: with UKTE, the page fault of
    //     the access itself (before its tag check); without it, a page
    //     fault at its tag address, which is not canonical: the tag table
    //     of U-mode holds the tags of the lower half only.
    li t1, (VA_D + UPPER + 0x40)
    li s2, 0
    run (VA_UC + CODE_LD), 0
    expect_trap CAUSE_LOAD_PAGE_FAULT, (VA_D + UPPER + 0x40)
    li t0, ENVCFG_UKTE
    csrc CSR_SENVCFG, t0
    li s2, 0
    run (VA_UC + CODE_LD), 0
    expect_trap CAUSE_LOAD_PAGE_FAULT, (VA_TU_ALIAS + TAG_OFF(VA_D + 0x40) + VITT_S_OFF)
    //     Zicbom with pointer masking on the upper alias of VA_D: with
    //     UKTE, Svukte rejects the pointer-masked upper-half VA; without
    //     UKTE, it succeeds without computing the non-canonical tag VA:
    li t1, ((VA_D + UPPER + 84) & 0x0FFFFFFFFFFFFFFF) | (5 << 60)
    li s2, 0
    mprv 0
    cbo_clean 6
    mprv_off
    expect_none
    li t0, ENVCFG_UKTE
    csrs CSR_SENVCFG, t0
    li s2, 0
    mprv 0
    cbo_clean 6
    mprv_off
    expect_trap CAUSE_STORE_PAGE_FAULT, (VA_D + UPPER + 84)
    li s2, 0
    mprv 0
    prefetch_r 0, 6
    mprv_off
    expect_none
    //  b. Effective privilege U (MPRV): with UKTE, a load raises the load
    //     page fault at the tag address in the upper half; without it, it
    //     is performed.
    li t0, VITT_U_UP
    csrw CSR_SVITTU, t0
    li t0, ENVCFG_UKTE
    csrs CSR_SENVCFG, t0
    ptr t1, (VA_D + 0x40), 7
    li s2, 0
    li t4, RD_CANARY
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_trap CAUSE_LOAD_PAGE_FAULT, TAG_UP_TVAL
    expect_canary t4
    li t0, ENVCFG_UKTE
    csrc CSR_SENVCFG, t0
    li s2, 0
    mprv 0
    ld t4, 0(t1)
    mprv_off
    expect_none
    bne t4, a5, fail
    //  c. VU-mode (vsatp with the same tables, hgatp = Bare), with
    //     vsvittu = VITT_U_UP: with senvcfg.UKTE, a load and settag raise
    //     the page faults at the tag address, with GVA = 1; without it, the
    //     load is performed.
    csrw hgatp, zero
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw vsatp, t0
    hfence.gvma
    hfence.vvma
    li t0, VITT_U_UP
    csrw CSR_VSVITTU, t0
    li t0, ENVCFG_UKTE
    csrs CSR_SENVCFG, t0
    ptr t1, (VA_D + 0x40), 7
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), MSTATUS_MPV
    expect_trap CAUSE_LOAD_PAGE_FAULT, TAG_UP_TVAL
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    ptr t1, (VA_D + 0x40), 3
    li s2, 0
    run (VA_UC + CODE_SETTAG), MSTATUS_MPV
    expect_trap CAUSE_STORE_PAGE_FAULT, TAG_UP_TVAL
    li t5, 1
    bne s5, t5, fail
    expect_tag_u (VA_D + 0x40), 7
    li t0, ENVCFG_UKTE
    csrc CSR_SENVCFG, t0
    ptr t1, (VA_D + 0x40), 7
    li s2, 0
    run (VA_UC + CODE_LD), MSTATUS_MPV
    expect_none
    bne t4, a5, fail
    //  d. HLV* in HU-mode (hstatus.HU, SPVP = 0, VUMT_MODE and HUPMM) use
    //     hstatus.HUKTE, not senvcfg.UKTE: with HUKTE, hlv.d raises the load
    //     page fault at the tag address, with GVA = 1; with UKTE alone, it is
    //     performed.
    li t0, HSTATUS_SPVP | HSTATUS_MTAG_I
    csrc hstatus, t0
    li t0, HSTATUS_HU | HSTATUS_VUMT | HSTATUS_HUPMM | HSTATUS_HUKTE
    csrs hstatus, t0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_HLV), 0
    expect_trap CAUSE_LOAD_PAGE_FAULT, TAG_UP_TVAL
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    li t0, HSTATUS_HUKTE
    csrc hstatus, t0
    li t0, ENVCFG_UKTE
    csrs CSR_SENVCFG, t0
    li s2, 0
    run (VA_UC + CODE_HLV), 0
    expect_none
    bne t4, a5, fail
    //  e. HLV* in M-mode (and HS-mode), with SPVP = 0, use senvcfg.UKTE:
    //     with it, hlv.d raises the load page fault at the tag address, with
    //     GVA = 1; with HUKTE alone, it is performed.
    li s2, 0
    li t4, RD_CANARY
    hlv.d t4, (t1)
    expect_trap CAUSE_LOAD_PAGE_FAULT, TAG_UP_TVAL
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    li t0, ENVCFG_UKTE
    csrc CSR_SENVCFG, t0
    li t0, HSTATUS_HUKTE
    csrs hstatus, t0
    li s2, 0
    hlv.d t4, (t1)
    expect_none
    bne t4, a5, fail
    li t0, HSTATUS_HU | HSTATUS_VUMT | HSTATUS_HUPMM | HSTATUS_HUKTE
    csrc hstatus, t0
    csrw vsatp, zero
    hfence.vvma
    csrw CSR_VSVITTU, zero
    li t0, VITT_U
    csrw CSR_SVITTU, t0
    la t1, root_table
    li t2, ROOT_UP * 8
    add t1, t1, t2
    sd zero, 0(t1)
    sfence.vma
    set_tag tag_u, (VA_D + 0x40), 0

    // ------------------------------------------------------------------
    // 18. [mh]stateen0.MT gating of non-CSR instructions under Sv39 and
    //     two-stage paging (riscv-memory-tagging issue #141).
    li t0, MSTATUS_VS
    csrs mstatus, t0
    csrs CSR_VSSTATUS, t0
    csrw hgatp, zero
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw vsatp, t0
    hfence.gvma
    hfence.vvma
    li t0, ENVCFG_MT_PMM | MENVCFG_CBZE | MENVCFG_CBCFE | MENVCFG_CBIE
    csrs CSR_MENVCFG, t0
    csrs CSR_SENVCFG, t0
    li t0, ENVCFG_MT_PMM | HENVCFG_CBZE | HENVCFG_CBCFE | HENVCFG_CBIE
    csrs CSR_HENVCFG, t0

    // 18a. Guest A leaves unmapped vsvittu/vsvitts = VA_UNM - (TVA >> 5)
    //      and exclusion masks (~0x2 in senvmtagexclude0, ~0x4 in
    //      henvmtagexclude0). Guest B runs with mstateen0.MT = 1,
    //      hstateen0.MT = 0:
    //      - VU-mode gentag, checktag, settag, and checked ld/sd/cbo.zero on
    //        tagged-data VA_D raise CAUSE_VIRTUAL_INSTRUCTION (22), GVA = 0,
    //        mtinst = 0, mtval2 = 0, mtval != mc_tag_va, rd/mem untouched.
    //      - VU-mode addtag succeeds.
    //      - VS-mode gentag succeeds (reads HS-level henvmtagexclude*);
    //        VS-mode checktag, settag, and checked ld/sd on VA_A raise 22.
    li t0, ~0x2
    csrw CSR_SENVMTAGEXCLUDE0, t0
    li t0, ~0x4
    csrw CSR_HENVMTAGEXCLUDE0, t0
    li t0, (VA_UNM - (TVA >> 5))
    csrw CSR_VSVITTU, t0
    csrw CSR_VSVITTS, t0
    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0
    csrc CSR_HSTATEEN0, t0

    la t0, page_d
    li a4, 0xCAFEBABE12345678
    sd a4, 0(t0)
    ptr t1, VA_D, 0
    .irp code_off, CODE_GENTAG, CODE_CHECKTAG, CODE_SETTAG, CODE_LD, CODE_SD, CODE_CBO_ZERO
        li s2, 0
        li t4, RD_CANARY
        run (VA_UC + \code_off), MSTATUS_MPV
        li t5, CAUSE_VIRTUAL_INSTRUCTION
        bne s2, t5, fail
        bnez s4, fail          // mtinst == 0
        bnez s5, fail          // GVA == 0
        bnez s8, fail          // mtval2 == 0
        li t5, (VA_UNM + (VA_D >> 5) - (TVA >> 5))
        beq s3, t5, fail       // mtval never exposes mc_tag_va
        expect_canary t4
    .endr
    la t0, page_d
    ld t2, 0(t0)
    bne t2, a4, fail
    expect_tag_u VA_D, 0

    // VU-mode addtag succeeds:
    ptr t1, VA_D, 2
    li s2, 0
    run (VA_UC + CODE_ADDTAG), MSTATUS_MPV
    expect_none
    ptr t2, VA_D, 3
    bne t4, t2, fail

    // VS-mode gentag succeeds (tag 2 from henvmtagexclude0), while checktag,
    // settag, and checked ld on VA_A raise CAUSE_VIRTUAL_INSTRUCTION:
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_GENTAG), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_none
    li t5, (2 << 60)
    bne t4, t5, fail
    ptr t1, VA_A, 0
    .irp code_off, CODE_CHECKTAG, CODE_SETTAG, CODE_LD
        li s2, 0
        li t4, RD_CANARY
        run (VA_NC + \code_off), (MSTATUS_MPP_S | MSTATUS_MPV)
        li t5, CAUSE_VIRTUAL_INSTRUCTION
        bne s2, t5, fail
        bnez s5, fail
        expect_canary t4
    .endr

    // Delegated virtual-instruction trap to HS-mode (medeleg[22]):
    // scause = 22, hstatus.GVA = 0, htinst = 0, htval = 0, stval != mc_tag_va.
    la t0, hs_trap
    csrw stvec, t0
    li t0, (1 << CAUSE_VIRTUAL_INSTRUCTION)
    csrs medeleg, t0
    ptr t1, VA_D, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    bnez s4, fail
    bnez s8, fail
    srli t5, s7, 6
    andi t5, t5, 1
    bnez t5, fail              // hstatus.GVA == 0
    li t5, (VA_UNM + (VA_D >> 5) - (TVA >> 5))
    beq s3, t5, fail
    expect_canary t4
    li t0, (1 << CAUSE_VIRTUAL_INSTRUCTION)
    csrc medeleg, t0

    // Two-stage paging (vsatp = Sv39 and hgatp = Sv39x4, mapping 0x80000000
    // gigapage while tag GPA is unmapped): VU/VS checked ld raises 22 with
    // mtval2 = 0, GVA = 0, mtinst = 0 (never walking G-stage for mc_tag_va).
    la t0, g_table
    li t2, ((0x80000000 >> 12) << 10) | PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D
    sd t2, 16(t0)
    srli t0, t0, RISCV_PGSHIFT
    li t2, (8 << 60)
    or t0, t0, t2
    csrw hgatp, t0
    hfence.gvma
    ptr t1, VA_D, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    bnez s4, fail
    bnez s5, fail
    bnez s8, fail              // mtval2 == 0
    expect_canary t4
    csrw hgatp, zero
    hfence.gvma

    // 18b. Non-trapping unchecked accesses under Sv39 when [mh]stateen0.MT = 0:
    //      - untagged data page (VA_B in S/VS),
    //      - sp-based load on tagged-data page (VA_A / VA_D),
    //      - tagcheck-exempt code page (VA_XC / VA_UXC) accessing tagged-data
    //        page (whereas checktag/settag on VA_XC/VA_UXC still trap!),
    //      - supervisor access to user tagged-data page (SUM = 1, VA_D),
    //      - Zicbom/Zicbop (CODE_CMO_PREF).
    // Test both (mstateen0.MT = 1, hstateen0.MT = 0) at V=1 and
    // (mstateen0.MT = 0) at V=0 and V=1:
    la t0, page_a
    sd a4, 0(t0)
    la t0, page_b
    sd a4, 0(t0)

    // At V=1 with mstateen0.MT = 1, hstateen0.MT = 0:
    ptr t1, VA_B, 5            // untagged S/VS page, even with mismatching tag
    li s2, 0
    run (VA_NC + CODE_LD), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_none
    bne t4, a4, fail
    ptr t1, VA_D, 5            // sp-based in VU-mode on tagged-data page
    li s2, 0
    run (VA_UC + CODE_LDSP), MSTATUS_MPV
    expect_none
    bne t4, a4, fail
    // Exempt code page VA_UXC / VA_XC: ld succeeds, checktag & settag trap!
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_UXC + CODE_LD), MSTATUS_MPV
    expect_none
    bne t4, a4, fail
    li s2, 0
    run (VA_UXC + CODE_CHECKTAG), MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    li s2, 0
    run (VA_UXC + CODE_SETTAG), MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    // CMO/prefetch on tagged-data page:
    li s2, 0
    run (VA_UC + CODE_CMO_PREF), MSTATUS_MPV
    expect_none
    // VS-mode access to VU tagged-data page VA_D with vsstatus.SUM = 1:
    li t0, MSTATUS_SUM
    csrs CSR_VSSTATUS, t0
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_NC + CODE_LD), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_none
    bne t4, a4, fail
    li t0, MSTATUS_SUM
    csrc CSR_VSSTATUS, t0

    // With mstateen0.MT = 0 (blocks S, U, VS, VU, and HS/HU HLV):
    li t0, STATEEN0_MT
    csrc CSR_MSTATEEN0, t0
    li t0, (VA_UNM - (TVA >> 5))
    csrw CSR_SVITTS, t0
    csrw CSR_SVITTU, t0

    // S-mode checked ld on VA_A traps (2), untagged VA_B succeeds, exempt
    // VA_XC ld succeeds while VA_XC checktag traps (2), S->U (SUM=1) VA_D
    // succeeds:
    ptr t1, VA_A, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    expect_canary t4
    ptr t1, VA_B, 5
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    bne t4, a4, fail
    ptr t1, VA_A, 5
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S
    expect_none
    bne t4, a4, fail
    li s2, 0
    run (VA_XC + CODE_CHECKTAG), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    li t0, MSTATUS_SUM
    csrs mstatus, t0
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    bne t4, a4, fail
    li t0, MSTATUS_SUM
    csrc mstatus, t0

    // U-mode checked ld on VA_D traps (2), sp-based and VA_UXC ld succeed:
    ptr t1, VA_D, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), 0
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    expect_canary t4
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_UC + CODE_LDSP), 0
    expect_none
    bne t4, a4, fail
    li s2, 0
    run (VA_UXC + CODE_LD), 0
    expect_none
    bne t4, a4, fail

    // 18c. Priority, page straddle, fault-only-first vector load, and
    //      VITT-range side-channel prevention under Sv39:
    //      - Unmapped VA_UNM faults with CAUSE_LOAD_PAGE_FAULT (13) at
    //        VA_UNM before PTE.MTAG can classify the page as checked:
    ptr t1, VA_UNM, 0
    li s2, 0
    run (VA_UC + CODE_LD), 0
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0
    csrc CSR_HSTATEEN0, t0
    li s2, 0
    run (VA_UC + CODE_LD), MSTATUS_MPV
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM

    //      - Straddling 8-byte load across untagged VA_N (PTE.MTAG = 0) and
    //        tagged-data VA_T (PTE.MTAG = 1): checked per Rule 6, so it
    //        raises virtual-instruction (VS, hstateen0.MT = 0) and
    //        illegal-instruction (S, mstateen0.MT = 0) with rd untouched:
    ptr t1, (VA_N + 0xFFC), 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_LD), (MSTATUS_MPP_S | MSTATUS_MPV)
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    expect_canary t4
    li t0, STATEEN0_MT
    csrc CSR_MSTATEEN0, t0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    expect_canary t4

    //      - Fault-only-first vle64ff.v (vl = 2, RVV §31.7.7):
    //        * At VA_T (element 0 on tagged-data page): raises illegal (2) /
    //          virtual (22) instruction with vl = 2 unmodified and vstart = 0.
    //        * At VA_N + 0xFF8 (element 0 in untagged VA_N, element 1 in
    //          tagged-data VA_T): no trap; loads element 0 (a4) and trims
    //          vl = 1 (vstart = 0), while vlseg2e64ff.v at VA_N + 0xFF8
    //          (element 0 field 1 in VA_T, still i == 0!) traps with vl = 2.
    la t0, page_b
    li t2, 0xFF8
    add t0, t0, t2
    sd a4, 0(t0)
    // Element 0 on VA_T -> traps (S with mstateen0.MT = 0):
    vsetivli zero, 2, e64, m1, ta, ma
    vmv.v.i v8, 0
    ptr t1, VA_T, 0
    li s2, 0
    run (VA_NC + CODE_VLEFF), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    csrr t5, vstart
    bnez t5, fail
    csrr t5, vl
    li t6, 2
    bne t5, t6, fail
    // Element 1 on VA_T (VA_N + 0xFF8) -> trims vl = 1, loads element 0:
    ptr t1, (VA_N + 0xFF8), 0
    li s2, 0
    run (VA_NC + CODE_VLEFF), MSTATUS_MPP_S
    expect_none
    csrr t5, vstart
    bnez t5, fail
    csrr t5, vl
    li t6, 1
    bne t5, t6, fail
    vmv.x.s t5, v8
    bne t5, a4, fail
    // Segment field j = 1 of element i = 0 on VA_T -> traps with vl = 2:
    vsetivli zero, 2, e64, m1, ta, ma
    li s2, 0
    run (VA_NC + CODE_VLSEG2FF), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    csrr t5, vl
    li t6, 2
    bne t5, t6, fail

    // Same in VS-mode with mstateen0.MT = 1, hstateen0.MT = 0:
    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0
    csrc CSR_HSTATEEN0, t0
    vsetivli zero, 2, e64, m1, ta, ma
    vmv.v.i v8, 0
    ptr t1, VA_T, 0
    li s2, 0
    run (VA_NC + CODE_VLEFF), (MSTATUS_MPP_S | MSTATUS_MPV)
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    csrr t5, vstart
    bnez t5, fail
    csrr t5, vl
    li t6, 2
    bne t5, t6, fail
    ptr t1, (VA_N + 0xFF8), 0
    li s2, 0
    run (VA_NC + CODE_VLEFF), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_none
    csrr t5, vl
    li t6, 1
    bne t5, t6, fail
    vmv.x.s t5, v8
    bne t5, a4, fail
    vsetivli zero, 2, e64, m1, ta, ma
    li s2, 0
    run (VA_NC + CODE_VLSEG2FF), (MSTATUS_MPP_S | MSTATUS_MPV)
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail

    //      - VITT-range side-channel prevention: set svittu = TVA and
    //        vsvittu = TVA so the stale VITT range [TVA, TVA + 2^33) covers
    //        all test pages. When blocked by hstateen0.MT = 0 (VU) or
    //        mstateen0.MT = 0 (U):
    //        * unchecked accesses (VA_UXC -> VA_D, CODE_LDSP -> VA_D) do
    //          NOT raise VITT-range CAUSE_LOAD_ACCESS (no leak of *vitt*);
    //        * checked ld and settag raise virtual/illegal-instruction (not
    //          CAUSE_LOAD_ACCESS / CAUSE_STORE_ACCESS);
    //        * positive control: re-enabling [mh]stateen0.MT = 1 makes the
    //          same unchecked VA_UXC -> VA_D load raise CAUSE_LOAD_ACCESS.
    li t0, TVA
    csrw CSR_SVITTU, t0
    csrw CSR_VSVITTU, t0
    // VU-mode (mstateen0.MT = 1, hstateen0.MT = 0):
    ptr t1, VA_D, 0
    li s2, 0
    run (VA_UXC + CODE_LD), MSTATUS_MPV
    expect_none
    bne t4, a4, fail
    li s2, 0
    run (VA_UC + CODE_LDSP), MSTATUS_MPV
    expect_none
    bne t4, a4, fail
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    expect_canary t4
    li s2, 0
    run (VA_UC + CODE_SETTAG), MSTATUS_MPV
    li t5, CAUSE_VIRTUAL_INSTRUCTION
    bne s2, t5, fail
    // U-mode (mstateen0.MT = 0):
    li t0, STATEEN0_MT
    csrc CSR_MSTATEEN0, t0
    li s2, 0
    run (VA_UXC + CODE_LD), 0
    expect_none
    bne t4, a4, fail
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), 0
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    expect_canary t4
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    // Positive control ([mh]stateen0.MT = 1): VA_UXC -> VA_D raises access fault!
    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0
    csrs CSR_HSTATEEN0, t0
    li s2, 0
    run (VA_UXC + CODE_LD), 0
    expect_access CAUSE_LOAD_ACCESS, VA_D
    li s2, 0
    run (VA_UXC + CODE_LD), MSTATUS_MPV
    expect_access CAUSE_LOAD_ACCESS, VA_D
    li t5, 1
    bne s5, t5, fail

    csrw CSR_SENVMTAGEXCLUDE0, zero
    csrw CSR_HENVMTAGEXCLUDE0, zero
    li t0, MSTATUS_VS
    csrc CSR_VSSTATUS, t0
    csrc mstatus, t0

    // ------------------------------------------------------------------
    // 19. Sdtrig triggers on load tag and store tag operations under
    //     Sv39 and two-stage paging (riscv-memory-tagging issue #142).
    csrw tselect, zero
    li t0, VITT_S
    csrw CSR_SVITTS, t0
    csrw CSR_VSVITTS, t0
    li t0, VITT_U
    csrw CSR_SVITTU, t0
    csrw CSR_VSVITTU, t0
    csrw hgatp, zero
    la t0, root_table
    srli t0, t0, RISCV_PGSHIFT
    li t1, SATP_MODE_SV39
    slli t1, t1, 60
    or t0, t0, t1
    csrw vsatp, t0
    hfence.gvma
    hfence.vvma
    la t0, page_a
    li a4, 0xCAFEBABE12345678
    sd a4, 0(t0)
    la t0, page_d
    sd a4, 0(t0)

    // 19a. S-mode and U-mode checked ld/sd match load triggers at
    //      mc_tag_va (GVA = 0, mtinst = 0), whereas checktag, settag,
    //      store triggers, untagged pages (VA_B, VA_C), exempt code pages
    //      (VA_XC, VA_UXC), supervisor->user accesses (SUM = 1 on VA_D),
    //      and unmapped data pages (VA_UNM -> page fault 13) do not:
    li a3, (VA_TS + TAG_OFF(VA_A))
    csrw tdata2, a3
    li t0, ((6 << 60) | (1 << 4) | 1)     // mcontrol6: s = 1, load = 1
    csrw tdata1, t0
    ptr t1, VA_A, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_trap CAUSE_BREAKPOINT, (VA_TS + TAG_OFF(VA_A))
    bnez s4, fail
    bnez s5, fail
    expect_canary t4
    li s2, 0
    li t4, 0x1111
    run (VA_NC + CODE_SD), MSTATUS_MPP_S
    expect_trap CAUSE_BREAKPOINT, (VA_TS + TAG_OFF(VA_A))
    bnez s5, fail
    la t0, page_a
    ld t2, 0(t0)
    bne t2, a4, fail
    // checktag, settag, exempt code VA_XC, untagged VA_B/VA_C do not trap:
    li s2, 0
    run (VA_NC + CODE_CHECKTAG), MSTATUS_MPP_S
    expect_none
    li s2, 0
    run (VA_NC + CODE_SETTAG), MSTATUS_MPP_S
    expect_none
    li s2, 0
    run (VA_XC + CODE_LD), MSTATUS_MPP_S
    expect_none
    bne t4, a4, fail
    ptr t1, VA_B, 0
    li t0, (VA_TS + TAG_OFF(VA_B))
    csrw tdata2, t0
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    ptr t1, VA_C, 0
    li t0, (VA_TS + TAG_OFF(VA_C))
    csrw tdata2, t0
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    // Supervisor access to user tagged-data page VA_D (SUM = 1) is unchecked:
    li t0, MSTATUS_SUM
    csrs mstatus, t0
    li t0, (VA_TS + TAG_OFF(VA_D))
    csrw tdata2, t0
    ptr t1, VA_D, 5
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    li t0, MSTATUS_SUM
    csrc mstatus, t0
    // Unmapped VA_UNM raises data load page fault (13), not tag trigger:
    li t0, (VA_TS + TAG_OFF(VA_UNM))
    csrw tdata2, t0
    ptr t1, VA_UNM, 0
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_trap CAUSE_LOAD_PAGE_FAULT, VA_UNM
    // Store trigger on mc_tag_va matches neither ld/sd nor settag/checktag:
    csrw tdata1, zero
    csrw tdata2, a3
    li t0, ((6 << 60) | (1 << 4) | 2)     // mcontrol6: s = 1, store = 1
    csrw tdata1, t0
    ptr t1, VA_A, 0
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_none
    li s2, 0
    mv t4, a4
    run (VA_NC + CODE_SD), MSTATUS_MPP_S
    expect_none
    li s2, 0
    run (VA_NC + CODE_CHECKTAG), MSTATUS_MPP_S
    expect_none
    li s2, 0
    run (VA_NC + CODE_SETTAG), MSTATUS_MPP_S
    expect_none
    // Straddling 8-byte load across untagged VA_N and tagged-data VA_T
    // (Rule 6: checked on both pages): matches load trigger at mc_tag_va
    // of VA_T:
    csrw tdata1, zero
    li t0, (VA_TS + TAG_OFF(VA_T))
    csrw tdata2, t0
    li t0, ((6 << 60) | (1 << 4) | 1)
    csrw tdata1, t0
    ptr t1, (VA_N + 0xFFC), 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    expect_trap CAUSE_BREAKPOINT, (VA_TS + TAG_OFF(VA_T))
    expect_canary t4
    // [mh]stateen0.MT = 0 beats a load trigger on mc_tag_va:
    li t0, STATEEN0_MT
    csrc CSR_MSTATEEN0, t0
    li s2, 0
    run (VA_NC + CODE_LD), MSTATUS_MPP_S
    li t5, CAUSE_ILLEGAL_INSTRUCTION
    bne s2, t5, fail
    li t0, STATEEN0_MT
    csrs CSR_MSTATEEN0, t0

    // U-mode checked ld matches u = 1 load trigger at VA_TU_ALIAS + TAG_OFF(VA_D),
    // while VA_UXC, checktag and settag do not:
    csrw tdata1, zero
    li a3, (VA_TU_ALIAS + TAG_OFF(VA_D))
    csrw tdata2, a3
    li t0, ((6 << 60) | (1 << 3) | 1)     // mcontrol6: u = 1, load = 1
    csrw tdata1, t0
    ptr t1, VA_D, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), 0
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    bnez s5, fail
    expect_canary t4
    li s2, 0
    run (VA_UXC + CODE_LD), 0
    expect_none
    bne t4, a4, fail
    li s2, 0
    run (VA_UC + CODE_CHECKTAG), 0
    expect_none
    li s2, 0
    run (VA_UC + CODE_SETTAG), 0
    expect_none

    // 19b. Guest tag addresses set GVA = 1 on load-trigger breakpoints:
    //      VS-mode, VU-mode, M-mode MPRV = 1 with MPV = 1 (suppressed by
    //      mstatus.MTAG_I = 1), and HS/HU HLV* (suppressed by
    //      hstatus.MTAG_I = 1).
    csrw tdata1, zero
    li t0, (VA_TS + TAG_OFF(VA_A))
    csrw tdata2, t0
    li t0, ((6 << 60) | (1 << 24) | 1)    // mcontrol6: vs = 1, load = 1
    csrw tdata1, t0
    ptr t1, VA_A, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_LD), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_trap CAUSE_BREAKPOINT, (VA_TS + TAG_OFF(VA_A))
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    li s2, 0
    run (VA_NC + CODE_CHECKTAG), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_none
    li s2, 0
    run (VA_NC + CODE_SETTAG), (MSTATUS_MPP_S | MSTATUS_MPV)
    expect_none

    // VU-mode:
    csrw tdata1, zero
    csrw tdata2, a3
    li t0, ((6 << 60) | (1 << 23) | 1)    // mcontrol6: vu = 1, load = 1
    csrw tdata1, t0
    ptr t1, VA_D, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), MSTATUS_MPV
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    li t5, 1
    bne s5, t5, fail
    expect_canary t4

    // M-mode MPRV = 1, MPV = 1, MPP = U (cur_privilege = M -> m = 1 trigger):
    // fires with GVA = 1 when mstatus.MTAG_I = 0, and is unchecked (no
    // trigger) when mstatus.MTAG_I = 1:
    csrw tdata1, zero
    li t0, ((6 << 60) | (1 << 6) | 1)     // mcontrol6: m = 1, load = 1
    csrw tdata1, t0
    li s2, 0
    li t4, RD_CANARY
    li t0, MSTATUS_MTAG_I
    csrs mstatus, t0
    csrsi mstatus, MSTATUS_MIE
    mprv MSTATUS_MPV
    ld t4, 0(t1)
    mprv_off
    csrci mstatus, MSTATUS_MIE
    li t0, MSTATUS_MTAG_I
    csrc mstatus, t0
    expect_none
    bne t4, a4, fail
    li s2, 0
    li t4, RD_CANARY
    csrsi mstatus, MSTATUS_MIE
    mprv MSTATUS_MPV
    ld t4, 0(t1)
    mprv_off
    csrci mstatus, MSTATUS_MIE
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    li t5, 1
    bne s5, t5, fail
    expect_canary t4

    // HS-mode and HU-mode HLV* (SPVP = 0 -> VU effective privilege,
    // cur_privilege = S or U -> s = 1 or u = 1 trigger): fires with
    // GVA = 1 when hstatus.MTAG_I = 0, and is unchecked when MTAG_I = 1:
    li t0, HSTATUS_SPVP
    csrc hstatus, t0
    li t0, HSTATUS_HU | HSTATUS_VUMT | HSTATUS_HUPMM
    csrs hstatus, t0
    csrw tdata1, zero
    li t0, ((6 << 60) | (1 << 4) | (1 << 3) | 1) // s = 1, u = 1, load = 1
    csrw tdata1, t0
    li t0, HSTATUS_MTAG_I
    csrs hstatus, t0
    li s2, 0
    run (VA_NC + CODE_HLV), MSTATUS_MPP_S
    expect_none
    li s2, 0
    run (VA_UC + CODE_HLV), 0
    expect_none
    li t0, HSTATUS_MTAG_I
    csrc hstatus, t0
    li s2, 0
    li t4, RD_CANARY
    run (VA_NC + CODE_HLV), MSTATUS_MPP_S
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_HLV), 0
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    li t5, 1
    bne s5, t5, fail
    expect_canary t4
    // M-mode hsv.d (checked -> breakpoint at mc_tag_va with GVA = 1,
    // mtval2 = 0, memory unchanged) vs hlvx.wu (always unchecked -> no
    // tag load, no trigger on mc_tag_va):
    csrw tdata1, zero
    li t0, ((6 << 60) | (1 << 6) | 1)     // m = 1, load = 1
    csrw tdata1, t0
    ptr t1, VA_D, 0
    li t4, 0x2222
    li s2, 0
    csrsi mstatus, MSTATUS_MIE
    hsv.d t4, (t1)
    csrci mstatus, MSTATUS_MIE
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    li t5, 1
    bne s5, t5, fail
    bnez s8, fail
    la t0, page_d
    ld t2, 0(t0)
    bne t2, a4, fail
    // hlvx.wu is always unchecked even with vsatp = Bare (where every page
    // is a tagged-data page for checked accesses):
    csrr t3, vsatp
    csrw vsatp, zero
    hfence.vvma
    la t1, code_page
    srli t0, t1, 5
    li t2, VITT_U
    add t0, t2, t0
    csrw tdata2, t0
    li s2, 0
    csrsi mstatus, MSTATUS_MIE
    hlvx.wu t4, (t1)
    csrci mstatus, MSTATUS_MIE
    csrw vsatp, t3
    hfence.vvma
    expect_none
    // Breakpoint delegated to HS-mode (medeleg[3], stvec = hs_trap):
    // VU-mode checked ld sets scause = 3, stval = mc_tag_va,
    // hstatus.GVA = 1, htinst = 0, htval = 0:
    csrw tdata1, zero
    csrw tdata2, a3
    li t0, ((6 << 60) | (1 << 23) | 1)    // vu = 1, load = 1
    csrw tdata1, t0
    la t0, hs_trap
    csrw stvec, t0
    li t0, (1 << CAUSE_BREAKPOINT)
    csrs medeleg, t0
    ptr t1, VA_D, 0
    li s2, 0
    li t4, RD_CANARY
    run (VA_UC + CODE_LD), MSTATUS_MPV
    li t0, (1 << CAUSE_BREAKPOINT)
    csrc medeleg, t0
    expect_trap CAUSE_BREAKPOINT, (VA_TU_ALIAS + TAG_OFF(VA_D))
    bnez s4, fail              // htinst == 0
    bnez s8, fail              // htval == 0
    srli t5, s7, 6
    andi t5, t5, 1
    li t6, 1
    bne t5, t6, fail           // hstatus.GVA == 1
    expect_canary t4

    csrw tdata1, zero
    li t0, HSTATUS_HU | HSTATUS_VUMT | HSTATUS_HUPMM
    csrc hstatus, t0

pass:
    call cleanup
    mv ra, s11
    li a0, 0
    ret
fail:
    call cleanup
    mv ra, s11
    li a0, 1
    ret

cleanup:
    csrci mstatus, MSTATUS_MIE
    csrw tselect, zero
    csrw tdata1, zero
    li t0, MSTATUS_MPRV | MSTATUS_SUM | MSTATUS_MXR | MSTATUS_MTAG_I
    csrc mstatus, t0
    csrw satp, zero
    csrw vsatp, zero
    csrw hgatp, zero
    sfence.vma
    hfence.gvma
    hfence.vvma
    li t0, (3 << MT_MODE_SHIFT) | (3 << PMM_SHIFT) | MENVCFG_CBZE | MENVCFG_CBCFE | MENVCFG_CBIE
    csrc CSR_MENVCFG, t0
    csrc CSR_SENVCFG, t0
    csrc CSR_HENVCFG, t0
    li t0, HSTATUS_SPVP | HSTATUS_HU | HSTATUS_MTAG_I | (3 << 50) | (3 << 48)
    csrc hstatus, t0
    li t0, (1 << CAUSE_LOAD_PAGE_FAULT) | (1 << CAUSE_FETCH_GUEST_PAGE_FAULT) | (1 << CAUSE_LOAD_GUEST_PAGE_FAULT) | (1 << CAUSE_STORE_GUEST_PAGE_FAULT)
    csrc medeleg, t0
    csrw CSR_SVITTU, zero
    csrw CSR_VSVITTS, zero
    csrw CSR_VSVITTU, zero
    li t0, STATEEN0_MT
    csrc CSR_HSTATEEN0, t0
    csrc CSR_MSTATEEN0, t0
    ret

// M-mode trap handler. An ecall returns to the M-mode code at s10.
// Any other trap records mcause in s2, mtval in s3, mtinst in s4,
// mstatus.GVA in s5, mstatus in s6 and mtval2 in s8, and resumes at
// mepc + 4.
.p2align 6
m_trap:
    csrr t5, mcause
    li t6, CAUSE_USER_ECALL
    beq t5, t6, 1f
    li t6, CAUSE_SUPERVISOR_ECALL
    beq t5, t6, 1f
    li t6, CAUSE_VIRTUAL_SUPERVISOR_ECALL
    beq t5, t6, 1f
    csrr s2, mcause
    csrr s3, mtval
    csrr s4, CSR_MTINST
    csrr s6, mstatus
    srli s5, s6, 38
    andi s5, s5, 1
    csrr s8, CSR_MTVAL2
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret
1:  li t5, MSTATUS_MPP
    csrs mstatus, t5
    li t5, MSTATUS_MPV
    csrc mstatus, t5
    csrw mepc, s10
    mret

// HS-mode trap handler: records scause in s2, stval in s3, htinst in s4,
// hstatus in s7 and htval in s8, and returns to M-mode with an ecall.
.p2align 2
hs_trap:
    csrr s2, scause
    csrr s3, stval
    csrr s4, CSR_HTINST
    csrr s7, hstatus
    csrr s8, CSR_HTVAL
    ecall

// Code run in S, U, HS, HU and VS-mode, through the mappings VA_XC,
// VA_NC and VA_UC. Each case ends with an ecall.
.p2align 12
code_page:
    ld t4, 0(t1)           // CODE_LD
    ecall
    checktag 6, 0          // CODE_CHECKTAG: checktag t1, 0
    ecall
    hlv.d t4, (t1)         // CODE_HLV
    ecall
    jr t1                  // CODE_JR
    ecall
    sd t4, 0(t1)           // CODE_SD
    ecall
    settag 6, 0            // CODE_SETTAG: settag t1, 0
    ecall
    settag 6, 1            // CODE_SETTAG1: settag t1, 1
    ecall
    settag 6, 15           // CODE_SETTAG15: settag t1, 15
    ecall
    cbo_zero 6             // CODE_CBO_ZERO: cbo.zero (t1)
    ecall
    cbo_clean 6            // CODE_CMO_PREF: Zicbom + Zicbop on t1
    cbo_flush 6
    cbo_inval 6
    prefetch_i 0, 6
    prefetch_r 64, 6
    prefetch_w -32, 6
    ecall
    cbo_clean 6            // CODE_CBO_CLEAN: cbo.clean (t1)
    ecall
    cbo_inval 6            // CODE_CBO_INVAL: cbo.inval (t1)
    ecall
    gentag 29              // CODE_GENTAG: gentag t4
    ecall
    addtag 29, 6, 1        // CODE_ADDTAG: addtag t4, t1, 1
    ecall
    mv a3, sp              // CODE_LDSP: ld t4, 0(sp) with sp = t1
    mv sp, t1
    ld t4, 0(sp)
    mv sp, a3
    ecall
    vle64ff.v v8, (t1)     // CODE_VLEFF: vle64ff.v v8, (t1)
    ecall
    vlseg2e64ff.v v8, (t1) // CODE_VLSEG2FF: vlseg2e64ff.v v8, (t1)
    ecall
.p2align 12
// ld t4, 0(t1) straddling straddle_p0 and straddle_p1, then ecall.
straddle_p0:
    .skip 4094
    .2byte 0x3e83
straddle_p1:
    .2byte 0x0003
    .2byte 0x0073
    .2byte 0x0000
.p2align 12
    .option pop
#else
    // Zimt is RV64-only; pass trivially on RV32.
    li a0, 0
    ret
#endif

#if __riscv_xlen == 64
.section .data
.p2align 14
g_table:                   // Sv39x4 root table
    .fill 16384, 1, 0
.p2align 12
root_table:
    .fill 4096, 1, 0
l1_table:
    .fill 4096, 1, 0
l0_table:
    .fill 4096, 1, 0
l1_top:                    // Section 9: VA 0xFFFFFFFFC0000000
    .fill 4096, 1, 0
page_a:
    .fill 4096, 1, 0
page_b:
    .fill 4096, 1, 0
page_d:
    .fill 4096, 1, 0
page_a2:
    .fill 4096, 1, 0
page_c:
    .fill 4096, 1, 0
tag_s:
    .fill 4096, 1, 0
tag_u:
    .fill 4096, 1, 0
root48:                    // Section 16j: Sv48 and Sv57 root tables
    .fill 4096, 1, 0
root57:
    .fill 4096, 1, 0
#endif
