#+private

package weave

import "core:sync"

// A direct job keeps a normal task token for scope accounting and joins.
// Only the pool worker runs its body. No fiber, trampoline or task context.
Direct_Entry :: proc(data: rawptr, rt: ^Runtime, slot: u32, deadline: i64) -> Error

direct_submit_locked :: proc(rt: ^Runtime, slot: u32, entry: Direct_Entry, deadline: i64) -> bool {
	pools := (^Pools_Runtime)(scheduler_pools_enter())
	if pools == nil {return false}
	defer scheduler_pools_leave()
	t := &rt.tasks[slot]
	// direct_execute takes rt.mutex before reading the task, so it cannot
	// run past this publication until we finish recording the park.
	err := pool_enqueue(&pools.blocking, {
		rt = rt, direct = entry, slot = slot, data = t.data,
		deadline_ns = earlier_deadline(deadline, t.inherited_deadline_ns),
	})
	if err != .None { return false }
	t.owner = tls_worker
	t.state, t.wait_reason, t.wait_interruptible = .Parked, .Pool_Job, false
	rt.workers[t.owner].short_waits += 1
	trace_locked(rt, slot, .Park)
	return true
}

direct_execute :: proc(job: Pool_Job) {
	rt := job.rt
	sync.lock(&rt.mutex)
	t := &rt.tasks[job.slot]
	e: Error
	if t.cancelled {e = .Cancelled} else if deadline_expired(job.deadline_ns) {e = .Deadline} else {
		t.scope_parent_started = true
		trace_locked(rt, job.slot, .Dispatch)
	}
	sync.unlock(&rt.mutex)
	if e == .None {
		e = job.direct(job.data, rt, job.slot, job.deadline_ns)
		if e == .None {e = io_worker_stop(rt, job.slot, job.deadline_ns)}
	}
	sync.guard(&rt.mutex)
	publish_terminal_locked(rt, job.slot, e, true)
}

// Direct jobs can always run as ordinary tasks when held by a limited
// scope, when the pool is full or when an operation needs the ring path.
Direct_Frame :: struct($A: typeid, $T: typeid) {
	result:   Result(T),
	arg:      A,
	retire:   proc(_: A),
	deadline: i64,
}

direct_async :: proc(
	$T: typeid,
	arg: $A,
	deadline: i64,
	$work: proc(_: A, _: ^Runtime, _: u32, _: i64) -> (T, Error),
	$fallback: proc(_: A, _: i64) -> (T, Error),
	retire: proc(_: A) = nil,
	use_pool := true,
) -> Future(T) {
	Frame :: Direct_Frame(A, T)
	direct := proc(p: rawptr, rt: ^Runtime, slot: u32, d: i64) -> Error {
		f := (^Frame)(p)
		f.result.value, f.result.err = work(f.arg, rt, slot, d)
		return f.result.err
	}
	return owned_async(T, arg, deadline, fallback, direct if use_pool else nil, retire)
}

// Socket operations always run on a fiber. Pool-capable jobs share the
// same ownership and cleanup path whether or not the pool accepts them.
owned_async :: proc(
	$T: typeid, arg: $A, deadline: i64,
	$fallback: proc(_: A, _: i64) -> (T, Error),
	direct: Direct_Entry = nil, retire: proc(_: A) = nil,
) -> Future(T) {
	Frame :: Direct_Frame(A, T)
	frame, ok := task_frame(Frame)
	if !ok {
		if retire != nil {retire(arg)}
		return future_launch_failed(T, .Out_Of_Memory)
	}
	frame.retire = retire
	cleanup := proc(p: rawptr) {
		f := (^Frame)(p)
		if f.retire != nil {f.retire(f.arg)}
		// take_result clears transferred values before calling cleanup.
		when T == []byte {
			release_unclaimed_bytes(f.result.value)
		} else when T == Blob {
			blob_release(f.result.value)
		} else when T == []Dir_Entry {
			free_listing(f.result.value)
		} else when T == TCP_Socket {
			if f.result.value.generation != 0 { close(f.result.value) }
		}
		task_frame_cleanup(Frame)(p)
	}
	frame.arg, frame.deadline = arg, deadline
	entry := proc(p: rawptr) -> Error {
		f := (^Frame)(p)
		f.result.value, f.result.err = fallback(f.arg, f.deadline)
		return f.result.err
	}
	token, e := task_submit(entry, frame, cleanup, direct = direct, direct_deadline = deadline)
	if e != .None {cleanup(frame);return future_launch_failed(T, e)}
	return {ops = future_ops(T), token = token}
}
