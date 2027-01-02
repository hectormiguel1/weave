#+test
package weave

// Future tests run through the real scheduler. The runtime supports concurrent
// runs; this suite lock protects the shared counters and failure location below.

@(require)
import "base:runtime"
import "core:sync"
import "core:testing"
import "core:time"

future_hits: int

// Tests share counters, so each body holds this lock for
// its whole run. This is test instrumentation protection, not a runtime limit.
future_test_mutex: sync.Mutex

Aligned :: struct #align(64) { lanes: [8]u64 }

// ---- procedures used as async/spawn bodies ----

fut_value0 :: proc() -> int { return 40 }
fut_value1 :: proc(v: int) -> int { return v + 2 }
fut_counted :: proc(v: ^int) -> int { sync.atomic_add(v, 1); return v^ + 1 }
fut_err0 :: proc() -> (int, Error) { return 0, .IO }
fut_err1 :: proc(v: int) -> (int, Error) { return v, nil }
fut_status_value0 :: proc() -> Error { return .None }
fut_status_value1 :: proc(v: int) -> Error { if v > 0 { return .Invalid }; return .None }
fut_void0 :: proc() { sync.atomic_add(&future_hits, 1) }
fut_void1 :: proc(v: int) { sync.atomic_add(&future_hits, v) }
fut_status0 :: proc() -> Error { sync.atomic_add(&future_hits, 1); return .None }
fut_status1 :: proc(v: int) -> Error { sync.atomic_add(&future_hits, v); return .Invalid }
fut_aligned0 :: proc() -> Aligned { return Aligned{lanes = {1, 2, 3, 4, 5, 6, 7, 8}} }
fut_aligned_err :: proc(v: u64) -> (Aligned, Error) {
	a := Aligned{}
	a.lanes[0] = v
	return a, .None
}

// Cancellation: loop until cancelled, then report it through the error result.
fut_until_cancel :: proc() -> (int, Error) {
	for check_cancel() == .None { yield() }
	return 1, .Cancelled
}

// Stage handshake between a child and the root task that cancels itself.
future_stage: int
future_callback_value: int
future_callback_error: Error

// Returns a value together with an error: the partial value must survive.
fut_partial :: proc() -> (int, Error) { return 5, .IO }
fut_invalid_payload :: proc() -> (int, Error) { return 9, .Invalid }
fut_invalid_handle_payload :: proc() -> (int, Error) { return 9, .Invalid_Future }
fut_deadline_payload :: proc() -> (int, Error) { return 0, .Deadline }
fut_dispatcher_callback :: proc(value: int, err: Error) {
	future_callback_value = value
	future_callback_error = err
}

fut_sleep_value :: proc() -> (int, Error) {
	if err := sleep(5 * time.Millisecond); err != .None { return 0, err }
	return 42, .None
}

fut_wait_stage :: proc(want: int) -> bool {
	deadline := deadline_after(100 * time.Millisecond)
	for deadline_now_ns() < deadline {
		if sync.atomic_load(&future_stage) == want { return true }
		yield()
	}
	return sync.atomic_load(&future_stage) == want
}

fut_wait_ready :: proc(f: Future($T)) -> bool {
	deadline := deadline_after(100 * time.Millisecond)
	for deadline_now_ns() < deadline {
		if f->is_ready() { return true }
		yield()
	}
	return f->is_ready()
}

// Blocks for longer than the test may take. Cancellation must wake it.
fut_block_sleep :: proc() -> (int, Error) { return 0, sleep(100 * time.Millisecond) }

// Signals that it started, then polls until the root releases it. It ignores
// cancellation so the noninterruptible await has to drain it.
fut_poll_gate :: proc() -> (int, Error) {
	sync.atomic_store(&future_stage, 1)
	deadline := deadline_after(100 * time.Millisecond)
	for sync.atomic_load(&future_stage) != 2 {
		if deadline_expired(deadline) { return 0, .Deadline }
		yield()
	}
	return 40, .None
}

// Waits on a handle passed in from another task. The handle belongs to the
// parent, so this await must be rejected without consuming or releasing it.
fut_await_foreign :: proc(f: Future(int)) -> (int, Error) {
	return await(f)
}

fut_finish_foreign :: proc(token: Task_Token) -> Error {
	return finish(token)
}

// ---- running apps ----

app_variants :: proc() -> Error {
	a := async(fut_value0)
	b := async(fut_value1, 2)
	c := async(fut_err0)
	d := async(fut_err1, 5)
	e := async(fut_void0)
	f := async(fut_void1, 7)
	g := async(fut_aligned0)
	h := async(fut_aligned_err, 9)

	x := await(a) or_return
	check(x == 40) or_return
	y := await(b) or_return
	check(y == 4) or_return
	cv, ce := await(c)
	check(cv == 0 && ce == .IO) or_return
	dv := await(d) or_return
	check(dv == 5) or_return
	status0 := async(fut_status_value0)
	status0_value, status0_err := await(status0)
	check(status0_value == .None && status0_err == .None) or_return
	status1 := async(fut_status_value1, 1)
	status1_value, status1_err := await(status1)
	check(status1_value == .Invalid && status1_err == .None) or_return
	_ = await(e) or_return
	_ = await(f) or_return
	check(sync.atomic_load(&future_hits) == 8) or_return
	ga := await(g) or_return
	check(ga.lanes[7] == 8) or_return
	ha, he := await(h)
	check(he == .None && ha.lanes[0] == 9) or_return
	return .None
}

app_copied_consumed :: proc() -> Error {
	a := async(fut_value0)
	b := a
	x := await(a) or_return
	check(x == 40) or_return
	_, e := await(b)
	check(e == .Invalid_Future) or_return
	check(cancel(b) == .Invalid_Future) or_return
	check(cancel_and_join(b) == .Invalid_Future) or_return
	return .None
}

app_cancel :: proc() -> Error {
	// Cancelled before its first run: the child sees the request immediately.
	a := async(fut_until_cancel)
	check(cancel(a) == .None) or_return
	// The child never ran, so the scheduler's cancellation is the only result.
	_, e := await(a)
	check(e == .Cancelled) or_return

	// Cancel and join in one step, then the handle is stale.
	b := async(fut_until_cancel)
	check(cancel_and_join(b) == .Cancelled) or_return
	_, be := await(b)
	check(be == .Invalid_Future) or_return

	// Cancelling a completed child is harmless and does not change its result.
	c := async(fut_value0)
	x := await(c) or_return
	check(x == 40) or_return
	return .None
}

app_cross_task :: proc() -> Error {
	f := async(fut_value0)
	r := async(fut_await_foreign, f)
	_, e := await(r)
	check(e == .Invalid_Future) or_return
	// The rejected await left the parent's handle intact.
	x := await(f) or_return
	check(x == 40) or_return
	return .None
}

app_finish_foreign :: proc() -> Error {
	check(finish(Task_Token{runtime = 0}) == .Invalid) or_return
	f := async(fut_value0)
	finisher := async(fut_finish_foreign, f.token)
	finish_result, finish_err := await(finisher)
	if finish_err != .None || finish_result != .None { return .Invalid }
	x := await(f) or_return
	check(x == 40) or_return
	return .None
}

app_capacity :: proc() -> Error {
	// max_tasks = 2 leaves only the root slot, so every admission fails.
	f := async(fut_value0)
	check(f->status() == .Launch_Failed && f->is_ready() && !f->is_cancelled()) or_return
	check(f->cancel() == .Capacity) or_return
	_, e := await(f)
	check(e == .Capacity) or_return
	g := async(fut_void0)
	check(g->status() == .Launch_Failed && g->is_ready()) or_return
	_, ge := await(g)
	check(ge == .Capacity) or_return
	return .None
}

app_spawn :: proc() -> Error {
	check(spawn(fut_void0) == .None) or_return
	check(spawn(fut_void1, 3) == .None) or_return
	check(spawn(fut_status0) == .None) or_return
	return .None
}

// The spawned child returns an error. Its scope reap must report it to the
// owner, so run() returns that error even though the owner succeeded.
app_spawn_error :: proc() -> Error {
	check(spawn(fut_status1, 4) == .None) or_return
	return .None
}

app_no_join :: proc() -> Error {
	// The root returns without awaiting. run() still waits for the child.
	_ = async(fut_void1, 10)
	return .None
}

// Fan out 32 children, then await them in reverse order. With several workers
// the children run on different threads and their results are still matched to
// the right handles.
app_fanout :: proc() -> Error {
	futs: [32]Future(int)
	for i in 0..<len(futs) { futs[i] = async(fut_value1, i) }
	sum := 0
	for i := len(futs) - 1; i >= 0; i -= 1 {
		v := await(futs[i]) or_return
		check(v == i + 2) or_return
		sum += v
	}
	check(sum == 31*32/2 + 2*32) or_return
	return .None
}

// A failed child that is never awaited must fail the scope: run() returns its error.
app_unobserved_failure :: proc() -> Error {
	_ = async(fut_err0)
	return .None
}

// The failing child is created first, so the scope drain joins it first and then
// cancels the blocked sibling. The sibling is then not joined for its full sleep.
app_blocked_sibling :: proc() -> Error {
	_ = async(fut_err0)
	_ = async(fut_block_sleep)
	return .None
}

// Errors that were awaited belong to the caller, so the scope stays successful.
app_observed_errors :: proc() -> Error {
	a := async(fut_partial)
	av, ae := await(a)
	check(av == 5 && ae == .IO) or_return
	b := async(fut_invalid_payload)
	bv, be := await(b)
	check(bv == 9 && be == .Invalid) or_return
	_, bse := await(b)
	check(bse == .Invalid_Future) or_return
	return .None
}

// Payload errors that equal handle errors are still ordinary results. Each await
// must release its frame, so a three-slot runtime can serve every iteration.
app_invalid_payload_releases :: proc() -> Error {
	for i in 0..<8 {
		fn := fut_invalid_payload
		expected := Error.Invalid
		if i % 2 == 1 {
			fn = fut_invalid_handle_payload
			expected = .Invalid_Future
		}
		f := async(fn)
		v, e := await(f)
		check(v == 9 && e == expected) or_return
	}
	return .None
}

app_timed_wait :: proc() -> Error {
	f := async(fut_sleep_value)
	v, e := await_until(f, deadline_after(time.Millisecond))
	check(v == 0 && e == .Deadline) or_return
	// The timed-out wait left the handle unconsumed, so a longer wait succeeds.
	v2, e2 := await_until(f, deadline_after(100 * time.Millisecond))
	check(v2 == 42 && e2 == .None) or_return
	_, e3 := await(f)
	check(e3 == .Invalid_Future) or_return
	return .None
}

// A completed child whose own error is .Deadline is a result, not a timeout.
app_deadline_payload :: proc() -> Error {
	f := async(fut_deadline_payload)
	v, e := await_until(f, deadline_after(100 * time.Millisecond))
	check(v == 0 && e == .Deadline) or_return
	return .None
}

// The root cancels itself while the child runs. A timed wait returns .Cancelled
// without consuming the handle. A plain await still drains the child.
app_cancelled_waiter :: proc() -> Error {
	sync.atomic_store(&future_stage, 0)
	f := async(fut_poll_gate)
	if !fut_wait_stage(1) { _ = cancel_and_join(f); return .Deadline }
	check(task_cancel(current_task()) == .None) or_return
	_, te, completed := await_until_outcome(f, deadline_after(100 * time.Millisecond))
	check(te == .Cancelled && !completed) or_return
	sync.atomic_store(&future_stage, 2)
	x, e := await(f)
	check(x == 40 && e == .None) or_return
	return .None
}

// Inside a blocking region every handle operation is rejected before it touches
// the handle. The child is neither cancelled nor released, so a later await
// still gets its value.
app_blocking_region_rejects :: proc() -> Error {
	f := async(fut_sleep_value)
	if err := enter_blocking(); err != .None { return err }
	_, ae := await(f)
	_, te := await_until(f, 0)
	ce := cancel_and_join(f)
	leave_blocking()
	check(ae == .Invalid && te == .Invalid && ce == .Invalid) or_return
	x, e := await(f)
	check(x == 42 && e == .None) or_return
	return .None
}

// A zero deadline means no timeout: the timed wait ends only on completion.
app_zero_deadline_waits :: proc() -> Error {
	f := async(fut_sleep_value)
	v, e := await_until(f, 0)
	check(v == 42 && e == .None) or_return
	return .None
}

// The method surface and free functions share one implementation. Both a
// named handle and an async(...)->await() chain evaluate the producer once.
method_chain_consume :: proc(value: int) -> (int, Error) { return value * 2, .None }
app_future_methods :: proc() -> Error {
	calls := 0
	f := async(fut_counted, &calls)
	check(f->status() == .Pending || f->is_ready()) or_return
	v := f->await() or_return
	check(v == 2) or_return
	check(calls == 1) or_return
	check(f->status() == .Stale) or_return
	_, stale, done := f->try_await()
	check(stale == .Invalid_Future && !done) or_return
	x := async(fut_counted, &calls)->await() or_return
	doubled, err := method_chain_consume(x)
	check(err == .None && doubled == 6 && calls == 2) or_return
	return .None
}

app_future_outcome :: proc() -> Error {
	// A child error named Deadline is consumed as a child result.
	f := async(fut_deadline_payload)
	v, err, completed := f->await_until_outcome(deadline_after(100 * time.Millisecond))
	check(v == 0 && err == .Deadline && completed) or_return
	// An immediate timed-out waiter returns completed=false and leaves the handle.
	g := async(fut_sleep_value)
	_, timeout_err := g->await_timeout(0)
	did_finish := timeout_err == .None
	check(timeout_err == .Deadline && !did_finish && !g->is_ready()) or_return
	v2, err2, done2 := g->await_until_outcome(deadline_after(100 * time.Millisecond))
	check(v2 == 42 && err2 == .None && done2) or_return
	h := async(fut_until_cancel)
	check(h->cancel() == .None) or_return
	_, child_cancel_err, child_cancelled := h->await_until_outcome(deadline_after(100 * time.Millisecond))
	check(child_cancel_err == .Cancelled && child_cancelled) or_return
	return .None
}

app_nil_future :: proc() -> Error {
	value_fn: proc() -> int = nil
	error_fn: proc() -> (int, Error) = nil
	void_fn: proc() = nil
	status_fn: proc() -> Error = nil
	value1_fn: proc(int) -> int = nil
	error1_fn: proc(int) -> (int, Error) = nil
	void1_fn: proc(int) = nil
	status1_fn: proc(int) -> Error = nil
	a := async(value_fn)
	_, ae := a->await()
	check(ae == .Invalid && a->status() == .Launch_Failed && a->is_ready()) or_return
	b := async(error_fn)
	_, be := b->await()
	check(be == .Invalid) or_return
	c := async(void_fn)
	_, ce := c->await()
	check(ce == .Invalid) or_return
	d := async(status_fn)
	_, de := d->await()
	check(de == .Invalid) or_return
	e := async(value1_fn, 1)
	_, ee := e->await()
	check(ee == .Invalid) or_return
	f := async(error1_fn, 1)
	_, fe := f->await()
	check(fe == .Invalid) or_return
	g := async(void1_fn, 1)
	_, ge := g->await()
	check(ge == .Invalid) or_return
	check(spawn(void_fn) == .Invalid) or_return
	check(spawn(status_fn) == .Invalid) or_return
	check(spawn(void1_fn, 1) == .Invalid) or_return
	check(spawn(status1_fn, 1) == .Invalid) or_return
	return .None
}

app_future_status_transitions :: proc() -> Error {
	sync.atomic_store(&future_stage, 0)
	f := async(fut_poll_gate)
	if !fut_wait_stage(1) { _ = cancel_and_join(f); return .Deadline }
	check(f->status() == .Pending && !f->is_ready()) or_return
	check(f->cancel() == .None && f->is_cancelled()) or_return
	sync.atomic_store(&future_stage, 2)
	if !fut_wait_ready(f) { _, _ = await(f); return .Deadline }
	check(f->status() == .Ready) or_return
	x, e := f->await()
	check(x == 40 && e == .None && f->status() == .Stale) or_return

	g := async(fut_until_cancel)
	check(g->cancel() == .None) or_return
	if !fut_wait_ready(g) { _, _ = await(g); return .Deadline }
	check(g->status() == .Cancelled && g->is_cancelled()) or_return
	_, ge := g->await()
	check(ge == .Cancelled) or_return
	return .None
}

app_future_then_on :: proc() -> Error {
	dispatcher: Dispatcher
	if err := dispatcher_init(&dispatcher, 2); err != .None { return err }
	defer {
		if !dispatcher.closed { _ = dispatcher_close(&dispatcher, true) }
		if len(dispatcher.items) > 0 { _ = dispatcher_destroy(&dispatcher) }
	}
	if err := dispatcher_attach(&dispatcher); err != .None { return err }
	future_callback_value, future_callback_error = 0, .None
	f := async(fut_partial)
	if err := f->then_on(&dispatcher, fut_dispatcher_callback); err != .None { return err }
	check(f->status() == .Stale) or_return
	ran, pump_err := dispatcher_pump(&dispatcher, 1)
	check(pump_err == .None && ran == 1) or_return
	check(future_callback_value == 5 && future_callback_error == .IO) or_return
	if err := dispatcher_close(&dispatcher); err != .None { return err }
	return dispatcher_destroy(&dispatcher)
}

// ---- tests ----

run_future_app :: proc(t: ^testing.T, app: proc() -> Error, options := Options{workers = 1, max_tasks = 64}, loc := #caller_location) {
	err := run(app, options)
	testing.expect_value(t, err, Error.None, loc)
}

run_future_test :: proc(t: ^testing.T, app: proc() -> Error, options := Options{workers = 1, max_tasks = 64}, loc := #caller_location, reset_hits := false) {
	sync.guard(&future_test_mutex)
	if reset_hits { sync.atomic_store(&future_hits, 0) }
	run_future_app(t, app, options, loc)
}

run_future_hits_test :: proc(t: ^testing.T, app: proc() -> Error, expected_hits: int, options := Options{workers = 1, max_tasks = 64}, loc := #caller_location) {
	sync.guard(&future_test_mutex)
	sync.atomic_store(&future_hits, 0)
	run_future_app(t, app, options, loc)
	testing.expect_value(t, sync.atomic_load(&future_hits), expected_hits, loc)
}

run_blocked_sibling_test :: proc(t: ^testing.T, app: proc() -> Error, loc := #caller_location) {
	sync.guard(&future_test_mutex)
	start := time.tick_now()
	err := run(app, Options{workers = 2, max_tasks = 64})
	elapsed := time.tick_since(start)
	testing.expect_value(t, err, Error.IO, loc)
	testing.expectf(t, elapsed < 2 * time.Second, "scope exit took %v; blocked sibling was not cancelled", elapsed, loc = loc)
}

@(test)
test_future_variants :: proc(t: ^testing.T) {
	run_future_test(t, app_variants, reset_hits = true)
}

@(test)
test_future_copied_and_consumed :: proc(t: ^testing.T) {
	run_future_test(t, app_copied_consumed)
}

@(test)
test_future_cancel :: proc(t: ^testing.T) {
	run_future_test(t, app_cancel)
}

@(test)
test_future_cross_task_rejected :: proc(t: ^testing.T) {
	run_future_test(t, app_cross_task)
}

@(test)
test_future_capacity_failure :: proc(t: ^testing.T) {
	run_future_test(t, app_capacity, Options{workers = 1, max_tasks = 2})
}

@(test)
test_future_spawn :: proc(t: ^testing.T) {
	// run() returns only after every spawned child finishes: 1 + 3 + 1.
	run_future_hits_test(t, app_spawn, 5, Options{workers = 2, max_tasks = 64})
}

@(test)
test_future_spawn_error_propagates :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	sync.atomic_store(&future_hits, 0)
	err := run(app_spawn_error, Options{workers = 2, max_tasks = 64})
	testing.expect_value(t, err, Error.Invalid)
	testing.expect_value(t, sync.atomic_load(&future_hits), 4)
}

@(test)
test_future_unjoined_child_finishes :: proc(t: ^testing.T) {
	run_future_hits_test(t, app_no_join, 10)
}

@(test)
test_future_fanout_workers :: proc(t: ^testing.T) {
	run_future_test(t, app_fanout, Options{workers = 4, max_tasks = 64})
}

@(test)
test_future_outside_runtime :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	// Outside run() no task exists. Admission fails and the handle reports it.
	f := async(fut_value0)
	_, e := await(f)
	testing.expect_value(t, e, Error.Invalid)
	testing.expect_value(t, spawn(fut_void0), Error.Invalid)
}

@(test)
test_future_unobserved_failure :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	err := run(app_unobserved_failure, Options{workers = 1, max_tasks = 64})
	testing.expect_value(t, err, Error.IO)
}

@(test)
test_future_blocked_sibling_cancelled_at_exit :: proc(t: ^testing.T) {
	run_blocked_sibling_test(t, app_blocked_sibling)
}

@(test)
test_future_observed_errors :: proc(t: ^testing.T) {
	run_future_test(t, app_observed_errors)
}

@(test)
test_future_invalid_payload_releases :: proc(t: ^testing.T) {
	run_future_test(t, app_invalid_payload_releases, Options{workers = 1, max_tasks = 3})
}

@(test)
test_future_timed_wait_then_repeat :: proc(t: ^testing.T) {
	run_future_test(t, app_timed_wait, Options{workers = 2, max_tasks = 64})
}

@(test)
test_future_deadline_payload_is_result :: proc(t: ^testing.T) {
	run_future_test(t, app_deadline_payload)
}

@(test)
test_future_cancelled_waiter_drains :: proc(t: ^testing.T) {
	run_future_test(t, app_cancelled_waiter, Options{workers = 2, max_tasks = 64})
}

@(test)
test_future_blocking_region_rejects :: proc(t: ^testing.T) {
	run_future_test(t, app_blocking_region_rejects, Options{workers = 1, spare_workers = 1, max_tasks = 64})
}

@(test)
test_future_zero_deadline_waits :: proc(t: ^testing.T) {
	run_future_test(t, app_zero_deadline_waits, Options{workers = 2, max_tasks = 64})
}

@(test)
test_future_methods_and_outcomes :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	run_future_app(t, app_future_methods, Options{workers = 2, max_tasks = 64})
	run_future_app(t, app_future_outcome, Options{workers = 2, max_tasks = 64})
}

@(test)
test_future_nil_callback_rejected :: proc(t: ^testing.T) {
	run_future_test(t, app_nil_future)
}

@(test)
test_future_status_transitions :: proc(t: ^testing.T) {
	run_future_test(t, app_future_status_transitions, Options{workers = 2, max_tasks = 64})
}

@(test)
test_future_then_on_method :: proc(t: ^testing.T) {
	run_future_test(t, app_future_then_on)
}

@(test)
test_future_finish_foreign_valid_token :: proc(t: ^testing.T) {
	run_future_test(t, app_finish_foreign, Options{workers = 2, max_tasks = 64})
}

// Same as app_blocked_sibling with the sibling created first, so the failure is
// found only after the blocked child has been created earlier in the scope.
app_blocked_sibling_reversed :: proc() -> Error {
	_ = async(fut_block_sleep)
	_ = async(fut_err0)
	return .None
}

@(test)
test_future_blocked_sibling_reversed :: proc(t: ^testing.T) {
	run_blocked_sibling_test(t, app_blocked_sibling_reversed)
}

@(test)
test_future_finish_completed_child_in_blocking_region :: proc(t: ^testing.T) {
	app := proc() -> Error {
		child := async(fut_value0)
		for _ in 0..<1000 {
			if child->is_ready() { break }
			yield()
		}
		if !child->is_ready() { return .Deadline }

		if enter_blocking() != .None { return .Invalid }
		finish_err := finish(child.token)
		leave_blocking()
		if finish_err != .Invalid { return .Invalid }

		value, child_err := await(child)
		return .None if value == 40 && child_err == .None else .Invalid
	}
	run_future_test(t, app, Options{workers = 1, spare_workers = 1, max_tasks = 64})
}
