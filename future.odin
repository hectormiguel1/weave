package weave

import "base:intrinsics"
import "base:runtime"
import "core:log"
import "core:sync"
import "core:time"

// Future is a single-consumer handle owned by the task that launched it.
// Copies are aliases of the same child token. The first await, cancel_and_join
// or release that consumes the token makes every alias stale: the generation
// check in the scheduler then rejects it with .Invalid_Future.
Future :: struct($T: typeid) {
	using ops:      ^Future_Ops(T),
	token:       Task_Token,
	ready_error: Error,
	failed:      bool,
}

// Future_Ops is initialized once per result type by future_ops. The static
// local is linker-initialized and immutable after package initialization.
@(private) Future_Ops :: struct($T: typeid) {
	await:              proc(Future(T)) -> (T, Error),
	await_until:        proc(Future(T), i64) -> (T, Error),
	await_until_outcome: proc(Future(T), i64) -> (T, Error, bool),
	await_timeout:      proc(Future(T), time.Duration) -> (T, Error),
	cancel:             proc(Future(T)) -> Error,
	cancel_and_join:    proc(Future(T)) -> Error,
	is_ready:           proc(Future(T)) -> bool,
	is_cancelled:       proc(Future(T)) -> bool,
	try_await:          proc(Future(T)) -> (T, Error, bool),
	status:             proc(Future(T)) -> Future_Status,
	then:               proc(Future(T), proc(T) -> (T, Error)) -> Future(T),
	then_on:            proc(Future(T), ^Dispatcher, proc(T, Error)) -> Error,
}

Future_Status :: enum { Launch_Failed, Pending, Ready, Cancelled, Stale }

@(private) future_ops :: proc($T: typeid) -> ^Future_Ops(T) {
	@(static) ops := Future_Ops(T){
		await = await, try_await = try_await, await_timeout = await_timeout,
		await_until = await_until, await_until_outcome = await_until_outcome,
		cancel = cancel, cancel_and_join = cancel_and_join,
		status = status, is_ready = is_ready, is_cancelled = is_cancelled,
		then = then_plain, then_on = then_on_plain,
	}
	return &ops
}

// Binding copies the capture and aliases the future. Only the continuation
// consumes the future. Use the free form of then to change the result type.
Captured_Future :: struct($T, $C: typeid) {
	future:  Future(T),
	value:   C,
	then:    proc(Captured_Future(T, C), proc(C, T) -> (T, Error)) -> Future(T),
	then_on: proc(Captured_Future(T, C), ^Dispatcher, proc(C, T, Error)) -> Error,
}

capture :: proc(f: Future($T), value: $C) -> Captured_Future(T, C) {
	return {
		future = f, value = value,
		then = proc(bound: Captured_Future(T, C), transform: proc(C, T) -> (T, Error)) -> Future(T) {
			return then(bound.future, bound.value, transform)
		},
		then_on = proc(bound: Captured_Future(T, C), queue: ^Dispatcher, callback: proc(C, T, Error)) -> Error {
			return then_on(bound.future, queue, bound.value, callback)
		},
	}
}

// Result is the first field of every future frame. Await reads it through the
// frame pointer without needing the procedure shape.
Result :: struct($T: typeid) { value: T, err: Error }

// Frames own a copy of the procedure and its argument. Each lives on the heap
// until task_release (or scope reap) invokes its cleanup exactly once.
Frame0_Value :: struct($T: typeid) { result: Result(T), fn: proc() -> T }
Frame0_Error :: struct($T: typeid) { result: Result(T), fn: proc() -> (T, Error) }
Frame0_Void  :: struct { result: Result(Unit), fn: proc() }
Frame0_Status :: struct { result: Result(Unit), fn: proc() -> Error }
Frame1_Value :: struct($A: typeid, $T: typeid) { result: Result(T), arg: A, fn: proc(A) -> T }
Frame1_Error :: struct($A: typeid, $T: typeid) { result: Result(T), arg: A, fn: proc(A) -> (T, Error) }
Frame1_Void  :: struct($A: typeid) { result: Result(Unit), arg: A, fn: proc(A) }
Frame1_Status :: struct($A: typeid) { result: Result(Unit), arg: A, fn: proc(A) -> Error }

@(private) future_launch_failed :: proc($T: typeid, err: Error) -> Future(T) {
	log.debugf("weave/future: launch failed (%v)", err)
	scope_record_admission_error(err)
	return Future(T){ops = future_ops(T), ready_error = err, failed = true}
}

frame_free :: proc(data: rawptr) {
	free(data, runtime.heap_allocator())
}

alloc_frame :: proc($F: typeid) -> (^F, bool) {
	frame, err := new(F, runtime.heap_allocator())
	return frame, err == nil
}

// launch submits a frame. On admission failure it frees the frame here, so the
// caller never has to clean up a frame that was not accepted.
launch :: proc($T: typeid, frame: ^$F, entry: Task_Entry) -> Future(T) {
	token, err := task_submit(entry, frame, frame_free)
	if err != .None {
		frame_free(frame)
		return future_launch_failed(T, err)
	}
	return Future(T){ops = future_ops(T), token = token}
}

// Non-generic entries for void and error-only procedures.
entry0_void :: proc(data: rawptr) -> Error {
	frame := (^Frame0_Void)(data)
	frame.fn()
	return nil
}
entry0_status :: proc(data: rawptr) -> Error {
	frame := (^Frame0_Status)(data)
	return frame.fn()
}

// Allocate directly into the final frame. In particular, a large result
// never needs a temporary on the launching fiber's stack.
@(private) call_frame :: proc($F: typeid, fn: $Fn, arg: $A) -> (^F, Error) {
	if fn == nil { return nil, .Invalid }
	frame, ok := alloc_frame(F)
	if !ok { return nil, .Out_Of_Memory }
	frame.fn = fn
	when intrinsics.type_has_field(F, "arg") { frame.arg = arg }
	return frame, .None
}

// Launch a zero- or one-argument frame. Only the matching call shape is
// emitted per specialization. A lone Error is a value for async.
@(private) frame_entry :: proc($T, $F, $A: typeid) -> Task_Entry {
	return proc(data: rawptr) -> Error {
		f := (^F)(data)
		when F == Frame0_Void {
			return entry0_void(data)
		} else when F == Frame0_Status {
			return entry0_status(data)
		} else when F == Frame1_Void(A) {
			f.fn(f.arg)
		} else when F == Frame1_Status(A) {
			return f.fn(f.arg)
		} else when F == Frame0_Error(T) {
			f.result.value, f.result.err = f.fn()
		} else when F == Frame1_Error(A, T) {
			f.result.value, f.result.err = f.fn(f.arg)
		} else {
			when F == Frame0_Value(T) {
				f.result.value = f.fn()
			} else {
				f.result.value = f.fn(f.arg)
			}
			when T == Error { scope_set_child_status_value(f.result.value) }
		}
		return f.result.err
	}
}

@(private) async_call :: proc($T, $F: typeid, fn: $Fn, arg: $A) -> Future(T) {
	frame, err := call_frame(F, fn, arg)
	if err != .None { return future_launch_failed(T, err) }
	return launch(T, frame, frame_entry(T, F, A))
}

async0_value :: proc(fn: proc() -> $T) -> Future(T) { return async_call(T, Frame0_Value(T), fn, Unit{}) }

async0_error :: proc(fn: proc() -> ($T, Error)) -> Future(T) {
	return async_call(T, Frame0_Error(T), fn, Unit{})
}

async0_void :: proc(fn: proc()) -> Future(Unit) { return async_call(Unit, Frame0_Void, fn, Unit{}) }

async1_value :: proc(fn: proc($A) -> $T, arg: A) -> Future(T) {
	return async_call(T, Frame1_Value(A, T), fn, arg)
}

async1_error :: proc(fn: proc($A) -> ($T, Error), arg: A) -> Future(T) {
	return async_call(T, Frame1_Error(A, T), fn, arg)
}

async1_void :: proc(fn: proc($A), arg: A) -> Future(Unit) {
	return async_call(Unit, Frame1_Void(A), fn, arg)
}

async :: proc{async0_value, async0_error, async0_void, async1_value, async1_error, async1_void}

// owned_data validates a token and checks that the calling task launched it.
// It does not join, consume or release anything.
owned_data :: proc(token: Task_Token) -> (rawptr, Error) { return task_data(token) }

// finish joins a validated child without interruption and releases its frame
// exactly once. The frame is released only when the join completed, so a join
// that did not finish never frees a live frame.
finish :: proc(token: Task_Token) -> Error {
	_, err, _ := future_consume(
		Future(Unit){token = token}, false, false, 0,
		take_value = false, allow_unowned = true, foreign_runtime_error = .Invalid,
	)
	return err
}

@(private) release_result :: proc(value: $T) {
	when T == []byte {
		release_unclaimed_bytes(value)
	} else when T == Blob {
		blob_release(value)
	} else when T == []Dir_Entry {
		free_listing(value)
	} else when T == TCP_Socket {
		if value.generation != 0 { close(value) }
	}
}

// Once detached from its slot the frame is private to the consumer. Copy
// potentially large payloads and run cleanup without holding the scheduler lock.
@(private) take_result :: proc(
	$T: typeid, data: rawptr, cleanup: Task_Cleanup, join_err: Error, take_value := true,
) -> (T, Error) {
	if !take_value {
		if cleanup != nil { cleanup(data) }
		return T{}, join_err
	}
	result := (^Result(T))(data)
	value, err := result.value, result.err
	if err == .None { err = join_err }
	when T == []Dir_Entry {
		if err != .None && cleanup == async_ls_cleanup {
			free_listing(value)
			value = nil
		}
	}
	// Transfer owned buffers and sockets before freeing their launch frames.
	when T == []byte || T == []Dir_Entry || T == TCP_Socket || T == Blob { result.value = {} }
	if cleanup != nil { cleanup(data) }
	return value, err
}

// await joins the child without interruption, so a cancelled waiter still drains
// the child. It returns the value and error together, then releases the frame. A
// second await on the same handle or any alias returns .Invalid_Future. Inside a
// blocking region it returns .Invalid before touching the handle, so a live frame
// is never read or released.
await :: proc(f: Future($T)) -> (T, Error) {
	value, err, _ := future_consume(f, false, false, 0)
	return value, err
}

// await_until waits for the child until deadline_ns (monotonic, from
// deadline_after). A zero deadline sets no timeout of its own: the wait ends only
// when the child completes or the waiter is cancelled. If the deadline passes or
// the waiter is cancelled first, the call returns .Deadline or .Cancelled and
// leaves the handle unconsumed, so the caller may wait again. Once the child has
// completed, the result is consumed even when its own error is .Deadline or
// .Cancelled. Inside a blocking region it returns .Invalid before touching the
// handle.
await_until :: proc(f: Future($T), deadline_ns: i64) -> (T, Error) {
	value, err, _ := await_until_outcome(f, deadline_ns)
	return value, err
}

// await_until_outcome reports whether the child completed and its
// result was consumed. completed is false for launch failures, stale/foreign
// handles, blocking-region rejection, waiter cancellation, and timeout. When
// completed is true, err belongs to the child (including .Deadline or
// .Cancelled returned by the child), never to the waiter's deadline.
await_until_outcome :: proc(f: Future($T), deadline_ns: i64) -> (value: T, err: Error, completed: bool) {
	return future_consume(f, false, true, deadline_ns)
}

// await_timeout is the duration-based form of await_until. A nonpositive
// duration is an immediate poll; zero is not an infinite wait.
await_timeout :: proc(f: Future($T), timeout: time.Duration) -> (T, Error) {
	return await_until(f, deadline_after(timeout))
}

// try_await consumes and returns a completed child result. If the child is
// still running, it returns T{}, .None, false without parking the caller.
try_await :: proc(f: Future($T)) -> (value: T, err: Error, completed: bool) {
	return future_consume(f, true, false, 0)
}

// Most fan-out joins find an already completed child. Validate ownership,
// observe the result and release the slot in a single critical section.
// A pending child stays owned by this task while the join parks.
@(private)
future_consume :: proc(
	f: Future($T), poll, interruptible: bool, deadline_ns: i64,
	take_value := true, allow_unowned := false, foreign_runtime_error := Error.Invalid_Future,
) -> (value: T, err: Error, completed: bool) {
	if f.failed { return T{}, f.ready_error, false }
	if blocking_region_active() { return T{}, .Invalid, false }
	rt := tls_runtime
	if rt == nil || f.token.runtime != rt.id { return T{}, foreign_runtime_error, false }
	data: rawptr
	cleanup: Task_Cleanup
	{
		sync.guard(&rt.mutex)
		if !task_valid_locked(rt, f.token) || (!allow_unowned && !future_owned_locked(rt, f.token)) {
			return T{}, .Invalid_Future, false
		}
		t := &rt.tasks[f.token.slot]
		if poll && t.state != .Complete { return }
		err = join_pending_locked(rt, t, interruptible, deadline_ns)
		if err != .None { return }
		t.observed = true
		err = t.result
		if t.parent == current_task() {
			cleanup, data = task_release_locked(rt, f.token.slot)
		}
	}
	value, err = take_result(T, data, cleanup, err, take_value)
	return value, err, true
}

// future_snapshot reads task state under the scheduler lock. It does not
// reserve or consume the future; state can change as soon as it returns.
future_snapshot :: proc(f: Future($T)) -> (Future_Status, bool) {
	if f.failed { return .Launch_Failed, f.ready_error == .Cancelled }
	rt := tls_runtime
	if rt == nil { return .Stale, false }
	sync.guard(&rt.mutex)
	if !future_owned_locked(rt, f.token) { return .Stale, false }
	t := &rt.tasks[f.token.slot]
	if t.state != .Complete { return .Pending, t.cancelled }
	if t.result == .Cancelled { return .Cancelled, true }
	return .Ready, t.cancelled
}

status :: proc(f: Future($T)) -> Future_Status {
	state, _ := future_snapshot(f)
	return state
}

is_ready :: proc(f: Future($T)) -> bool {
	state, _ := future_snapshot(f)
	return state == .Launch_Failed || state == .Ready || state == .Cancelled
}

is_cancelled :: proc(f: Future($T)) -> bool {
	_, cancelled := future_snapshot(f)
	return cancelled
}

// cancel requests cooperative cancellation of the child. It does not consume
// the handle and does not wait for the child to finish.
cancel :: proc(f: Future($T)) -> Error {
	if f.failed { return f.ready_error }
	return cancel_in_runtime(tls_runtime, f.token, owned = true)
}

// cancel_and_join cancels the child, drains it without interruption, and
// releases its frame. It returns the child's join result. A consumed, foreign
// or failed handle does nothing and returns its error, so the call is safe as a
// defer that runs after resource cleanup. Inside a blocking region it returns
// .Invalid without cancelling, joining or releasing anything.
cancel_and_join :: proc(f: Future($T)) -> Error {
	if f.failed { return f.ready_error }
	if blocking_region_active() { return .Invalid }
	cancel(f) or_return
	_, err, _ := future_consume(f, false, false, 0, take_value = false)
	return err
}

// spawn takes a result-free child. Its token is not returned, so the scheduler
// reaps it: detached children release their frame through scope reap, and an
// error from a `proc() -> Error` body is kept as the detached task result for
// that reap to report.
spawn :: proc{spawn0_void, spawn0_status, spawn1_void, spawn1_status}

@(private) spawn_call :: proc($F: typeid, fn: $Fn, arg: $A) -> Error {
	frame, err := call_frame(F, fn, arg)
	if err != .None {
		scope_record_admission_error(err)
		return err
	}
	return spawn_submit(frame, frame_entry(Unit, F, A))
}

spawn0_void :: proc(fn: proc()) -> Error { return spawn_call(Frame0_Void, fn, Unit{}) }
spawn0_status :: proc(fn: proc() -> Error) -> Error { return spawn_call(Frame0_Status, fn, Unit{}) }
spawn1_void :: proc(fn: proc($A), arg: A) -> Error { return spawn_call(Frame1_Void(A), fn, arg) }
spawn1_status :: proc(fn: proc($A) -> Error, arg: A) -> Error { return spawn_call(Frame1_Status(A), fn, arg) }

spawn_submit :: proc(frame: ^$F, entry: Task_Entry) -> Error {
	_, err := task_submit(entry, frame, frame_free, detached_result = true)
	if err != .None {
		log.debugf("weave/future: spawn failed (%v)", err)
		frame_free(frame)
		scope_record_admission_error(err)
	}
	return err
}
