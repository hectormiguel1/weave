package weave

import "core:log"
import "core:os"
import "core:thread"
import "core:sync"
import "core:time"
import "base:runtime"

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
	if p == nil || workers <= 0 || capacity <= 0 {
		log.debugf("weave/pools: invalid pool_init args (has_pool=%v workers=%d capacity=%d)",
			p != nil, workers, capacity)
		return .Invalid
	}
	if capacity > max(int)/size_of(Pool_Job) || workers > max(int)/size_of(^thread.Thread) {
		log.errorf("weave/pools: pool_init overflow (workers=%d capacity=%d)", workers, capacity)
		return .Out_Of_Memory
	}
	jobs, jobs_err := make([]Pool_Job, capacity)
	if jobs_err != nil {
		log.errorf("weave/pools: failed to allocate %d pool jobs: %v", capacity, jobs_err)
		return .Out_Of_Memory
	}
	threads, threads_err := make([dynamic]^thread.Thread, 0, workers)
	if threads_err != nil {
		delete(jobs)
		log.errorf("weave/pools: failed to allocate %d worker thread slots: %v", workers, threads_err)
		return .Out_Of_Memory
	}
	p.jobs = jobs
	p.threads = threads
	p.head, p.count = 0, 0
	p.closed = false
	p.spin = SCHEDULER_SPIN_ENABLED && os.get_processor_core_count() > 1
	for i in 0..<workers {
		worker := thread.create_and_start_with_poly_data2(p, context.logger, pool_worker_start, name = "weave-pool")
		if worker == nil {
			log.errorf("weave/pools: failed to start pool worker %d/%d", i, workers)
			pool_shutdown(p)
			return .Out_Of_Memory
		}
		// Preallocated to workers above, so append does not allocate here.
		append(&p.threads, worker)
	}
	log.debugf("weave/pools: pool initialized (workers=%d capacity=%d spin=%v)", workers, capacity, p.spin)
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
	count := len(p.threads)
	for worker in p.threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	delete(p.threads)
	delete(p.jobs)
	p.threads = nil
	p.jobs = nil
	p.head, p.count = 0, 0
	log.debugf("weave/pools: pool shutdown complete (workers=%d)", count)
}

// Wake a sleeping thread only for work that the polling workers cannot
// cover. Serial bursts stay on a warm worker. More jobs still fan out.
@(private) pool_enqueue :: proc(p: ^Pool, job: Pool_Job) -> Error {
	sync.mutex_lock(&p.lock)
	if p.closed {
		sync.mutex_unlock(&p.lock)
		log.debug("weave/pools: enqueue rejected (pool closed)")
		return .Closed
	}
	if p.count == len(p.jobs) {
		cap_len := len(p.jobs)
		sync.mutex_unlock(&p.lock)
		log.debugf("weave/pools: enqueue rejected (queue full, capacity=%d)", cap_len)
		return .Capacity
	}
	p.jobs[(p.head + p.count) % len(p.jobs)] = job
	p.count += 1
	if p.spinning > 0 { sync.atomic_add(&p.submit_seq, 1) }
	if p.waiting > 0 && p.count > p.spinning { sync.cond_signal(&p.ready) }
	sync.mutex_unlock(&p.lock)
	return .None
}

@(private) pool_worker_start :: proc(p: ^Pool, logger: runtime.Logger) {
	context.logger = logger
	log.debug("weave/pools: worker started")
	defer log.debug("weave/pools: worker stopped")
	pool_worker(p)
}

pool_worker :: proc(p: ^Pool) {
	ran_job := false
	for {
		sync.mutex_lock(&p.lock)
		if ran_job && p.spin && p.count == 0 && !p.closed {
			// Jobs tend to arrive in runs. After finishing one, wait a bounded moment for the next
			// without sleeping, so a steady caller does not pay a futex wake per job.
			p.spinning += 1
			seen := sync.atomic_load(&p.submit_seq)
			sync.mutex_unlock(&p.lock)
			_ = scheduler_idle_spin(&p.submit_seq, seen)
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
			// The deadline passed while the job waited in the queue. Skip the invocation entirely, then
			// publish expiration before waking the caller.
			if job.finished != nil { sync.atomic_store(job.finished, POOL_FINISHED_EXPIRED) }
		} else {
			job.invoke(job.data)
		}
		// invoke publishes the complete result before waking. It does not touch
		// job.data after the wake, so the resumed task may immediately free it.
		wait_wake_pinned(job.rt, job.wait, .None)
	}
}

pools_init :: proc(
	id: u64, blocking_workers: int = 0, cpu_workers: int = 0,
	pool_capacity: int = 0, enable_uring: bool = false, enable_iocp: bool = false,
) -> Error {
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
pools_init_internal :: proc(
	id: u64, blocking_workers, cpu_workers, capacity: int, enable_uring: bool, enable_iocp := false,
) -> (err: Error) {
	if blocking_workers <= 0 || cpu_workers <= 0 || capacity <= 0 {
		log.debugf("weave/pools: invalid pools_init limits for runtime %d (blocking=%d cpu=%d capacity=%d)",
			id, blocking_workers, cpu_workers, capacity)
		return .Invalid
	}
	sync.lock(&pools_lock)
	if pools_index_locked(id) >= 0 {
		sync.unlock(&pools_lock)
		log.debugf("weave/pools: runtime %d pools already initialized", id)
		return .Busy
	}
	if pools_count == len(pools) {
		sync.unlock(&pools_lock)
		log.errorf("weave/pools: pool registry full (limit=%d)", len(pools))
		return .Capacity
	}
	sync.unlock(&pools_lock)
	runtime := new(Pools_Runtime)
	if runtime == nil {
		log.errorf("weave/pools: failed to allocate Pools_Runtime for runtime %d", id)
		return .Out_Of_Memory
	}
	defer if err != .None { free(runtime) }
	runtime.id = id
	runtime.uring_enabled = enable_uring && POOL_NATIVE_RING_SUPPORTED
	pool_init(&runtime.blocking, blocking_workers, capacity) or_return
	defer if err != .None { pool_shutdown(&runtime.blocking) }
	pool_init(&runtime.cpu, cpu_workers, capacity) or_return
	defer if err != .None { pool_shutdown(&runtime.cpu) }
	when ODIN_OS == .Windows {
		if enable_iocp && !file_port_init(&runtime.file_port) {
			log.errorf("weave/pools: IOCP file port init failed for runtime %d", id)
			return .IO
		}
	} else when POOL_NATIVE_RING_SUPPORTED {
		// A kernel that refuses the ring still has a working pool fallback.
		if enable_uring {
			if ring_err := ring_init(&runtime.uring); ring_err != .None {
				log.warnf("weave/pools: io_uring requested for runtime %d but unavailable " +
					"(%v); falling back to blocking pool",
					id, ring_err)
			} else {
				log.infof("weave/pools: io_uring active for runtime %d", id)
			}
		}
	}
	// Worker startup can log, so recheck the registry after starting outside the lock.
	defer if err != .None {
		when POOL_NATIVE_RING_SUPPORTED { ring_close(&runtime.uring) }
		when ODIN_OS == .Windows { file_port_destroy(&runtime.file_port) }
	}
	sync.lock(&pools_lock)
	if pools_index_locked(id) >= 0 {
		sync.unlock(&pools_lock)
		return .Busy
	}
	if pools_count == len(pools) {
		sync.unlock(&pools_lock)
		log.errorf("weave/pools: pool registry full (limit=%d)", len(pools))
		return .Capacity
	}
	uring_enabled := runtime.uring_enabled
	pools[pools_count] = runtime
	pools_count += 1
	sync.unlock(&pools_lock)
	log.debugf("weave/pools: initialized runtime %d (blocking=%d cpu=%d capacity=%d uring=%v iocp=%v)",
		id, blocking_workers, cpu_workers, capacity, uring_enabled, enable_iocp && ODIN_OS == .Windows)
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
	if tls_task != 0 {
		log.debugf("weave/pools: pools_shutdown ignored inside task for runtime %d", id)
		return
	}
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
	waited := false
	for {
		sync.mutex_lock(&pools_lock)
		busy := runtime.refs
		sync.mutex_unlock(&pools_lock)
		if busy == 0 { break }
		if !waited {
			log.debugf("weave/pools: waiting for %d active pool ref(s) during shutdown of runtime %d", busy, id)
			waited = true
		}
		time.sleep(time.Millisecond)
	}
	when POOL_NATIVE_RING_SUPPORTED {
		ring_close(&runtime.uring)
	}
	when ODIN_OS == .Windows { file_port_destroy(&runtime.file_port) }
	pool_shutdown(&runtime.blocking)
	pool_shutdown(&runtime.cpu)
	free(runtime)
	log.debugf("weave/pools: shutdown complete for runtime %d", id)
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

// Tasks borrow directly. Other callers take a registry reference.
@(private) current_pools :: proc() -> (^Pools_Runtime, bool) {
	if p := scheduler_pools_enter(); p != nil { return cast(^Pools_Runtime)p, true }
	return pools_acquire(runtime_id()), false
}

@(private) release_current_pools :: proc(p: ^Pools_Runtime, direct: bool) {
	if direct { scheduler_pools_leave() } else { pools_release(p) }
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

// pool_submit_wait queues one job and parks the calling task until a worker finishes with it.
//
// The noninterruptible park keeps argument storage valid until the worker publishes `finished`,
// even if parking reports an error after enqueue. `gate` rejects callers that are already cancelled
// before enqueue, and cleanup disables it. A queued job can still run after cancellation.
// `deadline_ns` is absolute on the deadline_now_ns clock, and 0 means none. The caller checks it
// before enqueue and after the job returns, and the worker checks it on dequeue. The worker skips
// expired queued jobs. Started jobs finish, and their result stays valid with .Deadline or .Cancelled.
pool_submit_wait :: proc(
	pool: ^Pool, invoke: proc(rawptr), data: rawptr, finished: ^int,
	gate := true, deadline_ns: i64 = 0, inherit_deadline := false,
) -> Error {
	// One runtime critical section covers the gate, the deadline (with inherit_deadline, the shorter
	// of deadline_ns and the task's own, as call_deadline) and the wait registration.
	wait, deadline := wait_begin_pool(gate, inherit_deadline, deadline_ns) or_return
	err := pool_enqueue(pool, {
		invoke = invoke, data = data, wait = wait,
		deadline_ns = deadline, finished = finished, rt = tls_runtime,
	})
	if err != .None {
		wait_abort(wait)
		return err
	}

	// The park reports the cancellation flag and task deadline from the section that ends the wait.
	park_err, cancelled, task_deadline := wait_park_status(wait, interruptible = false)
	for sync.atomic_load(finished) == POOL_FINISHED_NONE { sync.cpu_relax() }
	if park_err != .None { return park_err }
	if sync.atomic_load(finished) == POOL_FINISHED_EXPIRED {
		log.debug("weave/pools: queued job expired before invocation")
		return .Deadline
	}
	if cancelled { return .Cancelled }
	if deadline_expired(task_deadline) || deadline_expired(deadline) { return .Deadline }
	return .None
}

// pool_run runs fn on a pool worker and parks the caller until the job finishes or is skipped.
//
// `ran` reports whether `fn` was invoked. If true, `result` is valid even with .Cancelled or
// .Deadline. If false, `err` explains why it never started, such as .Deadline, .Cancelled,
// .Capacity, or .Closed. `gate`, absolute `deadline_ns`, and `inherit_deadline` go to
// pool_submit_wait. Zero means no deadline. Inherited task deadlines are read in the same critical
// section as the gate.
pool_run :: proc(
	kind: Pool_Kind, fn: proc($A) -> $R, arg: A, gate: bool,
	deadline_ns: i64 = 0, inherit_deadline := false,
) -> (result: R, ran: bool, err: Error) {
	// Refuse a nil proc here. A worker would call it and crash the process.
	if fn == nil {
		log.debugf("weave/pools: pool_run rejected (nil fn, kind=%v)", kind)
		return {}, false, .Invalid
	}
	pool_runtime, direct := current_pools()
	if pool_runtime == nil {
		log.debugf("weave/pools: pool_run rejected (pools closed, kind=%v)", kind)
		return {}, false, .Closed
	}
	defer release_current_pools(pool_runtime, direct)
	// The noninterruptible wait keeps this frame live until the worker publishes finished.
	// The heap choice uses the size of the whole Pool_Call, including its argument and result.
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
pool_call_wait :: proc(
	pool: ^Pool, call: ^Pool_Call($A, $R), gate: bool,
	deadline_ns: i64, inherit_deadline: bool,
) -> (result: R, ran: bool, err: Error) {
	err = pool_submit_wait(pool, pool_invoke(A, R), call, &call.finished, gate, deadline_ns, inherit_deadline)
	ran = sync.atomic_load(&call.finished) == POOL_FINISHED_RAN
	if ran { result = call.result }
	return
}

// pool_run_cleanup runs a job whose effect must happen, such as closing a descriptor. It ignores
// cancellation and has no deadline, so the caller's timeout cannot skip the effect. On .Capacity it
// yields and retries. A refused job was never queued, so the retry is safe. Other errors, such as
// .Closed during shutdown, return without retrying.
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
