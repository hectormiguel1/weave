#+test
package consumer

import w "../.."
import "core:sync"
import "core:testing"
import "core:time"

scope_hits: i64
scope_invocations: i64
scope_invocation_test_mutex: sync.Mutex

scope_count_body :: proc() -> w.Error {
	sync.atomic_add(&scope_invocations, 1)
	return .None
}

scope_count_failure :: proc() -> w.Error {
	sync.atomic_add(&scope_invocations, 1)
	return .IO
}

scope_count_typed_success :: proc(value: int) -> w.Error {
	if value != 7 { return .Invalid }
	sync.atomic_add(&scope_invocations, 1)
	return .None
}

scope_count_error_value :: proc() -> w.Error {
	sync.atomic_add(&scope_invocations, 1)
	return .IO
}

scope_child :: proc(value: int) -> w.Error {
	sync.atomic_add(&scope_hits, i64(value))
	return .None
}

scope_success :: proc() -> w.Error {
	_ = w.async(scope_child, 1)
	_ = w.async(scope_child, 1)
	return .None
}

scope_typed :: proc(value: int) -> w.Error {
	if value != 23 { return .Invalid }
	_ = w.async(scope_child, 1)
	return .None
}

scope_failure :: proc(value: int) -> w.Error {
	if value == 1 { return .IO }
	if value == 2 { return .Deadline }
	return .None
}

scope_error_body :: proc() -> w.Error {
	_ = w.async(scope_failure, 1)
	_ = w.async(scope_failure, 2)
	_ = w.async(scope_failure, 3)
	return .None
}

scope_supervisor_body :: proc() -> w.Error {
	f := w.async(proc() -> w.Error { return .IO })
	value, join_err := f->await()
	if value != .IO || join_err != .None { return .Invalid }
	return .None
}

scope_error_value_io :: proc() -> w.Error { return .IO }
scope_error_value_deadline :: proc() -> w.Error { return .Deadline }
scope_error_value_success :: proc() -> w.Error { return .None }

scope_group_status_body :: proc() -> w.Error {
	futures := [2]w.Future(w.Error){w.async(scope_error_value_io), w.async(scope_error_value_deadline)}
	values: [2]w.Error
	join_errors: [2]w.Error
	if err := w.await_all(futures[:], values[:], join_errors[:]); err != .None { return err }
	if values[0] != .IO || values[1] != .Deadline { return .Invalid }
	if join_errors[0] != .None || join_errors[1] != .None { return .Invalid }
	return .None
}

scope_nil_status_fn: proc() -> w.Error

scope_rejection_body :: proc() -> w.Error {
	bad := w.async(scope_nil_status_fn)
	_ = bad
	_ = w.async(scope_error_value_success)
	_ = w.async(scope_error_value_success)
	return .None
}

scope_rejection_first_complete_body :: proc() -> w.Error {
	bad := w.async(scope_nil_status_fn)
	_ = bad
	return .None
}

scope_timeout_body :: proc() -> w.Error {
	_ = w.sleep(time.Second)
	return .None
}

scope_nested :: proc() -> w.Error {
	if err := w.scope(scope_success, .Wait_All); err != .None { return err }
	return .None
}

scope_app :: proc() -> w.Error {
	sync.atomic_store(&scope_hits, 0)
	// Default, policy shorthand, and an untyped options literal are all public.
	if err := w.scope(scope_success); err != .None { return err }
	if err := w.scope(scope_success, .Fail_Fast); err != .None { return err }
	if err := w.scope(scope_success, {policy = .Wait_All, max_concurrency = 2}); err != .None { return err }
	if err := w.scope(scope_typed, 23); err != .None { return err }
	if err := w.scope(scope_typed, 23, .Supervisor); err != .None { return err }
	if err := w.scope(scope_typed, 23, {policy = .Wait_All}); err != .None { return err }
	if err := w.scope(scope_nested); err != .None { return err }
	before_blocking := sync.atomic_load(&scope_hits)
	if err := w.enter_blocking(); err != .None { return err }
	blocked_err := w.scope(scope_success)
	w.leave_blocking()
	if blocked_err != .Invalid || sync.atomic_load(&scope_hits) != before_blocking { return .Invalid }

	report, err := w.scope_report(scope_typed, 23, {policy = .Wait_All})
	if err != .None || report.submitted != 1 || report.completed != 1 || report.succeeded != 1 || report.failed != 0 || report.winner != -1 { return .Invalid }
	async_report := w.async_scope(scope_success, .Wait_All)->await() or_return
	if async_report.submitted != 2 || async_report.completed != 2 || async_report.succeeded != 2 { return .Invalid }
	named := w.async_scope(scope_typed, 23, {policy = .Wait_All})
	named_report := named->await() or_return
	if named_report.submitted != 1 || named_report.succeeded != 1 { return .Invalid }

	// Keep the caller-owned error buffer alive through completion. It is
	// intentionally shorter than the number of child failures.
	error_buffer := [1]w.Error{.None}
	error_handle := w.async_scope(scope_error_body, {policy = .Wait_All, errors = error_buffer[:]})
	error_report, errors_err := error_handle->await()
	if errors_err == .None || error_report.submitted != 3 || error_report.failed != 2 || error_report.errors_written != 1 || error_report.first_error != errors_err || error_buffer[0] != .IO { return .Invalid }

	supervisor_report, supervisor_err := w.scope_report(scope_supervisor_body, .Supervisor)
	if supervisor_err != .None || supervisor_report.failed != 1 { return .Invalid }
	return .None
}

@(test)
test_scope_public_consumer :: proc(t: ^testing.T) {
	err := w.run(scope_app, w.Options{workers = 4, spare_workers = 1, max_tasks = 128})
	testing.expect_value(t, err, w.Error.None)
}

scope_invalid_app :: proc() -> w.Error {
	if err := w.scope(scope_success, {timeout = -1}); err != .Invalid { return .Invalid }
	if err := w.scope(scope_success, {max_concurrency = -1}); err != .Invalid { return .Invalid }
	if err := w.scope(scope_success, {policy = .Quorum, quorum = 0}); err != .Invalid { return .Invalid }
	if err := w.scope(nil); err != .Invalid { return .Invalid }
	return .None
}

@(test)
test_scope_rejects_invalid_public_options :: proc(t: ^testing.T) {
	err := w.run(scope_invalid_app, w.Options{workers = 2, max_tasks = 64})
	testing.expect_value(t, err, w.Error.None)
}

scope_status_regressions_app :: proc() -> w.Error {
	sync.atomic_store(&scope_invocations, 0)
	_, count_err := w.scope_report(scope_count_body, .Wait_All)
	if count_err != .None || sync.atomic_load(&scope_invocations) != 1 { return .Invalid }
	sync.atomic_store(&scope_invocations, 0)
	_ = w.async_scope(scope_count_body, .Wait_All)->await() or_return
	if sync.atomic_load(&scope_invocations) != 1 { return .Invalid }

	// Error-returning async procedures keep .IO as the value outside a scope;
	// an unconsumed handle cannot turn the owning implicit scope into a failure.
	dropped := w.async(scope_error_value_io)
	_ = dropped
	value, join_err := w.async(scope_error_value_io)->await()
	if value != .IO || join_err != .None { return .Invalid }

	// Group collection inside an explicit scope preserves both status values.
	group_report, group_err := w.scope_report(scope_group_status_body, .Supervisor)
	if group_err != .None || group_report.failed != 2 || group_report.succeeded != 0 { return .Invalid }

	// A one-slot buffer records the rejected first launch at index zero; later
	// children still run under Wait_All and the remaining outcomes are truncated.
	error_slot := [1]w.Error{.None}
	rejected_report, rejected_err := w.scope_report(scope_rejection_body, {policy = .Wait_All, errors = error_slot[:]})
	if rejected_err != .Invalid || rejected_report.rejected != 1 || rejected_report.submitted != 2 || rejected_report.errors_written != 1 || error_slot[0] != .Invalid { return .Invalid }

	first_report, first_err := w.scope_report(scope_rejection_first_complete_body, .First_Complete)
	if first_err != .Invalid || first_report.rejected != 1 || first_report.winner != 0 { return .Invalid }

	timeout_report, timeout_err := w.scope_report(scope_timeout_body, {policy = .Supervisor, timeout = 10 * time.Millisecond})
	if timeout_err != .Deadline || timeout_report.first_error != .Deadline { return .Invalid }
	return .None
}

@(test)
test_scope_status_and_rejection_regressions :: proc(t: ^testing.T) {
	sync.lock(&scope_invocation_test_mutex)
	defer sync.unlock(&scope_invocation_test_mutex)
	err := w.run(scope_status_regressions_app, w.Options{workers = 1, max_tasks = 128})
	testing.expect_value(t, err, w.Error.None)
}

scope_failing_async_chain_app :: proc() -> w.Error {
	_, err := w.async_scope(scope_count_body, .Wait_All)->await()
	if err != .None { return err }
	_, err = w.async_scope(scope_count_typed_success, 7, {policy = .Wait_All})->await()
	if err != .None { return err }
	_, err = w.async_scope(scope_count_failure, .Wait_All)->await()
	if err != .IO { return .Invalid }
	return .None
}

@(test)
test_async_scope_error_chains_launch_once :: proc(t: ^testing.T) {
	sync.lock(&scope_invocation_test_mutex)
	defer sync.unlock(&scope_invocation_test_mutex)
	sync.atomic_store(&scope_invocations, 0)
	err := w.run(scope_failing_async_chain_app, w.Options{workers = 1, max_tasks = 3})
	count := sync.atomic_load(&scope_invocations)
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, count, i64(3))
}

scope_async_error_value_app :: proc() -> w.Error {
	dropped := w.async(scope_count_error_value)
	_ = dropped
	value, join_err := w.async(scope_count_error_value)->await()
	if value != .IO || join_err != .None { return .Invalid }
	return .None
}

@(test)
test_async_error_value_chains_launch_once :: proc(t: ^testing.T) {
	sync.lock(&scope_invocation_test_mutex)
	defer sync.unlock(&scope_invocation_test_mutex)
	sync.atomic_store(&scope_invocations, 0)
	err := w.run(scope_async_error_value_app, w.Options{workers = 1, max_tasks = 64})
	count := sync.atomic_load(&scope_invocations)
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, count, i64(2))
}
