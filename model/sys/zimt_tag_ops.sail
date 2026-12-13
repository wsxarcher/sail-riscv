// =======================================================================================
// This Sail RISC-V architecture model, comprising all files and
// directories except where otherwise noted is subject the BSD
// two-clause license in the LICENSE file.
//
// SPDX-License-Identifier: BSD-2-Clause
// =======================================================================================

// Tag load/store operations for the Zimt memory tagging extension and
// the Svatag/Smvatag virtually-indexed tag table (v0.2, DRAFT).
//
// A memory chunk is 16 bytes; the tag of the chunk containing virtual
// address va lives at
//   mc_tag_va = VITT_BASE + (((va >> 4) * mc_tag_width) >> 3)
// i.e. two 4-bit tags packed per byte, or one 8-bit tag per byte.
// Checked regular loads and stores match Sdtrig load triggers at
// mc_tag_va on each distinct tag byte read (per riscv-memory-tagging
// issue #142) and read the byte via vmem_read_tag, while checktag and
// settag go through vmem_read_tag, vmem_read_tag_rmw and vmem_write_tag
// without trigger matching, so page faults and access faults on the tag
// table are reported against the tag virtual address as required. They
// are single bytes, so they never raise
// address-misaligned exceptions: "such operations must not raise
// misaligned exception" (the resolution of riscv-memory-tagging issue
// #60; the settag exceptions text that allows one without misaligned
// support predates it).
//
// Under first-stage paging, a regular access that spans the VITT range
// of its effective privilege, the mc_tag_va of its lowest to its highest
// virtual address, raises an access fault, and so does a settag whose
// chunks overlap that of the current privilege (Svatag, protection of
// tag storage; zimt_vitt_range).

// Software-check exception for a tag mismatch, xtval = 4. xtval does not
// hold a guest virtual address, so GVA is clear, except for HLV*/HSV*
// (`is_hlsv`): their tag mismatches set GVA as required by Zimt.
function make_mem_tag_exception(is_hlsv : bool) -> ExceptionContext =
  make_exception_context(E_Software_Check(), zero_extend(software_check_cause(SWC_MEM_TAG_FAULT)),
                         is_hlsv, None())

// Extract pointer_tag from the masked bits [xlen-1 .. xlen-w] of a pointer.
function extract_pointer_tag(ptr : xlenbits, w : zimt_tag_width) -> bits(7) = {
  let 'w = w;
  zero_extend(ptr[xlen - 1 .. xlen - w])
}

// Insert pointer_tag into bits [xlen-1 .. xlen-w] of a pointer.
function insert_pointer_tag(ptr : xlenbits, tag : bits(7), w : zimt_tag_width) -> xlenbits = {
  let 'w = w;
  [ptr with (xlen - 1) .. (xlen - w) = tag[w - 1 .. 0]]
}

// The mc_tag stored for / compared against pointer_tag `tag`:
// mc_tag_width is 4 for 4-bit pointer tags and 8 for 7-bit ones.
function mc_tag_of_pointer_tag(tag : bits(7), mode : MemTaggingMode) -> bits(8) =
  match mode {
    MT_MODE_Tag4 => zero_extend(tag[3 .. 0]),
    _            => zero_extend(tag),
  }

// Virtual address of the tag-table byte holding the mc_tag of the
// chunk with index `chunk` (= va >> 4), and whether it occupies the
// upper nibble of that byte (mc_tag_width = 4 only).
function zimt_tag_byte_addr(vitt : xlenbits, chunk : xlenbits, mode : MemTaggingMode) -> (xlenbits, bool) =
  match mode {
    MT_MODE_Tag4 => (vitt + (chunk >> 1), chunk[0] == bitone),
    _            => (vitt + chunk, false),
  }

// The index of the chunk `i` chunks after the chunk containing virtual
// address va. Chunk indexes are va >> 4, so like the addresses they wrap
// around from the last chunk of the address space to chunk 0.
function zimt_chunk(va : xlenbits, i : nat) -> xlenbits = (va + to_bits_truncate(xlen, 16 * i)) >> 4

// Perform a "load tag" operation for one memory chunk of checktag, with
// the translation context of `access_info`. Per riscv-memory-tagging
// issue #142, checktag never matches Sdtrig load or store triggers.
function zimt_load_mc_tag(vitt : xlenbits, chunk : xlenbits, mode : MemTaggingMode,
                          access_info : AccessInfo)
  -> result(bits(8), ExecutionResult) = {
  let (tag_va, upper_nibble) = zimt_tag_byte_addr(vitt, chunk, mode);
  match vmem_read_tag(Virtaddr(tag_va), access_info) {
    Err(e) => Err(e),
    Ok(byte) => Ok(match mode {
      MT_MODE_Tag4 => if upper_nibble then zero_extend(byte[7 .. 4]) else zero_extend(byte[3 .. 0]),
      _            => byte,
    }),
  }
}

// Perform a "store tag" operation for one memory chunk. For
// mc_tag_width = 4 this is a read-modify-write of the shared byte;
// the spec provides no atomicity guarantee for settag. The read is part
// of the store tag operation, so it is checked like the write (address
// translation, PMP and PMA as a Store(Tag) access) and raises store/AMO
// faults: "settag can raise store page fault or access fault depending
// on how tag storage is organized." Per riscv-memory-tagging issue #142,
// settag never matches Sdtrig load or store triggers.
function zimt_store_mc_tag(vitt : xlenbits, chunk : xlenbits, mc_tag : bits(8), mode : MemTaggingMode)
  -> result(unit, ExecutionResult) = {
  let (tag_va, upper_nibble) = zimt_tag_byte_addr(vitt, chunk, mode);
  let access_info = default_access_info(Store(Tag));
  match mode {
    MT_MODE_Tag4 => {
      let byte : bits(8) = match vmem_read_tag_rmw(Virtaddr(tag_va), access_info) {
        Err(e) => return Err(e),
        Ok(b)  => b,
      };
      let value : bits(8) = if upper_nibble then [byte with 7 .. 4 = mc_tag[3 .. 0]]
                            else [byte with 3 .. 0 = mc_tag[3 .. 0]];
      vmem_write_tag(Virtaddr(tag_va), value, access_info)
    },
    _ => vmem_write_tag(Virtaddr(tag_va), mc_tag, access_info),
  }
}

// A transformed instruction in mtinst/htinst may only describe an
// exception that arises from the explicit memory access of the trapping
// instruction, so a fault of a tag load writes zero there instead
// (unless it already carries a pseudoinstruction value).
function without_transformed_instruction(e : ExecutionResult) -> ExecutionResult =
  match e {
    Trap(priv, ctx, pc) => match ctx.excinst {
      None()  => Trap(priv, { ctx with excinst = Some(zeros()) }, pc),
      Some(_) => e,
    },
    _ => e,
  }

// Check the tags of the chunks that the bytes first .. last overlap
// against `expected`, in increasing address order; returns None() on
// success, or the resulting trap or pending trigger. Each distinct tag
// byte is read once (consecutive 4-bit chunks 2k and 2k + 1 share a byte)
// and matched as an individual 1-byte load at mc_tag_va (riscv-memory-
// tagging issue #142); re-matching `trigger_payload` after the tag
// address trigger makes [va, mc_tag_va] and [mc_tag_va, va] `before`
// trigger chains symmetric in priority over tag-load faults and tag
// mismatches.
function zimt_check_chunks(
  vitt : xlenbits,
  first : xlenbits,
  last : xlenbits,
  expected : bits(8),
  mode : MemTaggingMode,
  access_info : AccessInfo,
  trigger_payload : MemoryTriggerPayload,
) -> option(ExecutionResult) = {
  let is_gva = access_is_gva(access_info);
  // The number of chunks after the first one (the bytes may wrap around
  // the end of the address space).
  let nchunks = unsigned((last - [first with 3 .. 0 = zeros()]) >> 4);
  var prev_tag : option((xlenbits, bits(8))) = None();
  foreach (i from 0 to nchunks) {
    let (tag_va, upper_nibble) = zimt_tag_byte_addr(vitt, zimt_chunk(first, i), mode);
    let byte : bits(8) = match prev_tag {
      Some(prev_va, prev_byte) if prev_va == tag_va => prev_byte,
      _ => {
        match match_memory_trigger_before(cur_privilege, TriggerAddress(TriggerAddress_Load, tag_va, 1), is_gva) {
          Some(pti) => return Some(PendingTrigger(pti)),
          None()    => (),
        };
        match match_memory_trigger_before(cur_privilege, trigger_payload, is_gva) {
          Some(pti) => return Some(PendingTrigger(pti)),
          None()    => (),
        };
        let b : bits(8) = match vmem_read_tag(Virtaddr(tag_va), access_info) {
          Err(e) => return Some(without_transformed_instruction(e)),
          Ok(b)  => b,
        };
        match_memory_trigger_after(cur_privilege, TriggerLoadData(tag_va, b, 1), is_gva);
        prev_tag = Some(tag_va, b);
        b
      },
    };
    let mc_tag : bits(8) = match mode {
      MT_MODE_Tag4 => if upper_nibble then zero_extend(byte[7 .. 4]) else zero_extend(byte[3 .. 0]),
      _            => byte,
    };
    if mc_tag != expected then return Some(trap(make_mem_tag_exception(access_info.as_guest)));
  };
  None()
}

// Record whether the instruction being fetched comes from a
// tagcheck-exempt code page, given the result of the translation of one
// of its granules (the first one first).
function zimt_record_fetch(first_granule : bool, ext : ext_ptw) -> unit = {
  let exempt = ext.first_stage_leaf & ext.pte_mtag & ext.pte_x;
  zimt_code_exempt = exempt & (first_granule | zimt_code_exempt)
}

// An instruction whose fetch translation (of either granule) fails was
// not fetched from a tagcheck-exempt code page. Its fetch guest-page
// fault for an implicit access of the VS-stage walk writes a nonzero
// pseudoinstruction to xtinst, which deposits zimt_code_exempt in
// MTAG_I, so it must not keep the value of the previous instruction.
function zimt_fetch_fault() -> unit = zimt_code_exempt = false

// The MemTaggingMode of the memory tagging of a regular access
// ("xMT_MODE source"): that of its effective privilege, except for
// HLV*/HSV* executed in HU-mode with effective privilege VU ("Execution
// environment HU and effective privilege VU : hstatus.VUMT_MODE"; from
// HS-mode, and M-mode, VU uses senvcfg.MT_MODE and VS henvcfg.MT_MODE,
// as get_mt_mode does). MTAG_I does not change it.
function zimt_access_env_mt_mode(access_info : AccessInfo) -> MemTaggingMode = {
  let eff_priv = access_info.eff_privilege;
  if access_info.as_guest & eff_priv == VirtualUser & cur_privilege == User then {
    if not(currentlyEnabled(Ext_Zimt)) then return MT_MODE_Disabled;
    return mt_mode(hstatus[VUMT_MODE])
  };
  get_mt_mode(eff_priv)
}

// The MemTaggingMode of the implicit tag checks of a regular access:
// that of its memory tagging, unless MTAG_I makes it unchecked. "If
// MPRV=1 and mstatus.MTAG_I is set, then load and store instructions
// generate unchecked accesses", and "If hstatus.MTAG_I is set, then
// HLV*/HSV* instructions do not generate checked accesses" (MPRV does not
// affect HLV*/HSV*).
function zimt_access_mt_mode(access_info : AccessInfo) -> MemTaggingMode = {
  if access_info.as_guest then {
    if hstatus[MTAG_I] == 0b1 then return MT_MODE_Disabled
  } else if mstatus[MPRV] == 0b1 & mstatus[MTAG_I] == 0b1 then return MT_MODE_Disabled;
  zimt_access_env_mt_mode(access_info)
}

// A user page accessed with a supervisor effective privilege:
// "Supervisor accesses to user pages do not generate checked accesses
// and if memory tagging is enabled for user mode then MTAG bit in first
// stage page tables is ignored."
function zimt_supervisor_to_user(page : ext_ptw, eff_priv : Privilege) -> bool =
  (eff_priv == Supervisor | eff_priv == VirtualSupervisor) & page.pte_u

// A tagged-data page: "a page translated using page tables with MTAG
// bit set and execute permission bit clear in first stage page tables",
// unless its MTAG bit is ignored.
function zimt_tagged_data_page(page : ext_ptw, eff_priv : Privilege) -> bool =
  page.first_stage_leaf & page.pte_mtag & not(page.pte_x) & not(zimt_supervisor_to_user(page, eff_priv))

// Whether an access is a regular load or store of data (see the implicit
// tag checks below): scalar loads and stores (also HLV*/HSV*), LR/SC,
// AMOs, vector element accesses and cbo.zero. HLVX* use LoadExecute;
// Zicbom (cbo.clean, cbo.flush, cbo.inval) and Zicbop (prefetch.i/r/w)
// do not perform regular loads or stores (riscv-memory-tagging issue #136).
function zimt_regular_access(access : MemoryAccessType(mem_payload)) -> bool =
  match access {
    Load(Data)                   => true,
    Store(Data)                  => true,
    LoadReserved(_, _, Data)     => true,
    StoreConditional(_, _, Data) => true,
    Atomic(_, _, _, Data, Data)  => true,
    Load(Vector)                 => true,
    Store(Vector)                => true,
    CacheAccess(CB_zero())       => true,
    _                            => false,
  }

// ---------------------------------------------------------------------
// Stateen gating of instructions that implicitly read Zimt/Svatag CSRs
// (Privileged ISA §4.1; riscv-memory-tagging issue #141).
//
// When mstateen0.MT = 0 or hstateen0.MT = 0 blocks a mode's access to
// senvmtagexclude0/1, henvmtagexclude0/1, svitts, svittu, vsvitts or
// vsvittu, any non-CSR instruction executed in that mode that implicitly
// reads one of those blocked CSRs raises an illegal-instruction exception
// (mstateen0.MT = 0) or a virtual-instruction exception (V = 1 with
// hstateen0.MT = 0 and mstateen0.MT = 1 or Smstateen absent). M-mode
// execution (including MPRV = 1 and M-mode HLV*/HSV*) is never restricted.
//
// * gentag reads mmtagexclude1:0 in M-mode and menvmtagexclude1:0 in
//   S/HS-mode (both M-level, never gated); senvmtagexclude1:0 in U/HU-mode
//   and henvmtagexclude1:0 in VS-mode (gated below M-mode by mstateen0.MT);
//   and senvmtagexclude1:0 in VU-mode (gated by mstateen0.MT and
//   hstateen0.MT).
// * checktag, settag and checked regular loads/stores read svitts, svittu,
//   vsvitts or vsvittu for vitt_priv != Machine: gated below M-mode by
//   mstateen0.MT, and at V = 1 (VS/VU execution) by hstateen0.MT (HS/HU
//   execution of HLV*/HSV* runs at V = 0, so hstateen0.MT does not apply).

function zimt_check_gentag_stateen(priv : Privilege) -> option(ExecutionResult) =
  match priv {
    Machine           => None(),
    Supervisor        => None(),
    User              => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction()) else None(),
    VirtualSupervisor => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction()) else None(),
    VirtualUser       => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction())
                         else if not(is_mt_enabled_by_hstateen0()) then Some(Virtual_Instruction())
                         else None(),
  }

function zimt_check_vitt_stateen(exec_priv : Privilege, vitt_priv : Privilege) -> option(ExecutionResult) = {
  if vitt_priv == Machine then return None();
  match exec_priv {
    Machine           => None(),
    Supervisor        => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction()) else None(),
    User              => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction()) else None(),
    VirtualSupervisor => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction())
                         else if not(is_mt_enabled_by_hstateen0()) then Some(Virtual_Instruction())
                         else None(),
    VirtualUser       => if not(is_mt_enabled_by_mstateen0()) then Some(Illegal_Instruction())
                         else if not(is_mt_enabled_by_hstateen0()) then Some(Virtual_Instruction())
                         else None(),
  }
}

// ---------------------------------------------------------------------
// Protection of tag storage (Svatag).
//
// "Hart must raise access faults on regular loads and stores to virtual
// addresses spanning VITT range. Hart must also raise access fault on
// settag instruction if the memory chunk specified in rs1 overlaps with
// VITT range", where the VITT range of the current privilege is
//   mc_tag_va(LOWEST_VADDR_CURR_PRIV) .. mc_tag_va(HIGHEST_VADDR_CURR_PRIV).
// With Sv39, Sv48 or Sv57 (VADDR_BITS = 39, 48 or 57) the lowest and
// highest virtual addresses are 0 and 2^(VADDR_BITS - 1) - 1 for U and
// VU, and 2^(VADDR_BITS - 1) and 2^VADDR_BITS - 1 for S, HS and VS
// ("an even split in address space between user and supervisor"), which
// as XLEN-bit virtual addresses are -2^(VADDR_BITS - 1) and -1.
// mc_tag_va is computed as for the tag lookups (zimt_tag_byte_addr), on
// XLEN-bit addresses, so the range holds the tags of all the virtual
// addresses of the privilege; it may wrap around the end of the address
// space, and it is a whole number of pages. "In bare mode and M-mode,
// LOWEST_VADDR_CURR_PRIV and HIGHEST_VADDR_CURR_PRIV are implementation
// defined": this implementation has no VITT range there, nor without
// memory tagging (no mc_tag_width) or tag table base.
//
// The privilege of a regular access is its effective privilege, whose
// memory tagging gives mc_tag_width; mstatus.MTAG_I and hstatus.MTAG_I,
// which make accesses unchecked, do not change it, nor does a base
// register sp or a tagcheck-exempt code page. A regular access raises the
// access fault of its kind (load, or store/AMO) with the address of the
// access, or of its part in a page, that overlaps the range. It is an
// access fault of the data access, raised where its PMP and PMA access
// faults are, after its translation, so after its page faults and its
// implicit tag check. settag checks its chunks against the VITT range of
// the current privilege before it stores any tag, and raises a store/AMO
// access fault with the (pointer-masked) address in rs1.

// The VITT range of privilege priv with memory tagging mode: its first
// address and its size, 2^(VADDR_BITS - 1) >> 5 bytes with 4-bit tags
// and >> 4 with 8-bit tags.
function zimt_vitt_range(priv : Privilege, mode : MemTaggingMode) -> option((xlenbits, xlenbits)) = {
  if mode == MT_MODE_Disabled then return None();
  let base : xlenbits = match get_vitt_base(priv) {
    Some(b) => b,
    None()  => return None(),
  };
  let translation : SATPMode = match priv {
    Machine           => return None(),
    VirtualSupervisor => vsatp_mode(),
    VirtualUser       => vsatp_mode(),
    _                 => satp_mode(priv),
  };
  let half_bits : {38, 47, 56} = match translation {
    Sv39 => 38,
    Sv48 => 47,
    Sv57 => 56,
    _    => return None(),
  };
  let shift : {4, 5} = if mode == MT_MODE_Tag4 then 5 else 4;
  let lowest : xlenbits = if priv == User | priv == VirtualUser then zeros()
                          else to_bits_truncate(xlen, - (2 ^ half_bits));
  Some((base + (lowest >> shift), to_bits_truncate(xlen, 2 ^ (half_bits - shift))))
}

// Whether the width bytes from va (which may wrap around the end of the
// address space) overlap the VITT range (start, size).
function zimt_vitt_overlap((start, size) : (xlenbits, xlenbits), va : xlenbits, width : int) -> bool =
  unsigned(va - start) < unsigned(size) | unsigned(start - va) < width

// The val declaration is in vmem_utils.sail, whose translate_and_read_value
// and translate_and_write_value invoke this hook; the AMOs and cbo.zero,
// which do not use them, invoke it themselves. It runs once vaddr is
// translated, and only the bytes in the page of vaddr are: the parts of a
// split access are within one page, while LR/SC and AMOs, which are never
// split, translate their first page only, and one that crosses a page
// accesses no byte (its misaligned atomicity granule is at most a page),
// so the bytes in the next page are not protected (as they are not
// checked, see zimt_implicit_check).
function zimt_vitt_protected(vaddr, width, access, access_info) = {
  if not(currentlyEnabled(Ext_Zimt)) | not(zimt_regular_access(access)) then return false;
  // Checked accesses (and settag) already trap via zimt_check_vitt_stateen
  // before reaching here. For unchecked regular accesses when [mh]stateen0.MT
  // blocks the VITT CSR of eff_privilege for cur_privilege, do not consult
  // that blocked CSR to raise VITT-range access faults (doing so would leak
  // its value; see riscv-memory-tagging issue #141).
  if is_some(zimt_check_vitt_stateen(cur_privilege, access_info.eff_privilege)) then return false;
  let va = bits_of(vaddr);
  let to_page_end : int = 2 ^ pagesize_bits - unsigned(va[pagesize_bits - 1 .. 0]);
  match zimt_vitt_range(access_info.eff_privilege, zimt_access_env_mt_mode(access_info)) {
    Some(range) => zimt_vitt_overlap(range, va, if width <= to_page_end then width else to_page_end),
    None()      => false,
  }
}

// ---------------------------------------------------------------------
// Implicit tag checks on regular loads/stores.
//
// Regular loads and stores are those that an instruction other than
// settag and checktag generates ("Regular load and regular store memory
// operations are generated from an instruction (except settag and
// checktag) defined by ISA to perform memory accesses"), with the scope
// of the explicit memory accesses of pointer masking: scalar integer and
// floating-point loads and stores, LR/SC, AMOs, the element accesses of
// vector loads and stores, the store operations of cbo.zero (every chunk
// of its cache block, checked before the model's atomic write so no byte
// is zeroed on failure; riscv-memory-tagging issue #132), and HLV*/HSV*.
// A failing SC is checked like a store, as
// its memory permission checks are made ("For the purposes of memory
// protection, a failed SC.W may be treated like a store"). Not checked:
// HLVX* (they "always generate unchecked loads"), prefetches (hints that
// perform no memory access), cbo.clean, cbo.flush and cbo.inval (cache
// block operations, not regular loads or stores; riscv-memory-tagging
// issue #136), shadow stack accesses (to shadow stack pages, whose -W-
// permission is not that of a regular access) and the tag accesses
// themselves.
//
// When memory tagging is active for a regular access
// (zimt_access_mt_mode gives its MT_MODE), it is checked unless it is
// performed via the stack pointer (x2) as the base register or by an
// instruction from a tagcheck-exempt code page ("Instructions fetched
// from tagcheck-exempt code page always generate unchecked memory
// accesses"), as follows:
//
// * If its first-stage address translation (satp, or vsatp for VS/VU,
//   at its effective privilege) is Bare, every data page is a
//   tagged-data page ("If paging is disabled and memory tagging is
//   enabled for execution environment, then all data pages are
//   tagged-data page"), so all its chunks are checked. The G stage does
//   not count: a VS/VU access with vsatp = Bare is checked whatever
//   hgatp is, and the G stage translates its tag loads, which can then
//   raise load guest-page faults.
//
// * Otherwise its pages are translated first, since their PTEs tell
//   whether it is checked; a translation fault, or a misaligned
//   exception raised before translation, of the access comes first and
//   is raised by the access itself. It is checked if one of its pages is
//   a tagged-data page ("A load/store straddling between tagged-data
//   page and normal page is assumed as tagged-data page for both
//   pages"), in its chunks that are not in a user page accessed by a
//   supervisor.
//
// The tag loads have the translation context of the access (HLV*/HSV*:
// vsvitts or vsvittu as the tag table, two-stage translation and GVA).
// With first-stage paging, an LR/SC or AMO over two pages is not checked:
// the model never splits it, and it faults without accessing memory.
// A vector instruction checks each active element (or segment field)
// access in order: a data address trigger or a load address trigger on
// mc_tag_va fires before the tag comparison (taking a breakpoint with
// vstart = i even on fault-only-first loads), while a tag mismatch or
// tag-load fault traps with vstart = i, except on fault-only-first loads
// where element 0 traps (vl unmodified) and element i > 0 suppresses the
// trap and trims vl = i; inactive (masked-off, prestart, or tail)
// elements perform neither memory accesses nor tag checks
// (riscv-memory-tagging issues #134 and #142).
//
// The val declaration (with the type) is in vmem_utils.sail, where
// vmem_read_explicit/vmem_write_explicit invoke this hook; the AMOs and
// cbo.zero, which do not use them, invoke it themselves.
function zimt_implicit_check(base, raw_addr, vaddr, width, access, access_info, trigger_payload) = {
  if not(currentlyEnabled(Ext_Zimt)) then return None();
  // Only regular data loads/stores are checked.
  if not(zimt_regular_access(access)) then return None();
  // "Memory accesses performed using the stack pointer (x2) as the
  // base register do not generate checked accesses."
  if base == sp then return None();
  let mode = zimt_access_mt_mode(access_info);
  if mode == MT_MODE_Disabled then return None();
  if zimt_code_exempt then return None();
  let eff_priv = access_info.eff_privilege;
  let vitt : xlenbits = match get_vitt_base(eff_priv) {
    Some(b) => b,
    // No tag table available for this privilege: no checked accesses.
    None()  => return None(),
  };
  let first_stage_paging : bool = if privLevel_is_virtual(eff_priv)
    then vsatp_mode() != Bare
    else satp_mode(eff_priv) != Bare;
  // Without first-stage paging, every data page is a tagged-data page, so
  // this access is unconditionally checked and reads the VITT CSR before
  // any memory trigger or data access check (Privileged ISA Table 17).
  // With first-stage paging, whether the access is checked depends on
  // PTE.MTAG from translateAddr below, so triggers, pre-translation
  // alignment checks, and data translation faults precede the stateen check.
  if not(first_stage_paging) then {
    match zimt_check_vitt_stateen(cur_privilege, eff_priv) {
      Some(e) => return Some(e),
      None()  => (),
    };
  };
  // Load/store address breakpoints have higher priority than the
  // exceptions of the memory accesses of the instruction, so the
  // triggers of the data access are matched before its pages are
  // translated and the tags are loaded. Without first-stage paging, tag
  // loads and checks intentionally precede the misaligned check of the
  // data access (pending resolution of riscv-memory-tagging issue #126),
  // whereas with first-stage paging pre-translation misaligned faults and
  // data translation faults precede the tag check.
  match match_memory_trigger_before(cur_privilege, trigger_payload, access_is_gva(access_info)) {
    Some(pti) => return Some(PendingTrigger(pti)),
    None()    => (),
  };
  let w = enabled_pointer_tag_width(mode);
  let expected = mc_tag_of_pointer_tag(extract_pointer_tag(raw_addr, w), mode);
  let va = bits_of(vaddr);
  let last = va + to_bits(xlen, width - 1);
  if not(first_stage_paging) then return zimt_check_chunks(vitt, va, last, expected, mode, access_info, trigger_payload);

  // A misaligned exception (with the setting of LR/SC for them) comes
  // before the translation, as in vmem_read_addr/vmem_write_addr and the
  // AMOs.
  let res = is_load_reserved(access) | is_store_conditional(access);
  if not(is_aligned_addr(vaddr, width)) & is_some(plat_misaligned_exception(access, res)) then return None();
  // The bytes of the access in its first page and in the next one.
  let to_page_end : int = 2 ^ pagesize_bits - unsigned(va[pagesize_bits - 1 .. 0]);
  let (lo_bytes, hi_bytes) : (int, int) = if width <= to_page_end then (width, 0)
                                          else (to_page_end, width - to_page_end);
  // LR/SC and AMOs are never split: they translate their first page only
  // and are performed only within their misaligned atomicity granule (at
  // most a page), so one that crosses a page raises the fault of that
  // translation or its misaligned exception, and accesses no byte. It is
  // not checked, like a misaligned access whose exception precedes its
  // translation, and its next page is not translated (no A/D update).
  if hi_bytes != 0 & (res | is_amo_access(access)) then return None();
  let va1_raw = va + to_bits_truncate(xlen, lo_bytes);
  let va1 = bits_of(transform_effective_address(Virtaddr(va1_raw), access_info));
  // The pages are translated in the order of the split access of
  // vmem_read_addr/vmem_write_addr, so that with Svadu the A/D updates
  // are those of the access when one of its pages faults. A store that
  // then fails the tag check or takes a tag-load breakpoint keeps the D
  // bits that its translations set, as when it fails the PMP/PMA checks
  // that follow them. Tag loads themselves run in increasing address
  // order (page0 then page1) regardless of sys_misaligned_order_decreasing.
  let page1_first = hi_bytes != 0 & sys_misaligned_order_decreasing;
  let first_page : ext_ptw = match translateAddr(Virtaddr(if page1_first then va1 else va), access, eff_priv) {
    Ok(_, _, ext) => ext,
    Err(_)        => return None(),
  };
  let other_page : ext_ptw = if hi_bytes == 0 then first_page else
    match translateAddr(Virtaddr(if page1_first then va else va1), access, eff_priv) {
      Ok(_, _, ext) => ext,
      Err(_)        => return None(),
    };
  let (page0, page1) = if page1_first then (other_page, first_page) else (first_page, other_page);
  if not(zimt_tagged_data_page(page0, eff_priv) | zimt_tagged_data_page(page1, eff_priv)) then return None();
  // Once first-stage translation establishes that the access targets a
  // tagged-data page (so it is a checked access), reading a stateen-blocked
  // VITT CSR traps before any tag load or xtval = mc_tag_va reporting.
  match zimt_check_vitt_stateen(cur_privilege, eff_priv) {
    Some(e) => return Some(e),
    None()  => (),
  };
  if not(zimt_supervisor_to_user(page0, eff_priv)) then {
    match zimt_check_chunks(vitt, va, va1_raw - 1, expected, mode, access_info, trigger_payload) {
      Some(e) => return Some(e),
      None()  => (),
    }
  };
  if hi_bytes != 0 & not(zimt_supervisor_to_user(page1, eff_priv))
  then zimt_check_chunks(vitt, va1, va1 + to_bits_truncate(xlen, hi_bytes - 1), expected, mode, access_info, trigger_payload)
  else None()
}
