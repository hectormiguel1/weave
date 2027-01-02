#+test
package weave

import "base:runtime"
import "core:log"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

Pool_Test_Gate :: struct { started: int, release: int }

pools_test_add :: proc(x: int) -> int { return x + 7 }
pools_test_gate_job :: proc(gate: ^Pool_Test_Gate) -> int {
	sync.atomic_store(&gate.started, 1)
	deadline := deadline_after(100 * time.Millisecond)
	for sync.atomic_load(&gate.release) == 0 {
		if deadline_expired(deadline) { return 0 }
		sync.cpu_relax()
	}
	return 73
}
pools_test_cancel_child :: proc(gate: ^Pool_Test_Gate) -> (int, Error) {
	return blocking(pools_test_gate_job, gate)
}

pools_test_expect_locked :: proc(t: ^testing.T, app: proc() -> Error, options := Options{}, loc := #caller_location) {
	err := run_serialised(app, options)
	testing.expect_value(t, err, Error.None, loc)
}

pools_test_work_app :: proc() -> Error {
	value, err := blocking(pools_test_add, 35)
	if err != .None || value != 42 { return .Invalid }
	value, err = cpu(pools_test_add, 35)
	if err != .None || value != 42 { return .Invalid }

	full := Pool{jobs = make([]Pool_Job, 1), count = 1}
	defer delete(full.jobs)
	if pool_submit_wait(&full, nil, nil, nil) != .Capacity {
		return .Invalid
	}

	// Cancellation arrives while the job runs. The noninterruptible wait keeps the job's storage
	// alive, the completed result (73) is kept, and the caller learns of the cancellation.
	gate: Pool_Test_Gate
	future := async(pools_test_cancel_child, &gate)
	if !wait_flag(&gate.started) {
		sync.atomic_store(&gate.release, 1)
		_, _ = await(future)
		return .Deadline
	}
	if cancel(future) != .None {
		sync.atomic_store(&gate.release, 1)
		cancel_and_join(future)
		return .Invalid
	}
	sync.atomic_store(&gate.release, 1)
	value, err = await(future)
	if value != 73 || err != .Cancelled { return .Invalid }
	return .None
}

@(test)
pools_test_work :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_work_app)
}

// A caller that is cancelled before submitting is refused and its job never runs. A cleanup job,
// submitted with gate = false, still runs to completion and reports the cancellation after its result.
pools_test_refused_app :: proc() -> Error {
	if err := task_cancel(current_task()); err != .None { return .Invalid }
	value, err := blocking(pools_test_add, 35)
	if err != .Cancelled || value != 0 { return .Invalid }

	cleaned, ran, cerr := pool_run(.Blocking, pools_test_add, 35, false)
	if !ran || cleaned != 42 || cerr != .Cancelled { return .Invalid }
	return .None
}

@(test)
pools_test_refused_when_cancelled :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_refused_app)
}

@(test)
pools_test_configured_sizes_and_defaults :: proc(t: ^testing.T) {
	const_id: u64 = 0x7765617665
	if pools_init(const_id, -1, 0, 0, false) != .Invalid {
		testing.expect_value(t, false, true)
		return
	}
	if err := pools_init(const_id, 1, 3, 7, true); err != .None {
		testing.expect_value(t, err, Error.None)
		return
	}
	rt := pools_find(const_id)
	// Requesting the ring is honoured only where it exists. Elsewhere the flag stays false and the pool serves I/O.
	valid := rt != nil && len(rt.blocking.threads) == 1 && len(rt.cpu.threads) == 3 && len(rt.blocking.jobs) == 7 && rt.uring_enabled == POOL_NATIVE_RING_SUPPORTED
	pools_shutdown(const_id)
	testing.expect_value(t, valid, true)
	if err := pools_init(const_id); err != .None {
		testing.expect_value(t, err, Error.None)
		return
	}
	rt = pools_find(const_id)
	// The ring is off by default: no kernel ring exists and positional I/O stays on the blocking pool.
	valid = rt != nil && len(rt.blocking.threads) == POOL_WORKERS_DEFAULT && len(rt.cpu.threads) == POOL_WORKERS_DEFAULT && len(rt.blocking.jobs) == POOL_QUEUE_CAPACITY_DEFAULT && !rt.uring_enabled && !pools_test_ring_available(rt)
	pools_shutdown(const_id)
	testing.expect_value(t, valid, true)
}

// pools_test_ring_available reports whether the runtime holds a live kernel ring. Only Linux has one.
@(private)
pools_test_ring_available :: proc(rt: ^Pools_Runtime) -> bool {
	when POOL_NATIVE_RING_SUPPORTED {
		return rt.uring.available
	}
	return false
}

// ---- Deadlines ----------------------------------------------------------------------------------
//
// These tests decide when a queued job expires by writing its deadline under the pool lock, not by
// sleeping. Each one checks the exact deadline the job was queued with first. Every early return
// releases the held workers and joins every child before its locals go out of scope, so no worker
// keeps a pointer into the test frame.

Pool_Test_Hold :: struct {
	gate_a, gate_b: Pool_Test_Gate,
	fa, fb:         Future(int),
	joined:         bool,
}

Pool_Test_Deadline_Arg :: struct { gate: ^Pool_Test_Gate, deadline: i64 }
Pool_Test_Count_Arg :: struct { count: ^int, deadline: i64 }
Pool_Test_Inherit_Arg :: struct { count: ^int, inherited, explicit: i64 }
Pool_Test_Outcome :: struct { value: int, ran: bool }

pools_test_count_job :: proc(c: ^int) -> int {
	sync.atomic_add(c, 1)
	return 9
}

pools_test_outcome_count_child :: proc(a: Pool_Test_Count_Arg) -> (Pool_Test_Outcome, Error) {
	v, err, ran := blocking_until_outcome(pools_test_count_job, a.count, a.deadline)
	return Pool_Test_Outcome{value = v, ran = ran}, err
}

pools_test_inherit_child :: proc(a: Pool_Test_Inherit_Arg) -> (Pool_Test_Outcome, Error) {
	if err := set_deadline_ns(a.inherited); err != .None { return {}, err }
	v, err, ran := blocking_until_outcome(pools_test_count_job, a.count, a.explicit)
	return Pool_Test_Outcome{value = v, ran = ran}, err
}

pools_test_outcome_gate_child :: proc(a: Pool_Test_Deadline_Arg) -> (Pool_Test_Outcome, Error) {
	v, err, ran := blocking_until_outcome(pools_test_gate_job, a.gate, a.deadline)
	return Pool_Test_Outcome{value = v, ran = ran}, err
}

// pools_test_hold_workers occupies both blocking workers with gate jobs. Pair it with pools_test_join_workers.
pools_test_hold_workers :: proc(h: ^Pool_Test_Hold) -> Error {
	h.fa = async(pools_test_cancel_child, &h.gate_a)
	h.fb = async(pools_test_cancel_child, &h.gate_b)
	deadline := deadline_after(100 * time.Millisecond)
	for sync.atomic_load(&h.gate_a.started) == 0 || sync.atomic_load(&h.gate_b.started) == 0 {
		if deadline_expired(deadline) { pools_test_join_workers(h); return .Deadline }
		yield()
	}
	return .None
}

// pools_test_join_workers releases both gates and joins their futures. It is idempotent, so every path may call it.
pools_test_join_workers :: proc(h: ^Pool_Test_Hold) {
	if h.joined { return }
	h.joined = true
	sync.atomic_store(&h.gate_a.release, 1)
	sync.atomic_store(&h.gate_b.release, 1)
	_, _ = await(h.fa)
	_, _ = await(h.fb)
}

// pools_test_join_held_child joins the held workers and then the deadline child if it is still unjoined.
pools_test_join_held_child :: proc(h: ^Pool_Test_Hold, child: Future(Pool_Test_Outcome), child_joined: ^bool) {
	pools_test_join_workers(h)
	if !child_joined^ { _, _ = await(child) }
}

// pools_test_wait_queued waits until exactly one job is queued and returns that job's absolute deadline.
// It gives up after 100 ms, so a pool that never queues fails promptly.
pools_test_wait_queued :: proc(bp: ^Pool) -> (deadline: i64, ok: bool) {
	limit := deadline_after(100 * time.Millisecond)
	for deadline_now_ns() < limit {
		sync.mutex_lock(&bp.lock)
		if bp.count == 1 {
			deadline = bp.jobs[bp.head].deadline_ns
			sync.mutex_unlock(&bp.lock)
			return deadline, true
		}
		sync.mutex_unlock(&bp.lock)
		yield()
	}
	return 0, false
}

// pools_test_set_queued_deadline rewrites the deadline of the single queued job, under the pool lock.
pools_test_set_queued_deadline :: proc(bp: ^Pool, deadline_ns: i64) -> bool {
	sync.mutex_lock(&bp.lock)
	defer sync.mutex_unlock(&bp.lock)
	if bp.count != 1 { return false }
	bp.jobs[bp.head].deadline_ns = deadline_ns
	return true
}

// pools_test_rewrite_queued_deadline waits for the single queued job, checks its absolute
// deadline, and replaces it under the pool lock.
pools_test_rewrite_queued_deadline :: proc(expected, rewritten: i64) -> bool {
	pool := pools_find(runtime_id())
	if pool == nil { return false }
	queued_deadline, ok := pools_test_wait_queued(&pool.blocking)
	return ok && queued_deadline == expected && pools_test_set_queued_deadline(&pool.blocking, rewritten)
}

// Refused: an expired call never queues, and a completed call reports ran and its result.
pools_test_outcome_basic_app :: proc() -> Error {
	count: int
	if v, err, ran := blocking_until_outcome(pools_test_count_job, &count, deadline_now_ns() - 1); ran || v != 0 || err != .Deadline || sync.atomic_load(&count) != 0 {
		return .Invalid
	}
	if v, err, ran := cpu_until_outcome(pools_test_add, 35, deadline_after(10 * time.Second)); !ran || v != 42 || err != .None {
		return .Invalid
	}
	return .None
}

@(test)
pools_test_outcome_basic :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_outcome_basic_app)
}

// Queued, then skipped: the job's deadline is moved into the past while it is still queued, so the worker
// that reaches it must skip the invocation. The caller reports .Deadline with ran = false, and count stays 0.
pools_test_queued_skip_app :: proc() -> Error {
	h: Pool_Test_Hold
	if err := pools_test_hold_workers(&h); err != .None { return err }
	defer pools_test_join_workers(&h)

	count: int
	deadline := deadline_after(60 * time.Second) // a sentinel: this test never lets it pass by time
	child := async(pools_test_outcome_count_child, Pool_Test_Count_Arg{count = &count, deadline = deadline})
	child_joined := false
	defer pools_test_join_held_child(&h, child, &child_joined)

	if !pools_test_rewrite_queued_deadline(deadline, 1) { return .Invalid }

	pools_test_join_workers(&h)
	out, err := await(child)
	child_joined = true
	if err != .Deadline || out.ran || out.value != 0 || sync.atomic_load(&count) != 0 { return .Invalid }
	return .None
}

@(test)
pools_test_queued_skip :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_queued_skip_app)
}

// Inherited: the child's own task deadline is shorter than the explicit one it passes. The queued job must
// carry the shorter, inherited deadline, and skipping it on expiry must follow from that.
pools_test_inherited_skip_app :: proc() -> Error {
	h: Pool_Test_Hold
	if err := pools_test_hold_workers(&h); err != .None { return err }
	defer pools_test_join_workers(&h)

	count: int
	inherited := deadline_after(30 * time.Second)
	explicit := deadline_after(60 * time.Second)
	child := async(pools_test_inherit_child, Pool_Test_Inherit_Arg{count = &count, inherited = inherited, explicit = explicit})
	child_joined := false
	defer pools_test_join_held_child(&h, child, &child_joined)

	if !pools_test_rewrite_queued_deadline(inherited, 1) { return .Invalid }

	pools_test_join_workers(&h)
	out, err := await(child)
	child_joined = true
	if err != .Deadline || out.ran || sync.atomic_load(&count) != 0 { return .Invalid }
	return .None
}

@(test)
pools_test_inherited_deadline_skips_queued :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_inherited_skip_app)
}

// Started, then late: the job is queued with a short deadline. Its queued deadline is cleared,
// so a worker invokes it whatever the time. The deadline then passes while it runs. The result is kept,
// reported with .Deadline, and ran is true.
pools_test_started_late_app :: proc() -> Error {
	h: Pool_Test_Hold
	if err := pools_test_hold_workers(&h); err != .None { return err }
	defer pools_test_join_workers(&h)

	job_gate: Pool_Test_Gate
	deadline := deadline_after(2 * time.Millisecond)
	child := async(pools_test_outcome_gate_child, Pool_Test_Deadline_Arg{gate = &job_gate, deadline = deadline})
	child_joined := false
	defer {
		// The job spins on job_gate, so it must be released before the child is awaited.
		sync.atomic_store(&job_gate.release, 1)
		pools_test_join_held_child(&h, child, &child_joined)
	}

	if !pools_test_rewrite_queued_deadline(deadline, 0) { return .Invalid }
	if d := deadline - deadline_now_ns(); d > 0 {
		if err := sleep(time.Duration(d) + 5 * time.Millisecond); err != .None { return .Invalid }
	}
	// The deadline has passed. Release the job so the worker runs it, and the job reports its result.
	sync.atomic_store(&job_gate.release, 1)
	pools_test_join_workers(&h)
	out, err := await(child)
	child_joined = true
	if err != .Deadline || !out.ran || out.value != 73 { return .Invalid }
	return .None
}

@(test)
pools_test_started_late_keeps_result :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_started_late_app)
}

// A typed nil procedure has nothing to call. It is refused, and no worker runs it.
pools_test_typed_nil_app :: proc() -> Error {
	nilfn: proc(int) -> int
	if v, err := blocking(nilfn, 1); err != .Invalid || v != 0 { return .Invalid }
	if v, err := cpu(nilfn, 1); err != .Invalid || v != 0 { return .Invalid }
	if v, err := cpu_until(nilfn, 1, deadline_after(time.Second)); err != .Invalid || v != 0 { return .Invalid }
	if v, err := blocking(pools_test_add, 35); err != .None || v != 42 { return .Invalid }
	return .None
}

@(test)
pools_test_typed_nil_refused :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_typed_nil_app)
}

// A large job must keep using the heap path, even on a small fiber stack.
@(test)
pools_large_call_roundtrip :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		buf: [1024]byte
		buf[0], buf[1023] = 42, 71
		res, e := blocking(proc(arg: [1024]byte) -> [1024]byte {
			return arg
		}, buf)
		if e != .None { return e }
		if res != buf { return .Invalid }
		return .None
	}, Options{workers = 1, stack_size = 64*1024})
	testing.expect_value(t, err, Error.None)
}

// ---- Hot path -----------------------------------------------------------------------------------
//
// A pool call takes one runtime critical section to enter and one to leave, reaches its own pools
// through the runtime, signals a worker only when one sleeps, and is woken without the registry lock.
// These tests pin the behaviour those shortcuts must keep.

Pool_Test_Fan_Arg :: struct { n: int, seed: int }

pools_test_fan_child :: proc(a: Pool_Test_Fan_Arg) -> (int, Error) {
	sum := 0
	for i in 0..<a.n {
		v: int
		err: Error
		if i % 2 == 0 { v, err = blocking(pools_test_add, a.seed + i) } else { v, err = cpu(pools_test_add, a.seed + i) }
		if err != .None { return 0, err }
		sum += v
	}
	return sum, .None
}

// pools_test_runtime_quiet reports whether every hot-path counter is back at rest: no direct or
// registry user of the pools, no worker counted as waiting on a pool job.
pools_test_runtime_quiet :: proc() -> bool {
	rt := tls_runtime
	if sync.atomic_load(&rt.pools_users) != 0 { return false }
	pool := pools_find(rt.id)
	if pool == nil || rawptr(pool) != sync.atomic_load(&rt.pools) { return false }
	sync.mutex_lock(&pools_lock)
	refs := pool.refs
	sync.mutex_unlock(&pools_lock)
	if refs != 0 { return false }
	sync.lock(&rt.mutex)
	defer sync.unlock(&rt.mutex)
	for worker in rt.workers { if worker.short_waits != 0 { return false } }
	return true
}

pools_test_fanout_app :: proc() -> Error {
	TASKS :: 24
	PER :: 200
	futures: [TASKS]Future(int)
	for i in 0..<TASKS { futures[i] = async(pools_test_fan_child, Pool_Test_Fan_Arg{n = PER, seed = i * 1000}) }
	bad := false
	for i in 0..<TASKS {
		sum, err := await(futures[i])
		want := 0
		for j in 0..<PER { want += i*1000 + j + 7 }
		if err != .None || sum != want { bad = true }
	}
	if bad || !pools_test_runtime_quiet() { return .Invalid }
	return .None
}

// Many tasks on several scheduler workers push jobs through both pools at once. Every result is
// exact and every counter returns to rest.
@(test)
pools_test_fanout_keeps_results_and_counters :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_fanout_app, Options{workers = 4, blocking_workers = 2, cpu_workers = 2, pool_capacity = 64})
}

// Each call arrives after the pool workers and the scheduler worker have gone past their spin and
// are asleep, so every job depends on the conditional signal and the sleeping-worker wake.
pools_test_idle_wake_app :: proc() -> Error {
	for i in 0..<25 {
		if err := sleep(2 * time.Millisecond); err != .None { return err }
		v, err := blocking(pools_test_add, i)
		if err != .None || v != i + 7 { return .Invalid }
	}
	if !pools_test_runtime_quiet() { return .Invalid }
	return .None
}

@(test)
pools_test_sleeping_workers_are_woken :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_idle_wake_app, Options{workers = 2, blocking_workers = 1, cpu_workers = 1})
}

pools_test_task_deadline_child :: proc(count: ^int) -> (int, Error) {
	// A plain call works to the task deadline. An expired one is refused and never queued.
	if err := set_deadline_ns(deadline_now_ns() - 1); err != .None { return 0, err }
	if v, err := blocking(pools_test_count_job, count); err != .Deadline || v != 0 { return 1, .None }
	if v, err, ran := cpu_until_outcome(pools_test_count_job, count, deadline_after(time.Minute)); err != .Deadline || ran || v != 0 { return 2, .None }
	if sync.atomic_load(count) != 0 { return 3, .None }
	// Cleanup ignores the deadline for admission. It runs, and the lateness is reported with its result.
	if v, ran, err := pool_run_cleanup(.Blocking, pools_test_count_job, count); !ran || v != 9 || err != .Deadline { return 4, .None }
	if sync.atomic_load(count) != 1 { return 5, .None }
	// A far task deadline is carried by the queued job even though the call names none.
	if err := set_deadline_ns(0); err != .None { return 0, err }
	if v, err := blocking(pools_test_count_job, count); err != .None || v != 9 { return 6, .None }
	// Cancellation outranks an expired deadline at the gate, as check_cancel reports it.
	if err := set_deadline_ns(deadline_now_ns() - 1); err != .None { return 0, err }
	if err := task_cancel(current_task()); err != .None { return 0, err }
	if v, err := blocking(pools_test_count_job, count); err != .Cancelled || v != 0 { return 7, .None }
	if v, ran, err := pool_run_cleanup(.CPU, pools_test_count_job, count); !ran || v != 9 || err != .Cancelled { return 8, .None }
	if sync.atomic_load(count) != 3 { return 9, .None }
	return 0, .None
}

pools_test_task_deadline_app :: proc() -> Error {
	count: int
	step, _ := await(async(pools_test_task_deadline_child, &count))
	if step != 0 {
		return fail("pool gate step failed", Error.Invalid)
	}
	if !pools_test_runtime_quiet() { return .Invalid }
	return .None
}

@(test)
pools_test_gate_and_task_deadline_in_one_section :: proc(t: ^testing.T) {
	pools_test_expect_locked(t, pools_test_task_deadline_app)
}

Pool_Test_Detach :: struct { id: u64, entered, done: int }

// The pools were allocated by the thread that called run, so the shutdown must free them with that
// thread's allocator. The test stores its context here before it starts the runtime.
pools_test_detach_ctx: runtime.Context

pools_test_detach_thread :: proc(d: ^Pool_Test_Detach) {
	context = pools_test_detach_ctx
	sync.atomic_store(&d.entered, 1)
	pools_shutdown(d.id)
	sync.atomic_store(&d.done, 1)
}

// The pools of a live runtime are shut down from outside while a task is inside a job. The shutdown
// clears the pools shortcut and waits for that task without holding the registry lock. The test
// waits until the shortcut is cleared and the lock is free, then releases the job. The job's result
// stands. Later calls are refused with .Closed, and the runtime still exits cleanly.
pools_test_detach_app :: proc() -> Error {
	gate: Pool_Test_Gate
	future := async(pools_test_cancel_child, &gate)
	if !wait_flag(&gate.started) {
		sync.atomic_store(&gate.release, 1)
		_, _ = await(future)
		return .Deadline
	}

	d := Pool_Test_Detach{id = runtime_id()}
	th := thread.create_and_start_with_poly_data(&d, pools_test_detach_thread)
	if th == nil {
		sync.atomic_store(&gate.release, 1)
		_, _ = await(future)
		return .Invalid
	}
	defer { thread.join(th); thread.destroy(th) }
	if !wait_flag(&d.entered) {
		sync.atomic_store(&gate.release, 1)
		_, _ = await(future)
		return .Deadline
	}
	// Wait until shutdown has cleared the shortcut and released the registry lock. The gate is still closed.
	deadline := deadline_now_ns() + i64(100 * time.Millisecond)
	detached := false
	for !detached && deadline_now_ns() < deadline {
		if sync.atomic_load(&tls_runtime.pools) == nil && sync.mutex_try_lock(&scheduler_registry_mutex) {
			sync.mutex_unlock(&scheduler_registry_mutex)
			detached = true
		} else {
			yield()
		}
	}
	held := detached && sync.atomic_load(&d.done) == 0 // the job is still running, so shutdown must still wait
	sync.atomic_store(&gate.release, 1)
	value, err := await(future)
	if !wait_flag(&d.done) { return .Deadline }
	if !held || value != 73 || err != .None { return .Invalid }
	if sync.atomic_load(&tls_runtime.pools) != nil || sync.atomic_load(&tls_runtime.pools_users) != 0 { return .Invalid }
	if v, cerr := blocking(pools_test_add, 1); cerr != .Closed || v != 0 { return .Invalid }
	if v, ran, cerr := pool_run_cleanup(.Blocking, pools_test_add, 1); cerr != .Closed || ran || v != 0 { return .Invalid }
	return .None
}

@(test)
pools_test_external_shutdown_waits_for_direct_callers :: proc(t: ^testing.T) {
	sync.mutex_lock(&run_lock)
	pools_test_detach_ctx = context
	err := run(pools_test_detach_app, Options{workers = 2})
	sync.mutex_unlock(&run_lock)
	testing.expect_value(t, err, Error.None)
}

Pool_Test_Multi :: struct { result: Error, logged_thread: int }

pools_test_log :: proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
	if level == .Info && (text == "task" || text == "pool") && .Thread_Id in options {
		sync.atomic_store(&(^Pool_Test_Multi)(data).logged_thread, sync.current_thread_id())
	}
}

pools_test_multi_app :: proc(m: ^Pool_Test_Multi) -> Error {
	sum := 0
	for i in 0..<400 {
		v, err := blocking(pools_test_add, i)
		if err != .None { return err }
		sum += v
	}
	if sum != 400*399/2 + 400*7 || !pools_test_runtime_quiet() { return .Invalid }
	log.info("task")
	if sync.atomic_load(&m.logged_thread) != sync.current_thread_id() { return .Invalid }
	worker, err := blocking(proc(_: int) -> int {
		log.info("pool")
		return sync.current_thread_id()
	}, 0)
	if err != .None || worker == sync.current_thread_id() || sync.atomic_load(&m.logged_thread) != worker {
		return .Invalid
	}
	return .None
}

pools_test_multi_thread :: proc(m: ^Pool_Test_Multi) {
	context.logger = {procedure = pools_test_log, data = m, options = {.Thread_Id}}
	m.result = run_with_data(pools_test_multi_app, m, Options{workers = 2, blocking_workers = 1, cpu_workers = 1})
}

// Several runtimes run pool calls at the same time. Each call stays inside its own runtime's pools
// and each waiter is woken in its own runtime.
@(test)
pools_test_parallel_runtimes_stay_separate :: proc(t: ^testing.T) {
	sync.guard(&run_lock)
	runs: [4]Pool_Test_Multi
	threads: [4]^thread.Thread
	for i in 0..<len(runs) {
		runs[i].result = .Invalid
		threads[i] = thread.create_and_start_with_poly_data(&runs[i], pools_test_multi_thread)
	}
	for th, i in threads {
		if th == nil { testing.expect_value(t, false, true); continue }
		thread.join(th)
		thread.destroy(th)
		testing.expect_value(t, runs[i].result, Error.None)
	}
}

// A second job needs a second worker even if the first was published
// while another worker was spinning. Neither job can finish alone.
@(test)
pools_burst_wakes_second_worker :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		child :: proc(entered: ^int) -> (bool, Error) {
			return blocking(proc(n: ^int) -> bool {
				sync.atomic_add(n, 1)
				start := time.tick_now()
				for sync.atomic_load(n) < 2 {
					if time.tick_since(start) > 3*time.Second { return false }
					time.sleep(100*time.Microsecond)
				}
				return true
			}, entered)
		}
		for _ in 0..<16 {
			_, warm := blocking(pools_test_add, 1)
			if warm != .None { return warm }
			entered: int
			a := async(child, &entered)
			b := async(child, &entered)
			first, e1 := await(a)
			second, e2 := await(b)
			if !first || !second || e1 != .None || e2 != .None { return .Invalid }
		}
		return .None
	}, {workers = 1, blocking_workers = 2})
	testing.expect_value(t, err, Error.None)
}
