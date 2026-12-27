package weave

import "core:os"
import "core:thread"
import "core:sync"
import "core:time"

POOL_WORKERS_DEFAULT :: 2
POOL_QUEUE_CAPACITY_DEFAULT :: 64

// POOL_NATIVE_RING_SUPPORTED reports whether this platform has the native submission ring (Linux io_uring).
// Elsewhere Options.enable_uring is accepted and ignored: positional file I/O uses the blocking pool.
POOL_NATIVE_RING_SUPPORTED :: ODIN_OS == .Linux

// Pools_Ring_State is the native ring on Linux. Elsewhere it is an empty placeholder that no code reads,
// because every ring call sits behind POOL_NATIVE_RING_SUPPORTED.
when POOL_NATIVE_RING_SUPPORTED {
	Pools_Ring_State :: Ring
} else {
	Pools_Ring_State :: struct {}
}

when ODIN_OS != .Windows { File_Port :: struct {} }

Pool_Kind :: enum { Blocking, CPU }

// POOL_FINISHED_* is the state of one submitted job, written by the worker and read by the caller.
// A job that is refused before it is queued never leaves POOL_FINISHED_NONE.
POOL_FINISHED_NONE :: 0
POOL_FINISHED_RAN :: 1     // invoked; the result is valid
POOL_FINISHED_EXPIRED :: 2 // its deadline passed while queued; it was never invoked

Pool_Job :: struct {
	direct: Direct_Entry,
	slot: u32,
	invoke: proc(rawptr),
	data: rawptr,
	wait: Wait_Token,
	deadline_ns: i64, // absolute, deadline_now_ns clock; 0 = none
	finished: ^int,
	// The waiter's runtime. The parked, noninterruptible waiter keeps it alive until it is woken,
	// so the worker wakes it directly. nil falls back to the registry lookup.
	rt: ^Runtime,
}

Pool :: struct {
	lock: sync.Mutex,
	ready: sync.Cond,
	jobs: []Pool_Job,
	head, count: int,
	closed: bool,
	threads: [dynamic]^thread.Thread,
	// Workers blocked in cond_wait on `ready`. Guarded by lock. A submit signals only when it is
	// non-zero, because a worker that is running or spinning re-checks the queue before it sleeps.
	waiting: int,
	// Workers polling submit_seq with the lock released. Each will
	// reacquire the lock and take a queued job before it can sleep.
	spinning: int,
	// Bumped atomically on submit while workers poll, and on close. A worker that has just finished a job spins
	// on it briefly, without the lock, before it sleeps.
	submit_seq: u64,
	spin: bool, // false on a single-core machine
}

Pools_Runtime :: struct {
	id: u64,
	blocking, cpu: Pool,
	uring: Pools_Ring_State,
	file_port: File_Port,
	// uring_enabled is true only where the ring exists and was requested. It is never true on Windows.
	uring_enabled: bool,
	// Callers currently using this runtime. Guarded by pools_lock. Shutdown removes the runtime
	// from the registry first, then waits for refs to reach zero before it stops or frees anything.
	refs: int,
}

pools_lock: sync.Mutex
pools: [32]^Pools_Runtime
pools_count: int

pool_init :: proc(p: ^Pool, workers, capacity: int) -> Error {
	if workers <= 0 || capacity <= 0 { return .Invalid }
	p.jobs = make([]Pool_Job, capacity)
	p.spin = SCHEDULER_SPIN_ENABLED && os.get_processor_core_count() > 1
	for _ in 0..<workers {
		worker := thread.create_and_start_with_poly_data(p, pool_worker, name = "weave-pool")
		if worker == nil {
			pool_shutdown(p)
			return .Out_Of_Memory
		}
		append(&p.threads, worker)
	}
	return .None
}

// deadline_expired reports whether an explicit absolute deadline has passed. Zero means no deadline.
@(private) deadline_expired :: proc(deadline_ns: i64) -> bool {
	return deadline_ns != 0 && deadline_now_ns() >= deadline_ns
}

// pool_task_deadline returns the calling task's effective deadline (its own, or the shorter one it
// inherited from a parent). It is 0 outside a task or when the task has none.
@(private) pool_task_deadline :: proc() -> i64 {
	rt := tls_runtime
	if rt == nil || tls_task == 0 { return 0 }
	sync.guard(&rt.mutex)
	return effective_deadline_locked(&rt.tasks[tls_task])
}

// call_deadline is the deadline a call works to. It is the shorter of the explicit deadline argument
// and the calling task's effective deadline (its own, or one inherited from a parent). Every entry
// point uses it, whether plain (explicit = 0) or _until, so a task deadline also refuses an expired
// call and skips a job that is still queued when it passes. Cleanup never calls it, so a release
// always runs. A started job still drains, and its result is kept with .Deadline.
@(private) call_deadline :: proc(explicit: i64) -> i64 {
	return earlier_deadline(explicit, pool_task_deadline())
}

pool_shutdown :: proc(p: ^Pool) {
	sync.mutex_lock(&p.lock)
	p.closed = true
	sync.atomic_add(&p.submit_seq, 1)
	sync.cond_broadcast(&p.ready)
	sync.mutex_unlock(&p.lock)
	for worker in p.threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	delete(p.threads)
	delete(p.jobs)
	p.head, p.count = 0, 0
}

// Wake a sleeping thread only for work that the polling workers cannot
// cover. Serial bursts stay on a warm worker. More jobs still fan out.
@(private) pool_enqueue :: proc(p: ^Pool, job: Pool_Job) -> Error {
	sync.guard(&p.lock)
	if p.closed { return .Closed }
	if p.count == len(p.jobs) { return .Capacity }
	p.jobs[(p.head + p.count) % len(p.jobs)] = job
	p.count += 1
	if p.spinning > 0 { sync.atomic_add(&p.submit_seq, 1) }
	if p.waiting > 0 && p.count > p.spinning { sync.cond_signal(&p.ready) }
	return .None
}

pool_worker :: proc(p: ^Pool) {
	ran_job := false
	spin_budget := i64(SCHEDULER_IDLE_SPIN_NS)
	for {
		sync.mutex_lock(&p.lock)
		if ran_job && p.spin && p.count == 0 && !p.closed {
			// Jobs tend to arrive in runs. After finishing one, wait a bounded moment for the next
			// without sleeping, so a steady caller does not pay a futex wake per job.
			p.spinning += 1
			seen := sync.atomic_load(&p.submit_seq)
			sync.mutex_unlock(&p.lock)
			adaptive_spin(&p.submit_seq, seen, &spin_budget)
			sync.mutex_lock(&p.lock)
			p.spinning -= 1
		}
		for p.count == 0 && !p.closed {
			p.waiting += 1
			sync.cond_wait(&p.ready, &p.lock)
			p.waiting -= 1
		}
		if p.count == 0 && p.closed { sync.mutex_unlock(&p.lock); return }
		job := p.jobs[p.head]
		p.jobs[p.head] = {}
		p.head = (p.head + 1) % len(p.jobs)
		p.count -= 1
		sync.mutex_unlock(&p.lock)
		ran_job = true
		if job.direct != nil { direct_execute(job); continue }
		if deadline_expired(job.deadline_ns) {
			// The deadline passed while the job waited in the queue. Skip the invocation entirely, so
			// the job's effect never happens. The caller reads the state before it is woken.
			if job.finished != nil { sync.atomic_store(job.finished, POOL_FINISHED_EXPIRED) }
		} else {
			job.invoke(job.data)
		}
		// invoke publishes the complete result before waking. It does not touch
		// job.data after the wake, so the resumed task may immediately free it.
		wait_wake_pinned(job.rt, job.wait, .None)
	}
}

pools_init :: proc(id: u64, blocking_workers: int = 0, cpu_workers: int = 0, pool_capacity: int = 0, enable_uring: bool = false, enable_iocp: bool = false) -> Error {
	if blocking_workers < 0 || cpu_workers < 0 || pool_capacity < 0 { return .Invalid }
	bw, cw, cap := blocking_workers, cpu_workers, pool_capacity
	if bw == 0 { bw = POOL_WORKERS_DEFAULT }
	if cw == 0 { cw = POOL_WORKERS_DEFAULT }
	if cap == 0 { cap = POOL_QUEUE_CAPACITY_DEFAULT }
	return pools_init_internal(id, bw, cw, cap, enable_uring, enable_iocp)
}

pools_init_with_limits :: proc(id: u64, blocking_workers, cpu_workers, capacity: int) -> Error {
	return pools_init_internal(id, blocking_workers, cpu_workers, capacity, false)
}

@(private)
pools_init_internal :: proc(id: u64, blocking_workers, cpu_workers, capacity: int, enable_uring: bool, enable_iocp := false) -> (err: Error) {
	if blocking_workers <= 0 || cpu_workers <= 0 || capacity <= 0 { return .Invalid }
	sync.guard(&pools_lock)
	if pools_index_locked(id) >= 0 { return .Busy }
	if pools_count == len(pools) { return .Capacity }
	runtime := new(Pools_Runtime)
	if runtime == nil { return .Out_Of_Memory }
	defer if err != .None { free(runtime) }
	runtime.id = id
	runtime.uring_enabled = enable_uring && POOL_NATIVE_RING_SUPPORTED
	pool_init(&runtime.blocking, blocking_workers, capacity) or_return
	defer if err != .None { pool_shutdown(&runtime.blocking) }
	pool_init(&runtime.cpu, cpu_workers, capacity) or_return
	when ODIN_OS == .Windows {
		defer if err != .None { pool_shutdown(&runtime.cpu) }
		if enable_iocp && !file_port_init(&runtime.file_port) { return .IO }
	} else when POOL_NATIVE_RING_SUPPORTED {
		// A kernel that refuses the ring still has a working pool fallback.
		if enable_uring { _ = ring_init(&runtime.uring) }
	}
	pools[pools_count] = runtime
	pools_count += 1
	return .None
}

@(private) pools_index_locked :: proc(id: u64) -> int {
	for runtime, i in pools[:pools_count] {
		if runtime.id == id { return i }
	}
	return -1
}

// Runtime lifecycle hook. Shutdown waits for outstanding borrows and
// must run on the host after worker joins, never on a scheduler task.
pools_shutdown :: proc(id: u64) {
	if tls_task != 0 { return }
	sync.mutex_lock(&pools_lock)
	idx := pools_index_locked(id)
	if idx < 0 { sync.mutex_unlock(&pools_lock); return }
	runtime := pools[idx]
	pools_count -= 1
	pools[idx] = pools[pools_count]
	pools[pools_count] = nil
	sync.mutex_unlock(&pools_lock)
	// Removed from the registry, so no new caller can acquire it. Wait for callers already inside it.
	// Their jobs finish on live workers, which stop only after this wait.
	scheduler_pools_detach(id)
	for {
		sync.mutex_lock(&pools_lock)
		busy := runtime.refs
		sync.mutex_unlock(&pools_lock)
		if busy == 0 { break }
		time.sleep(time.Millisecond)
	}
	when POOL_NATIVE_RING_SUPPORTED {
		ring_close(&runtime.uring)
	}
	when ODIN_OS == .Windows { file_port_destroy(&runtime.file_port) }
	pool_shutdown(&runtime.blocking)
	pool_shutdown(&runtime.cpu)
	free(runtime)
}

// pools_find looks up a runtime without taking a reference. It is for inspection in tests and must
// not be used to reach the pools, because shutdown may free the runtime after this returns.
pools_find :: proc(id: u64) -> ^Pools_Runtime {
	sync.guard(&pools_lock)
	if i := pools_index_locked(id); i >= 0 { return pools[i] }
	return nil
}

// pools_acquire finds the runtime and takes a reference that keeps it alive. Pair every non-nil result
// with pools_release. A runtime being shut down is not found, so the call fails with .Closed.
pools_acquire :: proc(id: u64) -> ^Pools_Runtime {
	sync.guard(&pools_lock)
	i := pools_index_locked(id)
	if i < 0 { return nil }
	pools[i].refs += 1
	return pools[i]
}

pools_release :: proc(runtime: ^Pools_Runtime) {
	if runtime == nil { return }
	sync.mutex_lock(&pools_lock)
	runtime.refs -= 1
	sync.mutex_unlock(&pools_lock)
}

Pool_Call :: struct($A: typeid, $R: typeid) {
	fn: proc(A) -> R,
	arg: A,
	result: R,
	finished: int, // POOL_FINISHED_*, written atomically
}

pool_invoke :: proc($A: typeid, $R: typeid) -> proc(rawptr) {
	invoke :: proc(data: rawptr) {
		call := cast(^Pool_Call(A, R))data
		call.result = call.fn(call.arg)
		sync.atomic_store(&call.finished, POOL_FINISHED_RAN)
	}
	return invoke
}

// pool_submit_wait queues one job and parks the calling task until a worker has finished with it.
//
// The wait is noninterruptible, so task_cancel never wakes it. The argument storage therefore
// stays valid until the worker has published its state. The park is awaited once. If it returns
// an error after the job was queued, the call still spins on `finished`, because the worker still
// holds that storage. `gate` refuses a caller that is already cancelled before anything is queued.
// Cleanup passes gate = false so that a release reaches the pool even after cancellation.
//
// `deadline_ns` is an absolute deadline on the deadline_now_ns clock (0 = none). It is checked in
// three places, and only the first two stop an invocation:
//   - before queueing: an expired call returns .Deadline and is never queued;
//   - when a worker dequeues the job: an expired job is skipped, so it is never invoked;
//   - after the job ran: the result stands, and .Deadline is reported with it.
// A job that has started always runs to completion, so the caller never returns a borrowed buffer
// while a worker still uses it. Because of that, a deadline cannot end the caller's park early:
// the caller returns as soon as a worker reaches the job, whether to skip or to finish it.
//
// Once a job has run, its result stands. A cancellation that arrived while it ran is reported
// as .Cancelled after the result is complete, never in place of it.
pool_submit_wait :: proc(pool: ^Pool, invoke: proc(rawptr), data: rawptr, finished: ^int, gate := true, deadline_ns: i64 = 0, inherit_deadline := false) -> Error {
	// One runtime critical section covers the gate, the deadline (with inherit_deadline, the shorter
	// of deadline_ns and the task's own, as call_deadline) and the wait registration.
	wait, deadline, err := wait_begin_pool(gate, inherit_deadline, deadline_ns)
	if err != .None { return err }
	err = pool_enqueue(pool, {invoke = invoke, data = data, wait = wait, deadline_ns = deadline, finished = finished, rt = tls_runtime})
	if err != .None {
		wait_abort(wait)
		return err
	}

	// The park reports the cancellation flag and task deadline from the section that ends the wait.
	park_err, cancelled, task_deadline := wait_park_status(wait, interruptible = false)
	for sync.atomic_load(finished) == POOL_FINISHED_NONE { sync.cpu_relax() }
	if park_err != .None { return park_err }
	if sync.atomic_load(finished) == POOL_FINISHED_EXPIRED { return .Deadline }
	if cancelled { return .Cancelled }
	if deadline_expired(task_deadline) || deadline_expired(deadline) { return .Deadline }
	return .None
}

// pool_run runs fn on a pool worker and parks the caller until the job finishes or is skipped.
//
// `ran` reports whether the job was invoked. When it was, `result` is the job's own result and is
// valid even when `err` is .Cancelled or .Deadline. When `ran` is false the job never started, and
// `err` says why (.Deadline for an expired call or queued job, .Cancelled, .Capacity, .Closed, ...).
// `gate` is passed to pool_submit_wait. `deadline_ns` is absolute; 0 means none. With
// `inherit_deadline` the call also works to the calling task's deadline, as if deadline_ns had been
// passed through call_deadline, but without a separate lock for it.
pool_run :: proc(kind: Pool_Kind, fn: proc($A) -> $R, arg: A, gate: bool, deadline_ns: i64 = 0, inherit_deadline := false) -> (result: R, ran: bool, err: Error) {
	// A nil procedure, including a typed nil variable, has nothing to run. Refuse it here, because a
	// worker would otherwise call it and crash the process.
	if fn == nil { return {}, false, .Invalid }
	// A task reaches its own runtime's pools through the runtime. Anything else, and a runtime
	// whose pools are closing, goes through the registry.
	pool_runtime := cast(^Pools_Runtime)scheduler_pools_enter()
	direct := pool_runtime != nil
	if !direct {
		pool_runtime = pools_acquire(runtime_id())
		if pool_runtime == nil { return {}, false, .Closed }
	}
	defer if direct { scheduler_pools_leave() } else { pools_release(pool_runtime) }
	// The non-interruptible wait keeps this fiber's stack alive until the
	// worker publishes finished. Bound the stack cost for large user types.
	Call :: Pool_Call(A, R)
	pool := &pool_runtime.blocking
	if kind == .CPU { pool = &pool_runtime.cpu }
	when size_of(Call) <= 512 {
		call := Call{fn = fn, arg = arg}
		return pool_call_wait(pool, &call, gate, deadline_ns, inherit_deadline)
	} else {
		call := new(Call)
		if call == nil { return {}, false, .Out_Of_Memory }
		defer free(call)
		call.fn, call.arg = fn, arg
		return pool_call_wait(pool, call, gate, deadline_ns, inherit_deadline)
	}
}

@(private)
pool_call_wait :: proc(pool: ^Pool, call: ^Pool_Call($A, $R), gate: bool, deadline_ns: i64, inherit_deadline: bool) -> (result: R, ran: bool, err: Error) {
	err = pool_submit_wait(pool, pool_invoke(A, R), call, &call.finished, gate, deadline_ns, inherit_deadline)
	ran = sync.atomic_load(&call.finished) == POOL_FINISHED_RAN
	if ran { result = call.result }
	return
}

// pool_run_cleanup runs a job whose effect must happen, such as closing a descriptor. It ignores
// cancellation and has no deadline, so the effect is not skipped because the caller ran out of
// time. When the queue is full it yields and tries again, so the effect is never skipped for
// capacity reasons. It gives up only when the pool is closed or the call is outside a task.
pool_run_cleanup :: proc(kind: Pool_Kind, fn: proc($A) -> $R, arg: A) -> (result: R, ran: bool, err: Error) {
	for {
		result, ran, err = pool_run(kind, fn, arg, false)
		if ran || err != .Capacity { return }
		yield()
	}
}

blocking :: proc(fn: proc($A) -> $R, arg: A) -> (R, Error) { return blocking_until(fn, arg, 0) }

// blocking_until is blocking with an absolute deadline (deadline_now_ns clock, 0 = none). See pool_submit_wait.
blocking_until :: proc(fn: proc($A) -> $R, arg: A, deadline_ns: i64) -> (R, Error) {
	result, _, err := pool_run(.Blocking, fn, arg, true, deadline_ns, true)
	return result, err
}

cpu :: proc(fn: proc($A) -> $R, arg: A) -> (R, Error) { return cpu_until(fn, arg, 0) }

// cpu_until is cpu with an absolute deadline (deadline_now_ns clock, 0 = none). See pool_submit_wait.
cpu_until :: proc(fn: proc($A) -> $R, arg: A, deadline_ns: i64) -> (R, Error) {
	result, _, err := pool_run(.CPU, fn, arg, true, deadline_ns, true)
	return result, err
}

// blocking_until_outcome is blocking_until that also reports whether the job started. Use it when a
// side effect may have happened after an error. `ran` is false when the job was never invoked: it was
// refused, skipped in the queue, or never queued. It is true when a worker invoked the job. A started
// job always completes, so `value` is its result even when `err` is .Deadline or .Cancelled.
blocking_until_outcome :: proc(fn: proc($A) -> $R, arg: A, deadline_ns: i64) -> (value: R, err: Error, ran: bool) {
	value, ran, err = pool_run(.Blocking, fn, arg, true, deadline_ns, true)
	return
}

// cpu_until_outcome is cpu_until that also reports whether the job started. See blocking_until_outcome.
cpu_until_outcome :: proc(fn: proc($A) -> $R, arg: A, deadline_ns: i64) -> (value: R, err: Error, ran: bool) {
	value, ran, err = pool_run(.CPU, fn, arg, true, deadline_ns, true)
	return
}
