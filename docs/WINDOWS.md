# Windows amd64 preview

The root package has a Windows amd64 preview backend. It is compiled only for `windows_amd64`. No native Windows run is recorded in this repository, so behavior on a real Windows machine is unverified. Runs under Wine are listed in [Verification under Wine](#verification-under-wine). The standalone primitives in `ports/windows` are a separate prototype, and the runtime does not use them.

## Files

| File | Role |
| --- | --- |
| `fiber_windows_amd64.odin` | Worker thread conversion, one fiber per task, switch and delete. |
| `files_windows.odin` | Positional overlapped file transfers and Win32 error mapping. |
| `file_port_windows.odin` | Optional disk completion port and pump for native FS handles. |
| `net_windows.odin` | Generation-checked sockets over nonblocking Winsock. |
| `proc_io_windows.odin` | Pipes and `process_run`, started with a handle list. |
| `*_windows_test.odin` | Tests for these backends. The fiber test builds only for `windows amd64`. |
| `ports/windows/` | Standalone fiber and IOCP primitives, with an overlapped-read sample. |

Windows files carry `#+build windows`, and the fiber file uses the `_windows_amd64` filename suffix. Shared scheduler code selects the Windows paths with `when ODIN_OS == .Windows`.

## Scheduler and fibers

- A worker converts its thread with `ConvertThreadToFiberEx` and `FIBER_FLAG_FLOAT_SWITCH`. A failed conversion is a startup error for the runtime. The worker's thread fiber is the scheduler context. `ConvertFiberToThread` restores the thread at worker exit, after its task fibers are gone.
- A task gets a fiber from `CreateFiberEx` on its first dispatch. Commit size is zero. The reserve is `Options.stack_size`, or 256 KiB when that value is below 64 KiB. The scheduler deletes the fiber after the task reaches its terminal state. This backend has no per-worker stack cache.
- **Pinning.** Pinning is a Weave scheduling policy and applies on every platform. A task stays on the worker that first dispatches it, and its resumptions run there. The Linux backend follows the same policy, as described in the [scheduling reference](API.md#scheduling). The pin chooses only the owning worker. The runtime does not call `SetThreadAffinityMask`, so the OS chooses the CPU for each worker thread.
- **Guards.**
  - `fiber_task_start` and `task_trampoline` end by switching back to the worker fiber, then loop. A task fiber never returns into the Win32 start routine.
  - `fiber_switch` asserts a live destination.
  - `DeleteFiber` runs only from the scheduler, after the task has switched back.
  - Worker conversion is closed on the thread that opened it, after the worker loop stops.
  - Timer waits are clamped to between 1 ms and 0xFFFFFFFE ms, so a long wait cannot wrap to an immediate one.
  - Guard pages come from the Windows reservation. This path maps no guard region of its own, while the Linux backend maps a 64 KiB `PROT_NONE` guard.

## Blocking pool and asynchronous I/O

Blocking pool work and asynchronous I/O are separate on this backend.

- By default sequential file calls, positional file calls, DNS lookups, and process launch and cleanup run on the blocking pool. Each Win32 call on a pool thread waits for its own completion, so that thread is occupied until the call returns. `process_run` polls captured output cooperatively on the scheduler.
- Positional file calls pass a file offset in an `OVERLAPPED` structure, one call per chunk of up to 1 GiB. The overlapped structure carries the offset only. This is the default pool-backed path. Native FS disk handles can opt into IOCP.
- Sockets and pipes do not use the pool. Sockets use nonblocking calls with a retry deadline. Pipes poll with 1 ms waits.

## Sockets

Sockets use nonblocking Winsock. A call that would block parks the task with a 2 ms retry deadline, then retries the call. Close wakes a waiter at once. Cancellation and deadlines are checked on each wake. A socket takes one reader and one writer at a time. A second waiter in the same direction returns `.Busy`.

## Differences from Linux

- No completion port or overlapped socket path is used. The Linux epoll reactor has no counterpart in this backend.
- A parked socket retries every 2 ms. The retry interval is a deadline, and a wake can come later than that under load. Retry latency may therefore exceed 2 ms, and readiness can be seen later than 2 ms after it happens. Idle connections also cost periodic wakeups.
- No Windows measurements for idle connections, throughput or latency are recorded. The figures in [benchmarks](BENCHMARKS.md) come from Linux.

## Files and DNS

With `Options.enable_iocp = true`, native `fs->open` uses overlapped disk handles. A runtime owns one completion port and pump thread. Each accepted operation keeps its packet and buffer through the final wake. Cancellation waits for completion. See the [API guide](PERFORMANCE_API.md). The separate `open_file` API refuses the Windows `.Non_Blocking` flag.

Sequential calls run `core:os` reads and writes on the blocking pool. Positional calls issue one overlapped `ReadFile` or `WriteFile` per chunk, up to 1 GiB, on the blocking pool. The file pointer is saved before each positional call and restored after it. A zero-byte read is end of file, and a zero-byte write is `.IO`. `Options.enable_uring` is accepted and ignored, because `POOL_NATIVE_RING_SUPPORTED` is false here. Win32 errors map to `Error` values, and a code with no close match becomes `.IO`.

`resolve` and `resolve_until` run on the blocking pool. The lookup uses `DnsQuery` through the pinned `core:net`. Only IP literals are guaranteed to resolve without network access on every platform. Names such as `localhost` depend on the Windows resolver configuration, which this preview does not check. Linux reads `/etc/hosts` first.

## Pipes and processes

- `pipe_make` returns a named pipe pair. The server end is created with `FILE_FLAG_FIRST_PIPE_INSTANCE` and rejects remote clients. The client end is overlapped.
- `pipe_read` checks `PeekNamedPipe` and calls `ReadFile` only for buffered bytes. It sleeps 1 ms between empty checks, so it never blocks the worker.
- `pipe_write` polls an overlapped write every 1 ms. A deadline or cancellation cancels the pending write and drains it before returning. A write after the reader closed returns `.Closed`.
- `process_run` runs `CreateProcessW` on the blocking pool, with no shell. Stdout and stderr go to anonymous pipes, and stdin is `NUL`. A handle list limits the child's inherited handles to those three. Arguments follow `CommandLineToArgvW` quoting rules. The child inherits the caller's environment.
- On a deadline or cancellation, `TerminateProcess` kills the direct child. A grandchild that holds the pipes cannot hang the call. Output that a grandchild writes later is not captured.

## Relation to `ports/windows`

`ports/windows` holds a fiber wrapper and an IOCP helper. The runtime uses neither. The IOCP helper completes one overlapped file read, and `roundtrip.odin` checks that read against a fixture. Run it from the repository root with this command.

```powershell
odin run ports/windows -target:windows_amd64
```

The fixture is `ports/windows/roundtrip/payload.bin`.

## Native setup and checks

Requirements are these.

- Native Windows amd64. The script stops on any other platform.
- The pinned compiler named in `odin-version.txt`. Its `odin.exe` must sit in the SDK root that holds `core` and `base`.
- `WEAVE_ODIN` set to that `odin.exe`, or `odin` on PATH when `WEAVE_ODIN` is unset. The script checks the version and `odin root` before it runs anything.
- No NASM. The Windows backend uses the Win32 Fiber API, and the script does not call `scripts/with-nasm.sh`.
- Linking steps use the compiler's default linker. The script passes no `-linker` option.

Run this from the repository root in PowerShell.

```powershell
$env:WEAVE_ODIN = 'C:\SDK\Odin\odin.exe'
powershell -ExecutionPolicy Bypass -File scripts\check-windows.ps1
```

For optional overrides, set `$env:WEAVE_SKIP_EXAMPLES = '1'` to skip the examples. `T_CHECK`, `T_BUILD`, `T_TEST_DEBUG`, `T_TEST_SPEED`, `T_EXAMPLE` and `T_EXAMPLE_RUN` set the seconds allowed per step.

The script runs these steps on a snapshot of the tree, which excludes `.git` and `.tools`.

1. Compiler pin.
2. `check .` and an object build for `windows_amd64`.
3. Root tests in debug and speed.
4. `tests/consumer` and `tests/host_loop` in debug and speed. A package with no tests fails.
5. The examples selected in `scripts/check-windows.ps1`, each checked, built and run from the snapshot root. `service` also runs with 2 workers.

Exit status 0 means every step passed. 1 means a step failed, and 2 means a setup error. Logs go to a work folder under `.tools\tmp` and are removed on exit. A failed step prints the last 40 lines of its log.

## Running examples and programs

The Linux commands use `scripts/with-nasm.sh "$ODIN" build`. On Windows, the same build runs without the wrapper. Run it from the repository root, because `examples/service` reads `README.md`.

```powershell
New-Item -ItemType Directory -Force build | Out-Null
& $env:WEAVE_ODIN build examples\service -out:build\service.exe
build\service.exe
build\service.exe 2
```

Your own program builds the same way, for example `& $env:WEAVE_ODIN build path\to\app -out:build\app.exe`.

## Cross-validation

Cross-validation of the Windows amd64 target runs through `scripts/check-windows.sh`. Its toolchain setup is described in [WINDOWS_TOOLCHAIN.md](WINDOWS_TOOLCHAIN.md). Cross-validation does not replace the native run described above.

## Verification under Wine

The full root suite passed 190/190 tests under Wine on 4 test threads, including 29 shared socket tests. `tests/consumer` passed 14/14 tests, and `tests/host_loop` passed 7/7. The futures example, file read and EOF checks, and scope tests also passed. The standalone IOCP roundtrip sample ran successfully with its required linker libraries. These are Wine runs, not native Windows runs.

## Open items

- No native Windows run is recorded. A passing native run of `scripts/check-windows.ps1` is the evidence still needed.
- Sockets have no IOCP path and wake on a 2 ms retry. Retry latency may exceed 2 ms.
- IOCP is opt-in for native FS disk handles. The original File API and whole-path loads still use the blocking pool.
- Each task creates and deletes a fiber. That cost is not measured.
- Local DNS names and the Windows resolver configuration are unchecked.
- Workers have no CPU affinity.
