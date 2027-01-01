# Weave

Weave is a cooperative task runtime for Odin. Start work with `async` and collect a typed result with `->await()`. When a socket read has to wait, Weave parks the task with its call stack intact. The worker can run another task until the data arrives.

[Quick start](#quick-start) · [Documentation](https://hectormiguel1.github.io/weave/) · [API reference](docs/API.md) · [Generated API](docs/reference/index.md) · [Recipes](docs/RECIPES.md) · [Runtime](docs/DESIGN.md) · [Examples](examples/) · [Filesystems](docs/FILESYSTEMS.md) · [Benchmarks](docs/BENCHMARKS.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagram/schedule@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/diagram/schedule.light@2x.png">
  <img src="docs/diagram/schedule@2x.png" width="100%" alt="Task A waits for a socket read while task B runs on the same worker. After B yields, A resumes.">
</picture>

## Quick start

Use the [pinned compiler](odin-version.txt) and its matching SDK. On Linux amd64, install NASM. Other targets have their own [build instructions](#platform-support).

```sh
git clone https://github.com/hectormiguel1/weave.git
cd weave
odin version
odin run examples/hello
```

[hello](examples/hello/main.odin) starts one task and waits for it immediately. It prints `42`. To overlap work, keep the future and launch another task before you call `await`.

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

## Choosing an import

The root package includes the task and I/O APIs used in the examples. If a file only handles one part of the job, you can import that package directly. For example, a progress panel can import `"../weave/streams"` and accept a `streams.Source(Progress)` from a producer that uses `w.source`.

| Package | Use it for |
| --- | --- |
| [tasks](tasks/) | Starting work and collecting results |
| [streams](streams/) | Bounded channels, stream endpoints and host callbacks |
| [files](files/) | Reading files and working with filesystem providers |
| [net](net/) | Network connections and data transfers |
| [memory](memory/) | Sharing byte leases and reusing buffers |
| [containerfs](containerfs/) and [archivefs](archivefs/) | Mounting containers and archives |

The first four packages refer to the same procedures and types as the root. Splitting imports across files doesn't create a second runtime. A future still has one result to consume, and a copy of a blob still shares the original lease.

## Overlap two file reads

Launch both reads before waiting for either result. The [read_pair example](examples/read_pair/main.odin) uses one scheduler worker and runs the file jobs on the blocking pool. It adds `import "base:runtime"` and `import "core:time"` to the imports above.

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

Both reads share one absolute deadline. Each result owns its bytes. Register cleanup before checking for errors so a partial read cannot leak its buffer. An OS call already in progress can outlast the deadline.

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

The child given `3` fails with `.IO`. The other child finishes, then `scope_report` returns that error. If you use this `app` with the quick start's `main`, the program prints both counts and exits with status 1. The [scopes example](examples/scopes/main.odin) runs the same pair under `.Supervisor` so you can compare the reports.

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

## Pass events between tasks

Use a [stream](docs/API.md#event-streams) when a task produces a series of values. Pass a `Sink(T)` to each producer and a `Source(T)` to each consumer. A full stream parks the sending task and leaves its worker free. Consumers share the work. Each event goes to one of them in the order the stream accepts it.

The [events example](examples/events/main.odin) has two producers. A Weave task turns their results into progress updates. The UI thread applies each update when it pumps its dispatcher.

```odin
// In the task that starts the producers
listener := w.listen(w.source(&input), Forward{&input, out}, forward)

// On the UI thread
w.listen(w.source(&updates), &dispatcher, &progress, on_event, batch = 4) or_return
```

Both calls pass a typed capture as the callback's first argument. The worker can park while the UI catches up. Close the input after the producers finish, then await `listener` before freeing it.

## Working with a host loop

For a single result, pass the model to [`then_on`](docs/API.md#typed-captures) in the task that owns the future. With `w.then_on(f, &dispatcher, &counter, on_result)`, the UI thread calls `on_result(&counter, value, err)` when it pumps the dispatcher. Keep the counter alive until delivery. The [host loop](examples/host_loop/README.md) shows how to handle a full queue and shut down the runner.

In a threaded Bifröst window, the dispatcher's wake callback should call `desktop.render_notify(render)`. Pump the dispatcher on the UI thread before building the affected widgets. For a single-threaded GLFW loop, see [requesting a frame](https://github.com/hectormiguel1/bifrost/tree/main/desktop#requesting-a-frame).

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
| [`odin run examples/host_loop`](examples/host_loop/main.odin) | Send work to a background runtime and handle the results on the UI thread. |
| [`odin run examples/nested_pack`](examples/nested_pack/main.odin) | Mount a child archive and read an entry through the parent's mapping. |

The pipeline deliberately stalls its second run. The number of items delivered before the deadline can vary.

<img src="docs/assets/pipeline.png" width="660" alt="Terminal showing 32 items delivered normally, then 12 delivered before the stalled pipeline stops with Deadline.">

## Task lifetimes

A task gets a shallow copy of its arguments. If you pass a slice backed by a local array, join the task before leaving that scope. The automatic drain happens after the task body returns.

Copying a [future](docs/API.md#future-methods) gives you another handle to the same result. Only the owner can consume it, and only once. Use `await_until_outcome` to tell whether your wait timed out or the child itself returned `.Deadline`.

A concurrency limit controls how many children start. Queued children still use [task slots](docs/API.md#runtime-options). For long computations, check cancellation and yield periodically, or move the work to a [CPU pool](docs/API.md#pools).

## Platform support

| Target | Build and runtime notes |
| --- | --- |
| Linux amd64 | Install NASM. Sockets use epoll. Positional file I/O can use io_uring. |
| [Linux arm64](docs/ARM64.md) | Check stack sizes on systems with larger pages. |
| [Windows amd64](docs/WINDOWS.md) | Weave uses Windows fibers and polls for socket readiness. |
| [macOS arm64 and amd64](docs/DARWIN.md) | Sockets use kqueue. |

Linux amd64 is the primary target. Check the platform guides for prerequisites and [stack limits](docs/STACKS.md) before deploying elsewhere.

## Contributing

[Hector R.](https://github.com/hectormiguel1) designed the runtime and guided its development with engineering feedback and code review. Language models generated the code.

For a scheduling bug, include a small program and the worker count. The [contribution guide](CONTRIBUTING.md) covers bug reports, patches and testing.

## License

[MIT](LICENSE) © 2026 Hector R.
