# Swift Concurrency Runtime: Orientation Guide

A high-level map of how the structured concurrency runtime works, and where to
read to start improving it. Paths are relative to the `swift/` repo root unless
noted. File existence was verified against the checkout; the architectural
descriptions are from memory and should be confirmed against the code as you
read.

## 1. Mental model

### Async functions are heap-allocated continuations

- The compiler splits an `async` function at each `await` into resume partial
  functions.
- A suspended function's state lives in an `AsyncContext`. Contexts form a
  linked chain, allocated from the task's own stack-like allocator
  (`stdlib/public/Concurrency/TaskAlloc.cpp`).
- A suspended task is a data structure. No thread owns it.
- Calls use the swiftasync / swifttailcc conventions, so calls across
  suspension points are tail calls.
- Compiler side: `lib/IRGen/GenCoro.cpp`, `lib/IRGen/GenCall.cpp`.

### `AsyncTask` is a `Job`

- A `Job` is a unit of work with a priority and a `run` function.
  `AsyncTask` extends it (`include/swift/ABI/Task.h`, around line 357).
- Each task has an `ActiveTaskStatus`
  (`include/swift/ABI/TaskStatus.h`, `stdlib/public/Concurrency/TaskStatus.cpp`).
  It is an atomic multi-word status that packs:
  - priority
  - cancellation
  - escalation
  - enqueued / running flags
  - a linked list of status records
- Status records attach child tasks, task groups, cancellation handlers and
  priority-escalation handlers. Cancellation and escalation both walk them.
  This is the core of "structured" behaviour in the runtime.
- Futures use a wait queue. `swift_task_future_wait` pushes the waiter onto the
  target task's queue. On completion the task drains the queue and re-enqueues
  each waiter.

### Executors run jobs

- `SerialExecutorRef` is an (identity, witness table) pair plus flag bits. It
  can be generic, the main actor, a default actor, or a custom
  `SerialExecutor`.
- `TaskExecutor` is the separate, concurrent kind of executor.
- `swift_task_enqueue` hands a job to an executor. The executor later calls
  `swift_job_run` on a thread (`Actor.cpp`, around line 2307).
- The default global concurrent pool is Dispatch-backed
  (`DispatchGlobalExecutor.cpp`, `DispatchExecutor.swift`). Alternatives:
  cooperative (`CooperativeExecutor.swift`, `CooperativeGlobalExecutor.cpp`),
  `CFExecutor.*`, and the `PlatformExecutor*.swift` variants.
- The newer design routes through `ExecutorImpl.*` and `ExecutorBridge.*`.

### Actors are executors with a mailbox

- A default actor keeps a lock-free job queue in `ActiveActorStatus`, a
  two-word atomic holding flags, the drain-lock owner thread, and the first
  job (`Actor.cpp`, around line 1005).
- Enqueueing onto an idle actor schedules it. One thread then drains it,
  running jobs until the queue is empty. No lock is held across suspension.
- The actor's priority follows its highest-priority queued job.
- Hopping actors goes through `swift_task_switch` (`Actor.cpp`, around
  line 2614): suspend, enqueue on the new executor, resume there. There are
  fast paths for staying on the same executor.
- The comments near `Actor.cpp:1896` explain why `swift_task_switch` and the
  drain loop must be reasoned about together.

### Structured concurrency pieces

| Feature | Where |
| --- | --- |
| `async let` | `AsyncLet.cpp`, `AsyncLet.swift`. Child task is allocated in the parent's task allocator, so it must be awaited or cancelled before scope exit. |
| Task groups | `TaskGroup.cpp`, `TaskGroup.swift`, `TaskGroupPrivate.h`. Ready queue, pending count, group status records. |
| Discarding groups | `DiscardingTaskGroup.swift` |
| Task locals | `TaskLocal.cpp`, `TaskLocal.swift`. Linked list of bindings, inherited by children. |
| Cancellation | `TaskStatus.cpp`, `TaskCancellation.swift`, `TaskCancellationScope.swift` |
| Priority escalation | `TaskStatus.cpp`, `Task+PriorityEscalation.swift` |
| Deadlines | `Task+Deadline.swift` |
| Immediate tasks | `Task+immediate.swift.gyb` |
| Continuations | `Continuation.swift`, `CheckedContinuation.swift`, `SplitContinuation.cpp` |

### Compiler half of the model

- Isolation inference and checking: `lib/Sema/TypeCheckConcurrency.cpp`.
  Covers actor isolation, global actors, `Sendable`, isolation inheritance.
- Region-based isolation (data-race safety): 
  `lib/SILOptimizer/Mandatory/SendNonSendable.cpp`,
  `RegionAnalysisInvalidationTransform.cpp`.
- Actor init/deinit: `lib/SILOptimizer/Mandatory/FlowIsolation.cpp`.
- Hop lowering: `lib/SILOptimizer/Mandatory/LowerHopToActor.cpp`.
- Distributed actors: `lib/Sema/CodeSynthesisDistributedActor.cpp`,
  `docs/Distributed.md`.

### LLVM half of the model: async coroutine lowering

Swift reuses LLVM's coroutine infrastructure, but with the *async lowering*
(`llvm.coro.id.async`), not the C++20-style switched-resume lowering. After
`CoroSplit` runs, an `async` function is a set of ordinary functions. There is
no coroutine object, stack switching or `setjmp`-style trick.

Verified against `swift/lib/IRGen` and `llvm-project/llvm/lib/Transforms/Coroutines/`
(`CoroSplit.cpp`, `AsyncABI::splitCoroutine`) and `llvm/docs/Coroutines.md`
("Async Lowering", from line 169).

**What IRGen emits** (`lib/IRGen/GenCall.cpp`, `IRGenModule.cpp`)

- One LLVM function per Swift async function. It takes the callee's
  `AsyncContext` as an argument (marked `swiftasync`), returns `void`, and uses
  the `swifttailcc` convention.
- It begins with `llvm.coro.id.async`. The arguments are the initial context
  size and alignment, the context argument, and the address of the *async
  function pointer*, a `{ i32 relative_fn_ptr, i32 context_size }` struct.
- Every `await` is an `llvm.coro.suspend.async`. Its operands are:
  - the resume function, obtained from `llvm.coro.async.resume`;
  - a *context projection function*, which recovers the caller's context from
    the callee's context (`caller_context`), so the resume function can find its
    own frame again;
  - the function to transfer to (the callee) and its arguments.
- It ends with `llvm.coro.end.async`, usually carrying a must-tail call to the
  caller's resume function.

**What `CoroSplit` does** (`AsyncABI::splitCoroutine`)

- The original function becomes the *ramp*, which runs up to the first suspend.
  Each suspend point also gets a *resume function*, cloned from the original
  body and pruned down to the code reachable from that suspend. The clones are
  named `<fn>TQ<N>_` or `<fn>TY<N>_` (Swift mangling, chosen by which projection
  function the suspend uses; `TQ` is the await-resume case) and `.resume.<N>`
  otherwise.
- At each suspend, the "transfer to callee" call is built as a `musttail` call
  (if the target supports tail calls) and inlined into the ramp or resume
  function. The suspending function therefore returns straight after
  tail-calling the callee. The native stack doesn't grow across awaits, and no
  thread holds the suspended function.
- Values live across a suspend are spilled to a *frame*. The frame is not
  separately allocated. It sits at `FrameOffset` as a tail of the async
  context, after the `AsyncContext` header. Splitting computes the frame size
  and writes it back into `context_size` in the async function pointer. This is
  how the caller knows how much to allocate from the task allocator for each
  call.
- A resume function receives the *callee's* context (the one the callee just
  finished with), applies the projection function to recover its own context,
  and finds its frame at `async.ctx.frameptr`.

**Calling and returning at runtime** (from memory of the ABI, not re-verified
against `Task.h`/`Actor.cpp`)

- A call allocates the callee's context (sized from the callee's async function
  pointer) from the task allocator, links it to the caller's context, stores the
  resume pointer in the context, and tail-calls the callee's entry function.
- A return tail-calls the stored resume function with the callee's context.
- A suspension that really parks the task (for example `swift_task_switch` onto
  another executor, or waiting on a future) saves the resume function and
  context in the job and returns to the runtime. Execution continues later in
  `swift_job_run`, which calls that resume function from some thread's stack.

**Tagging funclets for tools** (Swift-specific code in `CoroSplit.cpp`,
`appendSwiftAsyncAttributes`)

- Because the split pieces look like ordinary functions, this fork's LLVM can
  tag them. IRGen adds the `async_entry` attribute to the original function
  (only when targeting Mach-O and `EmitAsyncFramePushPopMetadata` is on; see
  `IRGenSILFunction::emitSILFunction` in `lib/IRGen/IRGenSIL.cpp`).
- `CoroSplit` moves that attribute to the entry piece and marks resume pieces
  `async_ret` (the await-resume case, projection
  `__swift_async_resume_project_context`) or `async_continuation`.
- Backtracers and debuggers use these tags to tell whether a PC is in an async
  funclet and which kind.

**Where to read**

- `llvm/docs/Coroutines.md`, "Async Lowering" and the `llvm.coro.*.async`
  intrinsic descriptions.
- `llvm/lib/Transforms/Coroutines/CoroSplit.cpp`: `AsyncABI::splitCoroutine`,
  `replaceCoroEndAsync`, `updateAsyncFuncPointerContextSize`.
- `lib/IRGen/GenCall.cpp` (suspend emission, `coro_id_async`) and
  `lib/IRGen/GenCoro.cpp`.

## 2. Suggested reading order

1. `include/swift/ABI/Task.h` (~1270 lines)
   `Job`, `AsyncTask`, `AsyncContext`, future and group fragments. The data model.
2. `include/swift/ABI/TaskStatus.h` (~690 lines), then
   `stdlib/public/Concurrency/TaskStatus.cpp` (~1850 lines)
   Cancellation and escalation.
3. `stdlib/public/Concurrency/TaskPrivate.h` (~1490 lines)
   Internal state machine: `ActiveTaskStatus` operations, future and queue logic.
4. `stdlib/public/Concurrency/Task.cpp` (~3150 lines)
   Start with `swift_task_create` / `task_create_common`, then the completion
   path and `swift_task_future_wait`.
5. `stdlib/public/Concurrency/Actor.cpp` (~3080 lines)
   Long header comments, `ActiveActorStatus`, `DefaultActorImpl`,
   `swift_task_switch`, `swift_job_run`. Then `ExecutorChecks.cpp` and
   `Executor.swift` for custom executors and isolation checking.
6. `TaskGroup.cpp` (~2350 lines) and `AsyncLet.cpp`.
7. Public API: `Task.swift`, `TaskGroup.swift`, `Executor.swift`, `Actor.swift`,
   `MainActor.swift`, `GlobalActor.swift`.
8. Compiler ABI glue: `include/swift/Runtime/Concurrency.h`,
   `ConcurrencyHooks.def`, `ConcurrencyDebug.h`, `include/swift/AST/Concurrency.h`.

### First tracing exercises

- Follow one `await` from a non-isolated async function into an actor method:
  SIL, then `swift_task_switch`, then `swift_job_run`.
- Follow `withTaskGroup` through `addTask`, `next()` and group completion.
- Follow a `Task.cancel()` through the status records to a child task and a
  cancellation handler.

## 3. Documents

### In the repo

- `docs/proposals/Concurrency.rst`: early design document, likely historical.
- `docs/Distributed.md`: distributed actors.
- Doc comments in `Actor.cpp`, `TaskPrivate.h`, `TaskStatus.h`: the best
  runtime-internals documentation. They are extensive.
- Recent commits touched the Task documentation (DocC links, cancellation shield).
  Use `git log -- stdlib/public/Concurrency` to find them.

### External (no local swift-evolution checkout)

Swift Evolution proposals, which are the real design documents:

- SE-0296 async/await
- SE-0297 concurrency interop with ObjC
- SE-0298 AsyncSequence
- SE-0300 continuations
- SE-0302 Sendable
- SE-0304 structured concurrency
- SE-0306 actors
- SE-0313 actor isolation control
- SE-0316 global actors
- SE-0317 async let
- SE-0338 non-isolated async functions run off the actor
- SE-0392 custom actor executors
- SE-0414 region-based isolation
- SE-0417 task executors
- SE-0420 isolation inheritance
- SE-0431 and SE-0461: `@isolated(any)`, nonisolated nonsending / `@concurrent`
- SE-0472 `Task.immediate`

Verify these numbers against the swift-evolution repo before citing them. Also:

- WWDC21 "Swift concurrency: Behind the scenes"
- WWDC22 "Visualize and optimize Swift concurrency"
- The 2021 concurrency manifesto

## 4. Practical notes

### Build systems

There are two. Keep them in step.

- Old: `stdlib/public/Concurrency/CMakeLists.txt` (used by Darwin).
- New: `Runtimes/Core/Concurrency/` with `dispatch.cmake`, `hooked.cmake`,
  `none.cmake`, `singlethreaded.cmake`.

### Tests

- `test/Concurrency/Runtime/`: about 160 runtime tests (`actor_*`,
  `async_task_*`, custom executor, isolation assertion tests).
- `test/Concurrency/`: Sema, SILGen and diagnostics tests.
- Use the build dir's own ninja, not Homebrew's (see the ninja note in memory).

### ABI constraints

- Anything in `ABI/Task.h`, the status word layouts and entry-point signatures
  is ABI on Darwin.
- Check for `SWIFT_RUNTIME_STDLIB_SPI` and other versioning macros before
  changing layouts.
- Recent features were added in ways that tolerate older clients. Look at how
  `Task.immediate`, `TaskExecutor` and priority escalation were done.
- `tools/swift-inspect` and LLDB read task and actor layouts. Layout changes
  break them.

### Debugging and tracing

- `Tracing.h`, `TracingSignpost.*`: signposts.
- `Debug.h`, `ConcurrencyDebug.h`: debug hooks.
- `TaskRegistry.cpp`: task registration for inspection.

## 5. Possible next steps

- Deep dive on the status-word atomics and their memory ordering.
- Deep dive on the actor drain loop and priority escalation.
- Trace compiler-to-runtime lowering for one construct end to end.
- Build a call-graph map of one subsystem (task groups is a good candidate).
