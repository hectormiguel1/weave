#+test
package weave

import "core:sync"
import "core:testing"
import "core:time"

Scheduler_Pin_Probe :: struct { worker: int, temp_owner: rawptr }
Scheduler_Barrier :: struct { channel: Chan(Unit) }
Scheduler_Parallel_Barrier :: struct {
	mutex: sync.Mutex,
	cond: sync.Cond,
	arrived: int,
	first_worker: int,
	workers_differ: bool,
}

scheduler_pin_entry :: proc(data: rawptr) -> Error {
	probe := (^Scheduler_Pin_Probe)(data)
	probe.worker = current_worker()
	probe.temp_owner = context.temp_allocator.data
	for _ in 0..<8 {
		yield()
		if current_worker() != probe.worker || context.temp_allocator.data != probe.temp_owner { return .Invalid }
	}
	return sleep(1 * time.Millisecond)
}

scheduler_barrier_entry :: proc(data: rawptr) -> Error {
	barrier := (^Scheduler_Barrier)(data)
	return chan_send(&barrier.channel, Unit{})
}
scheduler_receiver_entry :: proc(data: rawptr) -> Error {
	barrier := (^Scheduler_Barrier)(data)
	_, err := chan_recv(&barrier.channel)
	return err
}

scheduler_parallel_barrier_entry :: proc(data: rawptr) -> Error {
	barrier := (^Scheduler_Parallel_Barrier)(data)
	worker := current_worker()
	sync.mutex_lock(&barrier.mutex)
	if barrier.arrived == 0 { barrier.first_worker = worker } else { barrier.workers_differ = worker != barrier.first_worker }
	barrier.arrived += 1
	sync.cond_broadcast(&barrier.cond)
	for barrier.arrived < 2 { sync.cond_wait(&barrier.cond, &barrier.mutex) }
	sync.mutex_unlock(&barrier.mutex)
	yield()
	if current_worker() != worker { return .Invalid }
	return .None
}

scheduler_workers_app :: proc() -> Error {
	barrier, err := chan_make(Unit, 0)
	if err != .None { return err }
	defer _ = chan_destroy(&barrier)
	barrier_data := Scheduler_Barrier{channel = barrier}
	pin_a, pin_b: Scheduler_Pin_Probe
	parallel: Scheduler_Parallel_Barrier
	barrier_a, barrier_b, pin_a_token, pin_b_token, parallel_a, parallel_b: Task_Token
	barrier_a, err = task_submit(scheduler_barrier_entry, rawptr(&barrier_data))
	if err != .None { return err }
	barrier_b, err = task_submit(scheduler_receiver_entry, rawptr(&barrier_data))
	if err != .None { return err }
	pin_a_token, err = task_submit(scheduler_pin_entry, rawptr(&pin_a))
	if err != .None { return err }
	pin_b_token, err = task_submit(scheduler_pin_entry, rawptr(&pin_b))
	if err != .None { return err }
	parallel_a, err = task_submit(scheduler_parallel_barrier_entry, rawptr(&parallel), owner_worker = 1)
	if err != .None { return err }
	parallel_b, err = task_submit(scheduler_parallel_barrier_entry, rawptr(&parallel), owner_worker = 2)
	if err != .None { return err }
	tokens := [6]Task_Token{barrier_a, barrier_b, pin_a_token, pin_b_token, parallel_a, parallel_b}
	for i in 0..<len(tokens) {
		token := tokens[i]
		if err = task_join(token, false); err != .None { return err }
		if err = task_release(token); err != .None { return err }
	}
	if !parallel.workers_differ { return .Invalid }
	if pin_a.worker < 0 || pin_a.worker >= 4 || pin_b.worker < 0 || pin_b.worker >= 4 { return .Invalid }
	if pin_a.temp_owner == nil || pin_b.temp_owner == nil || pin_a.temp_owner == pin_b.temp_owner { return .Invalid }
	return .None
}

@(test)
scheduler_multiworker_pinning_and_parked_wakes :: proc(t: ^testing.T) {
	err := run(scheduler_workers_app, Options{workers = 4, max_tasks = 32})
	testing.expect_value(t, err, Error.None)
}

scheduler_parallel_app :: proc() -> Error {
	barrier: Scheduler_Parallel_Barrier
	a, b: Task_Token
	err: Error
	a, err = task_submit(scheduler_parallel_barrier_entry, rawptr(&barrier), owner_worker = 1)
	if err != .None { return err }
	b, err = task_submit(scheduler_parallel_barrier_entry, rawptr(&barrier), owner_worker = 2)
	if err != .None { return err }
	if err = task_join(a, false); err != .None { return err }
	if err = task_join(b, false); err != .None { return err }
	_ = task_release(a)
	_ = task_release(b)
	if !barrier.workers_differ { return .Invalid }
	return .None
}

@(test)
scheduler_runs_two_pinned_workers_in_parallel :: proc(t: ^testing.T) {
	err := run(scheduler_parallel_app, Options{workers = 4, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

scheduler_reuse_app :: proc() -> Error {
	for _ in 0..<2 {
		token, err := task_submit(scheduler_pin_entry, rawptr(&(Scheduler_Pin_Probe{})), owner_worker = 1)
		if err != .None { return err }
		if err = task_join(token, false); err != .None { return err }
		if err = task_release(token); err != .None { return err }
	}
	allocations, reuses := scheduler_stack_stats()
	if allocations != 2 || reuses < 1 { return .Invalid }
	return .None
}

when ODIN_OS != .Windows {
	@(test)
	scheduler_reuses_guarded_stacks_within_worker :: proc(t: ^testing.T) {
		err := run(scheduler_reuse_app, Options{workers = 2, max_tasks = 8})
		testing.expect_value(t, err, Error.None)
	}
}

Scheduler_Deadline_Probe :: struct { started: bool }
scheduler_deadline_child :: proc(data: rawptr) -> Error {
	probe := (^Scheduler_Deadline_Probe)(data)
	probe.started = true
	_ = set_deadline_ns(deadline_after(1 * time.Second))
	w, err := wait_begin(current_task(), reason = .Explicit)
	if err != .None { return err }
	if err = wait_set_deadline(w, deadline_after(1 * time.Second)); err != .None { return err }
	rt := tls_runtime
	sync.lock(&rt.mutex)
	bound := rt.tasks[tls_task].wait_deadline_ns
	inherited := rt.tasks[tls_task].inherited_deadline_ns
	sync.unlock(&rt.mutex)
	if bound != inherited { wait_abort(w); return .Invalid }
	return wait_park(w)
}

scheduler_deadline_app :: proc() -> Error {
	probe: Scheduler_Deadline_Probe
	if err := set_deadline_ns(deadline_after(20 * time.Millisecond)); err != .None { return err }
	token, err := task_submit(scheduler_deadline_child, rawptr(&probe))
	if err != .None { return err }
	err = task_join(token, interruptible = false)
	_ = task_release(token)
	if err != .Deadline { return .Invalid }
	if err = set_deadline_ns(0); err != .None { return err }
	rt := tls_runtime
	sync.lock(&rt.mutex)
	remaining := rt.timer_len
	sync.unlock(&rt.mutex)
	if remaining != 0 { return .Invalid }
	return .None
}

@(test)
scheduler_inherited_deadline_caps_child_and_heap_cleans :: proc(t: ^testing.T) {
	err := run(scheduler_deadline_app, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

scheduler_explicit_deadline_child :: proc(data: rawptr) -> Error {
	_ = data
	rt := tls_runtime
	w, err := wait_begin(current_task(), reason = .Explicit)
	if err != .None { return err }
	if err = wait_set_deadline(w, deadline_after(120 * time.Minute)); err != .None { wait_abort(w); return err }
	sync.lock(&rt.mutex)
	deadline := rt.tasks[tls_task].wait_deadline_ns
	inherited := rt.tasks[tls_task].inherited_deadline_ns
	heap_deadline := rt.timer_heap[0].deadline_ns
	count := rt.timer_len
	sync.unlock(&rt.mutex)
	if inherited == 0 || deadline != inherited || heap_deadline != inherited || count != 1 { wait_abort(w); return .Invalid }
	if !wait_wake(w, .None) { wait_abort(w); return .Invalid }
	if err = wait_park(w); err != .None { return err }
	sync.lock(&rt.mutex)
	remaining := rt.timer_len
	sync.unlock(&rt.mutex)
	if remaining != 0 { return .Invalid }
	return .None
}

scheduler_explicit_deadline_heap_app :: proc() -> Error {
	if err := set_deadline_ns(deadline_after(60 * time.Minute)); err != .None { return err }
	token, err := task_submit(scheduler_explicit_deadline_child, nil)
	if err != .None { _ = set_deadline_ns(0); return err }
	err = task_join(token, interruptible = false)
	_ = task_release(token)
	_ = set_deadline_ns(0)
	return err
}

@(test)
scheduler_inherited_deadline_beats_longer_explicit_timer_and_cleans_heap :: proc(t: ^testing.T) {
	err := run(scheduler_explicit_deadline_heap_app, Options{workers = 1, max_tasks = 4})
	testing.expect_value(t, err, Error.None)
}

scheduler_timer_reuse_app :: proc() -> Error {
	for _ in 0..<32 {
		if err := sleep(1 * time.Microsecond); err != .None { return err }
		rt := tls_runtime
		sync.lock(&rt.mutex)
		count := rt.timer_len
		sync.unlock(&rt.mutex)
		if count != 0 { return .Invalid }
	}
	return .None
}

@(test)
scheduler_timer_heap_reuses_one_indexed_slot :: proc(t: ^testing.T) {
	err := run(scheduler_timer_reuse_app, Options{workers = 1, max_tasks = 4})
	testing.expect_value(t, err, Error.None)
}

Scheduler_Checkpoint_Probe :: struct { started: bool }
scheduler_checkpoint_child :: proc(data: rawptr) -> Error {
	(^Scheduler_Checkpoint_Probe)(data).started = true
	return .None
}
scheduler_checkpoint_app :: proc() -> Error {
	probe: Scheduler_Checkpoint_Probe
	token, err := task_submit(scheduler_checkpoint_child, rawptr(&probe))
	if err != .None { return err }
	for !probe.started {
		if err = checkpoint(); err != .None { return err }
	}
	if err = task_join(token, interruptible = false); err != .None { return err }
	return task_release(token)
}

@(test)
scheduler_checkpoint_dispatches_single_worker_child :: proc(t: ^testing.T) {
	err := run(scheduler_checkpoint_app, Options{workers = 1, max_tasks = 4})
	testing.expect_value(t, err, Error.None)
}

scheduler_scope_blocked_sibling :: proc(data: rawptr) -> Error {
	_ = data
	w, err := wait_begin(current_task(), reason = .Explicit)
	if err != .None { return err }
	return wait_park(w)
}
scheduler_scope_later_failure :: proc(data: rawptr) -> Error {
	_ = data
	_ = sleep(1 * time.Millisecond)
	return .IO
}
scheduler_scope_failure_app :: proc() -> Error {
	_, err := task_submit(scheduler_scope_blocked_sibling, nil)
	if err != .None { return err }
	_, err = task_submit(scheduler_scope_later_failure, nil)
	if err != .None { return err }
	return .None
}

@(test)
scheduler_later_unobserved_failure_cancels_parked_sibling :: proc(t: ^testing.T) {
	err := run(scheduler_scope_failure_app, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.IO)
}

Scheduler_Steal_Probe :: struct {
	mutex: sync.Mutex,
	cond: sync.Cond,
	done: bool,
	worker: int,
	after_yield: int,
}
scheduler_steal_child :: proc(data: rawptr) -> Error {
	probe := (^Scheduler_Steal_Probe)(data)
	worker := current_worker()
	yield()
	after_yield := current_worker()
	sync.lock(&probe.mutex)
	probe.worker, probe.after_yield = worker, after_yield
	probe.done = true
	sync.cond_broadcast(&probe.cond)
	sync.unlock(&probe.mutex)
	return .None
}
scheduler_steal_cleanup :: proc(data: rawptr) { free((^Scheduler_Steal_Probe)(data)) }
scheduler_steal_app :: proc() -> Error {
	probe := new(Scheduler_Steal_Probe)
	if probe == nil { return .Out_Of_Memory }
	probe.worker, probe.after_yield = -1, -1
	rt := tls_runtime
	sync.lock(&rt.mutex)
	rt.next_queue = 0 // force the fresh task into worker 0's stealable queue
	sync.unlock(&rt.mutex)
	token, err := task_submit(scheduler_steal_child, rawptr(probe), cleanup = scheduler_steal_cleanup)
	if err != .None { free(probe); return err }
	timeout_at := deadline_after(500 * time.Millisecond)
	sync.lock(&probe.mutex)
	for !probe.done {
		remaining := timeout_at - deadline_now_ns()
		if remaining <= 0 { break }
		_ = sync.cond_wait_with_timeout(&probe.cond, &probe.mutex, time.Duration(remaining))
	}
	done := probe.done
	worker, after_yield := -1, -1
	if done { worker, after_yield = probe.worker, probe.after_yield }
	sync.unlock(&probe.mutex)
	if !done {
		_ = task_cancel(token)
		_ = task_join(token, interruptible = false)
		_ = task_release(token)
		return .Deadline
	}
	if err = task_join(token, interruptible = false); err != .None { _ = task_release(token); return err }
	_ = task_release(token)
	if worker != 1 || after_yield != worker { return .Invalid }
	return .None
}

@(test)
scheduler_steals_unstarted_work_and_keeps_started_task_pinned :: proc(t: ^testing.T) {
	err := run(scheduler_steal_app, Options{workers = 2, max_tasks = 4})
	testing.expect_value(t, err, Error.None)
}

// The idle spin is bounded: it gives up after its budget when nothing changes, and it returns at once
// when the watched sequence has already moved.
@(test)
scheduler_idle_spin_is_bounded_and_notices_change :: proc(t: ^testing.T) {
	seq: u64 = 5
	start := time.tick_now()
	scheduler_idle_spin(&seq, 5)
	waited := i64(time.tick_since(start))
	testing.expect(t, waited >= SCHEDULER_IDLE_SPIN_NS, "an unchanged sequence uses the whole budget")
	testing.expect(t, waited < i64(5 * time.Second), "the spin is bounded")
	start = time.tick_now()
	for _ in 0..<1000 { scheduler_idle_spin(&seq, 4) }
	changed := i64(time.tick_since(start))
	testing.expect(t, changed < 1000 * SCHEDULER_IDLE_SPIN_NS, "a changed sequence returns without spinning")
}

scheduler_test_park_status_app :: proc() -> Error {
	task := current_task()
	// Woken before the park: the result comes back with the flag and deadline as they stand.
	deadline := deadline_after(time.Minute)
	if err := set_deadline_ns(deadline); err != .None { return err }
	w, err := wait_begin(task, interruptible = false, reason = .Explicit)
	if err != .None { return err }
	if !wait_wake(w, .Busy) { return .Invalid }
	result, cancelled, task_deadline := wait_park_status(w, interruptible = false)
	if result != .Busy || cancelled || task_deadline != deadline { return .Invalid }
	// A stale token is refused and reports nothing.
	result, cancelled, task_deadline = wait_park_status(w, interruptible = false)
	if result != .Invalid || cancelled || task_deadline != 0 { return .Invalid }
	// A pinned wake is the same wake, and cancellation shows in the status but does not end the wait.
	set_deadline_ns(0) or_return
	task_cancel(task) or_return
	w, err = wait_begin(task, interruptible = false, reason = .Explicit)
	if err != .None { return err }
	if !wait_wake_pinned(tls_runtime, w, .None) { return .Invalid }
	if wait_wake_pinned(tls_runtime, w, .None) || wait_wake_pinned(nil, w, .None) { return .Invalid }
	result, cancelled, task_deadline = wait_park_status(w, interruptible = false)
	if result != .None || !cancelled || task_deadline != 0 { return .Invalid }
	// wait_begin_pool: an ungated call registers even though the task is cancelled, and a gated one
	// is refused before anything is registered.
	w2, d2, e2 := wait_begin_pool(false, true, 0)
	if e2 != .None || d2 != 0 { return .Invalid }
	wait_abort(w2)
	if _, _, e3 := wait_begin_pool(true, true, 0); e3 != .Cancelled { return .Invalid }
	sync.lock(&tls_runtime.mutex)
	state := tls_runtime.tasks[tls_task].wait_state
	sync.unlock(&tls_runtime.mutex)
	if state != .None { return .Invalid }
	return .Cancelled
}

@(test)
scheduler_park_status_and_pinned_wake :: proc(t: ^testing.T) {
	testing.expect_value(t, run(scheduler_test_park_status_app, Options{workers = 1}), Error.Cancelled)
}

@(test)
scheduler_targets_owner_and_spreads_new_work :: proc(t: ^testing.T) {
	// Model the idle transition under the runtime lock. Signalling a
	// worker claims it until it next checks its queue.
	workers: [4]Worker
	tasks: [5]Task_Record
	rt := Runtime{workers = workers[:], tasks = tasks[:], base_workers = 3, idle_workers = 4}
	for &w in workers { w.sleeping = true }
	tasks[1].owner = 1
	queue_push_locked(&rt, 1)
	testing.expect(t, workers[0].sleeping && !workers[1].sleeping && workers[2].sleeping && workers[3].sleeping)
	tasks[2].owner, tasks[3].owner = -1, -1
	queue_push_locked(&rt, 2)
	queue_push_locked(&rt, 3)
	testing.expect(t, !workers[0].sleeping && !workers[2].sleeping && workers[3].sleeping)
	scheduler_signal_all_locked(&rt)
	testing.expect(t, !workers[3].sleeping)
}

// A retry timer can expire before we acquire the scheduler lock. It must
// still look like readiness to the retry loop. A task deadline wins ties.
@(test)
scheduler_retry_tick_at_registration :: proc(t: ^testing.T) {
	app := proc() -> Error {
		past := deadline_now_ns() - 1
		tick := wait_begin(current_task(), reason = .Socket_Read, deadline = past, on_timer = .None) or_return
		wait_park(tick) or_return
		set_deadline_ns(past) or_return
		_, err := wait_begin(current_task(), reason = .Socket_Read, deadline = past, on_timer = .None)
		set_deadline_ns(0) or_return
		if err != .Deadline { return .Invalid }
		return sleep_until(past)
	}
	testing.expect_value(t, run(app, Options{workers = 1}), Error.None)
}
