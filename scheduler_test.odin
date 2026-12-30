package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Sched_Pin_Probe :: struct { worker: int, temp_owner: rawptr }
@(private = "file")
Sched_Barrier :: struct {
	mutex:          sync.Mutex,
	cond:           sync.Cond,
	arrived:        int,
	first_worker:   int,
	workers_differ: bool,
}

@(private = "file")
sched_pin_entry :: proc(data: rawptr) -> Error {
	p := (^Sched_Pin_Probe)(data)
	p.worker, p.temp_owner = current_worker(), context.temp_allocator.data
	for _ in 0..<8 {
		yield()
		if current_worker() != p.worker || context.temp_allocator.data != p.temp_owner { return .Invalid }
	}
	return sleep(time.Millisecond)
}

@(private = "file")
sched_parallel_entry :: proc(data: rawptr) -> Error {
	b := (^Sched_Barrier)(data)
	w := current_worker()
	sync.mutex_lock(&b.mutex)
	if b.arrived == 0 { b.first_worker = w } else { b.workers_differ = w != b.first_worker }
	b.arrived += 1
	sync.cond_broadcast(&b.cond)
	for b.arrived < 2 { sync.cond_wait(&b.cond, &b.mutex) }
	sync.mutex_unlock(&b.mutex)
	yield()
	return .None if current_worker() == w else .Invalid
}

// Shared with scheduler_perf_test.odin.
scheduler_scope_blocked_sibling :: proc(_: rawptr) -> Error {
	w := wait_begin(current_task(), reason = .Explicit) or_return
	return wait_park(w)
}

@(test)
scheduler_multiworker_pinning_and_parallel :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		ch := chan_make(Unit, 0) or_return
		defer _ = chan_destroy(&ch)
		pin_a, pin_b: Sched_Pin_Probe
		par: Sched_Barrier
		tokens: [6]Task_Token
		tokens[0] = task_submit(proc(d: rawptr) -> Error { return chan_send((^Chan(Unit))(d), {}) }, rawptr(&ch)) or_return
		tokens[1] = task_submit(proc(d: rawptr) -> Error { _, e := chan_recv((^Chan(Unit))(d)); return e }, rawptr(&ch)) or_return
		tokens[2] = task_submit(sched_pin_entry, rawptr(&pin_a)) or_return
		tokens[3] = task_submit(sched_pin_entry, rawptr(&pin_b)) or_return
		tokens[4] = task_submit(sched_parallel_entry, rawptr(&par), owner_worker = 1) or_return
		tokens[5] = task_submit(sched_parallel_entry, rawptr(&par), owner_worker = 2) or_return
		for tok in tokens {
			task_join(tok, false) or_return
			task_release(tok) or_return
		}
		return check(par.workers_differ && pin_a.worker >= 0 && pin_a.worker < 4 &&
			pin_b.worker >= 0 && pin_b.worker < 4 &&
			pin_a.temp_owner != nil && pin_b.temp_owner != nil && pin_a.temp_owner != pin_b.temp_owner)
	}, Options{workers = 4, max_tasks = 32})
	testing.expect_value(t, err, Error.None)
}

when ODIN_OS != .Windows {
	@(test)
	scheduler_reuses_guarded_stacks_within_worker :: proc(t: ^testing.T) {
		err := run(proc() -> Error {
			for _ in 0..<2 {
				tok := task_submit(sched_pin_entry, rawptr(&(Sched_Pin_Probe{})), owner_worker = 1) or_return
				task_join(tok, false) or_return
				task_release(tok) or_return
			}
			allocs, reuses := scheduler_stack_stats()
			return check(allocs == 2 && reuses >= 1)
		}, Options{workers = 2, max_tasks = 8})
		testing.expect_value(t, err, Error.None)
	}
}

@(test)
scheduler_deadlines_and_timer_heap :: proc(t: ^testing.T) {
	// Inherited deadline caps child wait and leaves timer heap empty.
	testing.expect_value(t, run(proc() -> Error {
		set_deadline_ns(deadline_after(20 * time.Millisecond)) or_return
		tok := task_submit(proc(_: rawptr) -> Error {
			_ = set_deadline_ns(deadline_after(time.Second))
			w := wait_begin(current_task(), reason = .Explicit) or_return
			wait_set_deadline(w, deadline_after(time.Second)) or_return
			rt := tls_runtime
			sync.lock(&rt.mutex)
			ok := rt.tasks[tls_task].wait_deadline_ns == rt.tasks[tls_task].inherited_deadline_ns
			sync.unlock(&rt.mutex)
			if !ok { wait_abort(w); return .Invalid }
			return wait_park(w)
		}, nil) or_return
		err := task_join(tok, interruptible = false)
		_ = task_release(tok)
		set_deadline_ns(0) or_return
		sync.lock(&tls_runtime.mutex)
		rem := tls_runtime.timer_len
		sync.unlock(&tls_runtime.mutex)
		return check(err == .Deadline && rem == 0)
	}, Options{workers = 1, max_tasks = 8}), Error.None)

	// Inherited deadline beats longer explicit timer and cleans heap on wake.
	testing.expect_value(t, run(proc() -> Error {
		set_deadline_ns(deadline_after(60 * time.Minute)) or_return
		tok, terr := task_submit(proc(_: rawptr) -> Error {
			rt := tls_runtime
			w := wait_begin(current_task(), reason = .Explicit) or_return
			if err := wait_set_deadline(w, deadline_after(120 * time.Minute)); err != .None { wait_abort(w); return err }
			sync.lock(&rt.mutex)
			inh := rt.tasks[tls_task].inherited_deadline_ns
			ok := inh != 0 && rt.tasks[tls_task].wait_deadline_ns == inh && rt.timer_heap[0].deadline_ns == inh && rt.timer_len == 1
			sync.unlock(&rt.mutex)
			if !ok || !wait_wake(w, .None) { wait_abort(w); return .Invalid }
			wait_park(w) or_return
			sync.lock(&rt.mutex)
			rem := rt.timer_len
			sync.unlock(&rt.mutex)
			return check(rem == 0)
		}, nil)
		if terr != .None { _ = set_deadline_ns(0); return terr }
		err := task_join(tok, interruptible = false)
		_ = task_release(tok)
		_ = set_deadline_ns(0)
		return err
	}, Options{workers = 1, max_tasks = 4}), Error.None)

	// Timer heap reuses one-indexed slot.
	testing.expect_value(t, run(proc() -> Error {
		for _ in 0..<32 {
			sleep(time.Microsecond) or_return
			sync.lock(&tls_runtime.mutex)
			cnt := tls_runtime.timer_len
			sync.unlock(&tls_runtime.mutex)
			check(cnt == 0) or_return
		}
		return .None
	}, Options{workers = 1, max_tasks = 4}), Error.None)
}

@(test)
scheduler_checkpoint_scope_failure_and_steal :: proc(t: ^testing.T) {
	// Checkpoint dispatches single-worker child.
	testing.expect_value(t, run(proc() -> Error {
		started := false
		tok := task_submit(proc(d: rawptr) -> Error { (^bool)(d)^ = true; return .None }, rawptr(&started)) or_return
		for !started { checkpoint() or_return }
		task_join(tok, interruptible = false) or_return
		return task_release(tok)
	}, Options{workers = 1, max_tasks = 4}), Error.None)

	// Later unobserved failure cancels parked sibling.
	testing.expect_value(t, run(proc() -> Error {
		_ = task_submit(scheduler_scope_blocked_sibling, nil) or_return
		_ = task_submit(proc(_: rawptr) -> Error { _ = sleep(time.Millisecond); return .IO }, nil) or_return
		return .None
	}, Options{workers = 1, max_tasks = 8}), Error.IO)

	// Steals unstarted work and keeps started task pinned.
	testing.expect_value(t, run(proc() -> Error {
		Probe :: struct { mutex: sync.Mutex, cond: sync.Cond, done: bool, worker, after: int }
		probe := new(Probe)
		if probe == nil { return .Out_Of_Memory }
		probe.worker, probe.after = -1, -1
		sync.lock(&tls_runtime.mutex)
		tls_runtime.next_queue = 0
		sync.unlock(&tls_runtime.mutex)
		tok, err := task_submit(proc(d: rawptr) -> Error {
			p := (^Probe)(d)
			w := current_worker()
			yield()
			a := current_worker()
			sync.lock(&p.mutex)
			p.worker, p.after, p.done = w, a, true
			sync.cond_broadcast(&p.cond)
			sync.unlock(&p.mutex)
			return .None
		}, probe, cleanup = proc(d: rawptr) { free((^Probe)(d)) })
		if err != .None { free(probe); return err }
		dl := deadline_after(500 * time.Millisecond)
		sync.lock(&probe.mutex)
		for !probe.done {
			rem := dl - deadline_now_ns()
			if rem <= 0 { break }
			_ = sync.cond_wait_with_timeout(&probe.cond, &probe.mutex, time.Duration(rem))
		}
		done, w, a := probe.done, probe.worker, probe.after
		sync.unlock(&probe.mutex)
		if !done {
			_ = task_cancel(tok)
			_ = task_join(tok, interruptible = false)
			_ = task_release(tok)
			return .Deadline
		}
		jerr := task_join(tok, interruptible = false)
		_ = task_release(tok)
		return jerr if jerr != .None else check(w == 1 && a == w)
	}, Options{workers = 2, max_tasks = 4}), Error.None)
}

@(test)
scheduler_spin_park_status_targeting_and_retry :: proc(t: ^testing.T) {
	// Idle spin bounded and notices change.
	seq: u64 = 5
	start := time.tick_now()
	scheduler_idle_spin(&seq, 5)
	waited := i64(time.tick_since(start))
	testing.expect(t, waited >= SCHEDULER_IDLE_SPIN_NS && waited < i64(5 * time.Second))
	start = time.tick_now()
	for _ in 0..<1000 { scheduler_idle_spin(&seq, 4) }
	testing.expect(t, i64(time.tick_since(start)) < 1000 * SCHEDULER_IDLE_SPIN_NS)

	// Park status, pinned wake, and wait_begin_pool gating.
	testing.expect_value(t, run(proc() -> Error {
		task := current_task()
		dl := deadline_after(time.Minute)
		set_deadline_ns(dl) or_return
		w := wait_begin(task, interruptible = false, reason = .Explicit) or_return
		if !wait_wake(w, .Busy) { return .Invalid }
		res, cancelled, tdl := wait_park_status(w, interruptible = false)
		check(res == .Busy && !cancelled && tdl == dl) or_return
		res, cancelled, tdl = wait_park_status(w, interruptible = false)
		check(res == .Invalid && !cancelled && tdl == 0) or_return
		set_deadline_ns(0) or_return
		task_cancel(task) or_return
		w = wait_begin(task, interruptible = false, reason = .Explicit) or_return
		check(wait_wake_pinned(tls_runtime, w, .None) && !wait_wake_pinned(tls_runtime, w, .None) && !wait_wake_pinned(nil, w, .None)) or_return
		res, cancelled, tdl = wait_park_status(w, interruptible = false)
		check(res == .None && cancelled && tdl == 0) or_return
		w2, d2, e2 := wait_begin_pool(false, true, 0)
		check(e2 == .None && d2 == 0) or_return
		wait_abort(w2)
		_, _, e3 := wait_begin_pool(true, true, 0)
		sync.lock(&tls_runtime.mutex)
		st := tls_runtime.tasks[tls_task].wait_state
		sync.unlock(&tls_runtime.mutex)
		return .Cancelled if e3 == .Cancelled && st == .None else .Invalid
	}, Options{workers = 1}), Error.Cancelled)

	// Queue push targets owner and spreads new work.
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

	// Retry tick expired at registration.
	testing.expect_value(t, run(proc() -> Error {
		past := deadline_now_ns() - 1
		tick := wait_begin(current_task(), reason = .Socket_Read, deadline = past, on_timer = .None) or_return
		wait_park(tick) or_return
		set_deadline_ns(past) or_return
		_, err := wait_begin(current_task(), reason = .Socket_Read, deadline = past, on_timer = .None)
		set_deadline_ns(0) or_return
		check(err == .Deadline) or_return
		return sleep_until(past)
	}, Options{workers = 1}), Error.None)
}
