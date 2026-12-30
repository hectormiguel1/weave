package consumer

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
consume_aligned :: proc() -> Aligned_Result { return {lanes = {1, 2, 3, 4, 5, 6, 7, 8}} }
consume_aligned_arg :: proc(v: u64) -> Aligned_Result {
	r: Aligned_Result
	r.lanes[0], r.lanes[7] = v, v + 7
	return r
}
consume_bytes :: proc() -> [32]u8 {
	r: [32]u8
	for &b in r { b = 0x5a }
	return r
}
consume_wait :: proc() -> (int, w.Error) {
	if err := w.sleep(30 * time.Millisecond); err != .None { return 0, err }
	return 42, .None
}

make_counted_future :: proc() -> w.Future(int) {
	sync.atomic_add(&receiver_calls, 1)
	return w.async(consume_value0)
}

run_consumer_app :: proc(t: ^testing.T, app: proc() -> w.Error, opts := w.Options{workers = 4, max_tasks = 2048}) {
	testing.expect_value(t, w.run(app, opts), w.Error.None)
}

@(test)
test_consumer_core_methods_and_outcomes :: proc(t: ^testing.T) {
	run_consumer_app(t, proc() -> w.Error {
		// Basic values and chained aligned result.
		v0 := w.async(consume_value0)->await() or_return
		v1 := w.async(consume_value1, 14)->await() or_return
		ch := w.async(consume_aligned_arg, u64(9))->await() or_return
		if v0 != 42 || v1 != 42 || ch.lanes[0] != 9 || ch.lanes[7] != 16 { return .Invalid }

		// Alias and stale state.
		f := w.async(consume_value0)
		alias := f
		if f->is_cancelled() { return .Invalid }
		for !f->is_ready() { w.yield() }
		av := f->await() or_return
		_, ae := alias->await()
		if av != 42 || alias->is_ready() || ae != .Invalid_Future ||
			alias->cancel() != .Invalid_Future || alias->cancel_and_join() != .Invalid_Future { return .Invalid }

		// try_await, await_until, await_until_outcome, and timeout leaving handle live.
		of := w.async(consume_value0)
		qv, qe, qd := of->try_await()
		if !qd { qv, qe, qd = of->await_until_outcome(w.deadline_after(2 * time.Second)) }
		if !qd || qe != .None || qv != 42 { return .Invalid }
		ff := w.async(proc() -> (int, w.Error) { return 17, .IO })
		fv, fe, fd := ff->try_await()
		if !fd { fv, fe, fd = ff->await_until_outcome(w.deadline_after(2 * time.Second)) }
		if !fd || fe != .IO || fv != 17 { return .Invalid }
		bv, be := w.async(consume_wait)->await_until(w.deadline_after(2 * time.Second))
		ov, oe, od := w.async(consume_wait)->await_until_outcome(w.deadline_after(2 * time.Second))
		if be != .None || bv != 42 || !od || oe != .None || ov != 42 { return .Invalid }
		slow := w.async(consume_wait)
		if _, te := slow->await_timeout(2 * time.Millisecond); te != .Deadline { return .Invalid }
		_ = w.async(consume_void)
		if (slow->await() or_return) != 42 { return .Invalid }

		// Cancel and aligned return.
		cf := w.async(proc() -> (int, w.Error) { for w.check_cancel() == .None { w.yield() }; return 9, .Cancelled })
		if cf->cancel() != .None || !cf->is_cancelled() { return .Invalid }
		_ = cf->cancel_and_join()
		large := w.async(consume_aligned)->await() or_return
		if large.lanes[0] != 1 || large.lanes[7] != 8 { return .Invalid }

		// Receiver evaluated once.
		before := sync.atomic_load(&receiver_calls)
		rv := make_counted_future()->await() or_return
		if rv != 42 || sync.atomic_load(&receiver_calls) - before != 1 { return .Invalid }

		// Many futures and distinct types.
		fs := make([dynamic]w.Future(int), 0, 1200)
		defer delete(fs)
		for i in 0..<1200 { append(&fs, w.async(consume_value1, i)) }
		for i in 0..<len(fs) {
			if (fs[i]->await() or_return) != i * 3 { return .Invalid }
		}
		text := w.async(proc() -> string { return "ready" })->await() or_return
		_ = w.async(consume_void)->await() or_return
		wide := w.async(consume_aligned)->await() or_return
		return .None if text == "ready" && wide.lanes[7] == 8 else .Invalid
	})
	run_consumer_app(t, proc() -> w.Error {
		f := w.async(consume_value0)
		v, e := f->await()
		_, oe, done := f->try_await()
		return .None if v == 0 && e == .Capacity && f->cancel() == .Capacity &&
			f->cancel_and_join() == .Capacity && oe == .Capacity && !done else .Invalid
	}, w.Options{workers = 1, max_tasks = 2})
}

@(test)
test_consumer_simultaneous_first_use :: proc(t: ^testing.T) {
	State :: struct { index: int, err: w.Error }
	states: [12]State
	threads: [12]^thread.Thread
	for i in 0..<len(states) {
		states[i].index = i
		threads[i] = thread.create_and_start_with_poly_data(&states[i], proc(s: ^State) {
			opts := w.Options{workers = 2, max_tasks = 64}
			switch s.index % 4 {
			case 0:
				s.err = w.run(proc() -> w.Error {
					return .None if (w.async(proc() -> u128 { return 0x123456789abcdef0 })->await() or_return) == 0x123456789abcdef0 else .Invalid
				}, opts)
			case 1:
				s.err = w.run(proc() -> w.Error {
					v := w.async(consume_bytes)->await() or_return
					return .None if v[31] == 0x5a else .Invalid
				}, opts)
			case 2:
				s.err = w.run(proc() -> w.Error { _ = w.async(consume_void)->await() or_return; return .None }, opts)
			case 3:
				s.err = w.run(proc() -> w.Error {
					return .None if (w.async(consume_aligned)->await() or_return).lanes[7] == 8 else .Invalid
				}, opts)
			}
		})
	}
	for th in threads { thread.join(th); thread.destroy(th) }
	for s in states { testing.expect_value(t, s.err, w.Error.None) }
}
