# Swift async funclet table: conversation transcript

A Claude Code session with Carl Peto, 2026-12-09, about the Swift async funclet table that Felipe added to `llvm/lib/CodeGen/AsmPrinter/AsmPrinter.cpp`.

Notes on this transcript:
- User messages are verbatim.
- Assistant replies are verbatim, except that tool calls and raw tool output are left out, and interim progress notes inside long turns are condensed into "Working notes" lists.
- The diff of the assistant's changes is appended at the end.

---

## 1. User

> a colleague played with adding this code to ../llvm-project/llvm/lib/CodeGen/AsmPrinter/AsmPrinter.cpp, can you talk me through what it does?

```cpp
/// Creates a section to place *the* pointer to the async table of this CU.
static MCSection *createAsyncTablePointersSection(MCContext &Ctx) {
  Triple::ObjectFormatType OF = Ctx.getTargetTriple().getObjectFormat();

  switch (OF) {
  case Triple::ELF:
    // Program defined contents, occupies memory during execution.
    return Ctx.getELFSection(".asyncptr", ELF::SHT_PROGBITS, ELF::SHF_ALLOC);
  case Triple::MachO:
    // No dead stripping, has local relocations.
    return Ctx.getMachOSection("__DATA", "__asyncptr",
                               MachO::S_ATTR_NO_DEAD_STRIP |
                                   MachO::S_ATTR_LOC_RELOC,
                               SectionKind::getReadOnlyWithRel());
  case Triple::COFF:
    return Ctx.getCOFFSection(".asyncptr",
                              COFF::IMAGE_SCN_CNT_INITIALIZED_DATA |
                                  COFF::IMAGE_SCN_MEM_READ);
  default:
    break;
  }
  return nullptr;
}

class AsyncFuncHandler : public AsmPrinterHandler {
public:
  static constexpr auto AsyncTablePtrSymbolName = "__async_table_ptr";

  AsyncFuncHandler(AsmPrinter &A) : Printer(A) {}

protected:
  void beginFunction(const MachineFunction *MF) override {
    AsyncKind Kind = getAsyncKind(*MF);
    if (Kind == AsyncKind::NotAsync)
      return;
    AsyncKinds.push_back(Kind);
    MCSymbol *Start = Printer.getFunctionBegin();
    if (!Start)
      Start = Printer.createTempSymbol("");
    Starts.push_back(Start);
  }

  void endFunction(const MachineFunction *MF) override {
    if (getAsyncKind(*MF) == AsyncKind::NotAsync)
      return;
    MCSymbol *End = Printer.getFunctionEnd();
    if (!End)
      End = Printer.createTempSymbol("");
    Ends.push_back(End);
  }

  void endModule() override {
    if (Starts.empty())
      return;
    MCContext &Ctx = Printer.OutContext;
    MCSection *AsyncTablePointersSections =
        createAsyncTablePointersSection(Ctx);
    if (AsyncTablePointersSections == nullptr)
      return;

    assert(Starts.size() == Ends.size());
    assert(Starts.size() == AsyncKinds.size());

    // Place the tables inside the text section so that references to functions
    // are within the same section, and so that the table is always moved
    // together with the code.
    Printer.OutStreamer->switchSection(
        Ctx.getObjectFileInfo()->getTextSection());
    MCSymbol *ArraySym = Ctx.getOrCreateSymbol("__async_table");
    Printer.OutStreamer->emitLabel(ArraySym);
    emitTable(*ArraySym);

    // Emit a section containing a pointer to the table itself. This is the only
    // dynamic relocation needed.
    Printer.OutStreamer->switchSection(AsyncTablePointersSections);
    auto PtrSize = Printer.getPointerSize();
    Printer.emitAlignment(Align(PtrSize));
    Printer.OutStreamer->emitLabel(
        Ctx.getOrCreateSymbol(AsyncTablePtrSymbolName));
    Printer.OutStreamer->emitValue(MCSymbolRefExpr::create(ArraySym, Ctx),
                                   PtrSize);
  }

private:
  SmallVector<MCSymbol *> Starts;
  SmallVector<MCSymbol *> Ends;
  SmallVector<AsyncKind> AsyncKinds;
  AsmPrinter &Printer;

  /// Emits the contents for "__async_table", i.e. a list of tuples, one per
  /// async funclets:
  ///   (FuncStart, FuncSize, AsyncKind)
  /// To save a dynamic relocation, FuncStart is expressed as the distance to
  /// __async_table. The size is the distance between the start and end of the
  /// function:
  ///   (FuncStart - __async_table), (FuncEnd - FuncStart), AsyncKind
  void emitTable(MCSymbol &ArraySym) {
    // Emit a header with a version number and a bitfield, 4 bytes each.
    // For version 1, the LSB identifies whether the table is sorted by address.
    Printer.OutStreamer->emitInt64(1); // Version 1
    Printer.OutStreamer->emitInt64(0); // Not sorted.

    MCContext &Ctx = Printer.OutContext;
    for (auto [Start, End, Kind] : llvm::zip(Starts, Ends, AsyncKinds)) {
      const MCExpr *BeginExp =
          MCBinaryExpr::createSub(MCSymbolRefExpr::create(&ArraySym, Ctx),
                                  MCSymbolRefExpr::create(Start, Ctx), Ctx);
      const MCExpr *SizeExp =
          MCBinaryExpr::createSub(MCSymbolRefExpr::create(End, Ctx),
                                  MCSymbolRefExpr::create(Start, Ctx), Ctx);
      // For space efficiency, emit AsyncKind in the top two bits of the size.
      uint32_t KindMask = static_cast<uint32_t>(Kind) << 30;
      SizeExp = MCBinaryExpr::createOr(MCConstantExpr::create(KindMask, Ctx),
                                       SizeExp, Ctx);
      Printer.OutStreamer->emitValue(BeginExp, 4);
      Printer.OutStreamer->emitValue(SizeExp, 4);
    }
  }
};
} // namespace
// END SWIFT
```

## 1. Assistant

This is a Swift-specific addition to LLVM's AsmPrinter. It emits a side table describing where the module's async functions live in the binary, so the Swift runtime can find them without scanning code. The `// END SWIFT` marker shows it's downstream code, not upstream LLVM.

**What gets emitted**

Two pieces of data end up in the object file:

1. **`__async_table`** in the text section, next to the code. This is the table itself.
2. **`__async_table_ptr`** in a separate section (`.asyncptr` on ELF, `__DATA,__asyncptr` on Mach-O, `.asyncptr` on COFF). This is a single pointer-sized slot that points to the table.

Keeping the table in `__text` means its references to functions stay within one section, and the table moves with the code at link time. The pointer slot is the only thing that needs a dynamic/rebase relocation, and the runtime reads it to locate the table.

**How the pieces are collected**

- `beginFunction` checks `getAsyncKind(*MF)`. For async functions (including funclets), it records the kind and the function's start symbol (creating a temp symbol if there isn't one).
- `endFunction` records the end symbol for the same functions.
- `endModule` runs once per module. If there were no async functions, it does nothing. Otherwise it writes the table into `__text` and then writes the pointer slot.

**Table layout**

```
Header (16 bytes):
  int64 version = 1
  int64 flags   = 0      (LSB = "sorted by address"; here it's 0)

Per async function (8 bytes each):
  int32  FuncStart - __async_table        (signed offset back to the table)
  int32  (Kind << 30) | (FuncEnd - FuncStart)
```

The use of a relative start address avoids a relocation per entry. Only the pointer slot needs one. The kind is packed into the top two bits of the size word, so each entry is 8 bytes.

**Things worth checking**

- **Comment mismatch in the header.** The comment says "4 bytes each," but `emitInt64` writes 8 bytes per field, so the header is 16 bytes. If the runtime reader expects 8 bytes, this is fine, but the comment should be fixed.
- **Size limit.** The size shares its 32-bit word with the kind, so any function of 2^30 bytes or more would corrupt the kind bits. That's unlikely in practice, but it's an implicit assumption. The `AsyncKind` enum also has to fit in two bits.
- **Sorting.** The flags word says "not sorted," so readers must do a linear or search-by-scan lookup. If that's intended, it's fine.
- **Mach-O flags.** `S_ATTR_NO_DEAD_STRIP` keeps the pointer from being stripped by the linker, and `S_ATTR_LOC_RELOC` marks the local relocation. Without no-dead-strip, the linker could drop the slot and the runtime would never find the table.

**Likely purpose.** I inferred this from the code rather than from a design doc: the runtime enumerates the `__asyncptr` section, follows the pointer, and uses the (start, size, kind) tuples to recognize async function ranges. That would support things like async-aware backtraces or unwinding. If you want to confirm, the reader side in the Swift runtime is the place to look.

*(The user then ran `/model` and switched to Opus 5.5.)*

---

## 2. User

> the runtime for this has not yet been written, I'll probably be writing it and using a version of this table. Some points to clarify. We want to avoid one relocation and/or symbol per async funclet written to avoid issues with linker garbage collection not cleaning up properly. As I understand it, this code only emits one table per llvm "module"? Then each function is effectively an address relative to that symbol. Is that right? So the table entries themselves won't have any effect on the linker and won't be touched by it, because they don't have relocations and/or symbols per line is that right?

Follow-up sent mid-turn:

> also, will these funclets be output in increasing address order automatically, suitable for a binary search or similar? Or should we order them before emitting the table?

## 2. Assistant

Working notes (condensed):
- Read `AsmPrinter.cpp` in the local checkout. Confirmed that without debug info or EH, `getFunctionBegin()`/`getFunctionEnd()` can return null, and that the fallback temp symbols are never emitted as labels.
- Hand-wrote assembly matching what the handler emits and assembled it with Xcode's clang for arm64 Mach-O and for AArch64 ELF in three layouts (single `.text`, `-function-sections`, COMDAT), trying both subtraction orders. Then dumped the relocations.

Final reply:

I'd guessed some of this wrong, so I tested it. The biggest correction is that the entries are only relocation-free on ELF, and only when every async funclet is in the same section as the table. On Mach-O every entry gets relocations, and those relocations keep every funclet alive. That's the opposite of what you're after.

**Your three points**
- **One table per module:** yes. `endModule` runs once per LLVM module, so you get one table per object file and an image ends up with many tables.
- **Entries relative to one symbol:** yes, but I got the sign wrong last time. The code stores `__async_table - FuncStart`; only the doc comment says `FuncStart - __async_table`. The sign turns out to matter.
- **No symbols per entry:** right. The start/end labels are assembler temporaries (`Lfunc_begin…`) and don't go into the symbol table. Relocations are a different story.

**What I tested.** I hand-wrote assembly matching what the handler emits, assembled it with Xcode's clang and dumped the relocations (files are in `/tmp/asynctab`):

| Layout | Relocations per entry |
|---|---|
| ELF, everything in `.text` | none; only the one `R_AARCH64_ABS64` in `.asyncptr` |
| ELF, funclet in its own section (`-function-sections` or COMDAT), code's sign | assembler error: "Cannot represent a difference across sections" |
| Same, with the comment's sign | one `R_AARCH64_PREL32` for each such entry |
| Mach-O arm64 | `SUBTRACTOR` + `UNSIGNED` pair on every entry, with or without `.subsections_via_symbols`, and for non-global functions too |

**Why Mach-O behaves differently.** ld64 works in atoms, and every non-temporary symbol starts one. Each funclet is its own atom and so is `__async_table`. The assembler won't fold a difference across atoms, because ld64 may move or strip them independently. Those relocations reference the funclets. `__asyncptr` is `no_dead_strip` and points at the table, so the table stays live and keeps every funclet alive under `-dead_strip`.

You could force the subtraction to a constant (that's how `emitLabelDifference` avoids relocations on Darwin, using `.set`). But then the offsets go stale as soon as ld64 strips or reorders a funclet. So on Mach-O you choose between keeping everything alive and having wrong offsets after linking. ld64's usual way to drop entries along with their targets is a `live_support` section, which ASan uses. That needs a label and relocation per entry, which is exactly what you wanted to avoid.

**ELF.** Swift's default layout is a single `.text`, because `-function-sections` is opt-in (`lib/Frontend/CompilerInvocation.cpp:4043`). That case works as you intended. COMDAT funclets, e.g. inlinable async code emitted into a client module, get their own sections even by default:
- **Code's sign:** the assembler rejects them.
- **Comment's sign:** you get a relocation that keeps that section alive under `--gc-sections`. When the linker drops a duplicate COMDAT copy, it points into a discarded section, which I'd expect lld to reject. I didn't test that.

Either way, the handler needs a rule for entries outside the table's section: skip them, or emit one table per section.

**Sorting.** Within one section the entries are already in increasing address order. AsmPrinter emits functions in module order, the assembler lays a section out sequentially, and the handler records them in that same order. Because the table comes after all the functions, the stored offsets decrease as addresses increase. You couldn't sort by address in AsmPrinter anyway, because final addresses aren't known until the assembler lays everything out. Order isn't guaranteed across sections, and ld64 reordering fixes the values through relocations but doesn't re-sort the table.

My recommendation:
- Emit entries in the order they're recorded.
- Set the "sorted" bit only when every entry is in the table's section. That's also the only case with no relocations.
- Have the runtime sort a copy lazily when the bit is clear.
- On single-`.text` ELF, each object's range is contiguous, so the runtime can pick the table by address range and then binary-search it.

**Other problems I found**
- **Fallback labels never emitted.** Without debug info or EH, `getFunctionBegin()` can return null, and on Mach-O so can `getFunctionEnd()` (`../llvm-project/llvm/lib/CodeGen/AsmPrinter/AsmPrinter.cpp:3252` and `:2463`). The fallback `createTempSymbol("")` never gets an `emitLabel`, so it would fail as an undefined symbol. The simplest fix is to add async functions to those two conditions so the real labels always exist.
- **ELF runtime can't find `.asyncptr`.** The name isn't a valid C identifier, so the linker won't create `__start_`/`__stop_` symbols for it. Nothing references it either, so `--gc-sections` will drop it. Follow the `swift5_*` pattern in `stdlib/public/runtime/SwiftRT-ELF.cpp:56`. COFF probably needs the approach in `SwiftRT-COFF.cpp`; I didn't test COFF.
- **Header comment:** it says 4 bytes per field, but the code writes 8 (from my earlier answer).

---

## 3. User

> a module is an object file in llvm assembly printing then?

## 3. Assistant

Yes. In LLVM codegen, one `llvm::Module` goes through one AsmPrinter run and produces one object file (or one `.s` file). `endModule` fires once at the end of that run, so you get one `__async_table` per `.o`.

How Swift source maps to LLVM modules depends on the build mode:

- **Normal incremental builds:** each frontend job produces one LLVM module per primary source file, so you get one `.o` and one table per Swift source file.
- **Whole-module optimization (WMO):** the whole Swift module becomes a single LLVM module, so one `.o` and one table.
- **WMO with `-num-threads N`:** IRGen splits the work back into one LLVM module per source file, so you get multiple `.o` files and multiple tables.
- **LTO:**
  - **Full LTO:** all modules are merged into one at link time, so there's one table for everything.
  - **ThinLTO:** each module is still compiled to its own object, so you get one table per module.

In every case, a linked binary or library contains many objects and therefore many tables. The runtime has to walk every pointer in `__asyncptr` / the ELF equivalent, not just one. Static archives and `ld -r` don't change this: they bundle or merge objects, and each original table comes along intact.

---

## 4. User

> what is a MCSymbolRefExpr

## 4. Assistant

`MCSymbolRefExpr` is the node in LLVM's MC-layer expression tree that means "the address of symbol X". It's the in-memory form of writing a bare symbol name in assembly.

**Where it fits.** The MC layer (LLVM's assembler and object-writer layer) represents every value whose final number isn't known yet as an `MCExpr` tree. The main node types are:

- `MCConstantExpr`: a plain number, like `0x40000000`
- `MCSymbolRefExpr`: a reference to an `MCSymbol` (a label such as `__async_table` or `Lfunc_begin0`)
- `MCBinaryExpr` / `MCUnaryExpr`: arithmetic on other expressions (add, sub, or, and so on)
- `MCTargetExpr`: target-specific forms

A symbol ref can also carry a modifier, such as `@GOT`, `@PLT`, or arm64's `@PAGE`/`@PAGEOFF`, meaning "not the address itself, but its GOT slot / page / …".

**In your colleague's code:**

```cpp
MCBinaryExpr::createSub(MCSymbolRefExpr::create(&ArraySym, Ctx),
                        MCSymbolRefExpr::create(Start, Ctx), Ctx);
```

This builds the tree `Sub(SymRef(__async_table), SymRef(Lfunc_begin0))`. It's exactly what the assembler builds when it parses this line:

```asm
.long __async_table - Lfunc_begin0
```

That equivalence is why my hand-written assembly tests are a fair stand-in for what the handler emits.

**What happens to it.** `emitValue(Expr, 4)` reserves 4 bytes and attaches the expression as a fixup. Nothing is computed at that point, because the symbols may not have addresses yet. After the assembler has laid out the sections, the object writer tries to evaluate the tree:

- If it can reduce the tree to a number, it writes that number into the bytes. This happens when both symbols are in the same section, or on Mach-O the same atom.
- If it can't, it emits a relocation so the linker finishes the job. That's the `SUBTRACTOR`/`UNSIGNED` pairs and `PREL32`s from the tests.
- If the expression can't be expressed as a relocation at all, it reports an error. That's the "Cannot represent a difference across sections" case.

The `KindMask | (End - Start)` size expression only works because `End - Start` always reduces to a number, since both labels are inside the same function. Relocations can only encode "symbol ± constant" or "symbol − symbol", not a bitwise OR. If that subtraction ever failed to reduce, the size word would be an assembly error rather than a relocation.

---

## 5. User

> If we restrict the above mechanism to only output on ELF, can we avoid some of the linker garbage collection issues? The problem it's trying to resolve (recognising an async funclet based on where the program counter is) can be solved by other tricks on Darwin, so in general, we'll only need these tables on Linux, and on Linux it's fair to only do that for ELF files, because the vast majority of programs on Linux will use ELF.

## 5. Assistant

Working notes (condensed):
- Found `ld.lld` (LLD 23) in the local LLVM build, so `--gc-sections` behaviour could be tested directly.
- Built test objects in `/tmp/asynctab/gc`: a `main`, two "live" objects that both contain a COMDAT async funclet `g`, and one unreferenced "dead" object. Linked two designs: V1 (the colleague's layout) and V2 (a redesign).
- V1 with the duplicated COMDAT failed: `relocation refers to a discarded section: .text.g`.
- V1 without COMDAT kept the unreferenced `dead_f` alive under `--gc-sections`, because the retained pointer points at that object's `.text`.
- V1 as a shared library failed: `R_AARCH64_ABS64 cannot be used against local symbol; recompile with -fPIC`.
- V2 linked in every case. It dropped `dead.o`'s `.text` and slot, kept a single entry for `g`, and needed no dynamic relocations. Decoding the relative offsets landed exactly on each table.
- Found `MCObjectFileInfo::getPCSection` as an existing helper for `SHF_LINK_ORDER` metadata sections.

Final reply:

Yes, mostly. Restricting it to ELF removes the Mach-O problem entirely, and in Swift's default layout the colleague's design does what you want. But I linked test objects with `ld.lld --gc-sections` and found three remaining ELF problems. A small redesign fixes all three, and I tested that too.

**The colleague's design on ELF**

| Test | Result |
|---|---|
| A COMDAT async funclet appears in two objects (e.g. inlinable async code) | Link error: `relocation refers to a discarded section: .text.g` |
| An object whose async code nothing references | Its code survives `--gc-sections`, because the pointer has to be kept for the runtime and it points at that object's `.text` |
| Shared library | Link error: `R_AARCH64_ABS64 cannot be used against local symbol; recompile with -fPIC` |

The third failure happens because `.asyncptr` is created read-only (`SHF_ALLOC` without `SHF_WRITE`), and an absolute pointer in a shared library needs a dynamic relocation, which can't go in a read-only section. I'd expect PIE executables to fail the same way, but I didn't test that.

There's also the issue from before: `.asyncptr` isn't a valid C identifier, so the runtime has no `__start_`/`__stop_` symbols to find it with.

**Redesign (V2), tested with the same objects.** It links in every case. The unreferenced code and its entry are removed, only one copy of the COMDAT entry is kept, there are no dynamic relocations, and the pointer section can stay read-only. The changes:

1. **One table per code section, placed at the end of that section** instead of always in `.text`. Entries are still plain constants computed by the assembler. In Swift's default layout, that means one table in `.text` plus one per COMDAT funclet. It also handles PGO's `.text.hot` and `.text.unlikely` sections automatically. In the handler, record `OutStreamer->getCurrentSectionOnly()` in `beginFunction` and group entries by it in `endModule`.
2. **Mark the pointer section `SHF_LINK_ORDER`, linked to its code section, in the same COMDAT group, and don't mark it retained.** The linker then keeps it exactly when it keeps the code, and discards it along with a duplicate COMDAT group. LLVM already builds this kind of section: `MCObjectFileInfo::getPCSection` (`../llvm-project/llvm/lib/MC/MCObjectFileInfo.cpp:1421`). It also adds `SHF_WRITE`, which you won't need after step 3.
3. **Store a 32-bit relative offset (`table - .`) instead of an absolute pointer.** The static linker resolves it, so there's no dynamic relocation.
4. **Use a C-identifier section name** (I used `swift5_async`) and add it next to the existing ones in `stdlib/public/runtime/SwiftRT-ELF.cpp:56` to get `__start_`/`__stop_`.

**Cost:** you pay per code section, not per funclet. With `-function-sections` that becomes one small table per funclet. That's still safe for garbage collection, because the metadata follows the code instead of keeping it alive. At that point you may want a smaller header than 16 bytes.

**Sorting gets easier:** every table now covers a single section, so it's always sorted and you can always set the bit. Tables never overlap, so the runtime can sort the list of tables once, binary-search for the right table, and then binary-search inside it.

**Caveats**
- I only tested lld. GNU ld and gold treat `__start_`/`__stop_` and `SHF_LINK_ORDER` differently in places, so check whichever linker your Swift toolchain uses on Linux.
- Restricting to ELF leaves Windows (COFF) without a table. Worth confirming that's fine.
- The missing-label bug still applies on ELF, but only for the start label. The end label always exists on ELF because LLVM needs it for `.size`. The fix is the same as before: make sure function-start labels are always created for async functions.

The test files are in `/tmp/asynctab/gc`. `v1_*` is the colleague's layout and `v2_*` is the redesign.

---

## 6. User

> I think -function-sections and --gc-sections will be rare in Linux server programs written in Swift and I think we can ignore it. I'm confirming with colleagues from the swift server side teams. COMDAT is mostly a Windows thing isn't it? Again I think it'll be uncommon on Linux.

## 6. Assistant

Working notes (condensed):
- Re-linked the V1 COMDAT case without `--gc-sections`. It still failed, because COMDAT deduplication happens in every link.
- Checked SwiftPM: `ProductBuildDescription.swift:129-138` passes `--gc-sections` for Linux release builds, and `linkerDeadStrip` defaults to true.
- Checked Swift IRGen: `include/swift/IRGen/Linking.h:1928` returns early on ELF ("TODO: BFD and gold do not handle COMDATs properly").
- Checked swift-driver: it adds `-pie` for Linux executables (`GenericUnixToolchain+LinkerSupport.swift:121`). Re-linked V1 with `-pie`: same `R_AARCH64_ABS64` error. V2 with `-pie` linked with zero dynamic relocations.

Final reply:

You're right that `-function-sections` is off by default, and right that COMDAT won't come up today, though for a different reason. But `--gc-sections` is not rare: SwiftPM turns it on for every release build on Linux. And one problem remains regardless of either flag.

**`--gc-sections` is on in release builds.** SwiftPM passes `-Xlinker --gc-sections` for every `-c release` build on Linux (`swiftpm/Sources/Build/BuildDescription/ProductBuildDescription.swift:129-138`), and `linkerDeadStrip` defaults to true (`swiftpm/Sources/CoreCommands/Options.swift:765`). Most production server binaries are built with `swift build -c release`, so assume it's on.

The good news is that without `-function-sections`, garbage collection works on each object's whole `.text`, so the colleague's single table in `.text` stays correct. But the pointer section has to survive. As written, nothing references `.asyncptr`, so a release link would drop every table. Marking it retained would fix that, but it would also keep each object's code alive. Linking it to `.text` with `SHF_LINK_ORDER` (step 2 of the redesign) avoids both problems.

**COMDAT.** It isn't a Windows-only thing in general: C++ on Linux puts every inline function and template instantiation in a COMDAT group. For Swift, though, you're right. Swift's IRGen deliberately skips COMDATs on ELF (`include/swift/IRGen/Linking.h:1928`: "TODO: BFD and gold do not handle COMDATs properly"). Duplicate inlinable or specialized functions go into each object's plain `.text` as weak symbols. Every copy stays in the binary and is covered by its own object's table, so the entries remain valid.

That line is a TODO, though. If someone fixes it, the colleague's code turns into a link error for any program with more than one module. I re-ran the test without `--gc-sections` and it still fails, because COMDAT deduplication happens in every link. So I'd add a guard: skip any function that isn't in the table's section. That covers the COMDAT TODO, anyone who does pass `-function-sections`, PGO's `.text.hot`/`.text.unlikely` sections, and explicit section attributes. Without the guard, the current subtraction order turns any of these into a hard assembler error.

**Still broken regardless: the absolute pointer.** The driver adds `-pie` to every normal Linux executable (`swift-driver/Sources/SwiftDriver/Jobs/GenericUnixToolchain+LinkerSupport.swift:121`). I just linked the colleague's layout with `-pie` and lld rejects it with the same `R_AARCH64_ABS64 … recompile with -fPIC` error as the shared library. Changing the slot to a 32-bit relative offset fixes it with no dynamic relocations, which I tested. Making the section writable would also work, but the relative offset is better.

**Minimal ELF-only design**
1. One table at the end of `.text`, as the colleague wrote it, skipping functions in other sections.
2. A pointer section with a C-identifier name, flags `SHF_ALLOC | SHF_LINK_ORDER` linked to `.text`, holding a relative offset. Add its `__start_`/`__stop_` to `SwiftRT-ELF.cpp`.
3. Always create the function-start label for async functions (the earlier bug).
4. Always set the "sorted" bit. With the skip rule, every table covers a single section, so it's always sorted. Each object's `.text` sits contiguously in the linked binary, so tables never overlap.

One caveat on testing: the driver doesn't choose a linker unless you use LTO, in which case it picks lld. Otherwise clang uses its own default, which on most distros is GNU ld. I've only tested with lld, so it's worth running this on a Linux box with GNU ld before relying on it.

---

## 7. User

> firstly, isn't linker dead strip an lld thing affecting macho rather than elf? seconly, my guess is gc-sections doesn't do much unless -function-sections and possibly -data-sections are on? secondly, you can access Felipe's code from ~/Code/swift-project/llvm-project with the remote "felipe" and branch felipe/wip_async_table ... you can use it as a base, create a speculative branch in my current ~/Code/swift-project/llvm-project folder and add a version of this work on here that we can pair program on. Feel free to add your own suggested modifications there, together with explanatory comments. In particular, add comments that this will break with -function-sections and only output this table on ELF binaries for now. fan out if needed

## 7. Assistant

Opening answers:

1. **No.** `linkerDeadStrip` is just SwiftPM's name for the option, borrowed from Darwin's `-dead_strip`. `ProductBuildDescription.swift:129-138` maps it per platform: `-dead_strip` on Apple, `/OPT:REF` on Windows, and `--gc-sections` everywhere else, including Linux release builds. GNU ld, gold and lld all support `--gc-sections`.
2. **Mostly right.** Without `-function-sections`, each object's code is one `.text`, so there's little to collect. The one effect that matters is that any section nothing references gets dropped, and that includes the table pointer section.

Working notes (condensed):
- `git fetch felipe` failed with an SSH access error, but the branch was already available locally as `felipe/felipe/wip_async_table`. Felipe's work is the top three commits. Two are CoroSplit tagging, which is already in the current `stable/23.x`. The third is the AsmPrinter handler.
- His branch is based on a 2025-era `next`, about 113k commits behind the current checkout. So I created `speculative/async-table-elf` from the current `stable/23.x` and cherry-picked only the AsmPrinter commit (`eb37567f5919`, applied cleanly).
- **Key finding:** Swift's IRGen only adds `async_entry` when targeting Mach-O (`swift/lib/IRGen/IRGenSIL.cpp:2870-2874`), so on Linux the table is never populated. Swift already has a separate Darwin mechanism, `swift/lib/LLVMPasses/LLVMEmitAsyncEntryReturnMetadata.cpp`, which has no object-format check.
- Rewrote the handler, with `CHANGED:` and `NOTE:` comments, and wrote tests for AArch64 and X86.
- Rebuilt `llc` with Xcode's ninja (`ninja` isn't on the PATH). The build directory was older than the checkout, so this took about 2,600 steps (15 minutes).
- First test runs exposed three issues in the tests themselves: the relocation section is named `.relaswift5_async_tables` (no dot); Mach-O can't lower COMDATs, so llc aborted on the test input; and the x86 output has no `.text` directive before the table. I fixed the tests and checked every resolved table value against the code layout by hand.
- End to end: linked real llc output with `ld.lld -pie --gc-sections` and walked it with a Python script, the way the runtime will. Correct tables; the unreferenced object and its slot were removed.
- A background reviewer found problems, which I then confirmed:
  - RISC-V/LoongArch with `+relax`: `C | (A - B)` is a hard error ("expected relocatable expression").
  - The fixed symbol names could clash.
  - Execute-only `.text` can't be read as data.
  - The x86-64 large code model uses `.ltext`.

  I fixed or documented each, added a RISC-V test, and re-verified a RISC-V relaxed link end to end. lld also accepts mixing the runtime's `"aR"` placeholder section with `SHF_LINK_ORDER` slots.
- Final test run: 44/44, i.e. the 41 existing Swift-async CodeGen tests plus the 3 new ones.

Final reply:

I've set up the branch `speculative/async-table-elf` in `~/Code/swift-project/llvm-project`. The handler builds, three new tests and all existing Swift-async CodeGen tests pass, and real `llc` output links and works end to end. But it won't do anything for Swift code yet: Swift's IRGen only tags async functions when targeting Mach-O (`swift/lib/IRGen/IRGenSIL.cpp:2870-2874`), so on Linux the table is always empty. That needs a Swift-side change, which I haven't made.

**Your two questions**
- **Dead strip:** that's just SwiftPM's option name. On Linux it becomes `--gc-sections` for every release build.
- **`--gc-sections` without `-function-sections`:** you're right that it removes very little. The one thing it does remove is any section nothing references, and the original pointer section was one of those.

**Branch layout**
- Felipe's branch is based on a 2025-era `next`, so I didn't use it directly; it would have broken your current Swift build. Instead I cherry-picked his AsmPrinter commit onto your `stable/23.x` as `eb37567f5919`. His CoroSplit tagging is already in your tree.
- My changes are uncommitted on top of it, so `git diff` shows exactly what I changed. In `AsmPrinter.cpp`, `CHANGED:` comments mark each change and why, and `NOTE:` comments mark known limitations.

**What I changed**
- **ELF only.** The handler is only registered for ELF, with a comment explaining why.
- **`-function-sections`.** A loud `NOTE` says it doesn't work with it. Funclets outside `.text` are skipped; that covers COMDAT, explicit sections, PGO hot/cold sections, the x86-64 large code model and basic-block sections. The same comment explains how to support them later.
- **Pointer section.** It's now `swift5_async_tables`, read-only, linked to `.text` with `SHF_LINK_ORDER`, and holds a relative offset. This fixes the PIE/shared-library link error and the table being garbage-collected.
- **Header.** It's now three 32-bit fields (version, flags, count). The count is new: before, a reader couldn't tell where the table ends.
- **Sorted.** The sorted flag is now set, since entries are in address order by construction.
- **Labels and alignment.** The never-emitted start label is fixed, and the table is now aligned.

A background reviewer found three more problems, which I confirmed and fixed:
- **RISC-V/LoongArch.** On these targets with linker relaxation (the default on RISC-V), `kind | size` was a hard assembler error. It now uses addition instead, which gives the same value.
- **Fixed symbol names.** `__async_table` could clash with user symbols; it's now a temporary label.
- **Execute-only code.** No table is emitted there, because the runtime couldn't read it.

**Verification**
- **Tests:** `swift-async-table-elf.ll` under `llvm/test/CodeGen/` for AArch64, X86 and RISCV. I checked the resolved table values against the code layout by hand.
- **End to end with lld:** I linked real `llc` output with `ld.lld -pie --gc-sections` and walked it the way the runtime will, on AArch64 and on RISC-V with relaxation. The tables are correct, unreferenced objects and their slots are removed, and the table adds no dynamic relocations.
- **Not tested:** GNU ld and gold, which aren't available on this Mac, and the full LLVM test suite.

**Your build directory:** it was older than your checkout, so the first build recompiled about 2,600 steps (15 minutes). It's current now. Your next Swift build will relink against this branch, so switch back to `stable/23.x` if you don't want that.

**Left for us to decide or do**
- **The Swift side.**
  - Add `async_entry` on ELF in `IRGenSIL.cpp`.
  - Restrict `AsyncEntryReturnMetadataPass` to Mach-O. It has no format check today and would emit Mach-O section names on ELF.
  - Declare `swift5_async_tables` in `SwiftRT-ELF.cpp`.
- **The section name:** `swift5_async_tables` is my suggestion; it's yours to agree with the runtime.
- **Committing:** I haven't committed my changes. Say if you want them as a commit on the branch.

---

## 8. User

> write out a markdown transcript of our conversation, append the diff of the changes you wrote to the bottom. save as async-improvements-work.md in my home directory. Also send a copy to my windows pc using "scp cpwin"

## 8. Assistant

*(This file.)*

---

## Appendix: diff of the assistant's changes

- **Repository:** `~/Code/swift-project/llvm-project`, branch `speculative/async-table-elf`.
- **Base:** `eb37567f5919` ("[AsmPrinter] Tag swift async functions", Felipe's commit cherry-picked onto `stable/23.x` at `c21ea2742cfe`).
- **Contents:** the uncommitted changes on top of that base, i.e. the `AsmPrinter.cpp` modifications plus three new test files.
