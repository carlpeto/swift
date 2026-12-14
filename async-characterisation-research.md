# Characterising Swift async frames on Linux: research notes

2026-12-14. Sources: swift `7491439be94` (branch `concurrency-orientation-and-async-table-patch`),
llvm-project `be0845a74227`, binutils HEAD as of this date. Experiments ran in the
`linux-swift-build-6.4-arm` container (aarch64, Ubuntu 24.04) with the toolchain at
`~/swift-project/build/Ninja-ReleaseAssert/swift-linux-aarch64`.

How each claim was established:

- **[verified]**: run or read directly during this investigation.
- **[agent, tested]**: a research agent ran an experiment.
- **[agent, source]**: a research agent read source code or documentation but ran nothing.

## 1. The problem

On Linux, the Swift backtracer has to work out, from a frame-pointer walk, which frame
belongs to an async function. At that frame it switches to the async context chain: the
context is at `fp-8`, and from there it follows Parent/ResumeParent. Today it does this as
follows:

- Darwin tags async frames by setting bit 60 in the saved FP. Swift turns this off for every
  non-Darwin target (`lib/Frontend/CompilerInvocation.cpp:4460`,
  `SwiftAsyncFramePointerKind::Never`). Linux binaries contain no `orr x29, x29, #1<<60`.
  **[verified]**
- `FramePointerUnwinder.isAsyncFrame` is Darwin-only (`stdlib/public/RuntimeModule/FramePointerUnwinder.swift:131`).
  On Linux the unwinder calls `isAsyncPC` instead (`:89`, called at `:190`). That function
  looks up the ELF symbol for the PC and checks for a `TQ<n>_`/`TY<n>_` suffix. **[verified]**
  - Stripped binaries have no `.symtab`, so it finds no async frames at all. **[agent, tested]**
    A crash in a stripped build of the demo missed the async frame.
  - It never matches async entry functions, only resume funclets. **[verified]**
  - It loads and sorts each image's symbol table, building a `String` for every symbol
    (`Elf.swift:1064`, cached through `ElfImageCache`). **[verified]**
- `Backtrace.capture` uses the frame-pointer unwinder for every `UnwindAlgorithm` on Linux.
  A comment at `RuntimeModule/Backtrace.swift:484` says DWARF unwinding "would be nice"
  eventually. `.eh_frame` plays no part in today's crash logs. **[verified]**

The proposal under discussion (`async-improvements-work.patch`, discussed in
`async-improvements-work.md`) is a per-object table of funclets placed at the end of
`.text`, with one slot per object in `swift5_async_tables` that the runtime finds through
`__start_`/`__stop_`.

## 2. Unwind tables (.eh_frame) investigated and rejected

### 2.1 What an ELF Swift binary contains

Demo program: `~/fib-crash-demo` in the container, which is
`~/linux/linux-swift-build-6.4-arm-home-build-user/fib-crash-demo` on the Mac.
**[verified]**

- **Sections survive linking.** There are 58 section headers. The loader reads only the
  program headers, and `llvm-objcopy --strip-sections` leaves a binary that still runs.
- **Unwind info is `.eh_frame` plus `.eh_frame_hdr`.** Both are allocated, sit in the first
  `PT_LOAD`, and are pointed to by `PT_GNU_EH_FRAME`.
  - Sizes at `-Onone -g`: 19,820 B and 5,260 B.
  - There are 656 FDEs and 2 CIEs, both with augmentation `"zR"`, so there is no personality
    routine or LSDA.
  - There is no `.debug_frame` and no `.gcc_except_table`.
- **No epilogue CFI anywhere.** The tables are synchronous: the module flag says
  `uwtable` = 2 (async), but no function carries a `uwtable` attribute.
- **`strip` keeps them.** It keeps `.eh_frame` and `.eh_frame_hdr`, and it keeps non-alloc
  sections such as `.swift_ast` and `.comment`.
- **`.eh_frame_hdr` format.** It holds only sorted `(initial_location, fde_address)` pairs,
  with nowhere to put flags. A lookup must also check the FDE's address range, because
  functions without FDEs leave gaps.

### 2.2 FDE coverage depends on nounwind, not on asyncness

| Build | Functions | FDEs |
|---|---|---|
| `-Onone -g` | 660 | 656 |
| `-Onone` | 660 | 567 |
| `-O` | 649 | 164 |
| `-O -g` | 649 | 634 |

**[verified]**

- **At `-O` without `-g`, a function has an FDE exactly when LLVM couldn't prove it
  `nounwind`.** All 157 functions that might unwind have one; none of the 470 `nounwind`
  functions do. Swift IRGen doesn't mark Swift functions `nounwind`. FunctionAttrs infers
  it, and gives up when a function calls a stdlib declaration or makes an indirect call.
- **`-g` makes LLVM emit CFI for every function** (`AsmPrinter.cpp:1409`). LLVM picks one
  CFI section per module (`DwarfCFIException.cpp:118`), so all of it goes into `.eh_frame`.
- **Async coverage at `-O` without `-g`:**

  | Kind | With an FDE |
  |---|---|
  | Async entries | 10 of 82 |
  | `TQ` funclets | 3 of 93 |
  | `TY` funclets | 61 of 204 |

  That is 74 of 379 in total. At `-O -g` and at `-Onone` they all have one.
- **FDE size:** 29–35 B per FDE plus 8 B of header table.

### 2.3 Can a marker survive linking?

Test: a hand-written CIE linked alongside clang-generated FDEs (`/tmp/augtest` in the
container). **[verified]**

| Marker | gold | GNU ld | lld | lld `--icf=all` |
|---|---|---|---|---|
| New CIE augmentation character (`"zRX"`) | header table dropped for the whole binary, no message | header table dropped for the whole binary, "no .eh_frame_hdr table will be created", link succeeds | 7-entry table | link fails, "unknown .eh_frame augmentation string" |
| Byte in the FDE augmentation data, CIE `"zR"` | 7-entry table | 7-entry table | 7-entry table | links fine |

- Every binary ran.
- binutils `readelf` read the FDE-augmentation-data variant; `llvm-dwarfdump` failed on it
  with "parsing augmentation data at 0x18 failed".

Tool tolerance from source reading **[agent, source]**:

- **Tolerate a trailing character with no CIE data:** libgcc, LLVM libunwind, nongnu
  libunwind, gdb, lldb, elfutils.
- **Reject the CIE outright:** LLVM's `DWARFDebugFrame` (llvm-dwarfdump,
  `llvm-readelf --unwind`, BOLT) and JITLink, which would break Swift immediate mode.
- **Skip or error:** Breakpad skips those FDEs; gimli errors.
- **perf** relies on the header table, so it loses DWARF unwinding whenever the table is
  dropped.
- **Precedent:** `'G'` (AArch64 MTE) only became acceptable to GNU ld in binutils 2.45
  (July 2025). gold still doesn't accept it.

**Conclusion.** An FDE-augmentation-data marker plus FDEs forced onto async functions would
get through all three linkers. It still can't give reliable negative answers, because no
image can prove all its objects were built that way. Nearly every lookup in a frame-pointer
walk is a negative: every frame until the first async frame, and every frame on threads
with no async code. So the backtracer would fall back to the symbol lookup anyway.
Rejected.

## 3. Facts that constrain any design

- **Async-to-async calls are always musttail on aarch64 and x86_64, at every optimisation
  level.** **[agent, source + tested]**
  - `IRGenModule.cpp:583-591` picks `TCK_MustTail`; only Wasm gets `TCK_Tail`.
  - CoroSplit always emits musttail (`CoroSplit.cpp:1819-1836`, `1913-1919`).
  - The demo IR has 462 and 442 `swifttailcc` calls, all musttail.
- **The context is stored at `fp-8` whenever the function has a frame.** This is not gated
  by the bit-60 mode (`AArch64PrologueEpilogue.cpp:1075-1088`). **[agent, source]**
  - The frame record sits at the bottom of the save area, not at CFA-16. For example
    `descend…TY0_` does `sub sp,#0x60; stp x29,x30,[sp,#0x18]`. **[agent, tested]**
- **Many resume funclets have no frame record:** 106 of 297 at `-O` and 67 of 297 at
  `-Onone` on aarch64. Today's unwinder prints garbage for a crash inside one
  (`/tmp/jb/leaf.swift`: `1 [async] 0xf8356af8b4000058`). **[agent, tested]**
- **x86_64 Linux at `-O` has no frame pointers in Swift user code.**
  - **[verified]** x86_64 Linux IR has no `frame-pointer` attribute at `-O` and `"all"` at
    `-Onone`; aarch64 has `non-leaf-no-reserve` at both. LLVM's x86 backend doesn't force a
    frame for `swiftasync` functions (`X86FrameLowering::hasFPImpl`; the only forced case
    is MinGW `main`), and the extended async frame needs `HasFP`
    (`X86FrameLowering.cpp:1724`).
  - **[agent, source]** Swift passes `-Os` to clang (`CompilerInvocation.cpp:3386`), clang's
    Linux x86_64 default omits frame pointers when optimising (`CommonArgs.cpp:133-143`),
    and IRGen inherits that (`IRGenModule.cpp:1805`). The stdlib is built with frame
    pointers (`AddSwiftStdlib.cmake:1283`).
  - Effect: any frame-pointer backtrace through optimised Swift code on x86_64 Linux is
    unreliable, whatever design is used to spot async frames.

## 4. Recommended: mark the runtime's resume call (no compiler change)

Two agents reached this independently.

### 4.1 Idea

- Because async-to-async calls are musttail, one job activation leaves at most one async
  frame on the machine stack: the current funclet. Each tail call replaces the previous one.
- That frame sits directly above the runtime code that resumed the task, and everything
  above it is sync code it called.
- So classifying PCs is unnecessary. A frame is async exactly when its saved return
  address (`[fp+8]`) is a runtime resume site.

### 4.2 Evidence

- **[agent, tested]** In `fib-stripped` crashes (modes `fatal`, `overflow`, `unwrap`), the
  frame just below `runJobInEstablishedExecutorContext+200` was always the async frame.
  - The funclet at `0x14558` does `stp x29,x30,[sp,#0x10]; str x22,[sp,#8]`, and the runtime
    calls it with `blr x8`.
  - Today's unwinder missed it, because the binary has no symbols.

### 4.3 Where the runtime resumes tasks

**[agent, source; call instructions checked in the built .so]**

- **All executors** reach `swift_job_run` / `swift_job_run_on_*` (`Actor.cpp:2306-2370`).
  That covers Dispatch `jobInvoke` (`Task.cpp:1213`), `_swift_job_run_c`
  (`GlobalExecutor.cpp:119`), `runSynchronously` (`PartialAsyncTask.swift:30`), run_inline
  (`Task.cpp:2258`) and the task-to-thread paths.
  - These reach `runJobInEstablishedExecutorContext` (`Actor.cpp:217`), which is also used
    by `defaultActorDrain` (`:1960`).
  - Inside it, the only task resume is at `:204` (`blr x8` at +0xc4).
- **Other resumes that are not tail calls:**
  - `swift_task_switch` → `runOnAssumedThread`, without tracking (`Actor.cpp:2586`;
    `blr x8` at `swift_task_switch+0x214`).
  - `TaskGroupBase::waitAll` (`TaskGroup.cpp:2173`). The function isn't `swiftasync`, so
    the resume is a tail call today only because of inlining.
  - Distributed `dispatchToDistributedAccessor` (`DistributedActor.cpp:207-252`;
    `blr x24` and `blr x8`). That leaves two async frames with a sync frame between them.
- **Already guaranteed tail calls (no marker needed):** `Actor.cpp:2578/2643`,
  `TaskGroup.cpp:1899`, `AsyncLet.cpp:235`, `Task.cpp:2378/2626/2710`,
  `SplitContinuation.cpp:396/439/620`.
- **Legitimate nesting** gives several boundaries on one stack: `Task.immediate`
  (`Actor.cpp:2696-2721`), a resumer donating its thread (`Task.cpp:2765-2801`),
  `startOnMainActor` (`Task.cpp:3116-3124`), and nested run loops.
- **Non-task jobs:** `JobInvokeFunction` (`Executor.h:304`) has no `SWIFT_ASYNC_CONTEXT`, so
  those jobs have no context slot. Only the task branch should go through the marker.
  `Actor.cpp:235` stays a plain call.

### 4.4 Design

**Trampoline** (a new Concurrency `.S`, aarch64 and x86_64):
`swift_task_resumeTrampoline(task, fn, ctx)`.

- Saves FP/LR and the swiftself/async registers (x20/x22, or r13/r14;
  `CallingConvention.td:700-701`, `X86CallingConv.td:1133`).
- Stores the task and a check value `fp ^ K` at fixed offsets.
- Loads ctx into x22/r14, makes one call, and exports the return label.
- Needs `bti c`/`endbr64`, `.note.gnu.property` and CFI. Strip PAC before comparing
  addresses.

**Call sites:** route `Actor.cpp:204`, `Actor.cpp:2586`, `TaskGroup.cpp:2173` and the
Distributed calls through the trampoline.

**Unwinder rule:**

1. If `strip([fp+8])` is the trampoline return label: the context is `[fp-8]`, and
   `T = [fp]` is the trampoline frame.
2. Check the value in T against `fp ^ K`, and read the task pointer from T.
3. Validate the chain: following Parent must end at the task's initial context, which is at
   task + header size (`Task.cpp:1905-1907, 2019`). Optionally check that ResumeParent
   points into a text segment.
4. Emit the async frames, then continue the sync walk from T, so the executor and thread
   frames below appear too.
5. **Frame 0 without a frame record:** if LR is the trampoline return and fp is T's frame,
   the crashing PC is in a frameless funclet and the context is in x22/r14. Validate it
   the same way.
6. Keep `isAsyncPC` as a fallback for code outside the trampoline, such as older runtimes.

**Delivery to `swift-backtrace`:** reuse the task-registry pattern. Core exports
`_swift_concurrency_task_registry_addr` (`runtime/Backtrace.cpp:53`), copies it into
CrashInfo (`:1527`), and `TargetLinux.swift:136` reads it.

- Add a Core-exported descriptor pointer that Concurrency fills in lazily on its first
  `task_create`, plus a CrashInfo field (`CrashInfo.h`).
- This works with `libswift_Concurrency.so` and with `-static-stdlib`, needs no
  constructors, and `Backtrace.capture` can read the same global.
- eBPF profilers can match the trampoline label if it is exported in `.dynsym`. Offline
  `perf --call-graph` cannot follow the chain, because contexts live on the heap.

**Cost:** about 8 instructions per job resume.

### 4.5 Failure modes

1. **x86_64 `-O` user code has no frame pointers.** Fatal for every frame-pointer scheme,
   tables included (§3). Fix: default to frame pointers for x86_64 Linux.
2. **Frameless funclet as the crashing frame.** Fixable with the LR + x22 rule above.
3. **A sync function sibcalled from a runtime async function sits directly above the
   trampoline.** `swift_task_switch` ends with `b flagAsAndEnqueueOnExecutor`, and
   `swift_continuation_await` ends with `b _swift_task_clearCurrent`. These cover custom
   executor `enqueue` crashes and many profiler samples. Fixable: validation rejects the
   frame, and adding `disable_tail_calls` to those functions removes the sibcall (musttail
   still works).
4. **`swift_continuation_await` takes its context in x0** (`RuntimeFunctions.def:2598-2603`)
   and its prologue has no `fp-8` slot. Fixable: give it an internal `swiftasync`
   implementation.
5. **Resumes that aren't tail calls** (§4.3). Fixable: route them through the trampoline.
6. **A task resumed on another thread after enqueue** makes the chain racy. Inherent, and
   the same on Darwin. Validation limits the damage.
7. **Leaf functions that use x29 as a general register** (`no-reserve`). Not specific to
   this design; LR and x22 still recover the async part.

Rejected variants:

- **Record the resume SP in TLS:** the frame record isn't at CFA-16, and swifttailcc tail
  calls with stack arguments move SP.
- **TLS, an AsyncTask field, or `ExecutorTrackingInfo`:** workable but weaker. `ucontext`
  holds neither TPIDR_EL0 nor fs_base, `pause_thread` would need a TLSDESC read inside a
  signal handler, and `ExecutorTrackingInfo` is reused by drain loops and shared by
  `runOnAssumedThread`.

## 5. Also viable: classifying any PC with a compiler change

Use one of these if profilers need to classify arbitrary PCs, or as a second signal.

### 5.1 A dedicated `swift5_async_text` section (best compiler-side option)

**[agent, source + tested]**

- **LLVM:** hook `TargetLoweringObjectFileELF::SelectSectionForGlobal`
  (`TargetLoweringObjectFileImpl.cpp:958`) behind a TargetOptions flag that Swift sets for
  ELF.
  - Any function with a `swiftasync` parameter goes to `swift5_async_text` (`"ax"`), with a
    unique ID under `-function-sections`/COMDAT.
  - That is the predicate frame lowering already uses to reserve the context slot
    (`AArch64ISelLowering.cpp:9135`, `X86ISelLoweringCall.cpp:1869`). So it covers CoroSplit
    funclets (`CoroSplit.cpp:917`) and the C++ `swiftasync` functions in the runtime.
  - Explicit user sections still win. Basic-block sections and machine-function splitting
    stay in the same-named section (`Impl.cpp:1148-1152`).
- **Why not IRGen:** setting `section` in IRGen also works, because CoroSplit clones inherit
  it (`CloneFunction.cpp:196` → `Globals.cpp:236`). But explicit sections ignore
  `-function-sections` unless `SeparateNamedSections` is set, and they suppress hot/cold
  prefixes. A clang `__attribute__((section))` test with `-ffunction-sections` put two
  functions in one input section.
- **Reader:** find the section by name through `.shstrtab` and cache `[start, end)` per
  image. The check is then O(1).
  - Don't reference `__start_`/`__stop_`. On gold, GNU ld (by default) and mold, that
    keeps every async section alive (§6.1).
  - Section headers survive `strip`, but not `--strip-sections` or sstrip.
- **Linker behaviour** **[agent, tested on gold 1.16, GNU ld 2.42, lld 21; mold from source]**:
  - All four put the orphan section in the RX segment next to `.text`.
  - All four GC each function's section individually when nothing references `__start_`.
  - None of them ICF-folds a section with a C-identifier name.
  - `llvm-strip` keeps it, because it is an alloc section.
- **Costs:**
  - No ICF for async code, which also means ICF can't misclassify it.
  - PGO hot/cold prefixes are lost.
  - BOLT moves code out of the range.
  - A catch-all `*(*)` linker script absorbs the section.
  - Objects from older compilers aren't covered.
  - aarch64 images over 128 MiB need branch thunks, which all four linkers generate.
- **Effort:** roughly 30 lines of LLVM and 50 of runtime.
- **Kinds:** one section is enough to detect async frames. Separate entry/resume sections
  would need the `async_*` attributes, which Swift adds only on Mach-O today.

### 5.2 A marker instruction after every call in async code

**[agent, tested]**

- **aarch64: `movz xzr, #imm16{, lsl #hw}`** (`movz xzr,#0x5a11` = `d28b423f`). It is
  bundled after `bl`/`blr` in functions where `hasSwiftAsyncContext()` is true.
  - A scan of 760k calls in 179 Ubuntu libraries and 16.9M calls in 195 Swift toolchain
    binaries found it after a call 0 times. MOVZ/MOVN/MOVK into ZR appeared only 5 times
    anywhere, all inside libcrypto data.
  - The HINT space is the worst choice. NOP followed a call 16,145 times, `paciasp` 12,134,
    `bti j` 5,070 and `bti c` 1,244, and Arm keeps allocating new hints.
  - Two tempting encodings are wrong: `orr`/`add` with Rd=31 write SP, not ZR.
  - Cost: 1 µop, reciprocal throughput 0.13–0.5 across A55 to X4.
- **x86_64: `movl $MAGIC, %r11d`.** BOLT's `RemoveNops` pass deletes `nopl disp32`
  payloads, but it keeps this.
- **Precedent:** objc4 checks `*(uint32_t*)ra == 0xaa1d03fd` (`mov fp, fp`) at the return
  address.
- **Where to emit:** copy `expandCALL_RVMARKER`/`expandCALL_BTI`
  (`AArch64ExpandPseudoInsts.cpp:938, 994`) and `X86ExpandPseudo.cpp:204`. Don't emit
  from AsmPrinter, because branch relaxation would see the wrong instruction sizes.
- **Also needed:** a swift-async check in `AArch64InstrInfo::isFunctionSafeToOutlineFrom`
  (`:10787`).
- **Frame 0:** use the trap immediate in async functions (`brk #imm`, `ud1 MAGIC`).
- **Bonus:** putting the marker after the call fixes noreturn calls at the end of a
  function.
- **Limit:** old binaries aren't covered.

### 5.3 The current per-object table (`swift5_async_tables`)

- Costs 8 B per funclet plus 16 B per object.
- No entries under `-function-sections`, COMDAT or hot/cold splitting.
- The tables are unsorted across objects.
- Has a GC problem on gold and GNU ld (§6.1).
- §5.1 is smaller, exact under GC on every linker, and covers more configurations.

## 6. Findings that apply whichever design is chosen

### 6.1 The current patch keeps dead code alive under `--gc-sections`

**[agent, tested; `/tmp/asl` in the container and on the Mac]**

- On gold, GNU ld (without `-z start-stop-gc`) and mold, any reference to
  `__start_swift5_async_tables` keeps every input section with that name, including
  `SHF_LINK_ORDER` ones. Their relocations then keep the code they point at.
- An otherwise-dead object containing async code survived `--gc-sections` on both gold
  and GNU ld.
- The patch's comment ("keeps this section exactly when it keeps .text") holds only for
  lld, or GNU ld with `-z start-stop-gc`.
- Mitigation **[agent, source]**: in default builds Swift's records are already in
  `llvm.used`, which becomes `SHF_GNU_RETAIN`, so a lot of code is kept anyway. The problem
  shows up with `-function-sections` or `ConditionalRuntimeRecords`.

### 6.2 Existing unwinder bug: no `pc - 1` for return addresses

- `FramePointerUnwinder.swift:190` passes the raw return address to `isAsyncPC`.
  **[verified]**
- When a call is the last instruction of a function, as with noreturn calls, the return
  address is the first instruction of the next function. **[agent, tested]** Example: the
  `bl` at `0xa834` in `fibViaContinuation…TY3_` returns to `0xa838`, which is the entry of
  `asyncLetPhase`. There are 15 such sites in `fib-O-nog`.
- Fix: look up `pc - 1` for frames found by the frame-pointer walk. For async resume
  pointers, look up the exact address; those are funclet entry points.

### 6.3 Quick wins without a new design

**[agent, source]**

- **Skip threads with no current task.** Such a thread has no async frames.
  `_swift_concurrency_currentTask` is an exported `thread_local` (`Actor.cpp:110-127`).
  `pause_thread` (`CrashHandlerLinux.cpp:397`) already runs on every thread and could
  record it in `struct thread` (`CrashInfo.h:84`), through a hook that Concurrency
  registers.
- **Use the existing debug-symbol search.** Point `isAsyncPC` at the debuglink /
  `.gnu_debugdata` chain that `DefaultSymbolLocator.swift:240-273` already implements.
  Fedora's MiniDebugInfo keeps the `TQ`/`TY` function symbols.
- **Cache less per image.** Keep a sorted array of async ranges instead of a `String` for
  every symbol.

## 7. Ideas ruled out

| Idea | Why |
|---|---|
| Re-enable bit 60 on aarch64 Linux (relying on Top Byte Ignore) | Disabled in commit `2381233ac10` (PR #39245) "since the system libraries don't support it". Kernel perf user callchains stop, because `access_ok` untags only with TIF_TAGGED_ADDR and the `tail >= fp` check fails anyway. eBPF `bpf_probe_read_user` never untags. The sanitizer fast unwinder's `IsValidFrame` truncates. Neither libunwind nor compiler-rt understands bit 60. On x86_64 the address isn't canonical; LAM is gated in Kconfig, and to the agent's knowledge AMD UAI has no upstream support. **[agent, source]** |
| Check value stored in the frame (`fp-16`) | `ctx ^ K` goes stale because funclets rewrite `fp-8`. `fp ^ K` suffers from stale stack data at the same depth across job runs, which gives repeatable false positives. **[agent, tested]** |
| `SHF_LINK_ORDER` records, `.ARM.exidx`-style | gold neither GCs nor sorts them (`layout.cc:1288`, "FIXME: Handle SHF_LINK_ORDER", tested). mold has no support. Precedents on gold: `__sancov_pcs` keeps dead functions, `__patchable_function_entries` loses the whole section, `.stack_sizes` is a hard error. **[agent, tested + source]** |
| `.eh_frame` markers | §2 |
| Table built after linking by the driver | Needs a frontend mode or LLVM-Object tool. Misses Bazel `rules_swift`, clang-linked targets and Swift's own runtime libraries. `llvm-strip`'s default drops non-alloc sections. Goes stale after BOLT. **[agent, tested + source]** |
| MiniDebugInfo for funclets | `llvm-strip` and `eu-strip` drop it, reading it needs liblzma at crash time, and it holds symbols rather than a classification. **[agent]** |
| Existing Swift metadata | `Tu` async function pointers are ordinary `.data`, one per entry, with no funclets and no size (`GenMeta.cpp:8403-8419`). Other metadata reaches only polymorphic entry points. Nothing static lists funclets. **[agent, source + tested]** |
| Live task state as the primary signal | False positives, for example frames holding a context pointer at `fp-8` such as `swift_task_dealloc`. `ResumeContext` is stale while the task runs (`Task.h:378`). The slab allocator can be turned off (`TaskPrivate.h:1065`). Useful as a gate or validator only. **[agent, source]** |
| Custom program header or a separate `PT_LOAD` | Needs a PHDRS linker script. **[agent, source]** |

## 8. Suggested next steps

1. Prototype the resume trampoline: route the four call sites through it and add the
   unwinder rule, with the frame-0 and validation handling from §4.4.
2. Fix the `pc - 1` lookup (§6.2), and add the current-task gate and debuglink fallback
   (§6.3).
3. Raise frame pointers on x86_64 Linux upstream (§3). Ubuntu 24.04 and Fedora already
   build their own packages with frame pointers.
4. Add a compiler-side classifier only if profilers need arbitrary-PC answers. If so,
   prefer the `swift5_async_text` section (§5.1) over `swift5_async_tables`.
5. If `swift5_async_tables` goes ahead anyway, revisit its `__start_` GC behaviour on
   gold and GNU ld (§6.1).

## Appendix A: related Darwin findings (same investigation)

**[verified]**

- **Where unwind info lives.** In Mach-O it is in `__TEXT,__unwind_info` (compact unwind)
  and `__TEXT,__eh_frame`, which the linker builds from `__LD,__compact_unwind` and the
  objects' FDEs. LLVM emits FDEs only for functions it can't encode compactly.
  `dsymutil` copies `__eh_frame`, but not `__unwind_info`, into the dSYM.
- **Swift falls back to DWARF a lot.** In `swift-frontend`, 4,151 functions fall back to
  DWARF unwind info, and 4,139 of them are Swift. Two causes:
  - `uwtable(async)` on functions with C++ exception-trap landing pads
    (`lib/IRGen/GenCall.cpp:5891`) produces epilogue CFI, which the arm64 compact encoder
    can't express.
  - swifterror functions skip x21, which breaks the register pairs compact unwind needs.
- **Async funclets that save callee-saved registers always use DWARF mode,** because the
  context slot at FP-8 breaks the contiguous register-pair layout compact unwind requires.
- **Without `-g`, `nounwind` Swift functions get no unwind entry at all** (encoding 0).

## Appendix B: scratch locations

These are temporary; `/tmp` may be cleared.

**In the container:**

| Path | Contents |
|---|---|
| `/tmp/fib-variants` | build variants, IR, dumps |
| `/tmp/augtest` | augmentation linker tests |
| `/tmp/elf-unwind-scripts` | coverage scripts |
| `/tmp/fpcheck` | frame-pointer attribute check |
| `/tmp/jb` | frameless funclet demo |
| `/tmp/asl` | linker-layout tests |
| `/tmp/asx` | strip tests |
| `/tmp/marker-scan/scan.py` | call-site marker false-positive scan |

**On the Mac:**

| Path | Contents |
|---|---|
| `/tmp/asl` | copy of the linker-layout tests |
| `/tmp/ehf_research_src` | downloaded binutils, gcc, mold, libunwind, elfutils, Breakpad and gimli sources |

**Demo project:** `~/linux/linux-swift-build-6.4-arm-home-build-user/fib-crash-demo`. It
holds the sources, `build.sh`, `run.sh` and the captured backtraces.
