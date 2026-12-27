# Weave runtime design

**Approved architecture** · [Overview](../README.md) · [Delivery plan](PLAN.md) · [Implementation status](#6-implementation-status)

Sections 1 to 5 hold the approved target. Each build note in them is a separate paragraph that starts with **Status.** and describes the build as of 2026-12-26. Notes are not part of the approved design. Section 6 records what is built, partly built or open. The [API reference](API.md#open-items) describes the same gaps from the user side.

## 1. Programming model

A task has its own stack. A procedure three calls deep can wait for a packet, keep its locals and resume at the next instruction. The caller needs no extra annotation. Concurrency begins at an explicit task launch. Parallel execution depends on available workers.

Consider an application loading a file while dialing a service. Each helper is an ordinary Odin procedure. Each can issue several sequential I/O calls. The caller decides to overlap them by launching both before joining either one.

```odin
// Proposed call site. Each helper returns a small value plus w.Error.
local  := w.async(read_manifest_header, path)
remote := w.async(fetch_service_status, endpoint)

header := w.await(local) or_return
status := w.await(remote) or_return
```

If the remote task finishes first, its stack can be recycled immediately after the scheduler regains control. Its typed result stays in a separate slot until the parent collects it. If the local task fails, the parent's early return cancels and joins the outstanding remote task. Both helpers own and close their own handles.

### API contract

These are the intended call shapes. The overloads that are implemented are listed in the [API reference](API.md).

| Call | Result and behaviour |
| --- | --- |
| `run(app, options)` | Starts a runtime with a root `proc() -> Error`, drives it to quiescence, and returns an error or nil. Options are optional. |
| `async(fn)`, `async(fn, arg)` | Eagerly queues a child and returns a `Future(T)`. A submission failure produces an immediately failed handle without another allocation. |
| `await(f)` | Returns `(T, Error)`. Consumes the future and joins the child, including its cleanup. An already completed child needs no switch. |
| `await_until(f, deadline)` | Like `await`, but gives up at an absolute deadline and leaves the future valid. |
| `cancel(f)` | Requests cooperative cancellation in the child's subtree. Does not consume the handle. Join to establish that cleanup has finished. |
| `spawn(fn, arg)` | Starts a scoped, result-free child and returns an admission error or nil. Completed children are reaped promptly. |
| `yield()`, `check_cancel()`, `sleep(duration)` | Give another task a turn, inspect cancellation, or wait on a monotonic timer. Waiting calls report cancellation. |
| `blocking(fn, arg)`, `cpu(fn, arg)` | Run a synchronous operation on the appropriate bounded pool and park the caller until completion. Wrap in a child to overlap other work. |

- Begin with zero arguments or one typed value. Bundle multiple inputs in a struct. Use procedure groups and Odin's parametric polymorphism. Keep the procedure and its argument in a typed frame. No capturing closures, public `any` payloads or untyped user arguments.
- A procedure returning `T` produces `Future(T)`. A procedure returning `(T, Error)` uses the same future and forwards the error. For a void procedure, use `Future(Unit)` or `spawn`. Other multiple results travel in a struct. An application-specific error can be a field of that struct. If overload resolution is ambiguous, reserve `async_try` for the fallible form and keep the simple spelling for plain values.
- Keep cancellation, deadline, closed, busy, capacity, invalid handle and OS failures distinguishable. Preserve operation, native error and transferred byte count where relevant. Panics keep Odin's usual behaviour. The scheduler makes no recovery or unwinding guarantee after a panic.
- Inside `run`, task operations require a running Weave task. Reject nested `run`, foreign-thread waits and use outside a runtime. Start with an explicit worker count and an automatic default based on available CPUs. Support one worker for deterministic tests and small tools.

**Status.** The calls in the table are built, along with `await_until_outcome`, `await_timeout`, `try_await`, `status`, `is_ready`, `is_cancelled`, `then_on`, `await_any`, `await_all`, `cancel_all`, `blocking_until`, `cpu_until`, `request_shutdown` and `wait_shutdown_until`. Each future method has a free function of the same name, and `then_on` is both. `run_with_data(app, arg, options)` passes one typed argument to the root task. `async_try` is not built. An `Error`-only procedure passed to `async` matches the value overload.

### Ownership and cancellation

**A future is a single-consumer handle owned by the launching task.** A runtime identity, slot index and generation identify the result. Copying a handle creates an alias. Validate before access, reject a second join, cross-task use or stale generation, and never look up a freed runtime through a raw pointer. The producer publishes its result before waking the consumer. Result reads synchronize with that publication. Return the slot to its pool on consumption or scope cleanup. An admission error stored directly in a handle has no associated child or slot. It reports the same error on every read. Use channels to distribute data among several consumers.

Every task owns a child scope. Its return closes admission to that scope. On normal return, join the remaining children. On error or cancellation, request cancellation first, then join. Propagate the first unobserved child failure if the owner succeeded. An observed error belongs to the caller. A long-running service can call `cancel_children()` to signal all current children before joining. There is no detached work in the first release.

An explicit scope creates a dedicated owner task around a `proc() -> Error` or a one-argument `proc(A) -> Error` body. The owner tracks every direct child launched by the body, including `async`, `spawn` and nested scopes, then drains them before publishing a `Scope_Report`. `Fail_Fast`, `Wait_All`, `First_Complete`, `First_Success`, `Supervisor` and `Quorum` select how child outcomes resolve. A caller-supplied `errors` slice stores outcomes by launch attempt index; `first_error` records the first failure published, which can differ from launch order.

**Borrowed locals need an explicit lifetime.** Odin runs a procedure's defers as it returns. The outer task trampoline can only drain children afterwards. Arguments are shallow copies. A parent passing a slice, pointer, string or allocator must keep its backing data alive and synchronized until the child has joined. Join explicitly before returning from the owning frame or freeing borrowed memory, including on error paths. For borrowed inputs, register `defer w.cancel_and_join(f)` immediately after launching, and after the resource cleanup defers, so the join runs first. This cleanup helper ignores an already consumed handle and never follows a recycled slot. Never borrow from a frame that can return earlier.

Transfer a resource-bearing result only to a caller that will consume and release it, or supply a typed discard procedure for unclaimed results. A scope can reclaim the result slot, but cannot infer how to destroy arbitrary Odin values. Prefer small value results and child-owned cleanup. A result must never point into a recycled stack or temporary arena.

Cancellation is a sticky request checked at runtime waits, explicit checkpoints and before the first dispatch. A running procedure returns normally through its defers. A completed result stays completed. A task that ignores cancellation can delay shutdown. A join must finish draining even when its caller is cancelled. To bound an operation, attach an absolute deadline to the child or I/O call. Inherit the earliest parent deadline. A deadline starts cancellation and cannot promise a hard return time for an uninterruptible call.

## 2. Execution engine

```text
  root task ── child scope ── typed future slots
                   │
       queue of unstarted procedures  ◄── idle workers take work
            ┌──────┴────────┐
       worker 0         worker 1          … worker N−1
       local FIFO       local FIFO
       inbox            inbox              ◄── cross-thread notifications
       timer heap       timer heap
       poller           poller             ◄── socket readiness
            └──────┬────────┘
            bounded job queues
             ├─ files, DNS, blocking libraries
             └─ long CPU computations
```

**Scheduling.** One scheduler per OS worker. Start with a shared, bounded injection queue for unstarted tasks and owner-local queues for resumptions. Claim a task exactly once and allocate its stack on first dispatch. Later, add worker-local launch queues with stealing of unstarted jobs if measurements justify them. A running or suspended stack stays on its initial worker. This preserves thread-local assumptions and poller ownership. A task needing a specific worker can be submitted internally to that owner. Reserve admission capacity for the task and its stack before promising execution. Reject excess launches instead of deadlocking when every available stack belongs to a waiting parent.

**Status.** Each worker has its own fresh-task queue, and an idle worker steals unstarted tasks from the others. Resumptions stay on the owner. There is no admission reservation yet. See section 6.

A pass drains a bounded batch of inbox messages, expires timers, admits work and runs a bounded number of ready tasks. Alternate fresh tasks with resumptions. Poll with zero timeout while work remains. Otherwise sleep until the earliest deadline or wake signal. Publish inbox work before signalling the worker. A durable wake source and a final queue check prevent sleeping through a submission. Keep capacity reserved for completions and shutdown even when launch limits are exhausted.

**Cooperation.** No compiler-inserted safepoints or arbitrary interruption. A tight loop can starve every task pinned to that worker. Provide `yield`, cancellation checks, worker-stall diagnostics and a separate CPU pool. Ordinary blocking file, network, mutex and foreign calls still block an OS thread. Only Weave-aware waits suspend a task.

**Status.** Added after approval. A blocking region lets one unavoidable synchronous native call run without losing a worker. The task enters the region, and a spare worker takes over queued work until the task leaves. `Options.spare_workers` sets how many such regions can overlap. A region cannot wait or yield, and it belongs to the task that entered it. The contract is in the [API reference](API.md#spare-workers-and-blocking-regions).

### One wait protocol

Futures, timers, channels, pool jobs and I/O share one wait protocol. Only the owning worker can resume a stack.

1. Check readiness and register under the same synchronization. Assign a fresh wait generation before publishing the registration.
2. If a producer finishes during registration or the switch, record a pending wake. The scheduler commits the parked state only after the stack has been saved.
3. The first valid event claims the wait. Store the outcome before publication. A remote producer posts a stable token to the owner's inbox. It never switches to the waiting stack.
4. The owner schedules the task once, after resolving outstanding buffer use. Unlink losing registrations before reusing their storage. Reject a delayed event for a previous task or wait generation.

A token identifies a task slot, task generation and wait generation. Validate against stable storage before dereferencing anything. Hold registration references until producers can no longer access them. An epoch check alone cannot protect a freed waiter. No scheduler lock spans a context switch or a call to user code.

### Stacks, ABI and Odin context

- Start with a configurable 256 KiB usable stack and a 64 KiB inaccessible lower guard on Linux amd64. Reserve virtual memory on demand, cap cached mappings per worker, and recycle only on the scheduler stack. At 10,000 live stacks this layout reserves about **3.05 GiB of address space** before metadata. Measure resident pages separately. A large unchecked frame can jump over a guard. Do not promise automatic stack growth.
- Isolate save, restore and first entry behind one out-of-line ABI boundary. Try an Odin naked procedure containing an assembly template first. Verify the emitted call, saved stack and return path, SysV callee-saved registers, floating-point control state, alignment and first-entry trampoline. Exercise nested calls and optimized builds. If the compiler cannot express this safely, use a minimal foreign `.asm` file imported by Odin. Detect or explicitly exclude unsupported shadow-stack configurations.
- Enter through a trampoline that installs the task's Odin context before calling user code. Keep stable runtime metadata outside the task stack. Preserve context changes across yields. Give each task a lazy, independent temporary arena and random state. Restore the scheduler context on return. Shared allocators, loggers and user pointers must be safe on the selected worker. Do not silently share the parent's temporary arena. Provide a task-aware arena checkpoint for long-lived tasks.
- Use typed argument and result storage with correct alignment. Keep casts inside private, paired generic entry adapters and the ABI boundary. Reuse wait nodes. Count allocations and forbid hidden allocations on the warmed-up switch, yield, park, wake and ready-channel paths.

## 3. I/O and other asynchronous work

| Work | First implementation | Later extension |
| --- | --- | --- |
| Timers and deadlines | Per-worker monotonic min-heap, timeout derived from the next expiry | Tune batching with measured timer latency |
| TCP and UDP | Nonblocking sockets, level-triggered epoll and eventfd per worker | Alternate completion backend |
| Regular files | Bounded workers for open, positional read/write, stat, sync and close | Native io_uring with completion tracking |
| Name lookup and synchronous libraries | Bounded blocking workers | Pluggable resolver |
| Long calculations | Separate bounded CPU workers | Cooperative algorithms may share scheduler workers |
| Streams | Borrowed, stable adapters for Odin `core:io.Stream` | Buffered protocols and TLS libraries above streams |

**Status.** Added after approval, process and pipe calls. The timer heap and the socket reactor are per runtime, not per worker. The reactor uses edge-triggered epoll, and it wakes through an eventfd. Positional file calls can use io_uring through `Options.enable_uring`. Pipes are nonblocking socketpairs, and `process_run` starts the child on the blocking pool. File, DNS and pool calls take absolute deadlines through `_until` variants. A queued job can be skipped only when a worker reaches it; a FIFO backlog can delay the return beyond the deadline or indefinitely. A started job drains before its call returns. Explicit socket deadlines bound parked time for readiness.

**Status.** The root package also has a Darwin preview backend for arm64 and amd64. Darwin sockets use nonblocking POSIX calls and one-shot `EVFILT_READ` and `EVFILT_WRITE` registrations in one kqueue reactor per runtime. `EVFILT_USER` wakes the reactor. Socket generations reject stale events after descriptor reuse, and `SO_NOSIGPIPE` is set per socket. Darwin file operations use the platform file backend. Cross-target checks and object builds pass on Linux. No native macOS execution is recorded, so this does not establish Darwin kernel behavior.

**Status.** Added after approval, `FS` supports native and custom whole-file providers through `read_file` and `async_read_file`, plus custom positional and batched reads through `read_file_at` and `read_files_at`. A callback gets a caller-owned path and allocator and runs on a blocking-pool worker. Synchronous `read_file` returns storage owned by the caller's task allocator. Async results use the heap and are freed by the scheduler if no future consumer claims them. The optional `containerfs` package provides a mapped read-only backing file and named ranges, with `async_mount` and `async_mount_child` variants. Child entry offsets are relative to a parent entry. A mounted child pins its parent until unmount, and an async child mount must await the parent's successful mount future first. `load` returns owned bytes, while `with_view` lends a zero-copy range only for its callback. See [the filesystem guide](FILESYSTEMS.md) and [`examples/virtual_files`](../examples/virtual_files).

### Explicit Linux io_uring ring

A caller may create a `Ring` with `ring_init`, issue positional `ring_read` and `ring_write`, then call `ring_close`. When kernel ring setup is unsupported, the same calls use the blocking pool. Ordinary file operations continue to use the blocking pool and sockets continue to use epoll. Neither API selects a `Ring` on its own, except that `Options.enable_uring` routes positional file reads and writes through the runtime's ring.

### Socket behaviour

Expose `listen_tcp`, `accept`, `dial_tcp`, `recv`, `send`, `send_all`, `recv_from`, `send_to` and `close`. Reuse Odin endpoint types. A socket has one owning poller, one pending reader and one pending writer. Return a busy error for a second operation in the same direction. Foreign workers route requests through the owner. The owner serialises syscalls, close and cancellation. A server may assign a newly accepted socket to the handler's worker before its first registration.

Attempt the nonblocking operation immediately. On would-block, arm the relevant interest and park. Readiness permits a retry. It does not guarantee transfer. Check the pending socket error after a nonblocking connect. Disable writable interest when there is no waiting writer. Preserve partial progress, handle EOF and distinguish a zero-length UDP datagram. Use per-send protection against SIGPIPE on Linux and per-socket `SO_NOSIGPIPE` on Darwin. Avoid process-wide signal changes.

On close, prevent new requests, unregister interest, retire requests and wake affected waiters. Tag events with a descriptor slot and generation so stale events cannot touch a newly reused file descriptor. Limit accepts and bytes per turn. Bound connections, pending requests, queued bytes and pool jobs. A full queue must park a producer on a cancellable capacity wait or return an explicit capacity error.

**Status.** The socket table size is set by `Options.max_sockets`, with a default of 4096. Linux uses edge-triggered epoll and eventfd. Darwin uses one-shot kqueue filters and an `EVFILT_USER` wakeup. Both use generation-checked handles and one reader and writer per socket. Darwin arm64 and amd64 pass cross-target checks and object builds on Linux, with no native macOS execution recorded. `send_all` writes at most 64 KiB per send chunk and yields between chunks. Accept batching limits are not built, and a socket is not handed to another worker. An empty TCP receive returns `(0, .None)` without parking; an empty UDP datagram remains valid.

### A connection handler

This proposed handler borrows a buffer from its own stack. It can wait repeatedly without creating a future for every packet. The surrounding accept loop limits concurrency and transfers socket ownership only after a successful `spawn`. If admission fails, the loop closes the socket.

```odin
echo :: proc(conn: w.TCP_Socket) {
    defer w.close(conn)
    buf: [4096]byte
    for {
        n, read_err := w.recv(conn, buf[:])
        if n > 0 {
            _, write_err := w.send_all(conn, buf[:n])
            if write_err != nil { return }
        }
        if read_err != nil || n == 0 { return }
    }
}
```

A successful ownership transfer also needs a cleanup path if the task is cancelled before its first instruction. Use a typed launch cleanup for the accepted socket, disarmed on entry when the handler takes responsibility. A task that has already started runs its normal defers.

### Buffer safety is the completion rule

**Once a waiting call returns, no backend may still read or write its borrowed buffer.** Readiness polling keeps user memory out of the kernel between socket attempts. A file job that has begun must finish before returning borrowed memory. Propagate partial progress even when cancellation races with an operation. Never silently replay an externally visible write.

A future io_uring backend must track the original request separately from its cancellation request. Keep payloads and identifiers live until the original completion and any auxiliary completions have been accounted for. Close late accepted sockets and release unclaimed resources. Preserve the readiness and file-pool paths for unsupported systems. Both backends must pass identical user-visible tests.

Why start with epoll here? The installed December SDK's `core:nbio.remove` suppresses the callback and submits cancellation asynchronously on Linux. The [published nbio reference](https://pkg.odin-lang.org/core/nbio/#remove) also describes a separate cancellation API for buffer operations. This SDK snapshot lacks that entry point. Depending on it would leave the runtime without a reliable per-request signal for buffer reuse. The [Linux epoll manual](https://man7.org/linux/man-pages/man7/epoll.7.html) also explains the stale event problem on close.

## 4. Channels, host integration, observability and shutdown

**Channels.** Typed `Chan(T)` supports rendezvous at capacity zero, bounded FIFO buffering, send, receive, try operations and close. After close, drain buffered values, then return a closed indication. Sending to a closed channel returns an error. Waiters use the same cancellation protocol as futures. Select runs across channel operations, timers and cancellation, with stable lock ordering, one winning claim and explicit loser removal. Ready-case order rotates. A value never transfers before its case wins. Provide task-aware mutexes, semaphores and wait groups on the same primitive.

**Status.** `chan_select` takes an absolute deadline, and a timed-out select returns `.Deadline`. Sync primitives have deadline variants. `chan_try_send` and `chan_try_recv` never block and are safe from any thread, so a host thread can feed a channel. Groups (`await_any`, `await_all` and `cancel_all`) were added after approval.

**Status.** Added after approval, for a host thread that is not a Weave worker. The host sends work into Weave with `chan_try_send`, which returns `.Busy` on a full buffer and keeps the value with the host. A `Dispatcher` carries completions back. The host attaches the dispatcher to its own thread and pumps it, Weave tasks post results with `then_on`, and callbacks run inside the pump. `examples/host_loop` shows the arrangement, with the runtime on a native thread and the host pumping from its main thread. `Dispatcher` is a bounded queue with attach, post, pump and close. `then_on` is built as a function and as a method. A post that finds the queue full returns `.Capacity` and queues nothing. A pending `then_on` holds one slot until its future completes. The wake hook runs only when a post turns an empty queue non-empty. A partial pump does not cause a later wake, so the host must keep pumping until the queue is empty. The README has the full rules.

**Observability.** Give each task an ID, parent, name, worker, creation site and current wait reason. Expose counts for queued, running and parked tasks, stack reservations, pool pressure, pending I/O, wake latency and timer slip. A diagnostic snapshot should explain a stalled join without requiring native stack unwinding. Report deadlock only with a consistent view of all workers, pending timers, work publishers, blocking jobs and I/O. Treat an inconclusive snapshot as diagnostic information.

**Status.** Snapshots, a bounded trace and opt-in deadlock detection exist. Task IDs, parents, status, wait reasons and deadlines are reported. Task names, creation sites and wake-latency measurements are not recorded.

**Shutdown.** Close admission, propagate cancellation on error or explicit stop, continue pumping pollers and inboxes, drain children and jobs, retire registrations, close handles, join workers and release pools. Every publisher reserves runtime lifetime before enqueueing. Retire wake sources only after all publishers are gone. Report work that exceeds a grace period. Never reclaim a live stack to meet a timeout.

**Status.** `request_shutdown` cancels the root and its descendants from any thread. `wait_shutdown_until` lets a host thread wait for the runtime to leave the registry, and it never kills workers or frees stacks. `run` waits for every task. There is no grace period and no report of stuck work.

## 5. What remains outside the first release

Moving live stacks between workers, transparent stack growth, preemption of arbitrary Odin code, recovery from fatal panics and interception of arbitrary blocking libraries require separate feasibility work. Windows x64 has a preview backend that still needs a native run and a completion-based socket path. Darwin has integrated arm64 and amd64 backends in preview, with native macOS execution still open. Linux arm64 and Darwin still need native validation before platform support claims. The public task and I/O contracts should survive those ports.

## 6. Implementation status

Recorded on 2026-12-26 against `dev-2026-12-nightly:709b1cf`. The status comes from the root package, the `tests/abi` suites, the examples and the manual checks listed in the [README](../README.md#verification). Partial and open rows are approved target work that is not finished.

| Area (section) | Status | Built | Differs or missing |
| --- | --- | --- | --- |
| Call shapes (1) | Built | `run`, `run_with_data`, `async` as method and function, `await`, `await_until`, `await_until_outcome`, `await_timeout`, `try_await`, `status`, `is_ready`, `is_cancelled`, `cancel`, `cancel_and_join`, `then_on`, `spawn`, `yield`, `check_cancel`, `sleep`, `cancel_children`, `blocking`, `cpu`, `blocking_until`, `cpu_until`, `blocking_until_outcome`, `cpu_until_outcome`, `await_any`, `await_all`, `cancel_all`, `request_shutdown`, `wait_shutdown_until` | `async_try` is not built. An `Error`-only procedure passed to `async` matches the value overload. |
| Typed futures (1) | Built | Generation-checked tokens, `.Invalid_Future` on reuse, cross-task use and aliases. Zero and stale handles are safe through free functions. | A refused launch allocates and frees its frame before storing the error. A method call on a zero handle crashes, because the handle has no procedure table. |
| Scope lifetime (1) | Built | Children join at scope end, errors propagate, and a failing scope cancels its children first | Borrowed locals still need the explicit join described above. |
| Explicit scopes (added) | Built | Public sync, reporting and async scope calls, six policies, child accounting, cancellation, concurrency limits and caller-owned outcome buffers are present in `scope.odin`, `scope_engine.odin` and `scheduler.odin`. Policy and lifetime tests plus `examples/scopes` pass the full Linux amd64 integration check. | None in this lane. |
| Cancellation (1) | Built | Sticky flag, checkpoints, interruptible waits, `cancel_children`, and cancellation before first dispatch | Joins and started pool jobs do not stop early, as the design allows. |
| Deadlines (1) | Built for the listed calls | Absolute deadlines on `await_until`, channel send and receive, `chan_select`, semaphores, fiber mutexes, wait groups, socket calls, pipe calls, `process_run`, file calls, `resolve_until`, `blocking_until` and `cpu_until`. `set_deadline_ns` gives a task a deadline that its children inherit. | `blocking_until` and `cpu_until` cannot tell a skipped job from one that ran late, and the `_outcome` variants can. `file_sync_until` can leave data unsynced when its call is skipped. |
| Stacks (2) | Built | Guarded mapping, 256 KiB default, 64 KiB guard, up to eight cached stacks per worker | Stack allocation happens at first dispatch. A failure reports `.Out_Of_Memory`. There is no admission reservation. |
| Stack switch and ABI (2) | Built on the NASM path | `fiber_linux_amd64.asm` assembled by NASM, with the `tests/abi` suites. The arm64 switch has 8 ABI tests that pass under qemu. | The inline assembly probes did not produce a usable switch, so the foreign file is the shipped path. |
| Context and temporary arena (2) | Built | Context and independent random state survive yields. Each task has a lazy 64 KiB-minimum arena. | No checkpoint API. |
| Scheduling and pinning (2) | Built | Worker-local fresh queues with round-robin placement. Idle workers steal unstarted tasks only. Resumptions stay on the owner. | No stack admission reservation. |
| Spare workers and blocking regions (2) | Built | `Options.spare_workers`, `enter_blocking` and `leave_blocking` | The contract relies on the caller. A task that returns inside a region is reported as `.Invalid`. |
| Wait protocol (2) | Built | `wait_begin`, `wait_park` and `wait_wake` with generations | The allocation-free warm path has not been measured. |
| Timers (3) | Built per runtime | A min-heap per runtime serves `sleep` and deadlines | Not per worker. |
| Sockets (3) | Integrated preview | Linux has nonblocking sockets, edge-triggered epoll, one reader and one writer, generation-checked handles, and a configurable socket table. Darwin arm64 and amd64 have nonblocking POSIX sockets, one-shot kqueue, per-socket `SO_NOSIGPIPE`, and generation-checked handles. | One reactor per runtime, not per worker. Darwin has cross-target checks and object builds only, with no native macOS execution recorded. No cross-thread routing or accept handoff. Accept batching limits are not built; `send_all` yields between 64 KiB chunks. |
| Files and DNS (3) | Built | Bounded blocking pool, one operation at a time per file, `file_stream`, `close_file_cleanup`, `_until` deadline variants, positional io_uring calls with `Options.enable_uring`, and native or custom `FS` providers through `read_file`, `read_file_at` and `async_read_file` | Pool sizes are configurable. Pool saturation has not been measured. The optional mapped `containerfs` package has its own lifecycle and ownership contract in the filesystem guide. |
| CPU jobs (3) | Built | A separate `cpu` pool sized by `Options.cpu_workers`, with `cpu_until` and `cpu_until_outcome`, which reports whether the job ran | `cpu_until` alone does not say whether the job ran. |
| Processes and pipes (3, added) | Built | `pipe_make`, `pipe_read` and `pipe_write` with deadlines, and `process_run` with an output limit and a deadline | Not part of the approved design. |
| Windows amd64 preview (2, 3) | Partly built | Per-task `CreateFiberEx` fibers on worker threads, pool-backed file operations, opt-in IOCP for native FS disk handles, `DnsQuery` through `core:net`, pipes and `process_run` with a handle list, and nonblocking sockets that retry every 2 ms. | No native Windows run is recorded. Sockets have no completion-port path. No Windows ring and no CPU affinity. See [Windows](WINDOWS.md). |
| Darwin arm64 and amd64 preview (2, 3) | Cross-target checked | Root fiber, file and socket backends, with kqueue readiness and generation-checked socket handles. | Cross-target and object checks ran on Linux. Native macOS execution is not recorded. See [Darwin](DARWIN.md) and the [`scripts/check-darwin.sh`](../scripts/check-darwin.sh) workflow. |
| io_uring backend (3, 4) | Partly built | Caller-owned `Ring` with `ring_init`, `ring_read`, `ring_write`, `ring_close` and `_until` forms, plus positional file calls with `Options.enable_uring` | Sockets use epoll. Completion-based socket I/O is not built. |
| Channels (4) | Built | Rendezvous and buffered channels, close, try operations, and `chan_select` with a default case and a deadline | None. |
| Sync primitives (4) | Built | Semaphore, fiber mutex and wait group, with deadline variants | None. |
| Groups (added) | Built | `await_any`, `await_all` and `cancel_all` over slices of handles from one task | A slice that still holds a consumed winner must be rebuilt before a later group call. |
| Host integration (added) | Built | `Dispatcher` with attach, post, pump and close. `then_on` as a function and a method. `chan_try_send` from a host thread. `examples/host_loop`. | The allocator captured by `dispatcher_init` must be safe on all producer threads and the pump thread, and live until destroy. The wake hook fires only on an empty-to-non-empty post; a host must keep pumping until the queue is empty. |
| Observability (4) | Partly built | `runtime_snapshot` with task IDs, parents, status, wait reasons, deadlines and counters. A bounded trace and opt-in deadlock detection. | Task names and creation sites are not recorded. |
| Shutdown (4) | Partly built | Scope drain, workers exit when no task is live, pools and reactor close, `request_shutdown` and `wait_shutdown_until` | No grace period and no report of stuck work. A task parked forever stalls `run`. |
| Error classes (4) | Built | The `Error` enum, including `.Deadlock`, with the meanings in the [API reference](API.md#errors) | None. |
| Buffer completion rule (3) | Built for sockets, pool calls and ring calls | Socket syscalls run inside the waiting call. Pool jobs finish before their call returns. Ring buffers stay borrowed until completion, including after cancellation. | Completion-based socket I/O is not built. |
