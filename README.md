# Weave

Weave is a cooperative task runtime for Odin. Start work with `async` and collect a typed result with `->await()`. When a socket read has to wait, Weave parks the task with its call stack intact. The worker can run another task until the data arrives.

[Quick start](#quick-start) · [API reference](docs/API.md) · [Recipes](docs/RECIPES.md) · [Runtime](docs/DESIGN.md) · [Examples](examples/) · [Filesystems](docs/FILESYSTEMS.md) · [Benchmarks](#performance) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagram/schedule@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/diagram/schedule.light@2x.png">
  <img src="docs/diagram/schedule@2x.png" width="100%" alt="Task A waits for a socket read while task B runs on the same worker. After B yields, A resumes.">
</picture>

## Quick start

Use the [pinned Odin compiler](odin-version.txt) with its matching SDK. The tested build is `dev-2026-12-nightly:709b1cf` ([compiler source](https://github.com/odin-lang/Odin/tree/709b1cf510c95f4890976aae2f57e06e2efde230)). Linux amd64 also needs NASM on `PATH`. See [platform support](#platform-support) for other targets.

```sh
git clone https://github.com/hectormiguel1/weave.git
cd weave
odin version
odin run examples/hello
```

The program prints `42`. Here is the complete [hello example](examples/hello/main.odin).

```odin
package main

import "core:fmt"
import "core:os"
import w "../.."

answer :: proc() -> int {
	return 40 + 2
}

app :: proc() -> w.Error {
	value := w.async(answer)->await() or_return
	fmt.println(value)
	return .None
}

main :: proc() {
	if err := w.run(app); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
```

To use Weave in your own project, put the checkout alongside your application directory and change the import to `import w "../weave"`. Run `odin run app` from the directory that contains both `app/` and `weave/`.

## Overlap two file reads

A chained await is convenient when you need the answer immediately. To overlap independent reads, launch both before you join either one. The [read_pair example](examples/read_pair/main.odin) runs on a single scheduler worker. File jobs run on the blocking pool. This example adds `import "base:runtime"` and `import "core:time"` to the imports above.

```sh
odin run examples/read_pair
```

```odin
app :: proc() -> w.Error {
	deadline := w.deadline_after(2 * time.Second)
	version := w.async_read_file("odin-version.txt", deadline_ns = deadline)
	license := w.async_read_file("LICENSE", deadline_ns = deadline)

	// Both joins run even if the first read fails. Errors can carry partial data.
	a, a_err := version->await()
	defer delete(a, runtime.heap_allocator())
	b, b_err := license->await()
	defer delete(b, runtime.heap_allocator())
	if a_err != .None { return a_err }
	if b_err != .None { return b_err }

	fmt.println("Compiler pin and license:", len(a) + len(b), "bytes")
	return .None
}
```

Both reads share one absolute deadline. Each result owns its bytes, including any partial data returned with an error. That is why this example registers cleanup before inspecting either error. An OS call already in progress can outlast the deadline.

For a custom filesystem, pass a `w.FS` as the second argument to `async_read_file`. The same call can read [a generated file](examples/virtual_files/main.odin) or [a compressed member inside another archive](examples/compressed_pack/main.odin). For repeated reads from a mapped container, see [when to borrow a view](docs/FILESYSTEMS.md#picking-a-read-path).

## Decide what a group should do on failure

A scope owns the work its body launches. The default policy cancels siblings on the first failure. Use `.Wait_All` when every child should finish, for example when checking a set of inputs and reporting all errors.

```odin
child :: proc(value: int) -> w.Error {
	if value == 3 { return .IO }
	return .None
}

work :: proc(value: int) -> w.Error {
	_ = w.async(child, value)
	_ = w.async(child, value + 1)
	return .None
}

app :: proc() -> w.Error {
	report, err := w.scope_report(work, 3, {policy = .Wait_All})
	fmt.println(report.succeeded, "succeeded,", report.failed, "failed")
	return err
}
```

Here the child given `3` fails with `.IO`. The other succeeds. The [runnable version](examples/scopes/main.odin) checks both outcomes, repeats the failure under `.Supervisor`, then starts a successful asynchronous scope.

```sh
mkdir -p build
odin build examples/scopes -out:build/scopes
./build/scopes
```

<img src="docs/assets/scopes.png" width="720" alt="Terminal showing Wait_All with one success and one IO failure, Supervisor isolating that failure, and async_scope with two successes.">

| If the caller needs | Use |
| --- | --- |
| The first failure to stop sibling work | `.Fail_Fast` |
| Every result, even after a child fails | `.Wait_All` with an `errors` slice |
| One answer from competing requests | `.First_Complete` or `.First_Success` |
| A minimum number of successes | `.Quorum` with `quorum` set |
| Child failures in the report while the body decides the return error | `.Supervisor` |

A decision can trigger cancellation immediately. The scope still joins the children before it returns. See [scope lifetime](docs/API.md#scope-lifetime) for timeouts, limits and nested scopes.

## Working with a host loop

For a UI, attach a dispatcher to the UI thread and run Weave on a background thread. Submit work with `chan_try_send`, handle `.Busy` on the host, and call `then_on` from the task that owns the future. The callback runs when the UI thread pumps the dispatcher. The [host loop](examples/host_loop/README.md) shows how to handle backpressure and shut down the runner.

The diagram shows one completed request. The host can keep pumping events while the job runs.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagram/host-loop@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/diagram/host-loop.light@2x.png">
  <img src="docs/diagram/host-loop@2x.png" width="100%" alt="The UI submits work through a channel. A Weave task posts the result to a dispatcher. The UI pumps the dispatcher and runs the callback.">
</picture>

## Examples

Run these commands from the repository root. The [example index](examples/README.md) also covers tracing, load tests, and the expected failure cases.

| Command | What to look for |
| --- | --- |
| [`odin run examples/futures`](examples/futures/main.odin) | A timed wait leaves the handle available for another join. |
| [`odin run examples/fan_in`](examples/fan_in/main.odin) | Collect the first completion, then drain the remaining handles. |
| [`odin run examples/service`](examples/service/main.odin) | A loopback echo, a timer, a file read and a cancelled socket read share one worker. |
| [`odin run examples/pipeline`](examples/pipeline/main.odin) | A bounded channel fills when its consumer stalls. The upstream stage reaches its deadline. |
| [`odin run examples/host_loop`](examples/host_loop/main.odin) | Verify that each callback runs once on the host thread. |
| [`odin run examples/nested_pack`](examples/nested_pack/main.odin) | Mount a child archive and read an entry through the parent's mapping. |

The pipeline deliberately stalls its second run. The number of items delivered before the deadline can vary.

<img src="docs/assets/pipeline.png" width="660" alt="Terminal showing 32 items delivered normally, then 12 delivered before the stalled pipeline stops with Deadline.">

## Before deploying

- **Keep borrowed storage alive.** Launch arguments are shallow copies. Join every task using a local buffer before that buffer leaves scope. The implicit drain runs after the task body returns.
- **Join once.** Copies of a future share one result. Only its owner can consume it. `await_until_outcome` tells you whether a child returned `.Deadline` or the wait itself expired. [Future ownership](docs/API.md#future-methods)
- **Bound the work.** A concurrency limit controls how many children start. Pending children still occupy task slots. Handle `.Capacity` and size the pools for your workload. [Runtime options](docs/API.md#runtime-options)
- **Keep workers available.** Long loops should yield for fairness and check cancellation to stop promptly. Use `w.blocking` for synchronous libraries and `w.cpu` for compute-heavy jobs. [Pool behavior](docs/API.md#pools)
- **Plan for shutdown.** Cancellation is cooperative. Keep buffers and handles alive through the final join. A host can request shutdown, bound its wait, and inspect what remains with `runtime_snapshot`. [Shutdown](docs/API.md#shutdown-from-a-host-thread)

## Performance

The following Linux amd64 measurements use a warm 4 KiB file. Keeping the file open avoids repeated open and close work. The future case launches and joins one read at a time, so it measures the cost of a single call.

![Median time per warm read across 51 processes. An open-handle read took 1.13 microseconds, a whole-file read 5.11 and a whole-file future 5.01.](docs/assets/reads.svg)

The second benchmark measures the whole group, including launch and the final join. A single worker lets the parent cancel the children before any of them starts. Running jobs can take longer to drain.

![Median admission, cancellation and join time for groups of 64, 512 and 2048 children was 16.37, 126.31 and 504.26 microseconds respectively.](docs/assets/drain.svg)

These samples came from a shared Intel Core Ultra 9 386H host. The medians do not measure tail latency. [Run the benchmarks and inspect the raw samples](benchmarks/sample/README.md) · [Other measurements](docs/BENCHMARKS.md)

## Platform support

| Target | Verification | Notes |
| --- | --- | --- |
| Linux amd64 | Native debug and optimized suites | NASM, epoll, optional io_uring for positional file I/O |
| [Linux arm64](docs/ARM64.md) | Debug and optimized suites under QEMU | Native hardware remains unverified. |
| [Windows amd64](docs/WINDOWS.md) | Windows executables tested under Wine | Native fibers. Socket readiness uses polling. Native Windows validation is pending. |
| [macOS arm64 and amd64](docs/DARWIN.md) | Cross-compiled and linked on Linux | Native execution, kqueue and stack guards still need validation on a Mac. |

## Verification

On Linux amd64, point `WEAVE_ODIN` at the pinned compiler executable in its SDK directory. The check script builds a snapshot, runs debug and optimized tests and builds the examples.

```sh
export WEAVE_ODIN="$(command -v odin)"
scripts/check.sh
STRESS_RUNS=3 scripts/stress.sh
```

Read the [runtime design](docs/DESIGN.md), [known limitations](docs/API.md#runtime-limits), and [stack notes](docs/STACKS.md) before changing scheduler or platform code.

## Development and contributions

[Hector R.](https://github.com/hectormiguel1) designed Weave’s architecture, made the engineering decisions and guided development through review and feedback. Large language models generated the code under his direction.

We welcome human-written, AI-assisted and AI-generated contributions, including bug reports, tests, documentation and code. The [contribution guide](CONTRIBUTING.md) explains how to report a problem, run checks and submit a change.

## License

[MIT](LICENSE) © 2026 Hector R.
