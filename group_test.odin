#+test
package weave

import "core:sync"
import "core:testing"
import "core:time"

group_test_gate: int

group_value :: proc(v: int) -> int { return v }
group_partial :: proc(v: int) -> (int, Error) { return v, .IO }
group_deadline :: proc() -> (int, Error) { return 42, .Deadline }
group_gate_value :: proc(v: int) -> int {
	for sync.atomic_load(&group_test_gate) == 0 { yield() }
	return v
}
group_cancel_loop :: proc() -> (int, Error) {
	for check_cancel() == .None { yield() }
	return 0, .Cancelled
}
group_cancelled_waiter :: proc() -> (int, Error) {
	fs := [?]Future(int){async(group_gate_value, 71), async(group_gate_value, 72)}
	i, value, err := await_any(fs[:])
	if err != .None { return 0, err }
	other := 1-i
	_, other_err := await(fs[other])
	if other_err != .None { return 0, other_err }
	return value, .None
}

group_waiter_is_parked_on_join :: proc(tok: Task_Token) -> bool {
	rt := tls_runtime
	if rt == nil { return false }
	deadline := deadline_after(time.Second)
	for {
		sync.lock(&rt.mutex)
		parked := task_valid_locked(rt, tok)
		if parked {
			t := &rt.tasks[tok.slot]
			parked = t.state == .Parked && t.wait_state == .Parked && t.wait_reason == .Join && t.wait_interruptible && t.wait_generation != 0
		}
		sync.unlock(&rt.mutex)
		if parked { return true }
		if deadline_now_ns() >= deadline { return false }
		yield()
	}
}

group_app :: proc() -> Error {
	fs := [?]Future(int){async(group_value, 1), async(group_value, 2), async(group_partial, 3)}
	vals: [3]int
	errs: [3]Error
	if all_err := await_all(fs[:], vals[:], errs[:]); all_err != .None { return all_err }
	if vals[0] != 1 || vals[1] != 2 || vals[2] != 3 || errs[2] != .IO { return .Invalid }
	any_futures := [?]Future(int){async(group_partial, 21), async(group_value, 22)}
	i, v, e := await_any(any_futures[:])
	if i < 0 || i >= len(any_futures) { return .Invalid }
	if i == 0 {
		if v != 21 || e != .IO { return .Invalid }
	} else {
		if v != 22 || e != .None { return .Invalid }
	}
	// await_any consumes only the winner; the other handle remains usable.
	other := 1-i
	ov, oe := await(any_futures[other])
	if oe != .None && !(other == 0 && oe == .IO) { return .Invalid }
	if ov != 21+other { return .Invalid }
	return .None
}

group_edge_app :: proc() -> Error {
	if _, _, e := await_any(([]Future(int))(nil)); e != .Invalid { return .Invalid }
	if await_all(([]Future(int))(nil), nil, nil) != .Invalid { return .Invalid }
	a := async(group_value, 7)
	dup := [?]Future(int){a, a}
	if _, _, e := await_any(dup[:]); e != .Invalid_Future { return .Invalid }
	if _, e := await(a); e != .None { return e }
	return .None
}

group_timeout_retry_app :: proc() -> Error {
	sync.atomic_store(&group_test_gate, 0)
	fs := [?]Future(int){async(group_gate_value, 11), async(group_gate_value, 12)}
	if i, _, e := await_any(fs[:], deadline_after(2*time.Millisecond)); i != -1 || e != .Deadline { return .Invalid }
	// A timed out group wait must have removed its join registration. The same
	// futures can be waited on again and then individually awaited.
	sync.atomic_store(&group_test_gate, 1)
	i, v, e := await_any(fs[:])
	if e != .None || i < 0 || v != 11+i { return .Invalid }
	other := 1-i
	ov, oe := await(fs[other])
	if oe != .None || ov != 11+other { return .Invalid }

	// await_all also leaves every valid handle unconsumed when the group wait
	// times out, so a second call can finish into the same caller buffers.
	sync.atomic_store(&group_test_gate, 0)
	all := [?]Future(int){async(group_value, 31), async(group_gate_value, 32)}
	values: [2]int
	errors: [2]Error
	if await_all(all[:], values[:], errors[:], deadline_after(2*time.Millisecond)) != .Deadline { return .Invalid }
	// The first input was already ready. The timed out call must leave even
	// that result unobserved, so retrying the complete batch still succeeds.
	sync.atomic_store(&group_test_gate, 1)
	await_all(all[:], values[:], errors[:]) or_return
	if values[0] != 31 || values[1] != 32 || errors[0] != .None || errors[1] != .None { return .Invalid }
	return .None
}

group_large_and_child_deadline_app :: proc() -> Error {
	fs := make([]Future(int), 1000)
	values := make([]int, 1000)
	errors := make([]Error, 1000)
	defer delete(fs)
	defer delete(values)
	defer delete(errors)
	for i in 0..<len(fs) { fs[i] = async(group_value, i) }
	if e := await_all(fs, values, errors); e != .None { return e }
	for i in 0..<len(fs) {
		if values[i] != i || errors[i] != .None { return .Invalid }
	}
	child := [?]Future(int){async(group_deadline)}
	if e := await_all(child[:], values[:1], errors[:1]); e != .None { return e }
	if values[0] != 42 || errors[0] != .Deadline { return .Invalid }
	return .None
}

group_cancel_app :: proc() -> Error {
	fs := [?]Future(int){async(group_cancel_loop), async(group_cancel_loop)}
	if e := cancel_all(fs[:]); e != .None { return e }
	values: [2]int
	errors: [2]Error
	if e := await_all(fs[:], values[:], errors[:]); e != .None { return e }
	if errors[0] != .Cancelled || errors[1] != .Cancelled { return .Invalid }

	// Interrupt an owner while it is waiting on multiple children. The group
	// wait must clear every registration so its children can finish and the
	// cancelled owner can be joined without losing any live task handles.
	sync.atomic_store(&group_test_gate, 0)
	waiter := async(group_cancelled_waiter)
	defer sync.atomic_store(&group_test_gate, 1)
	if !group_waiter_is_parked_on_join(waiter.token) {
		sync.atomic_store(&group_test_gate, 1)
		_, _ = await(waiter)
		return .Deadline
	}
	if e := cancel(waiter); e != .None {
		sync.atomic_store(&group_test_gate, 1)
		_, _ = await(waiter)
		return e
	}
	sync.atomic_store(&group_test_gate, 1)
	_, waiter_err := await(waiter)
	if waiter_err != .Cancelled { return .Invalid }
	return .None
}

group_admission_app :: proc() -> Error {
	failed := [?]Future(int){async(group_value, 1), async(group_value, 2)}
	if i, _, e := await_any(failed[:]); i < 0 || e != .Capacity { return .Invalid }
	values: [2]int
	errors: [2]Error
	if e := await_all(failed[:], values[:], errors[:]); e != .None { return e }
	if errors[0] != .Capacity || errors[1] != .Capacity { return .Invalid }
	return .None
}

group_registration_race_app :: proc() -> Error {
	// Repeated immediate completions exercise both sides of the registration
	// boundary: children may finish before publication or wake the shared token.
	for n in 0..<200 {
		fs := [?]Future(int){async(group_value, n), async(group_value, n+1)}
		i, v, e := await_any(fs[:])
		if e != .None || i < 0 || i > 1 || v != n+i { return .Invalid }
		other := 1-i
		ov, oe := await(fs[other])
		if oe != .None || ov != n+other { return .Invalid }
	}
	return .None
}

@(test)
test_group_wait_any_and_all :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, group_app, Options{workers = 3, max_tasks = 64})
}

@(test)
test_group_empty_duplicates :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, group_edge_app, Options{workers = 2, max_tasks = 32})
}

@(test)
test_group_timeout_retry :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, group_timeout_retry_app, Options{workers = 3, max_tasks = 32})
}

@(test)
test_group_cancel_and_admission_errors :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, group_cancel_app, Options{workers = 2, max_tasks = 8})
	run_future_app(t, group_admission_app, Options{workers = 2, max_tasks = 2})
}

@(test)
test_group_registration_race_stress :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, group_registration_race_app, Options{workers = 4, max_tasks = 64})
}

@(test)
test_group_large_and_child_deadline :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, group_large_and_child_deadline_app, Options{workers = 4, max_tasks = 2048})
}

// Exercise both sides of the default task table's bitmap boundary.
// Even a ready winner must not be consumed on a later validation error.
@(test)
group_ready_boundary_and_stale_handles :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		fs := make([]Future(int), 4097)
		defer delete(fs)
		for &f, i in fs { f = ready_future(i) }
		for slot in 4095..=4096 {
			f := fs[slot-2]
			if f.token.slot != u32(slot) { return .Invalid }
			if _, _, e := await_any([]Future(int){fs[0], f, f}); e != .Invalid_Future { return .Invalid }
		}
		i, value, e := await_any(fs)
		if i != 0 || e != .None || value != 0 { return .Invalid }
		if _, _, stale := await_any([]Future(int){fs[1], fs[0]}); stale != .Invalid_Future { return .Invalid }
		for f, j in fs[1:] {
			v, child_err := await(f)
			if child_err != .None || v != j+1 { return .Invalid }
		}
		return .None
	}, {workers = 1, max_tasks = 4102})
	testing.expect_value(t, err, Error.None)
}

// Force completion between validation and waiter registration, without sleeps.
@(test)
group_deadline_at_registration_preserves_winner :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		fs := []Future(int){async(group_value, 42)}
		check := group_validate(fs) or_return
		if check.ready >= 0 { return .Invalid }
		deadline := deadline_after(100 * time.Millisecond)
		for !is_ready(fs[0]) {
			if deadline_expired(deadline) { _, _ = await(fs[0]); return .Deadline }
			yield()
		}
		set_deadline_ns(deadline_now_ns()-1) or_return
		index, stop := group_wait_next(fs, 0)
		set_deadline_ns(0) or_return
		if stop != .Deadline || index != -1 { return .Invalid }
		value := await(fs[0]) or_return
		if value != 42 { return .Invalid }
		return .None
	}, {workers = 1})
	testing.expect_value(t, err, Error.None)
}
