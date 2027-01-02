#+test
package weave

import "core:sync"
import "core:testing"
import "core:time"

// These probes are per-run and passed by pointer so the tests do not depend on
// package globals or on the order in which the test runner schedules them.
Scope_Lifetime_Probe :: struct {
	active: int,
	peak: int,
	started: int,
	finished: int,
	gate: int,
	child: Task_Token,
	sema: sync.Sema,
}

scope_lifetime_work :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	now := sync.atomic_add(&p.active, 1) + 1
	for {
		peak := sync.atomic_load(&p.peak)
		if now <= peak { break }
		_, changed := sync.atomic_compare_exchange_strong(&p.peak, peak, now)
		if changed { break }
	}
	sync.atomic_add(&p.started, 1)
	// The first cohort cannot complete until all four have been admitted. This
	// verifies that parked children still consume scope concurrency slots.
	for sync.atomic_load(&p.started) < 4 { yield() }
	for _ in 0..<12 { yield() }
	sync.atomic_add(&p.finished, 1)
	sync.atomic_add(&p.active, -1)
	return .None
}

scope_lifetime_gate :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	sync.atomic_add(&p.started, 1)
	for check_cancel() == .None && sync.atomic_load(&p.gate) == 0 { yield() }
	if check_cancel() != .None { return .Cancelled }
	sync.atomic_add(&p.finished, 1)
	return .None
}

scope_lifetime_fail :: proc() -> Error { return .IO }

scope_lifetime_fast_work :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	sync.atomic_add(&p.started, 1)
	sync.atomic_add(&p.finished, 1)
	return .None
}

scope_lifetime_sleep :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	sync.atomic_add(&p.started, 1)
	err := sleep(5 * time.Second)
	if err != .None { sync.atomic_add(&p.finished, 1) }
	return err
}

scope_lifetime_blocking_job :: proc(p: ^Scope_Lifetime_Probe) -> int {
	sync.atomic_store(&p.started, 1)
	sync.sema_wait(&p.sema)
	sync.atomic_store(&p.finished, 1)
	return 42
}

scope_lifetime_blocking_child :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	p.child = current_task()
	_, err := blocking(scope_lifetime_blocking_job, p)
	return err
}

scope_lifetime_release_blocking :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	// Always release the blocking pool job, including on startup timeout or
	// cancellation, so a failed assertion cannot leave a pool worker parked.
	defer sync.sema_post(&p.sema)
	deadline := deadline_after(5 * time.Second)
	for sync.atomic_load(&p.started) == 0 {
		if deadline_expired(deadline) { return .Deadline }
		yield()
	}
	token := p.child
	for {
		rt := tls_runtime
		if rt == nil { return .Invalid }
		sync.lock(&rt.mutex)
		valid := task_valid_locked(rt, token)
		cancelled := valid && rt.tasks[token.slot].cancelled
		sync.unlock(&rt.mutex)
		if !valid { return .Invalid }
		if cancelled { return .None }
		if deadline_expired(deadline) { return .Deadline }
		yield()
	}
}

scope_lifetime_blocking_body :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	_ = async(scope_lifetime_blocking_child, p)
	deadline := deadline_after(4 * time.Second)
	for sync.atomic_load(&p.started) == 0 {
		if deadline_expired(deadline) { return .Deadline }
		yield()
	}
	// The blocking callback has entered and is parked on its semaphore. Expire
	// this scope now, under the scheduler lock, so cancellation is deterministic.
	rt := tls_runtime
	owner := current_task()
	if rt == nil || owner.slot == 0 do return .Invalid
	sync.lock(&rt.mutex)
	if !task_valid_locked(rt, owner) {
		sync.unlock(&rt.mutex)
		return .Invalid
	}
	owner_task := &rt.tasks[owner.slot]
	state := owner_task.explicit_scope
	if state == nil || !owner_task.explicit_scope_owner {
		sync.unlock(&rt.mutex)
		return .Invalid
	}
	expired := deadline_now_ns() - 1
	state.deadline_ns = expired
	owner_task.scope_deadline_ns = expired
	sync.unlock(&rt.mutex)
	return .None
}

scope_lifetime_blocking_drain_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	release := async(scope_lifetime_release_blocking, p)
	release_joined := false
	defer if !release_joined { _ = cancel_and_join(release) }
	_, err := scope_report(scope_lifetime_blocking_body, p,
		Scope_Options{policy = .Wait_All, timeout = 5 * time.Second})
	// Returning from scope_report must mean that the started blocking work was
	// drained, even though its releaser may still be finishing.
	if sync.atomic_load(&p.finished) != 1 { return .Invalid }
	_, release_err := await(release)
	release_joined = true
	if release_err != .None || err != .Deadline { return .Invalid }
	return .None
}

scope_lifetime_fanout :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	for _ in 0..<24 {
		_ = async(scope_lifetime_work, p)
	}
	return .None
}

scope_lifetime_report_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	opts := Scope_Options{policy = .Wait_All, max_concurrency = 4}
	report, err := scope_report(scope_lifetime_fanout, p, opts)
	if err != .None { return err }
	if report.submitted != 24 || report.completed != 24 || report.succeeded != 24 || report.failed != 0 { return .Invalid }
	if report.cancelled != 0 || report.skipped != 0 || report.winner != -1 { return .Invalid }
	if sync.atomic_load(&p.finished) != 24 { return .Invalid }
	return .None
}

scope_lifetime_capacity_body :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	for _ in 0..<16 { _ = async(scope_lifetime_fast_work, p) }
	return .None
}

scope_lifetime_capacity_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	// The body intentionally drops failed Future handles. Scope close still has
	// to surface admission failure so it cannot disappear from the result.
	return scope(scope_lifetime_capacity_body, p, Scope_Options{policy = .Wait_All})
}

scope_lifetime_repeated_body :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	f0 := async(scope_lifetime_fast_work, p)
	f1 := async(scope_lifetime_fast_work, p)
	if f0.failed { return f0.ready_error }
	if f1.failed { return f1.ready_error }
	deadline := deadline_after(time.Second)
	for !is_ready(f0) || !is_ready(f1) {
		if deadline_expired(deadline) { return .Deadline }
		yield()
	}
	// Both children have completed their work, but neither Future was awaited.
	// Scope close must publish and release both terminal slots before we repeat.
	return .None
}

scope_lifetime_repeated_slots_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	for _ in 0..<40 {
		report, err := scope_report(scope_lifetime_repeated_body, p,
			Scope_Options{policy = .Wait_All, max_concurrency = 2})
		if err != .None || report.submitted != 2 || report.completed != 2 || report.succeeded != 2 { return .Invalid }
	}
	return .None
}

scope_lifetime_nested_inner_body :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	_ = async(scope_lifetime_sleep, p)
	return .None
}

scope_lifetime_nested_outer_body :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	report, err := scope_report(scope_lifetime_nested_inner_body, p,
		Scope_Options{policy = .Wait_All, timeout = 20 * time.Millisecond})
	if err != .Deadline { return .Invalid }
	if report.failed != 1 || report.completed != 1 { return .Invalid }
	return .None
}

scope_lifetime_nested_deadline_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	_, err := scope_report(scope_lifetime_nested_outer_body, p,
		Scope_Options{policy = .Wait_All, timeout = time.Second})
	if err != .Deadline { return .Invalid }
	return .None
}

scope_lifetime_nested_supervisor_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	report, err := scope_report(scope_lifetime_nested_outer_body, p,
		Scope_Options{policy = .Supervisor, timeout = time.Second})
	if err != .None || report.failed != 1 || report.completed != 1 { return .Invalid }
	return .None
}

scope_lifetime_fail_fast_body :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	_ = async(scope_lifetime_gate, p)
	_ = async(scope_lifetime_gate, p)
	_ = async(scope_lifetime_fail)
	for _ in 0..<8 { _ = async(scope_lifetime_fast_work, p) }
	return .None
}

scope_lifetime_fail_fast_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	report, err := scope_report(scope_lifetime_fail_fast_body, p,
		Scope_Options{policy = .Fail_Fast, max_concurrency = 3})
	if err != .IO { return .Invalid }
	if report.failed != 1 || report.cancelled < 1 || report.skipped < 1 { return .Invalid }
	if sync.atomic_load(&p.started) > 3 { return .Invalid }
	return .None
}

scope_lifetime_async_cancel_app :: proc(p: ^Scope_Lifetime_Probe) -> Error {
	child := async_scope(scope_lifetime_nested_inner_body, p,
		Scope_Options{policy = .Wait_All})
	deadline := deadline_after(time.Second)
	for sync.atomic_load(&p.started) == 0 {
		if deadline_expired(deadline) { _ = cancel_and_join(child); return .Deadline }
		yield()
	}
	if err := cancel(child); err != .None { _, _ = await(child); return err }
	_, child_err := await(child)
	if child_err != .Cancelled { return .Invalid }
	// Reuse task and future slots immediately after the cancelled scope drains.
	quick := async_scope(scope_lifetime_fanout, p,
		Scope_Options{policy = .Wait_All, max_concurrency = 4})
	report, quick_err := await(quick)
	if quick_err != .None || report.completed != 24 || report.succeeded != 24 { return .Invalid }
	return .None
}

@(test)
test_scope_lifetime_report_and_concurrency :: proc(t: ^testing.T) {
	for iteration in 0..<2 {
		workers := 1
		if iteration == 1 { workers = 4 }
		probe: Scope_Lifetime_Probe
		err := run_with_data(scope_lifetime_report_app, &probe, Options{workers = workers, max_tasks = 96})
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, sync.atomic_load(&probe.peak), 4)
	}
}

@(test)
test_scope_lifetime_capacity_is_reported :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_capacity_app, &probe, Options{workers = 2, max_tasks = 4})
	testing.expect_value(t, err, Error.Capacity)
}

@(test)
test_scope_lifetime_repeated_terminal_slot_reuse :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_repeated_slots_app, &probe,
		Options{workers = 1, max_tasks = 5})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, sync.atomic_load(&probe.finished), 80)
}

@(test)
test_scope_lifetime_nested_deadline :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_nested_deadline_app, &probe,
		Options{workers = 2, max_tasks = 32})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_scope_lifetime_nested_deadline_supervisor :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_nested_supervisor_app, &probe,
		Options{workers = 2, max_tasks = 32})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_scope_lifetime_async_cancel_and_reuse :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_async_cancel_app, &probe,
		Options{workers = 2, max_tasks = 64})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_scope_lifetime_fail_fast_cancels_and_skips :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_fail_fast_app, &probe,
		Options{workers = 1, max_tasks = 64})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_scope_lifetime_deadline_drains_started_blocking_job :: proc(t: ^testing.T) {
	probe: Scope_Lifetime_Probe
	err := run_with_data(scope_lifetime_blocking_drain_app, &probe,
		Options{workers = 2, spare_workers = 1, blocking_workers = 1, cpu_workers = 1, pool_capacity = 8, max_tasks = 32})
	testing.expect_value(t, err, Error.None)
}
