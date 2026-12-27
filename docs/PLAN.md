# Implementation and testing plan

[Overview](../README.md) · [Design](DESIGN.md)

This is the original development plan. See [milestone status](#milestone-status) for progress and the [API reference](API.md) for current behavior.

## Target and evidence

Set `WEAVE_ODIN` to the compiler executable. Compare its version with [the pin](../odin-version.txt) and check `odin root` before comparing results.


The compiler and core-library observations below were checked against that snapshot. Paths are relative to the SDK root. Each row names what remains to verify.

| Evidence | What to verify |
| --- | --- |
| `core:sys/posix` supplies Darwin sockets and `core:sys/kqueue` supplies Darwin kqueue events. The root package has Darwin socket and filesystem backends, fiber switches, and `scripts/check-darwin.sh`. | Check and object-build both Darwin targets with the pinned SDK. Run the suite on native macOS before claiming runtime or kernel behavior. |
| `base/runtime/udivmod128_amd64.odin:5` uses an asm template. `base/runtime/entry_unix.odin:38` imports a standalone assembly file. | The [Odin assembly guide](https://odin-lang.org/docs/inline-asm/) documents templates. Test the switch boundary and inspect machine code in both build modes. |
| `core/slice/slice.odin:577` infers a callback's result type. `core/thread/thread.odin:412` takes typed procedure data. | Compile the six combinations of zero or one argument with void, value or value-plus-error returns. Check literal inference, overload selection, large aligned values and `or_return`. |
| `base/runtime/core.odin:537` describes context fields. `base/runtime/default_temporary_allocator.odin:54` checks the default thread-local arena. | Park two tasks with live temporary data, reset one arena and check the other. Verify nested context changes, logging and arena checkpoints. |
| `core/sys/linux/sys.odin:2822` and `core/sys/linux/sys.odin:3113` expose epoll and eventfd. `core/time/time_linux.odin:30` implements monotonic ticks. | Exercise an empty poller, remote wake, timer expiry, interruption and descriptor reuse. |
| `core/nbio/nbio.odin:183` documents silent removal. `core/nbio/impl_linux.odin:444` queues a cancel request. `core/sys/linux/uring/ops.odin:403` exposes asynchronous cancellation. | Test normal completion before and after cancellation, an already running request, a full submission ring and safe shutdown. |

## Milestones and exit tests

### 0 · Compiler and operating system probes

Verify the installed compiler, API examples and callback inference. Try the inline assembly boundary, disassemble it, then exercise two stacks with integer, floating-point and nested-call canaries. Inspect alignment, saved state and bootstrap behaviour. Exercise the fallback when needed. Check stack guards in a subprocess. Record what the nightly accepts and which ABI path ships. Do not depend on unverified stack switching.

### 1 · One worker, real futures

Integrate `run`, zero- and one-argument `async`, `await`, yield, timers, scope cleanup and cancellation. Test completion before registration, while switching and after parking. Hold a completed result while rapidly recycling the producer's stack. Test alias reuse, early return, cancellation before start, invalid handles, nested calls and allocation failure. Confirm that user defers run and all task slots return to baseline.

### 2 · The first useful service

Build TCP and UDP operations, bounded file and DNS jobs, and stream adapters. On one scheduler worker, stall client A mid-read, complete client B's echo and a file read, and observe a timer. Cancel A and immediately reuse its buffer. Check for late writes, lost wakeups, leaked handles and busy polling. Include short writes, EOF, failed connect, queue saturation, zero-length datagrams and close during a wait.

### 3 · Multicore scheduling and coordination

Add worker creation, cross-thread dispatch, bounded CPU jobs, channels and task-aware synchronization. Verify with barriers that two workers execute concurrently, that a started task remains pinned, and that an idle worker can claim new work. Exercise simultaneous cancellation, wake and stop. Repeatedly start and drain a runtime with active network and pool work. Run a three-stage channel pipeline across workers. Add select with duplicate channels, competing sends, timeout, close and losing-case cleanup.

### 4 · Native completions and release testing

The caller-owned `Ring` exposes `ring_init`, `ring_read`, `ring_write` and `ring_close`. Unsupported native setup falls back to the blocking pool. `Options.enable_uring` routes positional file reads and writes through the runtime's ring. Sockets do not use it. Keep verifying completion after cancellation, partial transfers and close-before-completion before considering broader integration.

Run ordinary correctness tests in debug and optimized modes. Use deterministic barriers, injected failures, a fake clock and a controlled poller. Gate on no leaked registrations, tasks, mappings or descriptors. Verify compatible stack-switch instrumentation before relying on sanitizer results.

Measured single-worker yield round trips, spawn and join, parked children, one million `yield()` calls, timer latency and runtime cycles are recorded in [BENCHMARKS](BENCHMARKS.md). A separate functional check held, echoed and joined 10,000 idle TCP clients on one worker. Burst traffic, resident versus reserved memory, allocation counts, throughput and broader latency measurements remain proposed; no figures for those workloads are recorded.

**Status.** Single-worker figures for yield round trips, spawn and join, parked children, timer latency and repeated runtime cycles are in [BENCHMARKS](BENCHMARKS.md), with the conditions and limits of that run.

## Milestone status

Recorded against the pinned compiler on 2026-12-26. Current evidence is in the [README verification section](../README.md#verification).

Release evidence.

- 10,000 simultaneous loopback TCP connections were held idle, one of them echoed, and all of them joined on one worker. This is `examples/idle_clients` with its default count.
- Under QEMU ARM64, the integrated check passed all 12 example runs. Root debug and speed each passed 163 tests in five runs at 16 threads. Native AArch64 hardware is untested. A prior hang was in a FIFO open test that used a fixed 20 ms wait before cancellation; it now gates on `runtime_snapshot(.Pool_Job)`. The queued-expiry fixture is deterministic. The earlier cause is plausible but not proven.
- The Windows amd64 preview backend is in the root package. Under Wine, 190 root tests, 14 consumer tests and 7 host-loop tests pass in debug and speed modes; the selected examples and the `ports/windows` IOCP round trip also run successfully. Native Windows remains untested.

| Milestone | Status | Built | Open |
| --- | --- | --- | --- |
| 0 · Probes | Largely done | The NASM switch ships. The `tests/abi` suites run in debug and speed modes. The inline assembly probes in `probes/abi/` did not give a usable switch. | Record the accepted nightly constructs in one place. Sanitizer-compatible instrumentation has not been checked. |
| 1 · One worker, real futures | Built | Futures with method and free forms, `run`, cancellation, scope cleanup, early-return draining, timed joins with `await_until`, `await_until_outcome` and `await_timeout`, plus `try_await`, `status`, `is_ready` and `is_cancelled`. | Keep the completion, allocation failure, invalid-handle and early-return cases covered as the runtime changes. A method call on a zero handle crashes. The README documents the free forms for that case. |
| 2 · First useful service | Demonstration built | `examples/service` on one and four workers. Files and DNS through the pools, with `_until` deadline variants. Native and custom `FS` reads, batch positional reads, and async read-only container mounts. Linux TCP through epoll and Darwin TCP and UDP through kqueue in the integrated preview. Groups with `await_any` and `await_all`. | Pool saturation has not been measured. Darwin has no native macOS run recorded. `send_all` yields between 64 KiB chunks; accept batching limits are not built. |
| 3 · Multicore and coordination | Partly built | Two pinned workers run in parallel. Fresh tasks are stolen from other workers, with a direct steal test in `scheduler_test.odin`. Channels, select with deadlines, sync primitives with deadlines, spare workers and blocking regions. `examples/pipeline` runs the three-stage shape. A host-thread bridge with `chan_try_send`, `then_on` and a dispatcher runs in `examples/host_loop` and `examples/ui_queue`. The host loop starts its runtime with `run_with_data`. Deadlock detection and tracing are opt-in. | Per-worker timers, inboxes and pollers are not built. Timers and sockets use one heap and one reactor per runtime. A host must keep pumping a dispatcher until it is empty, because the wake hook fires only on an empty-to-non-empty post. |
| 4 · Native completions and release | Partly built | The explicit `Ring` API, with `ring_read_until` and `ring_write_until`. Positional file calls through `Options.enable_uring`, with pool fallback. | Sockets do not use io_uring. More partial-transfer and close-before-completion cases remain. Benchmark figures are in [BENCHMARKS](BENCHMARKS.md), measured on one worker. Multi-worker scaling and high-count TCP are not measured. |
| Windows amd64 preview | Partly built | Native fibers per task, pool-backed file operations, opt-in IOCP for native FS disk handles, `DnsQuery` through `core:net`, pipes, and `process_run` with a handle list. Sockets retry nonblocking calls every 2 ms. See [Windows](WINDOWS.md). | No native Windows run is recorded. Sockets have no completion-port path. No Windows ring, and no CPU affinity. |
| Darwin arm64 and amd64 integrated preview | Cross-target checked | Root file and socket backends, one kqueue reactor per runtime, and target-specific fiber switches are present. The cross-target checks and object builds run through `scripts/check-darwin.sh` or the pinned Odin compiler. | Checks and test object builds on Linux do not execute tests or validate Darwin kernel behavior. No native macOS execution is recorded. See [Darwin](DARWIN.md) and [`scripts/check-darwin.sh`](../scripts/check-darwin.sh). |

The open items overlap with [open items](API.md#open-items) in the API reference.
