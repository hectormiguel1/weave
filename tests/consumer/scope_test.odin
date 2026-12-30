package consumer

import w "../.."
import "core:sync"
import "core:testing"
import "core:time"

scope_hits: i64
scope_invocations: i64
scope_invocation_test_mutex: sync.Mutex

scope_count_body :: proc() -> w.Error { sync.atomic_add(&scope_invocations, 1); return .None }
scope_count_error_value :: proc() -> w.Error { sync.atomic_add(&scope_invocations, 1); return .IO }
scope_child :: proc(value: int) -> w.Error { sync.atomic_add(&scope_hits, i64(value)); return .None }
scope_success :: proc() -> w.Error { _ = w.async(scope_child, 1); _ = w.async(scope_child, 1); return .None }
scope_typed :: proc(value: int) -> w.Error {
	if value != 23 { return .Invalid }
	_ = w.async(scope_child, 1)
	return .None
}
scope_error_value_io :: proc() -> w.Error { return .IO }
scope_failure :: proc(v: int) -> w.Error { return .IO if v == 1 else .Deadline if v == 2 else .None }
scope_count_typed_success :: proc(v: int) -> w.Error {
	if v != 7 { return .Invalid }
	sync.atomic_add(&scope_invocations, 1)
	return .None
}

@(test)
test_scope_public_consumer :: proc(t: ^testing.T) {
	err := w.run(proc() -> w.Error {
		sync.atomic_store(&scope_hits, 0)
		w.scope(scope_success) or_return
		w.scope(scope_success, .Fail_Fast) or_return
		w.scope(scope_success, {policy = .Wait_All, max_concurrency = 2}) or_return
		w.scope(scope_typed, 23) or_return
		w.scope(scope_typed, 23, .Supervisor) or_return
		w.scope(scope_typed, 23, {policy = .Wait_All}) or_return
		w.scope(proc() -> w.Error { return w.scope(scope_success, .Wait_All) }) or_return

		before := sync.atomic_load(&scope_hits)
		w.enter_blocking() or_return
		blocked_err := w.scope(scope_success)
		w.leave_blocking()
		if blocked_err != .Invalid || sync.atomic_load(&scope_hits) != before { return .Invalid }

		rep, rerr := w.scope_report(scope_typed, 23, {policy = .Wait_All})
		if rerr != .None || rep.submitted != 1 || rep.completed != 1 || rep.succeeded != 1 || rep.failed != 0 || rep.winner != -1 {
			return .Invalid
		}
		ar := w.async_scope(scope_success, .Wait_All)->await() or_return
		nr := w.async_scope(scope_typed, 23, {policy = .Wait_All})->await() or_return
		if ar.submitted != 2 || ar.completed != 2 || ar.succeeded != 2 || nr.submitted != 1 || nr.succeeded != 1 {
			return .Invalid
		}

		// Caller-owned error buffer intentionally shorter than failure count.
		err_buf := [1]w.Error{.None}
		er, ee := w.async_scope(proc() -> w.Error {
			_ = w.async(scope_failure, 1)
			_ = w.async(scope_failure, 2)
			_ = w.async(scope_failure, 3)
			return .None
		}, {policy = .Wait_All, errors = err_buf[:]})->await()
		if ee == .None || er.submitted != 3 || er.failed != 2 || er.errors_written != 1 || er.first_error != ee || err_buf[0] != .IO {
			return .Invalid
		}

		sr, se := w.scope_report(proc() -> w.Error {
			v, je := w.async(proc() -> w.Error { return .IO })->await()
			return .None if v == .IO && je == .None else .Invalid
		}, .Supervisor)
		return .None if se == .None && sr.failed == 1 else .Invalid
	}, w.Options{workers = 4, spare_workers = 1, max_tasks = 128})
	testing.expect_value(t, err, w.Error.None)
}

@(test)
test_scope_rejects_invalid_public_options :: proc(t: ^testing.T) {
	err := w.run(proc() -> w.Error {
		bad := []w.Scope_Options{
			{timeout = -1}, {max_concurrency = -1}, {policy = .Quorum, quorum = 0},
		}
		for opts in bad {
			if w.scope(scope_success, opts) != .Invalid { return .Invalid }
		}
		return .None if w.scope(nil) == .Invalid else .Invalid
	}, w.Options{workers = 2, max_tasks = 64})
	testing.expect_value(t, err, w.Error.None)
}

@(test)
test_scope_status_and_rejection_regressions :: proc(t: ^testing.T) {
	sync.guard(&scope_invocation_test_mutex)
	err := w.run(proc() -> w.Error {
		sync.atomic_store(&scope_invocations, 0)
		if _, e := w.scope_report(scope_count_body, .Wait_All); e != .None || sync.atomic_load(&scope_invocations) != 1 {
			return .Invalid
		}
		sync.atomic_store(&scope_invocations, 0)
		_ = w.async_scope(scope_count_body, .Wait_All)->await() or_return
		if sync.atomic_load(&scope_invocations) != 1 { return .Invalid }

		_ = w.async(scope_error_value_io)
		v, je := w.async(scope_error_value_io)->await()
		if v != .IO || je != .None { return .Invalid }

		gr, ge := w.scope_report(proc() -> w.Error {
			fs := [2]w.Future(w.Error){
				w.async(scope_error_value_io),
				w.async(proc() -> w.Error { return .Deadline }),
			}
			vals, errs: [2]w.Error
			w.await_all(fs[:], vals[:], errs[:]) or_return
			return .None if vals == [2]w.Error{.IO, .Deadline} && errs == [2]w.Error{.None, .None} else .Invalid
		}, .Supervisor)
		if ge != .None || gr.failed != 2 || gr.succeeded != 0 { return .Invalid }

		slot := [1]w.Error{.None}
		rr, re := w.scope_report(proc() -> w.Error {
			nil_fn: proc() -> w.Error
			_ = w.async(nil_fn)
			_ = w.async(proc() -> w.Error { return .None })
			_ = w.async(proc() -> w.Error { return .None })
			return .None
		}, {policy = .Wait_All, errors = slot[:]})
		if re != .Invalid || rr.rejected != 1 || rr.submitted != 2 || rr.errors_written != 1 || slot[0] != .Invalid {
			return .Invalid
		}
		fr, fe := w.scope_report(proc() -> w.Error {
			nil_fn: proc() -> w.Error
			_ = w.async(nil_fn)
			return .None
		}, .First_Complete)
		if fe != .Invalid || fr.rejected != 1 || fr.winner != 0 { return .Invalid }
		tr, te := w.scope_report(proc() -> w.Error { _ = w.sleep(time.Second); return .None }, {policy = .Supervisor, timeout = 10 * time.Millisecond})
		return .None if te == .Deadline && tr.first_error == .Deadline else .Invalid
	}, w.Options{workers = 1, max_tasks = 128})
	testing.expect_value(t, err, w.Error.None)
}

@(test)
test_async_scope_and_error_value_chains_launch_once :: proc(t: ^testing.T) {
	sync.guard(&scope_invocation_test_mutex)
	sync.atomic_store(&scope_invocations, 0)
	err := w.run(proc() -> w.Error {
		_, e1 := w.async_scope(scope_count_body, .Wait_All)->await()
		if e1 != .None { return e1 }
		_, e2 := w.async_scope(scope_count_typed_success, 7, {policy = .Wait_All})->await()
		if e2 != .None { return e2 }
		_, e3 := w.async_scope(scope_count_error_value, .Wait_All)->await()
		return .None if e3 == .IO else .Invalid
	}, w.Options{workers = 1, max_tasks = 3})
	testing.expect(t, err == .None && sync.atomic_load(&scope_invocations) == 3)

	sync.atomic_store(&scope_invocations, 0)
	err = w.run(proc() -> w.Error {
		_ = w.async(scope_count_error_value)
		v, je := w.async(scope_count_error_value)->await()
		return .None if v == .IO && je == .None else .Invalid
	}, w.Options{workers = 1, max_tasks = 64})
	testing.expect(t, err == .None && sync.atomic_load(&scope_invocations) == 2)
}
