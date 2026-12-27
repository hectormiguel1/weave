package weave

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:time"

Dispatcher_Test_Data :: struct { values: ^[dynamic]int, value: int }
dispatcher_test_cleanup_count: int
dispatcher_test_call :: proc(data: rawptr) {
	d := (^Dispatcher_Test_Data)(data)
	append(d.values, d.value)
}
dispatcher_test_wake :: proc(data: rawptr) { sync.atomic_add(cast(^int)data, 1) }
dispatcher_test_cleanup :: proc(data: rawptr) { _ = data; dispatcher_test_cleanup_count += 1 }

@(test)
dispatcher_owner_saturation_wake_and_fairness :: proc(t: ^testing.T) {
	d: Dispatcher
	wakes := 0
	testing.expect_value(t, dispatcher_init(&d, 3, dispatcher_test_wake, rawptr(&wakes)), .None)
	testing.expect_value(t, dispatcher_attach(&d), .None)
	values: [dynamic]int
	a := Dispatcher_Test_Data{&values, 1}
	b := Dispatcher_Test_Data{&values, 2}
	c := Dispatcher_Test_Data{&values, 3}
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, rawptr(&a)), .None)
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, rawptr(&b)), .None)
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, rawptr(&c)), .None)
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, rawptr(&c)), .Capacity)
	testing.expect_value(t, wakes, 1)
	ran, pump_err := dispatcher_pump(&d, 2)
	testing.expect_value(t, pump_err, .None)
	testing.expect_value(t, ran, 2)
	testing.expect_value(t, len(values), 2)
	testing.expect_value(t, values[0], 1)
	testing.expect_value(t, values[1], 2)
	ran, pump_err = dispatcher_pump(&d, 2)
	testing.expect_value(t, pump_err, .None)
	testing.expect_value(t, ran, 1)
	testing.expect_value(t, values[2], 3)
	testing.expect_value(t, dispatcher_close(&d), .None)
	testing.expect_value(t, dispatcher_destroy(&d), .None)
	delete(values)
}

@(test)
dispatcher_wrong_thread_rejected_and_discard_cleanup :: proc(t: ^testing.T) {
	d: Dispatcher
	testing.expect_value(t, dispatcher_init(&d, 1), .None)
	testing.expect_value(t, dispatcher_attach(&d), .None)
	d.owner_thread += 1
	_, wrong_thread_err := dispatcher_pump(&d, 1)
	testing.expect_value(t, wrong_thread_err, .Invalid)
	d.owner_thread -= 1
	values: [dynamic]int
	item := Dispatcher_Test_Data{&values, 7}
	dispatcher_test_cleanup_count = 0
	testing.expect_value(t, dispatcher_post_owned(&d, dispatcher_test_call, rawptr(&item), dispatcher_test_cleanup), .None)
	testing.expect_value(t, dispatcher_close(&d), .Busy)
	testing.expect_value(t, dispatcher_close(&d, true), .None)
	testing.expect_value(t, dispatcher_test_cleanup_count, 1)
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, rawptr(&item)), .Closed)
	ran, pump_err := dispatcher_pump(&d, 1)
	testing.expect_value(t, pump_err, .Closed)
	testing.expect_value(t, ran, 0)
	testing.expect_value(t, len(values), 0)
	testing.expect_value(t, dispatcher_destroy(&d), .None)
}

// ---- Contract tests added with the admission/close rework ----

// Serializes tests that share the globals below. Each body holds it for its run.
dispatcher_test_mutex: sync.Mutex

dispatcher_test_noop :: proc(data: rawptr) { _ = data }

dispatcher_then_calls: int
dispatcher_then_value: int
dispatcher_then_err: Error
dispatcher_then_callback :: proc(value: int, err: Error) {
	dispatcher_then_calls += 1
	dispatcher_then_value = value
	dispatcher_then_err = err
}

// Counts allocations and frees made through the dispatcher's allocator. It is
// thread-safe, so it stays valid while child tasks and discards run.
Dispatcher_Count_Allocator :: struct { allocs, frees: int }
dispatcher_test_stats: Dispatcher_Count_Allocator

dispatcher_count_alloc_proc :: proc(allocator_data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	stats := (^Dispatcher_Count_Allocator)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed: sync.atomic_add(&stats.allocs, 1)
	case .Free: sync.atomic_add(&stats.frees, 1)
	}
	base := runtime.heap_allocator()
	return base.procedure(base.data, mode, size, alignment, old_memory, old_size, loc)
}

// Sets the counting allocator only while dispatcher_init runs, so no other
// allocation in the caller is counted.
dispatcher_init_counted :: proc(d: ^Dispatcher, capacity: int) -> Error {
	saved := context.allocator
	context.allocator = runtime.Allocator{procedure = dispatcher_count_alloc_proc, data = rawptr(&dispatcher_test_stats)}
	defer { context.allocator = saved }
	return dispatcher_init(d, capacity)
}

// Records the first failing check in an app, reported by dispatcher_run.
dispatcher_fail_loc: runtime.Source_Code_Location
dispatcher_check :: proc(cond: bool, loc := #caller_location) -> Error {
	if cond { return .None }
	dispatcher_fail_loc = loc
	return .Invalid
}

dispatcher_run :: proc(t: ^testing.T, app: proc() -> Error, loc := #caller_location) {
	dispatcher_fail_loc = {}
	err := run(app, Options{workers = 1, spare_workers = 1, max_tasks = 64})
	testing.expect_value(t, err, Error.None, loc)
	if err != .None {
		testing.expectf(t, false, "failed at %v", dispatcher_fail_loc, loc = loc)
	}
}

dispatcher_cleanup :: proc(d: ^Dispatcher) {
	_ = dispatcher_close(d, true)
	_ = dispatcher_destroy(d)
}

dispatcher_reserved_count :: proc(d: ^Dispatcher) -> int {
	dispatcher_lock(d); defer dispatcher_unlock(d)
	return d.reserved
}

dispatcher_is_closed :: proc(d: ^Dispatcher) -> bool {
	dispatcher_lock(d); defer dispatcher_unlock(d)
	return d.closed
}

// Child that holds its then_on reservation open until the gate is released.
Dispatcher_Gate :: struct { release: int }
dispatcher_gate_child :: proc(gate: ^Dispatcher_Gate) -> (int, Error) {
	for sync.atomic_load(&gate.release) == 0 {
		if err := sleep(time.Millisecond); err != .None { return 0, err }
	}
	return 42, .None
}

// Launches the gated child and admits it with then_on from the same task.
Dispatcher_Reserve_Ctx :: struct { queue: ^Dispatcher, gate: ^Dispatcher_Gate, err: Error }
dispatcher_reserver :: proc(ctx: ^Dispatcher_Reserve_Ctx) {
	f := async(dispatcher_gate_child, ctx.gate)
	ctx.err = then_on(f, ctx.queue, dispatcher_then_callback)
}

dispatcher_partial :: proc() -> (int, Error) { return 5, .IO }
dispatcher_value0 :: proc() -> int { return 42 }
dispatcher_until_cancel :: proc() -> (int, Error) {
	for check_cancel() == .None { yield() }
	return 1, .Cancelled
}

// Future launched by the test app, but admitted from a different task.
Dispatcher_Foreign_Ctx :: struct { queue: ^Dispatcher, f: Future(int), err: Error }
dispatcher_foreign_then_on :: proc(ctx: ^Dispatcher_Foreign_Ctx) {
	ctx.err = then_on(ctx.f, ctx.queue, dispatcher_then_callback)
}

// Close and destroy refuse while a reservation is held, and a closed-then-
// discarded completion frees its storage without running its callback.
app_dispatcher_close_vs_reservation :: proc() -> Error {
	d: Dispatcher
	if err := dispatcher_init_counted(&d, 2); err != .None { return err }
	defer dispatcher_cleanup(&d)
	if err := dispatcher_attach(&d); err != .None { return err }

	gate: Dispatcher_Gate
	held := Dispatcher_Reserve_Ctx{queue = &d, gate = &gate}
	helper := async(dispatcher_reserver, &held)
	for dispatcher_reserved_count(&d) == 0 {
		if err := sleep(time.Millisecond); err != .None { return err }
	}

	dispatcher_check(dispatcher_close(&d, true) == .Busy) or_return
	dispatcher_check(dispatcher_close(&d) == .Busy) or_return
	dispatcher_check(dispatcher_destroy(&d) == .Busy) or_return
	dispatcher_check(dispatcher_reserved_count(&d) == 1 && !dispatcher_is_closed(&d)) or_return
	// The held slot counts toward capacity while the admission is in flight.
	dispatcher_check(dispatcher_post(&d, dispatcher_test_noop, nil) == .None) or_return
	dispatcher_check(dispatcher_post(&d, dispatcher_test_noop, nil) == .Capacity) or_return

	sync.atomic_store(&gate.release, 1)
	_, helper_err := await(helper)
	dispatcher_check(helper_err == .None && held.err == .None) or_return
	ran, pump_err := dispatcher_pump(&d, 8)
	dispatcher_check(pump_err == .None && ran == 2) or_return
	dispatcher_check(dispatcher_then_calls == 1 && dispatcher_then_value == 42 && dispatcher_then_err == .None) or_return

	// A second completion is queued, then discarded by close. Its callback must not run.
	released := Dispatcher_Gate{release = 1}
	second := Dispatcher_Reserve_Ctx{queue = &d, gate = &released}
	second_helper := async(dispatcher_reserver, &second)
	_, second_err := await(second_helper)
	dispatcher_check(second_err == .None && second.err == .None) or_return
	dispatcher_check(dispatcher_close(&d) == .Busy) or_return
	dispatcher_check(dispatcher_close(&d, true) == .None) or_return
	dispatcher_check(dispatcher_then_calls == 1) or_return
	dispatcher_check(dispatcher_destroy(&d) == .None) or_return
	return .None
}

// A full queue refuses then_on before it consumes the future, so a retry with the
// same future succeeds. Also covers child error payloads, cancel, blocking-region
// refusal, stale handles and handles admitted by a different task.
app_dispatcher_then_on_refusals :: proc() -> Error {
	d: Dispatcher
	if err := dispatcher_init_counted(&d, 1); err != .None { return err }
	defer dispatcher_cleanup(&d)
	if err := dispatcher_attach(&d); err != .None { return err }

	dispatcher_check(dispatcher_post(&d, dispatcher_test_noop, nil) == .None) or_return
	f := async(dispatcher_partial)
	dispatcher_check(then_on(f, &d, dispatcher_then_callback) == .Capacity) or_return
	ran, pump_err := dispatcher_pump(&d, 1)
	dispatcher_check(pump_err == .None && ran == 1) or_return
	dispatcher_check(then_on(f, &d, dispatcher_then_callback) == .None) or_return
	ran, pump_err = dispatcher_pump(&d, 1)
	dispatcher_check(pump_err == .None && ran == 1) or_return
	dispatcher_check(dispatcher_then_calls == 1 && dispatcher_then_value == 5 && dispatcher_then_err == .IO) or_return

	c := async(dispatcher_until_cancel)
	dispatcher_check(cancel(c) == .None) or_return
	dispatcher_check(then_on(c, &d, dispatcher_then_callback) == .None) or_return
	ran, pump_err = dispatcher_pump(&d, 1)
	dispatcher_check(pump_err == .None && ran == 1 && dispatcher_then_err == .Cancelled) or_return

	b := async(dispatcher_partial)
	dispatcher_check(enter_blocking() == .None) or_return
	blocked_err := then_on(b, &d, dispatcher_then_callback)
	leave_blocking()
	dispatcher_check(blocked_err == .Invalid) or_return
	blocked_value, blocked_result := await(b)
	dispatcher_check(blocked_value == 5 && blocked_result == .IO) or_return

	s := async(dispatcher_value0)
	stale_value, stale_err := await(s)
	dispatcher_check(stale_value == 42 && stale_err == .None) or_return
	dispatcher_check(then_on(s, &d, dispatcher_then_callback) == .Invalid_Future) or_return

	x := async(dispatcher_partial)
	borrowed := Dispatcher_Foreign_Ctx{queue = &d, f = x}
	borrow_helper := async(dispatcher_foreign_then_on, &borrowed)
	_, borrow_helper_err := await(borrow_helper)
	dispatcher_check(borrow_helper_err == .None && borrowed.err == .Invalid_Future) or_return
	x_value, x_err := await(x)
	dispatcher_check(x_value == 5 && x_err == .IO) or_return

	// Every refusal above left the queue untouched.
	dispatcher_check(dispatcher_reserved_count(&d) == 0) or_return
	ran, pump_err = dispatcher_pump(&d, 4)
	dispatcher_check(pump_err == .None && ran == 0) or_return
	dispatcher_check(dispatcher_close(&d) == .None) or_return
	dispatcher_check(dispatcher_destroy(&d) == .None) or_return
	return .None
}

@(test)
dispatcher_close_destroy_vs_active_reservation :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_then_calls, dispatcher_then_value, dispatcher_then_err = 0, 0, .None
	dispatcher_test_stats = {}
	dispatcher_run(t, app_dispatcher_close_vs_reservation)
	testing.expect(t, dispatcher_test_stats.allocs > 0)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs)
}

@(test)
dispatcher_then_on_refusals_and_child_payloads :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_then_calls, dispatcher_then_value, dispatcher_then_err = 0, 0, .None
	dispatcher_test_stats = {}
	dispatcher_run(t, app_dispatcher_then_on_refusals)
	testing.expect(t, dispatcher_test_stats.allocs > 0)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs)
}

@(test)
dispatcher_zero_nil_and_destroyed_contract :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	zero: Dispatcher
	testing.expect_value(t, dispatcher_init(nil, 1), Error.Invalid)
	testing.expect_value(t, dispatcher_init(&zero, 0), Error.Invalid)
	testing.expect_value(t, dispatcher_post(&zero, dispatcher_test_noop, nil), Error.Invalid)
	testing.expect_value(t, dispatcher_post(nil, dispatcher_test_noop, nil), Error.Invalid)
	testing.expect_value(t, dispatcher_post(&zero, nil, nil), Error.Invalid)
	testing.expect_value(t, dispatcher_attach(&zero), Error.Invalid)
	testing.expect_value(t, dispatcher_close(&zero), Error.Invalid)
	testing.expect_value(t, dispatcher_close(nil), Error.Invalid)
	testing.expect_value(t, dispatcher_destroy(&zero), Error.Invalid)
	_, zero_pump_err := dispatcher_pump(&zero, 1)
	testing.expect_value(t, zero_pump_err, Error.Invalid)

	testing.expect_value(t, dispatcher_init(&zero, 2), Error.None)
	testing.expect_value(t, dispatcher_init(&zero, 2), Error.Busy)
	testing.expect_value(t, dispatcher_post(&zero, dispatcher_test_noop, nil), Error.None)
	testing.expect_value(t, dispatcher_close(&zero), Error.Busy)
	testing.expect_value(t, dispatcher_close(&zero, true), Error.None)
	testing.expect_value(t, dispatcher_destroy(&zero), Error.None)

	// Destroyed storage reads as closed, not invalid.
	testing.expect_value(t, dispatcher_post(&zero, dispatcher_test_noop, nil), Error.Closed)
	testing.expect_value(t, dispatcher_attach(&zero), Error.Closed)
	testing.expect_value(t, dispatcher_close(&zero), Error.Closed)
	testing.expect_value(t, dispatcher_destroy(&zero), Error.Closed)

	testing.expect_value(t, dispatcher_init(&zero, 1), Error.None)
	testing.expect_value(t, dispatcher_destroy(&zero), Error.Busy) // open, not closed
	testing.expect_value(t, dispatcher_close(&zero), Error.None)
	testing.expect_value(t, dispatcher_destroy(&zero), Error.None)
}

@(test)
dispatcher_reservation_blocks_close_and_publishes_once :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	d: Dispatcher
	testing.expect_value(t, dispatcher_init(&d, 1), Error.None)
	testing.expect_value(t, dispatcher_reserve(&d), Error.None)
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_noop, nil), Error.Capacity)
	testing.expect_value(t, dispatcher_close(&d, true), Error.Busy)
	testing.expect_value(t, dispatcher_close(&d), Error.Busy)
	testing.expect_value(t, dispatcher_destroy(&d), Error.Busy)
	testing.expect_value(t, dispatcher_is_closed(&d), false)
	testing.expect_value(t, dispatcher_publish_reserved(&d, dispatcher_test_noop, nil, nil), Error.None)
	// The reservation is consumed exactly once: a second publish or unreserve must not touch it.
	testing.expect_value(t, dispatcher_publish_reserved(&d, dispatcher_test_noop, nil, nil), Error.Invalid)
	dispatcher_unreserve(&d)
	testing.expect_value(t, d.reserved, 0)
	testing.expect_value(t, dispatcher_close(&d, true), Error.None)
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)
}

// Discards must not invoke the discarded item's cleanup a second time, and
// destroy and post from inside that cleanup are refused.
dispatcher_reentry_target: ^Dispatcher
dispatcher_reentry_cleanups: int
dispatcher_reentry_results: [4]Error
dispatcher_reentry_cleanup :: proc(data: rawptr) {
	_ = data
	d := dispatcher_reentry_target
	dispatcher_reentry_results[0] = dispatcher_destroy(d)
	dispatcher_reentry_results[1] = dispatcher_post(d, dispatcher_test_noop, nil)
	dispatcher_reentry_results[2] = dispatcher_close(d, true)
	dispatcher_reentry_results[3] = dispatcher_reserve(d)
	dispatcher_reentry_cleanups += 1
}

@(test)
dispatcher_discard_cleanup_reentry_is_refused :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	d: Dispatcher
	testing.expect_value(t, dispatcher_init(&d, 2), Error.None)
	dispatcher_reentry_target = &d
	defer dispatcher_reentry_target = nil
	dispatcher_reentry_cleanups = 0
	dispatcher_reentry_results = {}
	testing.expect_value(t, dispatcher_post_owned(&d, dispatcher_test_noop, nil, dispatcher_reentry_cleanup), Error.None)
	testing.expect_value(t, dispatcher_close(&d, true), Error.None)
	testing.expect_value(t, dispatcher_reentry_cleanups, 1)
	testing.expect_value(t, dispatcher_reentry_results[0], Error.Busy)
	testing.expect_value(t, dispatcher_reentry_results[1], Error.Closed)
	testing.expect_value(t, dispatcher_reentry_results[2], Error.Closed)
	testing.expect_value(t, dispatcher_reentry_results[3], Error.Closed)
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)
}

// A wake hook runs outside the lock and can run while a producer is still inside
// post. Destroy must refuse while that hook is in flight.
dispatcher_reentry_wake_result: Error
dispatcher_reentry_wake :: proc(data: rawptr) {
	_ = data
	dispatcher_reentry_wake_result = dispatcher_destroy(dispatcher_reentry_target)
}

@(test)
dispatcher_wake_hook_destroy_is_refused :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	d: Dispatcher
	testing.expect_value(t, dispatcher_init(&d, 2, dispatcher_reentry_wake), Error.None)
	dispatcher_reentry_target = &d
	defer dispatcher_reentry_target = nil
	dispatcher_reentry_wake_result = .None
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_noop, nil), Error.None)
	testing.expect_value(t, dispatcher_reentry_wake_result, Error.Busy)
	testing.expect_value(t, dispatcher_close(&d, true), Error.None)
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)
}

// Storage and discards use the allocator captured at init, so a discard and the
// destroy that follows leave allocations and frees balanced.
@(test)
dispatcher_storage_uses_init_allocator_and_discards_release :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_test_stats = {}
	dispatcher_reentry_cleanups = 0
	d: Dispatcher
	testing.expect_value(t, dispatcher_init_counted(&d, 2), Error.None)
	testing.expect_value(t, dispatcher_post_owned(&d, dispatcher_test_noop, nil, dispatcher_reentry_count_cleanup), Error.None)
	testing.expect_value(t, dispatcher_close(&d, true), Error.None)
	testing.expect_value(t, dispatcher_reentry_cleanups, 1)
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)
	testing.expect_value(t, dispatcher_test_stats.allocs, 1)
	testing.expect_value(t, dispatcher_test_stats.frees, 1)
}

dispatcher_reentry_count_cleanup :: proc(data: rawptr) { _ = data; dispatcher_reentry_cleanups += 1 }
