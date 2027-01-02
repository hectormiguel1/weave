# Weave API reference

[Getting started](https://github.com/hectormiguel1/weave/blob/main/README.md) · [Runnable examples](https://github.com/hectormiguel1/weave/tree/main/examples/) · [Filesystem providers](FILESYSTEMS.md) · [Recipes](RECIPES.md) · [Lifecycle, ownership and limits](lifecycle.md)

[Launch](#launching-work) · [Futures](#future-methods) · [Scopes](#explicit-scopes) · [Groups](#groups) · [Deadlines](#deadlines) · [Channels](#channels-and-select) · [Event streams](#event-streams) · [Host threads](#host-threads-dispatcher-and-then_on) · [Pools](#pools) · [Files](#files) · [Sockets](#sockets) · [Processes](#processes-and-pipes) · [Options](#runtime-options) · [Errors](#errors)

This reference covers the supported API. Examples use `import w "../weave"` for an application beside the Weave package.

## Quick start

Start the scheduler with `w.run`. This program launches two children, joins them and chains a third operation.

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
	// Submit both children before waiting for either result.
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

Launch independent children before awaiting them to overlap work. The method form `f->name(args)` calls the same procedure as `w.name(f, args)`. It requires a future returned by `async`.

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
| `f->then(transform)` | `w.then(f, transform)` | `Future(B)` | Transform a successful result. The method keeps the same type. |
| `w.capture(f, c)->then(transform)` | `w.then(f, c, transform)` | `Future(B)` | Pass `c` and the input value to the transform. Only the free form can change the result type. |
| `w.capture(f, c)->then_on(&queue, cb)` | `w.then_on(f, &queue, c, cb)` | `Error` | Deliver `cb(c, value, err)` on the attached thread. |

### Typed captures

Pass a model pointer, a configuration value or a struct with several fields. Weave copies the capture when you bind it. Strings, slices and pointers still refer to their original storage. Keep that storage alive until the task finishes or the dispatcher delivers or discards the callback.

```odin
scale :: proc(factor: int, n: int) -> (int, w.Error) {
	return factor * n, .None
}

scaled := w.capture(f, 3)->then(scale)
```

`capture` returns an alias of the original future. You can consume it once across all aliases. A worker transform runs only on success and borrows the input for the call. A dispatcher callback receives the result and error, including failures. See [the UI queue](https://github.com/hectormiguel1/weave/blob/main/examples/ui_queue/main.odin) for a complete example.

### Status

| Status | Meaning |
| --- | --- |
| `Pending` | The child has not finished. |
| `Ready` | The child finished with a result. `await` still returns it. |
| `Cancelled` | The child finished with `.Cancelled` as its result. |
| `Launch_Failed` | The launch was refused. `await` returns the refusal. |
| `Stale` | The handle was consumed, is a copy of a consumed handle, belongs to another task or runtime, or is zero. |

### Timeouts and completion

`await_until` and `await_timeout` return `.Deadline` when the waiter gives up. The child can also return `.Deadline`. Use `await_until_outcome` to tell them apart. When `completed` is true, the child result was taken and the handle is consumed. Otherwise the handle remains valid after a waiter timeout or cancellation. Launch failures and invalid handles also have `completed = false` and cannot be retried.

```odin
_, err, completed := job->await_until_outcome(w.deadline_after(time.Second))
if !completed && err == .Deadline {
	// The waiter timed out. The job is still running and the handle is still valid.
}
```

`try_await` and `await_timeout(0)` both poll. Neither leaves the caller parked.

### Cancellation

- `cancel` is sticky and reaches every descendant of the task.
- A cancelled task's interruptible waits return `.Cancelled` at once. These are `sleep`, socket and pipe calls, channel operations, `select`, the sync primitives and `await_until`.
- `await`, a started `blocking` or `cpu` job, and the join at scope end do not stop early. A cancelled caller waits for them to finish.
- A task cancelled before its first dispatch finishes with `.Cancelled` without running its body.
- Inside a task, `check_cancel()` returns `.Cancelled` or `.Deadline` when either applies, and `.None` otherwise. It returns `.Invalid` outside a task, checks cancellation inside a blocking region, and never yields.
- `yield()` returns nothing. `checkpoint()` calls `check_cancel()`, yields, then calls `check_cancel()` again. It returns early with either check's error, or `.Invalid` outside a task or inside a blocking region.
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

An explicit scope gives one block of work a fixed set of children and a single result. `scope` runs the block and returns its error. `scope_report` also returns a `Scope_Report`. `async_scope` launches the same block and returns a `Future(Scope_Report)`. The procedures and types are in [`scope.odin`](https://github.com/hectormiguel1/weave/blob/main/scope.odin).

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

main :: proc() {
	fmt.println("Fail fast", w.run(fail_fast))
	fmt.println("Wait for all", w.run(report_wait_all))
	fmt.println("Quorum", w.run(quorum_wait))
}
```

The default policy is `Fail_Fast`. Set `timeout` to bound the scope or `max_concurrency` to limit how many admitted children start at once. Zero leaves either limit open. Negative values are invalid. The `.Quorum` policy requires a positive `quorum`.

To collect individual errors, supply an `errors` slice. Slot `i` corresponds to launch attempt `i`, including rejected attempts that fit in the slice. Keep it alive until the scope returns or the `async_scope` future resolves.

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

Use `w.completion_queue(T, capacity)` to drain results as children finish. For shared results, external completions or bounded fan-out, see [recipes](RECIPES.md). Filesystem receivers provide `open`, `async_load`, `load_many` and `walk`. See [filesystem providers](FILESYSTEMS.md) for details.

## Groups

| Call | Behaviour |
| --- | --- |
| `await_any(futures, deadline)` | Returns `(index, value, err)` for a completed future. |
| `await_all(futures, values, errors, deadline)` | Waits for every future, then writes each value and child error into the caller's buffers. Returns a wait or validation error. |
| `cancel_all(futures)` | Requests cancellation of every valid future. Returns the first handle error and does not join. |

- All handles must come from the calling task. Duplicate or stale handles return `.Invalid_Future`, and empty or mismatched slices return `.Invalid`. Validation checks the whole slice first.
- `await_any` reports the lowest failed launch index, or the lowest completed child index if all launches succeeded. It consumes a completed child. A failed launch keeps returning the same error until you remove it.
- If cancellation or a deadline interrupts either wait, no handles are consumed. `await_any` returns index `-1` and `await_all` leaves both buffers untouched. A child error has a valid index.

```odin
futures := [?]w.Future(int){w.async(nap, 30), w.async(nap, 5), w.async(nap, 60)}
index, value, err := w.await_any(futures[:], w.deadline_after(time.Second))
if err != .None { return err }
fmt.println("winner:", index, value)

futures[index] = futures[len(futures)-1]
values: [2]int
errs: [2]w.Error
err = w.await_all(futures[:2], values[:], errs[:], w.deadline_after(time.Second))
if err != .None { return err }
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
| `chan_make(T, capacity)` | Capacity zero is a rendezvous channel. A larger capacity gives a bounded FIFO and returns `.Out_Of_Memory` if byte size overflows `int` or allocation fails. |
| `chan_send(&c, v)` | Blocks until a receiver takes the value or the buffer has room. Returns `.Closed` after close. |
| `chan_recv(&c)` | Returns `(v, .None)`. After close, buffered values drain first, then `(zero, .Closed)`. |
| `chan_try_send(&c, v)`, `chan_try_recv(&c)` | Never block. Return `.Busy` when the operation would wait, and `.Closed` after close. Safe from any thread. |
| `close_channel(&c)` | Wakes waiters. Returns `.Closed` if the channel is already closed. |
| `chan_closed(&c)` | Reports whether the channel is closed. |
| `chan_destroy(&c)` | Frees the buffer with the allocator captured at creation and clears it. Returns `.Busy` unless the channel is closed with no waiters. |
| `chan_select(cases, default_case, deadline_ns)` | Returns `(index, value, err)`. The index is `-1` when no case completed. |

- Do not copy a `Chan` after its first use. Every operation takes its address.
- A buffered channel with a non-zero-sized `T` retains `context.allocator` from creation to free its buffer in `chan_destroy`. Keep that allocator alive and safe to use on the thread calling `chan_destroy`. Zero-sized (such as `Unit`) and rendezvous channels do not allocate or retain an allocator.
- All cases in one `chan_select` share an element type. A receive case's value is valid only for the winning case.
- Ready cases are chosen in a rotating order, so one busy case does not starve the others. A value moves only after its case wins. Losing registrations are removed before `chan_select` returns.
- A receive case on a closed, drained channel completes with `.Closed` in that case's error.
- `default_case = true` polls once and never blocks. It ignores `deadline_ns`.
- A `.Deadline` from `chan_select` means the time passed first. Nothing was delivered.

This example runs inside `w.run` and passes integers from one task to another through a bounded channel.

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

## Event streams

Create one stream and pass copies of its endpoints to as many tasks as you need. Keep the stream itself at a stable address until everyone has finished.

```odin
events, err := w.stream_make(Progress, 64)
if err != .None { return err }
outgoing := w.sink(&events)
incoming := w.source(&events)
```

A stream uses a channel with the same capacity. Zero pairs each send with a waiting receiver. A positive capacity buffers that many events. The stream delivers events in the order it accepts them. Concurrent producers can interleave. Each event goes to one consumer, and consumers may finish processing in any order.

| Call | Behaviour |
| --- | --- |
| `emit(outgoing, value)` | Park the sending task until the stream accepts the event. |
| `receive(incoming)` | Wait for one value and return `(value, err)`. |
| `receive_many(incoming, dst)` | Wait for the first event, then take up to the remaining space in `dst` without waiting. Returns `(count, err)`. |
| `try_emit`, `try_receive`, `try_receive_many` | Use from any thread. Return `.Busy` if no progress is possible right now. |
| `close_stream(&events)` | Stop new sends and wake parked tasks. Receivers can drain accepted events. |
| `stream_destroy(&events)` | Free the buffer. Returns `.Busy` while the stream is open, has unread events or still has a listener. |

Call the waiting forms from Weave tasks. Each accepts an optional absolute `deadline_ns` as its last argument. Cancellation or timeout leaves the unsent value with the producer. Both batch calls need a nonempty destination. Read only `dst[:count]`. A partial batch succeeds, then the next receive reports `.Closed` once a closed stream is empty.

Sending copies the value. Slices, strings and pointers still refer to the original storage. If you transfer ownership, the receiver frees the payload on success and the producer frees it on failure. Keep consuming while producers run. Waiting for all producers before starting the consumer can leave them parked on a full buffer.

### Process events in a Weave task

`listener := w.listen(incoming, capture, handle)` starts one task and returns a `Future(int)`. It calls `handle(capture, value)` for each event in turn. Omit the capture for a `proc(value: T)` callback. Either form can return `w.Error`. A callback can call `emit` on a second stream and park until the next stage has room.

Close the input once all producers finish. The listener drains it and returns the number of successful callbacks. Cancellation, a deadline or a callback error stops the task and returns the count so far and the error. The event that failed has already been taken. The caller owns the stream and must unblock any remaining producers, drain leftover events and join all users before destruction.

Multiple listeners on one source divide the events among them. Use one listener if callbacks must finish in order. A task listener also works on a zero-capacity stream.

### Deliver events to a host thread

Attach a dispatcher to the destination thread and register a callback on a buffered stream. You can pass a typed capture or omit it for a callback that takes only the event. The [events example](https://github.com/hectormiguel1/weave/blob/main/examples/events/main.odin) connects a worker listener to a host listener through a second bounded stream.

```odin
show_progress :: proc(app: ^App, event: Progress) {
	app.completed = event.completed
}

// After dispatcher_attach on the host thread
w.listen(incoming, &dispatcher, &app, show_progress, batch = 8) or_return
```

Each queued batch delivers up to `batch` events to the callback, one at a time. The default is 32. The pump checks its time budget between batches. One batch counts as one item in `dispatcher_pump`. A direct receiver on this stream competes with the listener for events.

A host listener reserves one dispatcher slot and allocates its callback storage once at registration. Registration returns `.Capacity` if the dispatcher is full and `.Busy` for a second host listener on the same stream. Keep pumping while producers run. After the last producer finishes, close the stream and pump until the last batch returns. The listener releases its slot automatically. Keep the callback's model alive through that point. Join all stream users before destroying the stream with the allocator that created it.

## Host threads, dispatcher and then_on

Weave runs inside `w.run` on its own threads. A host such as a UI toolkit keeps its own thread and exchanges work with Weave in two directions.

- **Host to Weave.** The host calls `chan_try_send` on a `Chan`. A Weave task receives with `chan_recv`. A full buffer returns `.Busy` and does not take the value, so the host keeps the item and retries on a later frame.
- **Weave to host.** A Weave task calls `then_on(future, &dispatcher, callback)`. The host attaches the dispatcher to its own thread and calls `dispatcher_pump` once per frame. Callbacks run on that thread, inside the pump.

### Dispatcher lifetime and backpressure

- `dispatcher_init(&d, capacity)` needs a positive capacity and captures `context.allocator`. That allocator must be safe to call from every producer thread and the pump thread, and must remain alive until `dispatcher_destroy`. `dispatcher_attach` binds pumping to the calling thread once. `dispatcher_post` works from any thread.
- `dispatcher_pump(&d, max_count, budget_ns)` must run on the attached thread, and it returns `.Invalid` elsewhere. Callbacks run unlocked. The time budget is checked after each callback. A zero budget means no time limit.
- A full queue makes `dispatcher_post` return `.Capacity`. Nothing is queued, and the caller keeps its data.
- Both `then_on` and `then_on_owned` reserve one slot before waiting. Publication converts the reservation into a queued item. Posts see that slot as used. A `then_on` refused for a full queue returns `.Capacity` without consuming its future.
- `wake` runs outside the lock when a post reaches an empty queue or an idle stream listener detaches on close. A pump that stops with items left does not trigger a new wake for later posts. Keep pumping until the queue is empty, or keep a flag that says work is pending.
- `dispatcher_close(&d, discard_pending)` returns `.Busy` while a stream listener or reservation exists. A nonempty queue also blocks close unless `discard_pending` is true. Discard skips delivery and frees the completion wrappers. Plain posts and `then_on` leave application resources with the caller. The owned form invokes its discard handler.
- Stop producers before `dispatcher_destroy`. Close the dispatcher and drain queued items, reservations and listeners. Wait for pumps, wake hooks and discard callbacks to return.
- `then_on` must run in a Weave task, because it waits for its future. Cancellation does not interrupt this wait. The dispatcher can still deliver the child's value and error unless the host discards the item. It is a method too, so `future->then_on(&d, cb)` works.
- Use `then_on_owned(f, &d, deliver, discard)` or `then_on_owned(f, &d, capture, deliver, discard)` for resource-owning results. The two callbacks have matching signatures. Refusal before consumption leaves the future and capture with the caller. After consumption exactly one handler takes ownership. The pump delivers, the closing thread discards queued work, and the producer handles a failed publication. See the [host loop](host-loop.md) for lifetimes.

### Run a host session

The [host loop example](https://github.com/hectormiguel1/weave/blob/main/examples/host_loop/README.md) handles a full channel, a full dispatcher and a runner that stops before all jobs finish. The program below uses its [host package](https://github.com/hectormiguel1/weave/blob/main/examples/host_loop/host/host.odin) to submit five jobs. The observer runs on the calling thread. Use it to update UI state.

```odin
package main

import "core:fmt"
import "core:time"
import w "../weave"
import host "../weave/examples/host_loop/host"

observe :: proc(_: rawptr, id, value: int, err: w.Error) {
	fmt.println(id, value, err)
}

main :: proc() {
	report, err := host.run({
		workers = 2, jobs = 5, channel_capacity = 2, dispatch_capacity = 2,
		timeout = 10 * time.Second, grace = time.Second, observe = observe,
	})
	defer host.destroy_report(&report)
	if err != .None {
		fmt.eprintln("Session failed", err)
		return
	}
	if message := host.verify(report); message != "" {
		fmt.eprintln(message)
	}
}
```

`host.run` drives the example loop until shutdown. When integrating with an existing event loop, follow the pump and submission logic in `drive`. Track failed launches separately from delivered callbacks. Waiting for a callback from every attempted launch can leave the host waiting forever.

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
- Pool saturation can return `.Capacity`. Once an OS operation or callback starts, cancellation waits for it to finish so it cannot touch released memory. An indefinitely blocked native call can occupy its pool thread indefinitely. Other tasks can still run. The [I/O benchmark](https://github.com/hectormiguel1/weave/blob/main/benchmarks/io/README.md) measures the warm paths.

## Files

- `open_file(path, flags, perm)` returns a `File`. The default flags open for reading. `open_file_until` takes a deadline before the flags.
- `read_at` and `write_at` return `Transfer{n, err}`. `n` counts the bytes completed even when `err` is set. Their `_until` forms keep that progress when the deadline passes during the transfer.
- `read_full_at` reads until the buffer is full, and returns `.EOF` if the file ends first.
- `read_entire_file(path)` returns a slice that the caller frees with `delete`.
- `read_ranges_at(&f, ranges, results)` and `write_ranges_at` take `[]File_Range` with a buffer and absolute offset per range. Check each `Transfer` in the completed prefix for errors, including EOF. A cancelled batch leaves the remaining result slots untouched.
- `read_file(path, fs = {}, deadline_ns = 0)` reads through a native or caller-supplied `FS`. It returns bytes allocated with the calling task's `context.allocator`. The caller owns and frees them with `delete(data, context.allocator)`, including when the call returns an error.
- `async_read_file(path, fs = {}, deadline_ns = 0)` starts a whole-file read and returns `Future([]byte)`. Consume it with `->await()` or another future join. The child allocates the returned bytes with `runtime.heap_allocator()`, and the caller frees them with `delete(data, runtime.heap_allocator())` after taking the result, including when the returned error is not `.None`. An unclaimed result is cleaned up with the child frame.
- A custom `FS` supplies `data` and a `load` callback with the shape `proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error)`. The callback allocates its result with the supplied allocator. A custom `FS` never falls back to the host filesystem. See [filesystem providers](FILESYSTEMS.md) and [`examples/virtual_files`](https://github.com/hectormiguel1/weave/tree/main/examples/virtual_files).
- `read_file_at` reads a byte range through `FS.read_at`. `read_files_at` processes `Read_Range` requests in order and writes one `Transfer` per request.
- `file_stat`, `file_sync` and `close_file` complete the handle API. `file_stream(&f)` adapts the file to `core:io` without copying. The file must outlive the stream.
- A file call runs on the blocking pool. On Linux, `Options.enable_uring` can route positional reads and writes to the ring. Windows accepts and ignores that option. Only one call per `File` may be in flight, and a second returns `.Busy`.
- `close_file` is refused with `.Busy` while another operation is in flight, and with `.Cancelled` when the caller is already cancelled. A refused close leaves the file open.
- On cleanup paths, `defer close_file_cleanup(&f)` releases the descriptor even when the task is cancelled. It waits for pool capacity and reports `.Cancelled` only after the close has finished.
- An open that ran after its deadline still completes. Its descriptor is closed, and the result is `.Deadline` with the zero `File`.

To overlap independent whole-file reads, launch several `async_read_file` futures before awaiting them, then consume each result and free its bytes. Keep borrowed paths and provider data alive until each call or future completes. The [filesystem guide](FILESYSTEMS.md) covers ownership and custom providers.

### Choosing a filesystem

Use `fs := w.native_fs()` for disk or `fs := w.provider_fs(&drive)` for a [typed provider](FILESYSTEMS.md#implementing-a-provider). Both support calls such as `fs->mkdir_all("notes")` and `fs->async_read_file("notes/log.txt")->await()`. For a hand-built callback record, call `w.bind_fs(raw)` first. A mounted container supports the same [receiver calls](FILESYSTEMS.md#receiver-calls).

[Writable mounts](FILESYSTEMS.md#writable-paths) keep edits in memory until unmount. Export files with `copy_file` or [save a TAR or ZIP](FILESYSTEMS.md#tar-and-zip) before closing. Release directory listings with `free_listing`.

For repeated reads, borrow a range with `cf.view` and release it once with `defer cf.release_view(&v)`. A cold compressed member decodes in full. See [cache limits](FILESYSTEMS.md#compressed-members-and-nested-packs) and the [compressed pack example](https://github.com/hectormiguel1/weave/blob/main/examples/compressed_pack/main.odin).

Await `cf.async_mount` before starting `cf.async_mount_child`. Child offsets are relative to the selected entry. Unmount the child first or the parent returns `.Busy`. To search several mounts by path, use a [catalog](FILESYSTEMS.md#one-filesystem-across-several-mounts).

The following provider serves a single file from memory.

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

- `listen_tcp(endpoint)`, `dial_tcp(endpoint, deadline_ns)`, `accept(listener, deadline_ns)` and `local_endpoint(sock)` use `core:net` endpoints. The deadline argument is optional and defaults to none. `listen_tcp` also takes `reuse_address`, which frees the port right after a server stops. It is on by default, except on Windows.
- `recv(sock, buf, deadline_ns)` returns `(n, err)`. A closed peer gives `(0, .EOF)` for a non-empty buffer. An empty TCP buffer returns `(0, .None)` without parking. A socket deadline bounds time parked for readiness.
- `send` can write fewer bytes than requested. `send_all` yields between 64 KiB chunks and reports the bytes written, including on error.
- `udp_socket`, `recv_from` and `send_to` cover datagrams. A zero-length datagram is a valid message.
- `close(sock)` closes a TCP or UDP socket. It wakes parked waiters with `.Closed`. Later calls on any copy return `.Closed`.
- A socket allows one parked reader and one parked writer. A second waiter in the same direction returns `.Busy`.
- A socket handle works only inside the runtime that created it. A handle from another runtime returns `.Invalid`.
- The socket table holds `Options.max_sockets` entries. A full table returns `.Capacity`. Creating a socket outside `run` returns `.No_Scope`.

## Processes and pipes

The details below describe Linux. Windows uses named pipes and `CreateProcessW`, see [Windows](WINDOWS.md#pipes-and-processes).

- On Linux, `pipe_make()` returns a connected `Pipe_Reader` and `Pipe_Writer`. Both ends are nonblocking. A write after the reader closed returns `.Closed` and raises no `SIGPIPE`.
- `pipe_read` returns `.EOF` after every writer has closed and the buffered bytes are read. `pipe_write` returns the bytes accepted before an error.
- Concurrent operations on the same endpoint return `.Busy`.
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
| `workers` | The smaller of the logical CPU count and 8 | Zero selects the default. Negative values and values above 64 return `.Invalid`. |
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

### Logging

Set `context.logger` before calling `run` or `run_with_data`. Weave copies that logger at startup for the root task, child tasks, the `cpu` and `blocking` pools, the network reactor, and the `io_uring` / IOCP file I/O worker. The logger can receive concurrent calls. Keep its backing data alive until the run returns.

Odin's console and file loggers can print the calling OS thread ID. Enable it once on the application logger before starting Weave.

```odin
context.logger.options += {.Thread_Id}
err := w.run(app)
```

For a custom asynchronous logger, read `os.get_current_thread_id()` in the logging callback and queue it with a copy of the message. Several tasks can share a worker thread.

Reassigning `context.logger` inside a task affects only that task's scope, including across yields. New tasks and pool jobs still use the startup logger. Dispatcher callbacks use the logger of the thread calling `dispatcher_pump`.

## Scheduling

- New tasks are distributed across workers. An idle worker can take an unstarted task from another worker. Started tasks stay on their first worker.
- A task resumes on the worker that first ran it, keeping its stack and thread-local context on one thread.
- Scheduling is cooperative. A loop that neither waits nor yields keeps its worker busy, and every task pinned to that worker waits with it. Call `checkpoint()` or `yield()` in long loops for fairness, or move the work to `cpu`. `check_cancel()` alone never yields.
- Weave does not intercept blocking calls in other code. It does not wrap `core:os`, `core:net`, `core:sync` or libc. A direct call such as a file read or a lock blocks the worker thread. Only Weave waits park a task.

## Spare workers and blocking regions

A blocking region lets one unavoidable synchronous native call run without losing a worker. Set `Options.spare_workers` to the number of regions the program needs at once.

- `enter_blocking()` is called by a task directly before a synchronous call. It makes a spare worker eligible to run queued tasks while the calling thread blocks. Call `leave_blocking()` after the call returns.
- Only the task that entered a region can leave it. A `leave_blocking` call from any other task does nothing.
- `enter_blocking` returns `.Invalid` outside a task, when a region is already active, or when the runtime is stopping. It returns `.Capacity` when every spare worker is busy. With `spare_workers = 0`, every call returns `.Capacity`.
- While a blocking region is active, waits and `checkpoint` return `.Invalid`, `yield` does nothing, and `check_cancel` reports cancellation or deadline without yielding. Do not wait on Weave in a blocking region.
- A task that returns while still inside a region has its accounting released, and its result becomes `.Invalid`.

## Trace and deadlock

Both options are off by default.

- `trace = true` records the latest 256 scheduler events. Each record names the task slot, its generation, the worker and an event kind. Read them with `runtime_trace_copy(id, out)`.
- `detect_deadlock = true` checks for a stall when a worker would sleep for lack of work. A stall is reported only when every live task is parked on a channel, select, join, semaphore or wait group, with no deadline, no timer and no blocking region. Any task waiting on a socket, file, pool job or external reason means no stall is reported.
- When a stall is found, each interruptible wait is woken with `.Deadlock`. Non-interruptible joins stay parked.
- Detection assumes that every producer is a task of the same runtime. A foreign thread that can complete a channel is invisible to it. Enable it only for programs where that holds.
- `runtime_status()` reports task slots, waits, workers, pool capacity and backend state for the calling runtime. Outside a runtime worker it returns `.Invalid`. Pool and scheduler counters are sampled separately. Use [shutdown and ownership rules](lifecycle.md) to interpret them.
- `runtime_snapshot(id, out)` copies every task slot into `out` and returns counters for the runtime. It can be called from any thread. Each task reports its id, parent, status, owner worker, wait reason, deadlines and cancellation. `runtime_current_id()` returns the id of the calling runtime.

## Stacks

- On Linux, each task runs on its own mapped stack. Stacks do not grow, so deep recursion and large frames must fit. The default size is 256 KiB.
- On Linux amd64, `stack_usage_current`, `stack_headroom` and `stack_resident_high_water` report current stack use, remaining space and page residency. See [stack notes](STACKS.md).
- Each task has its own temporary allocator, which grows from a 64 KiB minimum block on first allocation. Context changes and an independent random state survive yields.
- Windows switches fibers through the Win32 Fiber API. See [Windows](WINDOWS.md#scheduler-and-fibers).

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
| `.Invalid` | Invalid argument, missing task context or an operation forbidden inside a blocking region. |
| `.Unsupported` | An operation the platform does not provide. |
| `.Out_Of_Memory` | An allocation or thread creation failed, or a stack could not be mapped at first dispatch. |

Outside `run`, `sleep` and channel operations return `.Invalid`, and file and pool calls return `.Closed`.

## Runtime limits

Tasks run cooperatively on fixed-size stacks. A task can fail at first dispatch if its stack cannot be allocated. A panic escapes the task. See the platform notes for [Windows](WINDOWS.md) and [macOS](DARWIN.md).
