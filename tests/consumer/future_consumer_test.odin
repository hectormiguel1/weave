#+test
package consumer

// These are intentionally outside the weave package. The tests exercise only
// exported names through the real relative package import.
import w "../.."
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

Aligned_Result :: struct #align(64) { lanes: [8]u64 }

hits: i64
receiver_calls: i64

consume_value0 :: proc() -> int { return 42 }
consume_value1 :: proc(v: int) -> int { return v * 3 }
consume_void :: proc() { sync.atomic_add(&hits, 1) }
consume_fail :: proc() -> (int, w.Error) { return 17, .IO }
consume_wait :: proc() -> (int, w.Error) {
	if err := w.sleep(30 * time.Millisecond); err != .None { return 0, err }
	return 42, .None
}
consume_aligned :: proc() -> Aligned_Result {
	return Aligned_Result{lanes = {1, 2, 3, 4, 5, 6, 7, 8}}
}
consume_aligned_arg :: proc(v: u64) -> Aligned_Result {
	result := Aligned_Result{}
	result.lanes[0] = v
	result.lanes[7] = v + 7
	return result
}
consume_bytes :: proc() -> [32]u8 {
	result: [32]u8
	for i in 0..<len(result) { result[i] = 0x5a }
	return result
}
consume_cancel_loop :: proc() -> (int, w.Error) {
	for w.check_cancel() == .None { w.yield() }
	return 9, .Cancelled
}
make_counted_future :: proc() -> w.Future(int) {
	sync.atomic_add(&receiver_calls, 1)
	return w.async(consume_value0)
}

app_basic :: proc() -> w.Error {
	zero := w.async(consume_value0)
	arg := w.async(consume_value1, 14)
	zero_value := zero->await() or_return
	arg_value := arg->await() or_return
	if zero_value != 42 || arg_value != 42 { return .Invalid }
	chained := w.async(consume_aligned_arg, u64(9))->await() or_return
	if chained.lanes[0] != 9 || chained.lanes[7] != 16 { return .Invalid }
	return .None
}

app_alias_and_state :: proc() -> w.Error {
	f := w.async(consume_value0)
	alias := f
	if f->is_cancelled() { return .Invalid }
	for !f->is_ready() { w.yield() }
	value := f->await() or_return
	if value != 42 || alias->is_ready() { return .Invalid }
	_, err := alias->await()
	if err != .Invalid_Future { return .Invalid }
	if alias->cancel() != .Invalid_Future { return .Invalid }
	if alias->cancel_and_join() != .Invalid_Future { return .Invalid }
	return .None
}

app_outcomes :: proc() -> w.Error {
	f := w.async(consume_value0)
	quick_value, quick_err, quick_completed := f->try_await()
	if quick_completed {
		if quick_err != .None || quick_value != 42 { return .Invalid }
	} else {
		result_value, result_err, result_completed := f->await_until_outcome(w.deadline_after(2 * time.Second))
		if !result_completed || result_err != .None || result_value != 42 { return .Invalid }
	}

	fail := w.async(consume_fail)
	failed_value, failed_err, failed_completed := fail->try_await()
	if !failed_completed {
		failed_value, failed_err, failed_completed = fail->await_until_outcome(w.deadline_after(2 * time.Second))
	}
	if !failed_completed || failed_err != .IO || failed_value != 17 { return .Invalid }

	bounded := w.async(consume_wait)
	bounded_value, bounded_err := bounded->await_until(w.deadline_after(2 * time.Second))
	if bounded_err != .None || bounded_value != 42 { return .Invalid }
	outcome_future := w.async(consume_wait)
	outcome_value, outcome_err, outcome_completed := outcome_future->await_until_outcome(w.deadline_after(2 * time.Second))
	if !outcome_completed || outcome_err != .None || outcome_value != 42 { return .Invalid }

	// A timeout leaves a pending handle live for a later wait.
	slow := w.async(consume_wait)
	_, timed_err := slow->await_timeout(2 * time.Millisecond)
	if timed_err != .Deadline { return .Invalid }
	w.async(consume_void)
	value := slow->await() or_return
	if value != 42 { return .Invalid }
	return .None
}

app_cancel_and_alignment :: proc() -> w.Error {
	cancelled := w.async(consume_cancel_loop)
	if cancelled->cancel() != .None { return .Invalid }
	if !cancelled->is_cancelled() { return .Invalid }
	_ = cancelled->cancel_and_join()

	large := w.async(consume_aligned)
	value := large->await() or_return
	if value.lanes[0] != 1 || value.lanes[7] != 8 { return .Invalid }
	return .None
}

app_failed_handle :: proc() -> w.Error {
	f := w.async(consume_value0)
	value, err := f->await()
	if value != 0 || err != .Capacity { return .Invalid }
	if f->cancel() != .Capacity || f->cancel_and_join() != .Capacity { return .Invalid }
	_, outcome_err, completed := f->try_await()
	if outcome_err != .Capacity || completed { return .Invalid }
	return .None
}

app_receiver_once :: proc() -> w.Error {
	before := sync.atomic_load(&receiver_calls)
	value := make_counted_future()->await() or_return
	after := sync.atomic_load(&receiver_calls)
	if value != 42 || after - before != 1 { return .Invalid }
	return .None
}

app_many_futures :: proc() -> w.Error {
	fs := make([dynamic]w.Future(int), 0, 1300)
	for i in 0..<1200 {
		append(&fs, w.async(consume_value1, i))
	}
	for i in 0..<len(fs) {
		value := fs[i]->await() or_return
		if value != i * 3 { delete(fs); return .Invalid }
	}
	delete(fs)
	return .None
}

app_first_use_many_types :: proc() -> w.Error {
	// These result types instantiate the generic method table through the real
	// public constructor, including a zero-sized void result and an aligned one.
	text_future := w.async(proc() -> string { return "ready" })
	void_future := w.async(consume_void)
	wide_future := w.async(consume_aligned)
	text := text_future->await() or_return
	_ = void_future->await() or_return
	wide := wide_future->await() or_return
	if text != "ready" || wide.lanes[7] != 8 { return .Invalid }
	return .None
}

run_consumer_app :: proc(t: ^testing.T, app: proc() -> w.Error, opts := w.Options{workers = 4, max_tasks = 2048}) {
	err := w.run(app, opts)
	testing.expect_value(t, err, w.Error.None)
}

@(test)
test_consumer_basic :: proc(t: ^testing.T) { run_consumer_app(t, app_basic) }

@(test)
test_consumer_alias_and_state :: proc(t: ^testing.T) { run_consumer_app(t, app_alias_and_state) }

@(test)
test_consumer_outcomes :: proc(t: ^testing.T) { run_consumer_app(t, app_outcomes) }

@(test)
test_consumer_cancel_and_alignment :: proc(t: ^testing.T) { run_consumer_app(t, app_cancel_and_alignment) }

@(test)
test_consumer_failed_handle :: proc(t: ^testing.T) {
	run_consumer_app(t, app_failed_handle, w.Options{workers = 1, max_tasks = 2})
}

@(test)
test_consumer_receiver_evaluated_once :: proc(t: ^testing.T) { run_consumer_app(t, app_receiver_once) }

@(test)
test_consumer_many_futures :: proc(t: ^testing.T) { run_consumer_app(t, app_many_futures) }

@(test)
test_consumer_first_use_many_types :: proc(t: ^testing.T) { run_consumer_app(t, app_first_use_many_types) }

// Independent OS threads enter separate runtimes at once. Each uses a distinct
// generic result type on first call to expose racy method-table initialization.
Concurrent_First_Use :: struct { index: int, err: w.Error }

concurrent_first_use_thread :: proc(state: ^Concurrent_First_Use) {
	if state.index % 4 == 0 {
		state.err = w.run(proc() -> w.Error {
			f := w.async(proc() -> u128 { return 0x123456789abcdef0 })
			v := f->await() or_return
			if v != 0x123456789abcdef0 { return .Invalid }
			return .None
		}, w.Options{workers = 2, max_tasks = 64})
	} else if state.index % 4 == 1 {
		state.err = w.run(proc() -> w.Error {
			f := w.async(consume_bytes)
			v := f->await() or_return
			if v[31] != 0x5a { return .Invalid }
			return .None
		}, w.Options{workers = 2, max_tasks = 64})
	} else if state.index % 4 == 2 {
		state.err = w.run(proc() -> w.Error {
			f := w.async(consume_void)
			_ = f->await() or_return
			return .None
		}, w.Options{workers = 2, max_tasks = 64})
	} else {
		state.err = w.run(proc() -> w.Error {
			f := w.async(consume_aligned)
			v := f->await() or_return
			if v.lanes[7] != 8 { return .Invalid }
			return .None
		}, w.Options{workers = 2, max_tasks = 64})
	}
}

@(test)
test_consumer_simultaneous_first_use :: proc(t: ^testing.T) {
	states: [12]Concurrent_First_Use
	threads: [12]^thread.Thread
	for i in 0..<len(states) {
		states[i].index = i
		threads[i] = thread.create_and_start_with_poly_data(&states[i], concurrent_first_use_thread)
	}
	for th in threads { thread.join(th); thread.destroy(th) }
	for state in states { testing.expect_value(t, state.err, w.Error.None) }
}
