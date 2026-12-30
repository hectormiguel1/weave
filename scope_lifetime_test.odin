package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Scope_Lifetime_Probe :: struct {
	active, peak, started, finished, gate: int,
	child:                                 Task_Token,
	sema:                                  sync.Sema,
}

@(private = "file")
sl_work :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	now := sync.atomic_add(&p.active, 1) + 1
	for {
		peak := sync.atomic_load(&p.peak)
		if now <= peak { break }
		if _, ok := sync.atomic_compare_exchange_strong(&p.peak, peak, now); ok { break }
	}
	sync.atomic_add(&p.started, 1)
	for sync.atomic_load(&p.started) < 4 { yield() }
	for _ in 0..<12 { yield() }
	sync.atomic_add(&p.finished, 1)
	sync.atomic_add(&p.active, -1)
	return .None
}

@(private = "file")
sl_fast :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	sync.atomic_add(&p.started, 1)
	sync.atomic_add(&p.finished, 1)
	return .None
}

@(private = "file")
sl_sleep :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	sync.atomic_add(&p.started, 1)
	err := sleep(5 * time.Second)
	if err != .None { sync.atomic_add(&p.finished, 1) }
	return err
}

@(private = "file")
sl_gate :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	sync.atomic_add(&p.started, 1)
	for check_cancel() == .None && sync.atomic_load(&p.gate) == 0 { yield() }
	if check_cancel() != .None { return .Cancelled }
	sync.atomic_add(&p.finished, 1)
	return .None
}

@(private = "file")
sl_fanout :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	for _ in 0..<24 { _ = async(sl_work, p) }
	return .None
}

@(private = "file")
sl_inner :: proc(p: ^Scope_Lifetime_Probe) -> Error { _ = async(sl_sleep, p); return .None }

@(private = "file")
sl_outer :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	rep, err := scope_report(sl_inner, p, {policy = .Wait_All, timeout = 20 * time.Millisecond})
	return check(err == .Deadline && rep.failed == 1 && rep.completed == 1)
}

@(private = "file")
sl_blocking_job :: proc(p: ^Scope_Lifetime_Probe) -> int {
	sync.atomic_store(&p.started, 1)
	sync.sema_wait(&p.sema)
	sync.atomic_store(&p.finished, 1)
	return 42
}

@(private = "file")
sl_blocking_child :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	p.child = current_task()
	_, err := blocking(sl_blocking_job, p)
	return err
}

@(test)
test_scope_lifetime_report_capacity_and_reuse :: proc(t: ^testing.T) {
	for workers in ([2]int{1, 4}) {
		probe: Scope_Lifetime_Probe
		err := run_with_data(proc(p: ^Scope_Lifetime_Probe) -> Error {
			rep, err := scope_report(sl_fanout, p, {policy = .Wait_All, max_concurrency = 4})
			return check(err == .None && rep.submitted == 24 && rep.completed == 24 && rep.succeeded == 24 &&
				rep.failed == 0 && rep.cancelled == 0 && rep.skipped == 0 && rep.winner == -1 &&
				sync.atomic_load(&p.finished) == 24)
		}, &probe, Options{workers = workers, max_tasks = 96})
		testing.expect(t, err == .None && sync.atomic_load(&probe.peak) == 4)
	}

	probe: Scope_Lifetime_Probe
	err := run_with_data(proc(p: ^Scope_Lifetime_Probe) -> Error {
		return scope(proc(p: ^Scope_Lifetime_Probe) -> Error {
			for _ in 0..<16 { _ = async(sl_fast, p) }
			return .None
		}, p, {policy = .Wait_All})
	}, &probe, Options{workers = 2, max_tasks = 4})
	testing.expect_value(t, err, Error.Capacity)

	probe = {}
	err = run_with_data(proc(p: ^Scope_Lifetime_Probe) -> Error {
		for _ in 0..<40 {
			rep, rerr := scope_report(proc(p: ^Scope_Lifetime_Probe) -> Error {
				f0, f1 := async(sl_fast, p), async(sl_fast, p)
				if f0.failed { return f0.ready_error }
				if f1.failed { return f1.ready_error }
				dl := deadline_after(time.Second)
				for !is_ready(f0) || !is_ready(f1) {
					if deadline_expired(dl) { return .Deadline }
					yield()
				}
				return .None
			}, p, {policy = .Wait_All, max_concurrency = 2})
			check(rerr == .None && rep.submitted == 2 && rep.completed == 2 && rep.succeeded == 2) or_return
		}
		return .None
	}, &probe, Options{workers = 1, max_tasks = 5})
	testing.expect(t, err == .None && sync.atomic_load(&probe.finished) == 80)
}

@(test)
test_scope_lifetime_nested_cancel_fail_fast_and_drain :: proc(t: ^testing.T) {
	// Nested deadline under Wait_All and Supervisor.
	for policy in ([2]Scope_Policy{.Wait_All, .Supervisor}) {
		probe: Scope_Lifetime_Probe
		body := proc(p: ^Scope_Lifetime_Probe) -> Error {
			_, err := scope_report(sl_outer, p, {policy = .Wait_All, timeout = time.Second})
			return check(err == .Deadline)
		} if policy == .Wait_All else proc(p: ^Scope_Lifetime_Probe) -> Error {
			rep, err := scope_report(sl_outer, p, {policy = .Supervisor, timeout = time.Second})
			return check(err == .None && rep.failed == 1 && rep.completed == 1)
		}
		testing.expect_value(t, run_with_data(body, &probe, Options{workers = 2, max_tasks = 32}), Error.None)
	}

	// Async cancel and slot reuse.
	probe: Scope_Lifetime_Probe
	err := run_with_data(proc(p: ^Scope_Lifetime_Probe) -> Error {
		child := async_scope(sl_inner, p, {policy = .Wait_All})
		dl := deadline_after(time.Second)
		for sync.atomic_load(&p.started) == 0 {
			if deadline_expired(dl) { _ = cancel_and_join(child); return .Deadline }
			yield()
		}
		if e := cancel(child); e != .None { _, _ = await(child); return e }
		_, ce := await(child)
		check(ce == .Cancelled) or_return
		rep, qe := await(async_scope(sl_fanout, p, {policy = .Wait_All, max_concurrency = 4}))
		return check(qe == .None && rep.completed == 24 && rep.succeeded == 24)
	}, &probe, Options{workers = 2, max_tasks = 64})
	testing.expect_value(t, err, Error.None)

	// Fail_Fast cancels and skips under max_concurrency.
	probe = {}
	err = run_with_data(proc(p: ^Scope_Lifetime_Probe) -> Error {
		rep, rerr := scope_report(proc(p: ^Scope_Lifetime_Probe) -> Error {
			_ = async(sl_gate, p)
			_ = async(sl_gate, p)
			_ = async(proc() -> Error { return .IO })
			for _ in 0..<8 { _ = async(sl_fast, p) }
			return .None
		}, p, {policy = .Fail_Fast, max_concurrency = 3})
		return check(rerr == .IO && rep.failed == 1 && rep.cancelled >= 1 && rep.skipped >= 1 && sync.atomic_load(&p.started) <= 3)
	}, &probe, Options{workers = 1, max_tasks = 64})
	testing.expect_value(t, err, Error.None)

	// Deadline drains started blocking job before scope_report returns.
	probe = {}
	err = run_with_data(proc(p: ^Scope_Lifetime_Probe) -> Error {
		rel := async(proc(p: ^Scope_Lifetime_Probe) -> Error {
			defer sync.sema_post(&p.sema)
			dl := deadline_after(5 * time.Second)
			for sync.atomic_load(&p.started) == 0 {
				if deadline_expired(dl) { return .Deadline }
				yield()
			}
			for {
				rt := tls_runtime
				if rt == nil { return .Invalid }
				sync.lock(&rt.mutex)
				valid := task_valid_locked(rt, p.child)
				cancelled := valid && rt.tasks[p.child.slot].cancelled
				sync.unlock(&rt.mutex)
				if !valid { return .Invalid }
				if cancelled { return .None }
				if deadline_expired(dl) { return .Deadline }
				yield()
			}
		}, p)
		rel_joined := false
		defer if !rel_joined { _ = cancel_and_join(rel) }
		_, serr := scope_report(proc(p: ^Scope_Lifetime_Probe) -> Error {
			_ = async(sl_blocking_child, p)
			dl := deadline_after(4 * time.Second)
			for sync.atomic_load(&p.started) == 0 {
				if deadline_expired(dl) { return .Deadline }
				yield()
			}
			rt := tls_runtime
			owner := current_task()
			if rt == nil || owner.slot == 0 { return .Invalid }
			sync.lock(&rt.mutex)
			defer sync.unlock(&rt.mutex)
			if !task_valid_locked(rt, owner) { return .Invalid }
			ot := &rt.tasks[owner.slot]
			if ot.explicit_scope == nil || !ot.explicit_scope_owner { return .Invalid }
			exp := deadline_now_ns() - 1
			ot.explicit_scope.deadline_ns, ot.scope_deadline_ns = exp, exp
			return .None
		}, p, {policy = .Wait_All, timeout = 5 * time.Second})
		if sync.atomic_load(&p.finished) != 1 { return .Invalid }
		_, rerr := await(rel)
		rel_joined = true
		return check(rerr == .None && serr == .Deadline)
	}, &probe, Options{workers = 2, spare_workers = 1, blocking_workers = 1, cpu_workers = 1, pool_capacity = 8, max_tasks = 32})
	testing.expect_value(t, err, Error.None)
}
