# Weave API reference

[Getting started](../README.md) · [Runnable examples](../examples/) · [Filesystem providers](FILESYSTEMS.md) · [Performance](PERFORMANCE_API.md)

[Launch](#launching-work) · [Futures](#future-methods) · [Scopes](#explicit-scopes) · [Groups](#groups) · [Deadlines](#deadlines) · [Channels](#channels-and-select) · [Host threads](#host-threads-dispatcher-and-then_on) · [Pools](#pools) · [Files](#files) · [Sockets](#sockets) · [Processes](#processes-and-pipes) · [Options](#runtime-options) · [Errors](#errors)

This reference covers the supported calls. The package also exports implementation details that may change. Examples using `import w "../weave"` assume the application and Weave are sibling directories.

## Quick start

Everything task-related runs inside `w.run`. This program launches two children, joins them, and then chains one more. Adjust the import path to where the package lives.

```odin
package main

import "core:fmt"
import "core:time"
import w "../weave"

scale :: proc(n: int) -> (int, w.Error) {
	if err := w.sleep(10 * time.Millisecond); err != .None {
		return 0, err
	}
	return n * 2, .None
}

app :: proc() -> w.Error {
	// Both children start before the first await, so they overlap.
	a := w.async(scale, 21)
	b := w.async(scale, 5)
	x := a->await() or_return
	y := b->await() or_return
	fmt.println("overlapped:", x + y) // 52

	// Launch and join in one expression runs one child and waits for it.
	one := w.async(scale, 1)->await() or_return
	fmt.println("chained:", one) // 2

	// The free function reaches the same procedure as the method.
	free := w.await(w.async(scale, 2)) or_return
	fmt.println("free form:", free) // 4
	return .None
}

main :: proc() {
	if err := w.run(app); err != .None {
		fmt.eprintln("weave error:", err)
	}
}
```

- `w.async(fn, arg)` queues the child immediately and returns a `Future`. Launching several children before the first `await` lets them overlap.
- `w.async(fn, arg)->await()` launches one child and waits for it, so nothing overlaps.
- `f->name(args)` calls the same procedure as `w.name(f, args)`. The method form needs a handle that came from `async`. See [Zero and stale handles](#zero-and-stale-handles).

## Launching work

| Call | Accepted procedure shapes | Result |
| --- | --- | --- |
| `async(fn)`, `async(fn, arg)` | `proc()`, `proc() -> T`, `proc() -> (T, Error)`, each with or without one argument | `Future(T)`. A void procedure gives `Future(Unit)`. |
| `spawn(fn)`, `spawn(fn, arg)` | `proc()` or `proc() -> Error`, with or without one argument | An admission error only. The child is detached and its scope reaps it. |
| `blocking(fn, arg)`, `cpu(fn, arg)` | `proc(A) -> R` with exactly one argument | `(R, Error)` |
| `run(app, options)` | `proc() -> Error` | The root task's error |
| `run_with_data(app, arg, options)` | `proc(A) -> Error` with one typed argument | The root task's error |

- Pass `w.Unit{}` to `blocking` or `cpu` when the procedure needs no input. A zero-argument procedure does not compile there.
- A procedure that returns only `Error` matches the `T` overload of `async`. `await` then returns that error as the value with `.None`. Use `spawn`, or `proc() -> (w.Unit, w.Error)`, when the error should be the result.
- Arguments are copied shallowly. A pointer, slice, string or `^Chan` argument must stay valid until the child is joined.
- `run_with_data` passes one typed value to the root task. The value is copied shallowly, so a pointer in it must stay valid until `run_with_data` returns. Use it when the root needs a session object and `run` would need a global.
- Detached children are joined when the parent body returns. Locals passed to `spawn` are already dead by then, so pass heap data.
- A launch is refused with `.Invalid` outside a task or for a nil procedure, `.Capacity` when the task table is full, `.Cancelled` when the parent is cancelled, and `.Deadline` when the parent's deadline has passed. The refusal comes back from `await` and `status` reports `Launch_Failed`.

## Future methods

A `Future(T)` is a single-consumer handle owned by the task that launched it. Each method has a free form with the handle as its first argument. Both forms call the same procedure.

| Method | Free form | Returns | Behaviour |
| --- | --- | --- | --- |
| `f->await()` | `w.await(f)` | `(T, Error)` | Consumes `f`. Joins without interruption, so a cancelled caller still drains the child. |
| `f->await_until(deadline)` | `w.await_until(f, deadline)` | `(T, Error)` | Absolute deadline from `w.deadline_after`. Zero means no timeout. On `.Deadline` or `.Cancelled` from the waiter, the handle stays valid. |
| `f->await_until_outcome(deadline)` | `w.await_until_outcome(f, deadline)` | `(value, err, completed)` | Says whether the child's result was taken. See [Timeouts and completion](#timeouts-and-completion). |
| `f->await_timeout(duration)` | `w.await_timeout(f, duration)` | `(T, Error)` | Duration form of `await_until`. A zero or negative duration is an immediate poll, not an infinite wait. |
| `f->try_await()` | `w.try_await(f)` | `(value, err, completed)` | Never parks. Consumes `f` only when the child has finished. |
| `f->status()` | `w.status(f)` | `Future_Status` | See the status table below. |
| `f->is_ready()` | `w.is_ready(f)` | `bool` | True for `Ready`, `Cancelled` and `Launch_Failed`. |
| `f->is_cancelled()` | `w.is_cancelled(f)` | `bool` | True once cancellation was requested, or when the child finished cancelled. |
| `f->cancel()` | `w.cancel(f)` | `Error` | Requests cancellation. Does not consume `f` and does not wait. |
| `f->cancel_and_join()` | `w.cancel_and_join(f)` | `Error` | Cancels, joins and consumes `f`. Returns the child's error. The child's value is discarded. |
| `f->then_on(&queue, callback)` | `w.then_on(f, &queue, callback)` | `Error` | Consumes `f` and delivers its result to a dispatcher. See [Host threads](#host-threads-dispatcher-and-then_on). |

### Status

| Status | Meaning |
| --- | --- |
| `Pending` | The child has not finished. |
| `Ready` | The child finished with a result. `await` still returns it. |
| `Cancelled` | The child finished with `.Cancelled` as its result. |
| `Launch_Failed` | The launch was refused. `await` returns the refusal. |
| `Stale` | The handle was consumed, is a copy of a consumed handle, belongs to another task or runtime, or is zero. |

### Timeouts and completion

`await_until` and `await_timeout` return `.Deadline` when the waiter gives up. The child can also return `.Deadline` as its own result, so the two can look the same. `await_until_outcome` separates them. When `completed` is true, the value and error belong to the child, and the handle is consumed. When `completed` is false, no result was taken. That covers a waiter timeout or cancellation, which leave the handle valid, and it also covers a launch failure, a stale or foreign handle, and a call inside a blocking region, where a retry does not help. Check the error to tell these apart, or check `status` first.

```odin
_, err, completed := job->await_until_outcome(w.deadline_after(time.Second))
if !completed && err == .Deadline {
	// The waiter timed out. The job is still running and the handle is still valid.
}
```

`try_await` and `await_timeout(0)` both poll. Neither leaves the caller parked.

### Cancellation

- `cancel` is sticky. It reaches every descendant of the cancelled task.
- A cancelled task's interruptible waits return `.Cancelled` at once. These are `sleep`, socket and pipe calls, channel operations, `select`, the sync primitives and `await_until`.
- `await`, a started `blocking` or `cpu` job, and the join at scope end do not stop early. A cancelled caller waits for them to finish.
- A task cancelled before its first dispatch finishes with `.Cancelled` without running its body.
- `check_cancel()` returns `.Cancelled`, or `.Deadline` once the task's deadline has passed. `yield()` returns nothing, so call `check_cancel()` after it when a loop must stop.
- `cancel_children()` cancels every descendant of the calling task and leaves the caller running.
- When a task body returns an error, its remaining children are cancelled before they are joined. A successful body joins its children without cancelling them.

### Errors as values

Use `or_return` to propagate an error when the result needs no cleanup. When a call can return partial data, handle both return values explicitly. A child's error is reported by its `await`, and an unobserved child failure is reported when the enclosing scope ends.

### Zero and stale handles

- A zero `Future(T){}` has a nil procedure table. Free functions on it return `.Invalid_Future` from `await` and `cancel`, and `Stale` from `status`. A method call such as `zero->status()` dereferences nil and crashes the process. Use the free form when a handle may be zero.
- Only the task that launched a future can `await`, `cancel`, `cancel_and_join` or `then_on` it. Other tasks get `.Invalid_Future`.
- Copies are aliases of the same child. The first consuming call makes every copy stale. A second `await` on any copy returns `.Invalid_Future`.

```odin
zero: w.Future(int)
_, err := w.await(zero)  // .Invalid_Future
st := w.status(zero)     // .Stale
fmt.println(err, st)
// zero->status() would crash, because the handle has no procedure table.
```

## Explicit scopes

An explicit scope gives one block of work a fixed set of children and a single result. `scope` runs the block and returns its error. `scope_report` also returns a `Scope_Report`. `async_scope` launches the same block and returns a `Future(Scope_Report)`. The procedures and types are in [`scope.odin`](../scope.odin).

The three call groups accept zero-argument bodies or one typed argument. `scope` and `scope_report` run each scope in its own task and wait for it. `async_scope` returns a future for that task. A nil body and calls made inside a blocking region return `.Invalid` without launching the scope task.

| Call | Accepted procedure shapes | Result |
| --- | --- | --- |
| `scope(fn)`, `scope(fn, policy)`, `scope(fn, opts)` | `proc() -> Error` | `Error` |
| `scope(fn, arg)`, `scope(fn, arg, policy)`, `scope(fn, arg, opts)` | `proc(A) -> Error`, one argument | `Error` |
| `scope_report(...)` | The same forms as `scope` | `(Scope_Report, Error)` |
| `async_scope(...)` | The same forms as `scope` | `Future(Scope_Report)`. `->await()` returns `(Scope_Report, Error)`. |

A nil procedure, or a call inside a blocking region, returns `.Invalid`.

```odin
package main

import "core:fmt"
import w "../weave"

load :: proc(n: int) -> w.Error {
	if n == 3 { return .IO }
	return .None
}

// Fail_Fast, with a body that takes no argument. The first failing child cancels its siblings.
fail_fast :: proc() -> w.Error {
	return w.scope(proc() -> w.Error {
		_ = w.async(load, 2)
		_ = w.async(load, 3)
		return .None
	}, .Fail_Fast)
}

// A body with one argument. Wait_All lets every child finish and returns the report.
fan_out :: proc(first: int) -> w.Error {
	_ = w.async(load, first)
	_ = w.async(load, first + 1)
	return .None
}

report_wait_all :: proc() -> w.Error {
	rep, err := w.scope_report(fan_out, 2, {policy = .Wait_All})
	fmt.println("submitted:", rep.submitted, "failed:", rep.failed, "first:", rep.first_error)
	return err
}

// async_scope returns a future. The errors buffer must stay alive until the await returns.
quorum_wait :: proc() -> w.Error {
	errs: [2]w.Error
	job := w.async_scope(fan_out, 1, {policy = .Quorum, quorum = 2, errors = errs[:]})
	rep, err := job->await()
	fmt.println("errors written:", rep.errors_written)
	return err
}
```

The default policy is `Fail_Fast`.

`Scope_Options` also accepts `timeout`, `max_concurrency`, `quorum` and `errors`. A zero timeout has no scope deadline. A zero concurrency limit allows all admitted children to start. Negative timeout or concurrency values are invalid. `quorum` must be positive for `.Quorum`. The optional errors slice is caller-owned: outcome `i` is written at the slot for launch attempt `i`, including rejected attempts when the slot fits. Keep the slice alive until a synchronous scope returns, or until an `async_scope` future resolves.

| Policy | Behaviour |
| --- | --- |
| `Fail_Fast` | The first error cancels the other children, and the scope returns that error. |
| `Wait_All` | Waits for every child and does not cancel siblings. The scope returns `first_error`. |
| `First_Complete` | The first child to finish decides the result. A failure is returned, and a success becomes the winner. The other children are cancelled. |
| `First_Success` | The first success wins and the other children are cancelled. Earlier failures do not end the scope. When every child fails, the scope returns `first_error`. |
| `Supervisor` | Child failures are isolated. No sibling is cancelled, and the scope returns `.None` when the body returns `.None`. |
| `Quorum` | Returns `.None` once `quorum` children succeed, and cancels the rest. Returns the first error as soon as `quorum` can no longer be reached, and cancels what still runs. |

### Scope lifetime

- The body runs in its own task, so it takes a task slot from `max_tasks` like any other task.
- The scope controls every direct child. That includes children launched with `async` or `spawn` and nested scopes, even when the body awaits them.
- When the body returns `.None`, the scope joins the outstanding children. When the body returns an error, the scope cancels the children and drains them. This holds for `Supervisor` too.
- `timeout` is cooperative, and children inherit it. A scope timeout returns `.Deadline`. An external cancellation returns `.Cancelled`. A started blocking or CPU job cannot be interrupted, so the scope waits for it to return.
- `max_concurrency` limits the children that have started, including parked ones. A child that is admitted but has not started is pending, and it still uses a runtime task slot.
- The argument is copied shallowly, so a pointer inside it must stay valid until the scope has joined. Never pass a pointer to a local of the body, because that local ends when the body returns. The `errors` slice must also stay alive until the scope has joined, or until the `async_scope` future resolves.
- Inside an explicit scope, an async child whose procedure returns only `Error` counts as a policy status. Its error still feeds the report and the policy. `await` returns that error as a value with `.None`.

### Scope_Report

| Field | Meaning |
| --- | --- |
| `submitted` | Accepted children. |
| `rejected` | Launch attempts refused before admission. |
| `completed` | Accepted children that started and reached a terminal state. |
| `cancelled` | Started children whose outcome is `.Cancelled`. |
| `skipped` | Accepted children that never started, including held children cancelled before dispatch. |
| `succeeded` | Started children that returned `.None`. |
| `failed` | Started children that returned an error other than `.Cancelled`. |
| `first_error` | The first child or rejected-launch failure published. A scope deadline is recorded when it triggers. Body-only errors are returned separately. |
| `winner` | The launch attempt index of the winning child, or -1 when the policy has no winner. |
| `errors_written` | The number of entries written to `errors`. |

`errors[i]` holds the outcome of launch attempt `i`. Attempts are counted in launch order, and a rejected attempt takes an index too. `errors_written` is the number of attempt slots that fit in the caller's buffer. `winner` uses the same launch index. `First_Complete`, `First_Success` and a successful quorum report the winning child, and policies without a winner report `-1`.

### Compared with the implicit scope and groups

Every task owns an implicit child scope, which it joins when its body returns. A `spawn` child is detached inside that scope. The implicit scope has no policy and no report, and it cannot name a set of children. An explicit scope is its own task. It owns the children launched inside its body, applies a policy, and reports the result. The caller's implicit scope does not see those children.

`await_any`, `await_all` and `cancel_all` act on handles the task already holds. They launch nothing, apply no policy and join nothing that was not passed to them. An explicit scope launches its children and joins them whether or not the body keeps their handles.

## Completion queues and file handles

Use `w.completion_queue(T, capacity)` to drain results as children finish. Use `w.shared(f)` for several readers, `w.deferred(T)` to bridge an external completion and `w.parallel_for` to bound worker count. A future can chain `->then(transform)`.

Filesystem receivers offer `->open`, `->async_load`, `->load_many` and `->walk`. Open handles support concurrent positional operations. The [performance API guide](PERFORMANCE_API.md) covers ownership, deadlines, buffer pools, examples and native completion options.

## Groups

| Call | Behaviour |
| --- | --- |
| `await_any(futures, deadline)` | Returns `(index, value, err)` for one future that has finished. Consumes only that winner. |
| `await_all(futures, values, errors, deadline)` | Waits for every future. Writes each value and child error into the caller's buffers. Returns a wait or validation error. |
| `cancel_all(futures)` | Requests cancellation of every valid future. Returns the first handle error and does not join. |

- All handles must come from the calling task. A duplicate handle returns `.Invalid_Future`, and an empty slice returns `.Invalid`.
- A failed launch counts as finished at once.
- When several futures have finished by the time `await_any` checks, it returns the lowest index among them. That is not necessarily the one that finished first.
- A deadline of zero means none. On `.Deadline` or `.Cancelled`, the pending futures stay valid.
- The old slice still holds the consumed winner. Build a new slice from the rest before a later group call, or `await_all` returns `.Invalid_Future`.
- On a wait error, entries already consumed stay consumed. Retry with a slice of the rest.

```odin
futures := []w.Future(int){w.async(nap, 30), w.async(nap, 5), w.async(nap, 60)}
index, value, err := w.await_any(futures, w.deadline_after(time.Second)) // index and value of a finished future
fmt.println(index, value, err)

rest := []w.Future(int){futures[0], futures[2]}
values := make([]int, len(rest))
errs := make([]w.Error, len(rest))
err = w.await_all(rest, values, errs, w.deadline_after(time.Second))
fmt.println(values, errs)
```

## Deadlines

Deadlines are absolute monotonic times from `w.deadline_after(d)`, which returns now when `d` is zero or negative. A deadline of zero means none.

- Interruptible waits end with `.Deadline` and take nothing when they expire. These are `sleep`, channel send and receive, `chan_select`, semaphores, fiber mutexes, wait groups, socket calls, pipe calls, `await_until` and the group waits.
- Pool and file calls can be bounded with the `_until` variants. A call refused at entry never starts. A queued job is skipped when a worker reaches it after its deadline, so a FIFO backlog can make the call return late or wait indefinitely. A started job drains to completion before the call returns. Socket deadlines bound time parked for readiness.
- `set_deadline_ns(d)` gives the calling task a deadline. Its children inherit the earliest deadline above them. Interruptible waits in the task end with `.Deadline`.
- `await` and the join at scope end are not cut short by a task deadline. Only `await_until` gives up.

| Call | Timed form | Notes |
| --- | --- | --- |
| `await_until`, `await_timeout` | `(f, deadline)`, `(f, duration)` | The handle stays valid when the waiter gives up. |
| `chan_send_deadline`, `chan_recv_deadline`, `chan_select` | `deadline_ns` argument | On `.Deadline`, nothing was delivered and nothing stays registered. |
| `semaphore_acquire_deadline`, `fiber_mutex_lock_deadline`, `wait_group_wait_deadline` | `deadline_ns` argument | On `.Deadline`, nothing was taken and nothing stays waiting. |
| `accept`, `dial_tcp`, `recv`, `send`, `send_all`, `recv_from`, `send_to` | Trailing `deadline_ns` argument | `send_all` returns the bytes written before the deadline. |
| `pipe_read`, `pipe_write`, `process_run` | Trailing `deadline_ns` argument | `process_run` kills and reaps the child at the deadline. |
| `blocking_until`, `cpu_until`, `blocking_until_outcome`, `cpu_until_outcome` | `deadline_ns` argument | See [Pools](#pools). |
| `open_file_until`, `read_at_until`, `write_at_until`, `read_full_at_until`, `file_stat_until`, `file_sync_until`, `read_entire_file_until` | `deadline_ns` argument | See [Files](#files). |
| `resolve_until` | `deadline_ns` argument | See [DNS](#dns). |
| `ring_read_until`, `ring_write_until` | `deadline_ns` argument | See [Explicit io_uring ring](#explicit-io_uring-ring). |

## Time

`sleep(d)` parks the task on the runtime's monotonic timer. A duration of zero or less yields and then checks cancellation. Outside a task, `sleep` returns `.Invalid`.

## Channels and select

```odin
jobs, make_err := w.chan_make(int, 4) // buffered FIFO, capacity 4
```

| Call | Behaviour |
| --- | --- |
| `chan_make(T, capacity)` | Capacity zero is a rendezvous channel. A larger capacity gives a bounded FIFO. |
| `chan_send(&c, v)` | Blocks until a receiver takes the value or the buffer has room. Returns `.Closed` after close. |
| `chan_recv(&c)` | Returns `(v, .None)`. After close, buffered values drain first, then `(zero, .Closed)`. |
| `chan_try_send(&c, v)`, `chan_try_recv(&c)` | Never block. Return `.Busy` when the operation would wait, and `.Closed` after close. Safe from any thread. |
| `close_channel(&c)` | Wakes waiters. Returns `.Closed` if the channel is already closed. |
| `chan_closed(&c)` | Reports whether the channel is closed. |
| `chan_destroy(&c)` | Frees storage. Returns `.Busy` unless the channel is closed with no waiters. |
| `chan_select(cases, default_case, deadline_ns)` | Returns `(index, value, err)`. The index is `-1` when no case completed. |

- Do not copy a `Chan` after its first use. Every operation takes its address.
- All cases in one `chan_select` share an element type. A receive case's value is valid only for the winning case.
- Ready cases are chosen in a rotating order, so one busy case does not starve the others. A value moves only after its case wins. Losing registrations are removed before `chan_select` returns.
- A receive case on a closed, drained channel completes with `.Closed` in that case's error.
- `default_case = true` polls once and never blocks. It ignores `deadline_ns`.
- A `.Deadline` from `chan_select` means the time passed first. Nothing was delivered.

This sample belongs in a `package main` file that imports `core:fmt` and the weave package. It prints `sum: 10`.

```odin
Producer_Args :: struct {
	jobs:  ^w.Chan(int),
	count: int,
}

produce :: proc(a: Producer_Args) -> w.Error {
	for i in 0..<a.count {
		if err := w.chan_send(a.jobs, i); err != .None {
			return err
		}
	}
	return w.close_channel(a.jobs)
}

app :: proc() -> w.Error {
	jobs, make_err := w.chan_make(int, 4)
	if make_err != .None {
		return make_err
	}

	// jobs is a local, so the producer must be joined before this frame returns.
	sent := w.async(produce, Producer_Args{jobs = &jobs, count = 5})
	defer { _ = w.cancel_and_join(sent) }

	sum := 0
	for {
		v, err := w.chan_recv(&jobs)
		if err == .Closed {
			break
		}
		if err != .None {
			return err
		}
		sum += v
	}
	if _, perr := w.await(sent); perr != .None {
		return perr
	}
	fmt.println("sum:", sum)
	return .None
}
```

## Host threads, dispatcher and then_on

Weave runs inside `w.run` on its own threads. A host such as a UI toolkit keeps its own thread and exchanges work with Weave in two directions.

- **Host to Weave.** The host calls `chan_try_send` on a `Chan`. A Weave task receives with `chan_recv`. A full buffer returns `.Busy` and does not take the value, so the host keeps the item and retries on a later frame.
- **Weave to host.** A Weave task calls `then_on(future, &dispatcher, callback)`. The host attaches the dispatcher to its own thread and calls `dispatcher_pump` once per frame. Callbacks run on that thread, inside the pump.

The dispatcher rules are these.

- `dispatcher_init(&d, capacity)` needs a positive capacity and captures `context.allocator`. That allocator must be safe to call from every producer thread and the pump thread, and must remain alive until `dispatcher_destroy`. `dispatcher_attach` binds pumping to the calling thread once. `dispatcher_post` works from any thread.
- `dispatcher_pump(&d, max_count, budget_ns)` must run on the attached thread, and it returns `.Invalid` elsewhere. Callbacks run unlocked. The time budget is checked after each callback. A zero budget means no time limit.
- A full queue makes `dispatcher_post` return `.Capacity`. Nothing is queued, and the caller keeps its data.
- Each pending `then_on` holds one queue slot from the moment it is called until its future finishes. Posts see that slot as used. A `then_on` refused for a full queue returns `.Capacity` without consuming its future.
- `wake` runs only when a post turns an empty queue into a non-empty one, and it runs outside the lock. A pump that stops with items left does not trigger a new wake for later posts. Keep pumping until the queue is empty, or keep a flag that says work is pending.
- `dispatcher_close(&d, discard)` returns `.Busy` while a `then_on` reservation is pending, and while items are pending unless `discard` is true. With `discard = true`, pending items are dropped without running their callbacks, and their `then_on` storage is freed. Caller data is never touched.
- `dispatcher_destroy` needs a closed dispatcher with no items, pumps or reservations.
- `then_on` must run in a Weave task, because it waits for its future. It waits uninterruptibly, so a cancelled caller still delivers the callback with the child's value and error. It is a method too, so `future->then_on(&d, cb)` works.

This sample runs the Weave side on a separate thread and pumps from `main`, which stands in for the host loop. It prints five results.

```odin
package main

import "core:fmt"
import "core:thread"
import "core:time"
import w "../weave"

Job :: struct { id: int }

Host :: struct {
	jobs:    w.Chan(Job),  // host sends, Weave receives
	results: w.Dispatcher, // Weave posts, host pumps
}

host: Host
completed: int
total :: 5

process :: proc(job: Job) -> (int, w.Error) {
	if err := w.sleep(2 * time.Millisecond); err != .None { return 0, err }
	return job.id * 10, .None
}

// Runs on the host thread, inside dispatcher_pump.
on_done :: proc(value: int, err: w.Error) {
	fmt.println("result:", value, err)
	completed += 1
}

// One detached task per job. Its then_on waits only for its own future.
run_job :: proc(job: Job) -> w.Error {
	return w.then_on(w.async(process, job), &host.results, on_done)
}

bridge :: proc() -> w.Error {
	for {
		job, err := w.chan_recv(&host.jobs)
		if err == .Closed { return .None }
		if err != .None { return err }
		if serr := w.spawn(run_job, job); serr != .None { return serr }
	}
}

runtime_thread :: proc() {
	if err := w.run(bridge, w.Options{workers = 2}); err != .None {
		fmt.eprintln("weave error:", err)
	}
}

main :: proc() {
	jobs, cerr := w.chan_make(Job, 2)
	if cerr != .None { return }
	host.jobs = jobs
	if err := w.dispatcher_init(&host.results, 8); err != .None { return }
	if err := w.dispatcher_attach(&host.results); err != .None { return }
	defer {
		_ = w.dispatcher_close(&host.results, true)
		_ = w.dispatcher_destroy(&host.results)
		_ = w.chan_destroy(&host.jobs)
	}

	th := thread.create_and_start(runtime_thread)
	for id in 1 ..= total {
		job := Job{id}
		// A full channel returns .Busy and keeps the job here, so retry after pumping.
		for w.chan_try_send(&host.jobs, job) == .Busy {
			_, _ = w.dispatcher_pump(&host.results, 16, 2_000_000)
			time.sleep(time.Millisecond)
		}
	}
	_ = w.close_channel(&host.jobs)
	for completed < total {
		_, _ = w.dispatcher_pump(&host.results, 16, 2_000_000)
		time.sleep(time.Millisecond)
	}
	thread.join(th)
	thread.destroy(th)
	fmt.println("done:", completed)
}
```

### Shutdown from a host thread

- Inside the root task, `w.runtime_current_id()` returns the runtime's id. Pass it to the host.
- `w.request_shutdown(id)` cancels the root and all of its descendants. It is safe from any thread. Interruptible waits return `.Cancelled`. Running code keeps its stack until it checks for cancellation.
- `w.wait_shutdown_until(id, deadline)` runs on the host thread and returns `.None` once the runtime has left the registry, or `.Deadline`. It returns `.Invalid` when called from a task. A timeout stops nothing. Inspect the runtime with `runtime_snapshot`.
- The root's result is its ordinary return value, so `run` returns `.Cancelled` only when the root returns that error.

## Pools

`blocking` and `cpu` use two separate pools with the same code. Each has a fixed set of threads and a bounded queue. `Options.blocking_workers` and `Options.cpu_workers` set the thread counts, with a default of 2 each. `Options.pool_capacity` sets the queue length, with a default of 64. The pools belong to one runtime.

- `.Capacity` means the queue was full, and the job never ran. Retry after yielding, or slow the producer.
- A job that ran has a valid result. It can still return `.Cancelled` or `.Deadline` from its call, because the caller waits for a started job before it returns.
- `blocking_until_outcome` and `cpu_until_outcome` return `(value, err, ran)`. `ran` is false when the job was refused, skipped in the queue, or never queued, and true when a worker invoked it. A started job's `value` is valid even when `err` is `.Deadline` or `.Cancelled`. Use these when a side effect may have happened after an error.
- `blocking_until` and `cpu_until` return only `(value, err)`. Their `.Deadline` does not say whether the job ran, so treat the value as valid only when the error is `.None`.
- Plain `blocking` and `cpu` also honour the calling task's deadline when one is set, so an expired task deadline refuses them with `.Deadline`.

```odin
square :: proc(n: int) -> int { return n * n }

a, aerr := w.blocking(square, 7)       // 49, .None
b, berr := w.cpu(square, 8)            // 64, .None
_, derr := w.blocking_until(square, 3, w.deadline_after(0)) // .Deadline, never queued
v, err, ran := w.blocking_until_outcome(square, 3, w.deadline_after(0)) // 0, .Deadline, false
fmt.println(a, aerr, b, berr, derr)
fmt.println(v, err, ran)
```

## Starting I/O without waiting

Inside a Weave task, start independent operations before awaiting the results. The ordinary calls park only the calling fiber when they need to wait. The launch forms return typed futures so the same caller can keep working. Use the ordinary forms for sequential work to save a child task and its result frame.

```odin
// f is an open ^w.File. Keep both buffers and f alive until both joins.
read_header :: proc(f: ^w.File) -> w.Error {
    header: [64]byte
    read := w.async_read_full_at(f, header[:], 0)
    lookup := w.async_resolve("localhost:8080")
    n, read_err := read->await()
    addresses, lookup_err := lookup->await()
    if read_err != .None { return read_err }
    if lookup_err != .None { return lookup_err }
    fmt.println(n, addresses)
    return .None
}
```

| Operation | Launch forms | Result on await |
| --- | --- | --- |
| File lifetime and metadata | `async_open_file_into`, `async_close_file`, `async_file_sync`, `async_file_stat` | `Unit` or `File_Info`, plus error |
| File offsets | `async_read_at`, `async_read_full_at`, `async_write_at` | Byte count and error |
| Open file batch | `async_read_ranges_at`, `async_write_ranges_at` | Completed prefix and error |
| Path writes | `async_write_file`, `async_write_file_at`, `async_append_file`, `async_copy_file` | Byte count and error |
| Directory and file changes | `async_mkdir`, `async_mkdir_all`, `async_create_file`, `async_truncate_file`, `async_rename_path`, `async_remove_path` | `Unit` and error |
| Path metadata | `async_stat_path`, `async_ls` | `FS_Info` or a listing owned by the caller, plus error |
| Native or virtual paths | `async_read_file`, `async_read_file_at`, `async_read_files_at` | Owned bytes, byte count or completed prefix, plus error |
| DNS and TCP | `async_resolve`, `async_dial_tcp`, `async_accept` | Addresses or a socket, plus error |
| Network transfers | `async_send`, `async_send_all`, `async_recv`, `async_send_to`, `async_recv_from` | Byte count and error |
| Pipes and processes | `async_pipe_read`, `async_pipe_write`, `async_process_into` | Byte count or `Unit`, plus error |

- Arguments are shallow copies. Keep handles, paths, buffers, request arrays, output pointers and provider state alive and free of conflicting access until the child finishes. A timed-out waiter can still have a running child. Join it before returning from the procedure that owns the storage.
- A successful dial or accept transfers a socket to the consumer. Close it with `close`. An unconsumed result is closed at child cleanup. `async_accept` and `async_recv_from` take an optional peer address pointer before the deadline.
- Pass an empty, exclusive `File` or `Process_Result` to the `_into` calls. After joining, release any live file with `close_file_cleanup` and delete the process output arrays. This applies even if you discarded the future's status.
- Pool saturation can return `.Capacity`. Once an OS operation or callback starts, cancellation waits for it to finish so it cannot touch released memory. An indefinitely blocked native call can occupy its pool thread indefinitely. Other tasks can still run. The [I/O benchmark](../benchmarks/io/README.md) measures the warm paths.

## Files

- `open_file(path, flags, perm)` returns a `File`. The default flags open for reading. `open_file_until` takes a deadline before the flags.
- `read_at` and `write_at` return `Transfer{n, err}`. `n` counts the bytes completed even when `err` is set. Their `_until` forms keep that progress when the deadline passes during the transfer.
- `read_full_at` reads until the buffer is full, and returns `.EOF` if the file ends first.
- `read_entire_file(path)` returns a slice that the caller frees with `delete`. The default heap path opens, sizes, reads and closes in one pool job. Caller-specific allocators run on the caller with a separate open and read job. An enabled Linux ring keeps staged positional reads.
- `read_ranges_at(&f, ranges, results)` and `write_ranges_at` take `[]File_Range` with a buffer and absolute offset per range. The batch holds the file once and runs in input order. A pool batch uses one job. The ring submits eligible transfers individually. Check each `Transfer` in the completed prefix for errors, including EOF. A cancelled batch leaves the remaining result slots untouched.
- `read_file(path, fs = {}, deadline_ns = 0)` reads through a native or caller-supplied `FS`. It returns bytes allocated with the calling task's `context.allocator`. The caller owns and frees them with `delete(data, context.allocator)`, including when the call returns an error.
- `async_read_file(path, fs = {}, deadline_ns = 0)` starts a whole-file read and returns `Future([]byte)`. Consume it with `->await()` or another future join. The child allocates the returned bytes with `runtime.heap_allocator()`, and the caller frees them with `delete(data, runtime.heap_allocator())` after taking the result, including when the returned error is not `.None`. An unclaimed result is cleaned up with the child frame.
- A custom `FS` supplies `data` and a `load` callback with the shape `proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error)`. The callback allocates its result with the supplied allocator. A custom `FS` never falls back to the host filesystem. See [filesystem providers](FILESYSTEMS.md) and [`examples/virtual_files`](../examples/virtual_files).
- `read_file_at` reads a byte range through `FS.read_at`. `read_files_at` processes a list of `Read_Range` requests in order and writes one `Transfer` per request. The default blocking backend and custom providers each use one pool trip per batch. Explicit Linux io_uring keeps its per-request dispatch.
- `file_stat`, `file_sync` and `close_file` complete the handle API. `file_stream(&f)` adapts the file to `core:io` without copying. The file must outlive the stream.
- A file call runs as a job on the blocking pool. On Linux, `Options.enable_uring` can route positional reads and writes to the ring. Windows accepts and ignores that option, see [Windows](WINDOWS.md#files-and-dns). Only one call per `File` may be in flight, and a second returns `.Busy`.
- `close_file` is refused with `.Busy` while another operation is in flight, and with `.Cancelled` when the caller is already cancelled. A refused close leaves the file open.
- On cleanup paths, `defer close_file_cleanup(&f)` releases the descriptor even when the task is cancelled. It waits for pool capacity and reports `.Cancelled` only after the close has finished.
- An open that ran after its deadline still completes. Its descriptor is closed, and the result is `.Deadline` with the zero `File`.

To overlap independent whole-file reads, launch several `async_read_file` futures before awaiting them, then consume each result and free its bytes. Keep borrowed paths and provider data alive until each call or future completes. The [filesystem guide](FILESYSTEMS.md) covers ownership and custom providers.

[Writable paths](FILESYSTEMS.md#writable-paths) work on disk, on empty in-memory mounts and at every nesting level. Use `ls`, `mkdir_all`, `create_file`, `write_file`, `write_file_at`, `append_file`, `truncate_file`, `rename_path` and `remove_path` with the same `FS` as reads. Release directory results with `free_listing`. Mounted edits last until unmount. Use `copy_file` to export a logical file to disk. For TAR and ZIP, [archivefs](../archivefs) provides writable in-memory mounts and explicit saves through any whole-file provider. [Nested archive example](FILESYSTEMS.md#tar-and-zip) shows how to save a ZIP back into a TAR.

Use `fs := w.native_fs()` for disk or `fs := w.provider_fs(&drive)` for a [typed custom backend](FILESYSTEMS.md#implementing-a-provider). Define operations as procedure fields with a typed first argument such as `proc(this: ^Drive, path: string) -> w.Error`. With either handle, call `fs->mkdir_all("notes")` or `fs->async_read_file("notes/log.txt")->await()`. A mounted `^cf.Container` supports the same [receiver calls](FILESYSTEMS.md#receiver-calls). Use `w.bind_fs(raw)` before making arrow calls on a manually constructed callback record.

For nested archives, [`containerfs`](../containerfs) maps one read-only file and accepts an index and optional per-member compression metadata. [`examples/compressed_pack`](../examples/compressed_pack/main.odin) mounts a zlib-compressed pack containing a gzip-compressed file. Use `cf.view` to acquire a read-only range and `defer cf.release_view(&v)` to release it. On unedited mounts, mapped and cached ranges need no mutex, payload copy or pool hop. A cold member decodes in full on a blocking worker. For repeated reads, slice the held view directly. A bounded single-producer, single-consumer ring supports parallel cold decodes and optional ready-first delivery. The [catalog](FILESYSTEMS.md#one-filesystem-across-several-mounts) resolves overlay, loose, archive and zone layers, owns child mounts and supports reversible in-memory edits. Its shared byte budget and per-member expansion limits bound decoded payloads. See [cache limits and view ownership](FILESYSTEMS.md#compressed-members-and-nested-packs).


`async_mount` and `async_mount_child` return futures for mounting on a blocking worker. For startup, await `cf.async_mount(&parent, ...)` successfully before starting `cf.async_mount_child(&child, &parent, ...)`. Child entry offsets are relative to the selected parent entry. A mounted child pins its parent until the child is unmounted, so parent unmount returns `.Busy` while a child remains mounted. This supports nested packed archives without copying the child range.

```odin
import "base:runtime"
import w "../weave"

Virtual_Data :: struct { text: string }

load_virtual :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, w.Error) {
	if path != "hello.txt" { return nil, .Invalid }
	virtual_data := (^Virtual_Data)(data)^
	text := virtual_data.text
	bytes, alloc_err := make([]byte, len(text), allocator)
	if alloc_err != nil { return nil, .Out_Of_Memory }
	copy(bytes, transmute([]byte)text)
	return bytes, .None
}

app :: proc() -> w.Error {
	virtual := Virtual_Data{text = "hello from memory"}
	fs := w.FS{data = &virtual, load = load_virtual}

	first, err := w.read_file("hello.txt", fs)
	if err != .None { delete(first, context.allocator); return err }
	defer delete(first, context.allocator)

	job := w.async_read_file("hello.txt", fs)
	second, err := job->await()
	if err != .None { delete(second, runtime.heap_allocator()); return err }
	defer delete(second, runtime.heap_allocator())
	return .None
}
```

## DNS

`resolve("host:port")` returns `Resolved_Addresses` with `ip4`, `ip6`, `has_ip4` and `has_ip6`. Hostnames run on the blocking pool. Numeric IP endpoints parse directly on the calling task. On Linux, names ending in `.local` use multicast DNS, so avoid them in offline tests. The Windows resolver path is described in [Windows](WINDOWS.md#files-and-dns).

`resolve_until` takes a deadline. A lookup that finishes after the deadline still returns its addresses, with `.Deadline`.

## Sockets

- `listen_tcp(endpoint)`, `dial_tcp(endpoint, deadline_ns)`, `accept(listener, deadline_ns)` and `local_endpoint(sock)` use `core:net` endpoints. The deadline argument is optional and defaults to none.
- `recv(sock, buf, deadline_ns)` returns `(n, err)`. A closed peer gives `(0, .EOF)` for a non-empty buffer. An empty TCP buffer returns `(0, .None)` without parking. A socket deadline bounds time parked for readiness.
- `send` can write fewer bytes than requested. `send_all` loops until everything is written or an error occurs, and reports the bytes written.
- `udp_socket`, `recv_from` and `send_to` cover datagrams. A zero-length datagram is a valid message.
- `close(sock)` closes a TCP or UDP socket. It wakes parked waiters with `.Closed`. Later calls on any copy return `.Closed`.
- A socket allows one parked reader and one parked writer. A second waiter in the same direction returns `.Busy`.
- A socket handle works only inside the runtime that created it. A handle from another runtime returns `.Invalid`.
- On Linux, each call tries the syscall first and parks only on `EAGAIN`. One edge-triggered epoll reactor per runtime registers sockets on their first wait. A per-direction sequence check prevents missing a readiness change between a syscall and parking. Darwin uses a kqueue reactor with one-shot read and write events and per-socket `SO_NOSIGPIPE`. Windows uses a 2 ms retry instead, see [Windows](WINDOWS.md#sockets).
- The socket table holds `Options.max_sockets` entries. A full table returns `.Capacity`. Creating a socket outside `run` returns `.No_Scope`.
- Recorded Linux amd64 run. With one worker, 10,000 simultaneous loopback TCP server readers were confirmed parked on `Socket_Read`, held idle for one second, and then every client's one-byte challenge was echoed and checked before join. This is `examples/idle_clients` with its default count.

## Processes and pipes

The details below describe Linux. Windows uses named pipes and `CreateProcessW`, see [Windows](WINDOWS.md#pipes-and-processes).

- On Linux, `pipe_make()` returns a connected `Pipe_Reader` and `Pipe_Writer`. Both ends are nonblocking. A write after the reader closed returns `.Closed` and raises no `SIGPIPE`.
- `pipe_read` returns `.EOF` after every writer has closed and the buffered bytes are read. `pipe_write` returns the bytes accepted before an error.
- In a single-worker runtime, when a POSIX pipe would block and another task is runnable, Weave gives that task one turn and retries. If no task is available or the retry still needs to wait, the operation temporarily borrows a reactor slot. Linux uses epoll and Darwin uses kqueue. A full table falls back to timed retries. Concurrent operations on the same endpoint return `.Busy`.
- `pipe_reader_close` and `pipe_writer_close` release the ends.
- `process_run(argv, deadline_ns, output_limit, allocator)` starts `argv` directly, with no shell. The child inherits the caller's environment, and on Linux its stdin is `/dev/null`.
- `process_run` drains stdout and stderr together. `output_limit` caps their combined size, which defaults to 8 MiB. Over the limit the child is killed and the call returns `.Capacity`.
- On success it returns `Process_Result{state, stdout, stderr}`. The caller frees both output arrays with `delete`.
- On cancellation or a deadline, the child is killed and reaped before the call returns.
- Nothing here installs or changes process signal handlers.

## Explicit io_uring ring

On Linux, a caller can create a `Ring` with `ring_init(&r, entries)`. `entries` is a power of two no larger than 32, and the default is 32. Then use `ring_read`, `ring_write` or their `_until` forms, and call `ring_close`. If native setup is unsupported, the `Ring` stays usable and the calls run through the blocking pool.

A buffer stays borrowed by the kernel until the call returns, even when the task is cancelled during the call. Sockets never use the ring.

## Runtime options

```odin
err := w.run(app, w.Options{workers = 4, stack_size = 256 * 1024, max_tasks = 4096})
```

| Option | Default | Limits |
| --- | --- | --- |
| `workers` | The smaller of the logical CPU count and 8 | 1 to 64. Other values return `.Invalid`. |
| `spare_workers` | 0 | Extra threads that stay idle until a blocking region needs one. `workers + spare_workers` is at most 64. |
| `stack_size` | 256 KiB | Values below 64 KiB become 256 KiB. |
| `max_tasks` | 4096 | Zero or less gives 4096. A value of 1 becomes 2. A launch past the limit returns `.Capacity`. |
| `max_sockets` | 4096 | Zero gives 4096. Negative values and values above 1,048,576 return `.Invalid`. |
| `blocking_workers`, `cpu_workers` | 2 each | Threads in each pool. |
| `pool_capacity` | 64 | Queue slots in each pool. |
| `enable_iocp` | `false` | Windows only. Use overlapped completion ports for native FS disk handles. |
| `enable_uring` | `false` | Linux only. Positional file reads and writes use io_uring when the kernel allows it. Windows accepts the option and ignores it. |
| `detect_deadlock` | `false` | Enables stall detection. See [Trace and deadlock](#trace-and-deadlock). |
| `trace` | `false` | Keeps the latest 256 scheduler events. |

- `run` returns after the root task and every task it created have finished. A task that stays parked forever keeps `run` from returning.
- A nested `run` returns `.Invalid`.
- Each `run` starts its own threads. The scheduler registry holds 128 runtimes at once, and the pool registry holds 32.

## Scheduling

- Each runtime has one fresh-task queue per base worker. A new task goes to the next base worker in turn, and a worker runs its own fresh tasks first.
- A worker with no fresh work of its own steals an unstarted task from another worker's fresh queue. Stealing never moves a task that has started.
- A task is pinned to the worker that first runs it. Its resumptions go to that worker's queue and wake that worker alone. A new earliest timer, shutdown and spare-worker changes may wake several workers.
- On multicore hosts, a scheduler worker awaiting a short completion and a pool worker that just finished a job can spin for about 20 µs before sleeping. Use `-define:WEAVE_IDLE_SPIN=false` to favor lower CPU use. This setting affects the whole build.
- Scheduling is cooperative. A loop that neither waits nor yields keeps its worker busy, and every task pinned to that worker waits with it. Call `yield()` or `check_cancel()` in long loops, or move the work to `cpu`.
- Weave does not intercept blocking calls in other code. It does not wrap `core:os`, `core:net`, `core:sync` or libc. A direct call such as a file read or a lock blocks the worker thread. Only Weave waits park a task.

## Spare workers and blocking regions

A blocking region lets one unavoidable synchronous native call run without losing a worker. Set `Options.spare_workers` to the number of regions the program needs at once.

- `enter_blocking()` is called by a task directly before a synchronous call. It makes a spare worker eligible to run queued tasks while the calling thread blocks. Call `leave_blocking()` after the call returns.
- Only the task that entered a region can leave it. A `leave_blocking` call from any other task does nothing.
- `enter_blocking` returns `.Invalid` outside a task, when a region is already active, or when the runtime is stopping. It returns `.Capacity` when every spare worker is busy. With `spare_workers = 0`, every call returns `.Capacity`.
- While a region is active, waits, `yield` and `check_cancel` do not suspend the task. A wait returns `.Invalid`, `yield` does nothing, and `check_cancel` returns `.Invalid`. A region must not wait on Weave.
- A task that returns while still inside a region has its accounting released, and its result becomes `.Invalid`.

## Trace and deadlock

Both options are off by default.

- `trace = true` records the latest 256 scheduler events. Each record names the task slot, its generation, the worker and an event kind. Read them with `runtime_trace_copy(id, out)`.
- `detect_deadlock = true` checks for a stall when a worker would sleep for lack of work. A stall is reported only when every live task is parked on a channel, select, join, semaphore or wait group, with no deadline, no timer and no blocking region. Any task waiting on a socket, file, pool job or external reason means no stall is reported.
- When a stall is found, each interruptible wait is woken with `.Deadlock`. Non-interruptible joins stay parked.
- Detection assumes that every producer is a task of the same runtime. A foreign thread that can complete a channel is invisible to it. Enable it only for programs where that holds.
- `runtime_snapshot(id, out)` copies every task slot into `out` and returns counters for the runtime. It can be called from any thread. Each task reports its id, parent, status, owner worker, wait reason, deadlines and cancellation. `runtime_current_id()` returns the id of the calling runtime.

## Stacks

- On Linux, each task runs on its own mapped stack. The default is 256 KiB, with a 64 KiB `PROT_NONE` guard below it. Stacks do not grow, so deep recursion and large frames must fit. A single large frame can jump over the guard.
- On Linux, a stack is mapped at the task's first dispatch. Each worker caches up to eight completed stacks for reuse.
- On Linux amd64, `stack_usage_current`, `stack_headroom` and `stack_resident_high_water` report current stack use, remaining space and page residency. See [stack notes](STACKS.md).
- Each task has its own temporary allocator, which grows from a 64 KiB minimum block on first allocation. Context changes and an independent random state survive yields.
- On Linux amd64, the stack switch is `fiber_linux_amd64.asm`, assembled by NASM. Windows switches fibers through the Win32 Fiber API, see [Windows](WINDOWS.md#scheduler-and-fibers).

## Errors

| Error | Meaning |
| --- | --- |
| `.None` | Success. |
| `.Cancelled` | The task was cancelled at a checkpoint, during a wait, or before it started. |
| `.Deadline` | A deadline passed before the operation completed. Some calls return it with a valid result, as described above. |
| `.Deadlock` | Stall detection woke this wait. Only with `detect_deadlock`. |
| `.Closed` | A channel, socket, pipe or pool is closed, or the call ran outside `run` where a pool is required. |
| `.Busy` | A second operation in the same direction, a file already in use, a try operation that would wait, a dispatcher with pending work, or a semaphore or mutex in the wrong state. |
| `.Capacity` | The task table, socket table, pool queue, dispatcher queue or output limit is full, or no spare worker is free. |
| `.Invalid_Future` | The handle was consumed, is stale, or belongs to another task. |
| `.No_Scope` | A socket was created outside `run`. |
| `.EOF` | End of stream on a read or receive. |
| `.IO` | An operating-system failure. |
| `.Invalid` | A bad argument, or a call that needs a task made outside one, or inside a blocking region. |
| `.Unsupported` | An operation the platform does not provide. |
| `.Out_Of_Memory` | An allocation or thread creation failed, or a stack could not be mapped at first dispatch. |

Outside `run`, `sleep` and channel operations return `.Invalid`, and file and pool calls return `.Closed`.

## Open items

These items are part of the approved design and are not built, or are built in part. The [delivery plan](PLAN.md) lists them by milestone.

| Area | Status |
| --- | --- |
| io_uring for sockets | Not built. Linux sockets use epoll and Darwin sockets use kqueue. io_uring is used only for positional file calls with `enable_uring` and for the explicit `Ring`. |
| Per-worker timers, pollers and inboxes | Not built. Timers use one heap per runtime, and sockets use one reactor thread per runtime. |
| Fairness | `send_all` yields between 64 KiB chunks. Accept batching limits are not built. A zero-length UDP datagram remains a valid message. |
| Socket affinity | Routing from foreign threads and handing an accepted socket to another worker are not built. |
| Stack admission | No reservation before a launch. A stack that cannot be mapped fails at the first dispatch. |
| Observability | Task ids, parents, status, wait reasons and trace are built. Task names and creation sites are not. |
| Shutdown report | `request_shutdown` and `wait_shutdown_until` are built. There is no grace period report and no list of work that will not finish. |
| Exported internals | `pool_run`, `Chan_Waiter`, `Fiber_Context` and `future_snapshot` are visible but not a stable contract. |
| arm64 runtime | Linux arm64 is tested under QEMU. Native hardware remains untested. |
| Windows amd64 | The preview backend has no native Windows run recorded. Sockets still poll. Native FS disk handles support opt-in IOCP, and the original File API uses the blocking pool. See [Windows](WINDOWS.md). |
| Darwin native validation | The root package includes arm64 and amd64 file and socket backends. Cross-target checks and object builds are available on Linux. Native execution and kernel behavior still need validation on macOS. See [Darwin](DARWIN.md) and [`scripts/check-darwin.sh`](../scripts/check-darwin.sh). |
| Stack growth, preemption, panic recovery | Outside the first release. See the [design](DESIGN.md#5-what-remains-outside-the-first-release). |
