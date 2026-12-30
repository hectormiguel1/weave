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
dispatcher_test_noop :: proc(_: rawptr) {}

dispatcher_test_mutex: sync.Mutex
dispatcher_then_calls: int
dispatcher_then_value: int
dispatcher_then_err: Error
dispatcher_then_callback :: proc(value: int, err: Error) {
	dispatcher_then_calls += 1
	dispatcher_then_value = value
	dispatcher_then_err = err
}

Dispatcher_Count_Allocator :: struct { allocs, frees: int }
dispatcher_test_stats: Dispatcher_Count_Allocator

dispatcher_count_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, align: int, old: rawptr, old_sz: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	stats := (^Dispatcher_Count_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed: sync.atomic_add(&stats.allocs, 1)
	case .Free: sync.atomic_add(&stats.frees, 1)
	}
	base := runtime.heap_allocator()
	return base.procedure(base.data, mode, size, align, old, old_sz, loc)
}

dispatcher_init_counted :: proc(d: ^Dispatcher, capacity: int) -> Error {
	saved := context.allocator
	context.allocator = {procedure = dispatcher_count_alloc_proc, data = &dispatcher_test_stats}
	defer context.allocator = saved
	return dispatcher_init(d, capacity)
}

dispatcher_cleanup :: proc(d: ^Dispatcher) {
	_ = dispatcher_close(d, true)
	_ = dispatcher_destroy(d)
}

@(private = "file")
dispatcher_run_counted :: proc(t: ^testing.T, app: proc() -> Error, loc := #caller_location) {
	sync.guard(&dispatcher_test_mutex)
	dispatcher_then_calls, dispatcher_then_value, dispatcher_then_err = 0, 0, .None
	dispatcher_test_stats = {}
	testing.expect_value(t, run(app, Options{workers = 1, spare_workers = 1, max_tasks = 64}), Error.None, loc)
	testing.expect(t, dispatcher_test_stats.allocs > 0, loc = loc)
	testing.expect_value(t, dispatcher_test_stats.frees, dispatcher_test_stats.allocs, loc)
}

@(private = "file")
dispatcher_reserved_count :: proc(d: ^Dispatcher) -> int {
	dispatcher_lock(d)
	defer dispatcher_unlock(d)
	return d.reserved
}

@(private = "file")
dispatcher_is_closed :: proc(d: ^Dispatcher) -> bool {
	dispatcher_lock(d)
	defer dispatcher_unlock(d)
	return d.closed
}

@(private = "file")
Dispatcher_Gate :: struct { release: int }
@(private = "file")
Dispatcher_Reserve_Ctx :: struct { queue: ^Dispatcher, gate: ^Dispatcher_Gate, err: Error }
@(private = "file")
dispatcher_reserver :: proc(ctx: ^Dispatcher_Reserve_Ctx) {
	f := async(proc(gate: ^Dispatcher_Gate) -> (int, Error) {
		for sync.atomic_load(&gate.release) == 0 {
			if err := sleep(time.Millisecond); err != .None { return 0, err }
		}
		return 42, .None
	}, ctx.gate)
	ctx.err = then_on(f, ctx.queue, dispatcher_then_callback)
}

@(private = "file")
dispatcher_partial :: proc() -> (int, Error) { return 5, .IO }

@(test)
dispatcher_owner_saturation_wake_and_fairness :: proc(t: ^testing.T) {
	d: Dispatcher
	wakes := 0
	testing.expect_value(t, dispatcher_init(&d, 3, dispatcher_test_wake, &wakes), Error.None)
	testing.expect_value(t, dispatcher_attach(&d), Error.None)
	values: [dynamic]int
	defer delete(values)
	items := [3]Dispatcher_Test_Data{{&values, 1}, {&values, 2}, {&values, 3}}
	for &it in items { testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, &it), Error.None) }
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, &items[2]), Error.Capacity)
	testing.expect_value(t, wakes, 1)
	ran, perr := dispatcher_pump(&d, 2)
	testing.expect(t, perr == .None && ran == 2 && len(values) == 2 && values[0] == 1 && values[1] == 2)
	ran, perr = dispatcher_pump(&d, 2)
	testing.expect(t, perr == .None && ran == 1 && values[2] == 3)
	testing.expect_value(t, dispatcher_close(&d), Error.None)
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)
}

@(test)
dispatcher_wrong_thread_rejected_and_discard_cleanup :: proc(t: ^testing.T) {
	d: Dispatcher
	testing.expect_value(t, dispatcher_init(&d, 1), Error.None)
	testing.expect_value(t, dispatcher_attach(&d), Error.None)
	d.owner_thread += 1
	_, wrong_err := dispatcher_pump(&d, 1)
	testing.expect_value(t, wrong_err, Error.Invalid)
	d.owner_thread -= 1
	values: [dynamic]int
	item := Dispatcher_Test_Data{&values, 7}
	dispatcher_test_cleanup_count = 0
	testing.expect_value(t, dispatcher_post_owned(&d, dispatcher_test_call, &item, dispatcher_test_cleanup), Error.None)
	testing.expect_value(t, dispatcher_close(&d), Error.Busy)
	testing.expect_value(t, dispatcher_close(&d, true), Error.None)
	testing.expect_value(t, dispatcher_test_cleanup_count, 1)
	testing.expect_value(t, dispatcher_post(&d, dispatcher_test_call, &item), Error.Closed)
	ran, perr := dispatcher_pump(&d, 1)
	testing.expect(t, perr == .Closed && ran == 0 && len(values) == 0)
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)
}

@(test)
dispatcher_close_destroy_vs_active_reservation :: proc(t: ^testing.T) {
	dispatcher_run_counted(t, proc() -> Error {
		d: Dispatcher
		dispatcher_init_counted(&d, 2) or_return
		defer dispatcher_cleanup(&d)
		dispatcher_attach(&d) or_return

		gate: Dispatcher_Gate
		held := Dispatcher_Reserve_Ctx{queue = &d, gate = &gate}
		helper := async(dispatcher_reserver, &held)
		for dispatcher_reserved_count(&d) == 0 { sleep(time.Millisecond) or_return }
		check(dispatcher_close(&d, true) == .Busy && dispatcher_close(&d) == .Busy) or_return
		check(dispatcher_destroy(&d) == .Busy && dispatcher_reserved_count(&d) == 1 && !dispatcher_is_closed(&d)) or_return
		check(dispatcher_post(&d, dispatcher_test_noop, nil) == .None) or_return
		check(dispatcher_post(&d, dispatcher_test_noop, nil) == .Capacity) or_return

		sync.atomic_store(&gate.release, 1)
		_, herr := await(helper)
		check(herr == .None && held.err == .None) or_return
		ran, perr := dispatcher_pump(&d, 8)
		check(perr == .None && ran == 2 && dispatcher_then_calls == 1 &&
			dispatcher_then_value == 42 && dispatcher_then_err == .None) or_return

		// A queued completion discarded by close must not invoke its callback.
		released := Dispatcher_Gate{release = 1}
		second := Dispatcher_Reserve_Ctx{queue = &d, gate = &released}
		_, serr := await(async(dispatcher_reserver, &second))
		check(serr == .None && second.err == .None && dispatcher_close(&d) == .Busy) or_return
		check(dispatcher_close(&d, true) == .None && dispatcher_then_calls == 1) or_return
		return dispatcher_destroy(&d)
	})
}

@(test)
dispatcher_then_on_refusals_and_child_payloads :: proc(t: ^testing.T) {
	dispatcher_run_counted(t, proc() -> Error {
		d: Dispatcher
		dispatcher_init_counted(&d, 1) or_return
		defer dispatcher_cleanup(&d)
		dispatcher_attach(&d) or_return

		check(dispatcher_post(&d, dispatcher_test_noop, nil) == .None) or_return
		f := async(dispatcher_partial)
		check(then_on(f, &d, dispatcher_then_callback) == .Capacity) or_return
		ran, perr := dispatcher_pump(&d, 1)
		check(perr == .None && ran == 1 && then_on(f, &d, dispatcher_then_callback) == .None) or_return
		ran, perr = dispatcher_pump(&d, 1)
		check(perr == .None && ran == 1 && dispatcher_then_calls == 1 &&
			dispatcher_then_value == 5 && dispatcher_then_err == .IO) or_return

		c := async(proc() -> (int, Error) { for check_cancel() == .None { yield() }; return 1, .Cancelled })
		check(cancel(c) == .None && then_on(c, &d, dispatcher_then_callback) == .None) or_return
		ran, perr = dispatcher_pump(&d, 1)
		check(perr == .None && ran == 1 && dispatcher_then_err == .Cancelled) or_return

		b := async(dispatcher_partial)
		enter_blocking() or_return
		blocked_err := then_on(b, &d, dispatcher_then_callback)
		leave_blocking()
		bv, berr := await(b)
		check(blocked_err == .Invalid && bv == 5 && berr == .IO) or_return

		s := async(proc() -> int { return 42 })
		sv, serr := await(s)
		check(sv == 42 && serr == .None && then_on(s, &d, dispatcher_then_callback) == .Invalid_Future) or_return

		Foreign :: struct { queue: ^Dispatcher, f: Future(int), err: Error }
		x := async(dispatcher_partial)
		borrowed := Foreign{queue = &d, f = x}
		_, bherr := await(async(proc(ctx: ^Foreign) { ctx.err = then_on(ctx.f, ctx.queue, dispatcher_then_callback) }, &borrowed))
		xv, xerr := await(x)
		check(bherr == .None && borrowed.err == .Invalid_Future && xv == 5 && xerr == .IO) or_return

		ran, perr = dispatcher_pump(&d, 4)
		check(dispatcher_reserved_count(&d) == 0 && perr == .None && ran == 0) or_return
		check(dispatcher_close(&d) == .None) or_return
		return dispatcher_destroy(&d)
	})
}

@(test)
dispatcher_zero_nil_and_destroyed_contract :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	zero: Dispatcher
	_, zperr := dispatcher_pump(&zero, 1)
	testing.expect(t, dispatcher_init(nil, 1) == .Invalid && dispatcher_init(&zero, 0) == .Invalid)
	testing.expect(t, dispatcher_post(&zero, dispatcher_test_noop, nil) == .Invalid && dispatcher_post(nil, dispatcher_test_noop, nil) == .Invalid)
	testing.expect(t, dispatcher_post(&zero, nil, nil) == .Invalid && dispatcher_attach(&zero) == .Invalid)
	testing.expect(t, dispatcher_close(&zero) == .Invalid && dispatcher_close(nil) == .Invalid && dispatcher_destroy(&zero) == .Invalid)
	testing.expect_value(t, zperr, Error.Invalid)

	testing.expect(t, dispatcher_init(&zero, 2) == .None && dispatcher_init(&zero, 2) == .Busy)
	testing.expect(t, dispatcher_post(&zero, dispatcher_test_noop, nil) == .None && dispatcher_close(&zero) == .Busy)
	testing.expect(t, dispatcher_close(&zero, true) == .None && dispatcher_destroy(&zero) == .None)
	testing.expect(t, dispatcher_post(&zero, dispatcher_test_noop, nil) == .Closed && dispatcher_attach(&zero) == .Closed)
	testing.expect(t, dispatcher_close(&zero) == .Closed && dispatcher_destroy(&zero) == .Closed)
	testing.expect(t, dispatcher_init(&zero, 1) == .None && dispatcher_destroy(&zero) == .Busy)
	testing.expect(t, dispatcher_close(&zero) == .None && dispatcher_destroy(&zero) == .None)
}

@(private = "file")
dispatcher_reentry_target: ^Dispatcher
@(private = "file")
dispatcher_reentry_cleanups: int
@(private = "file")
dispatcher_reentry_results: [4]Error
@(private = "file")
dispatcher_reentry_wake_result: Error

@(test)
dispatcher_reservation_reentry_and_init_allocator :: proc(t: ^testing.T) {
	sync.guard(&dispatcher_test_mutex)
	d: Dispatcher
	testing.expect_value(t, dispatcher_init(&d, 1), Error.None)
	testing.expect(t, dispatcher_reserve(&d) == .None && dispatcher_post(&d, dispatcher_test_noop, nil) == .Capacity)
	testing.expect(t, dispatcher_close(&d, true) == .Busy && dispatcher_close(&d) == .Busy && dispatcher_destroy(&d) == .Busy)
	testing.expect(t, !dispatcher_is_closed(&d) && dispatcher_publish_reserved(&d, dispatcher_test_noop, nil, nil) == .None)
	testing.expect_value(t, dispatcher_publish_reserved(&d, dispatcher_test_noop, nil, nil), Error.Invalid)
	dispatcher_unreserve(&d)
	testing.expect(t, d.reserved == 0 && dispatcher_close(&d, true) == .None && dispatcher_destroy(&d) == .None)

	// Re-entry from discard cleanup is refused; cleanup runs once.
	testing.expect_value(t, dispatcher_init(&d, 2), Error.None)
	dispatcher_reentry_target = &d
	defer dispatcher_reentry_target = nil
	dispatcher_reentry_cleanups = 0
	dispatcher_reentry_results = {}
	testing.expect_value(t, dispatcher_post_owned(&d, dispatcher_test_noop, nil, proc(_: rawptr) {
		t := dispatcher_reentry_target
		dispatcher_reentry_results = {
			dispatcher_destroy(t), dispatcher_post(t, dispatcher_test_noop, nil),
			dispatcher_close(t, true), dispatcher_reserve(t),
		}
		dispatcher_reentry_cleanups += 1
	}), Error.None)
	testing.expect(t, dispatcher_close(&d, true) == .None && dispatcher_reentry_cleanups == 1)
	testing.expect_value(t, dispatcher_reentry_results, [4]Error{.Busy, .Closed, .Closed, .Closed})
	testing.expect_value(t, dispatcher_destroy(&d), Error.None)

	// Destroy during wake hook is refused.
	dispatcher_reentry_wake_result = .None
	testing.expect_value(t, dispatcher_init(&d, 2, proc(_: rawptr) {
		dispatcher_reentry_wake_result = dispatcher_destroy(dispatcher_reentry_target)
	}), Error.None)
	testing.expect(t, dispatcher_post(&d, dispatcher_test_noop, nil) == .None && dispatcher_reentry_wake_result == .Busy)
	testing.expect(t, dispatcher_close(&d, true) == .None && dispatcher_destroy(&d) == .None)

	// Storage and discards use the allocator captured at init.
	dispatcher_test_stats = {}
	dispatcher_reentry_cleanups = 0
	testing.expect_value(t, dispatcher_init_counted(&d, 2), Error.None)
	testing.expect_value(t, dispatcher_post_owned(&d, dispatcher_test_noop, nil, proc(_: rawptr) {
		dispatcher_reentry_cleanups += 1
	}), Error.None)
	testing.expect(t, dispatcher_close(&d, true) == .None && dispatcher_reentry_cleanups == 1 && dispatcher_destroy(&d) == .None)
	testing.expect(t, dispatcher_test_stats.allocs == 1 && dispatcher_test_stats.frees == 1)
}
