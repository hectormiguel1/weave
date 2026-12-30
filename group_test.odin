package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
group_test_gate: int
@(private = "file")
group_value :: proc(v: int) -> int { return v }
@(private = "file")
group_partial :: proc(v: int) -> (int, Error) { return v, .IO }
@(private = "file")
group_gate_value :: proc(v: int) -> int {
	for sync.atomic_load(&group_test_gate) == 0 { yield() }
	return v
}
@(private = "file")
group_cancel_loop :: proc() -> (int, Error) {
	for check_cancel() == .None { yield() }
	return 0, .Cancelled
}

@(test)
test_group_cases :: proc(t: ^testing.T) {
	sync.guard(&future_test_mutex)
	Case :: struct { app: proc() -> Error, opts: Options }
	cases := []Case{
		// await_any and await_all consume only winners / leave other handles usable.
		{opts = {workers = 3, max_tasks = 64}, app = proc() -> Error {
			fs := [?]Future(int){async(group_value, 1), async(group_value, 2), async(group_partial, 3)}
			vals: [3]int
			errs: [3]Error
			await_all(fs[:], vals[:], errs[:]) or_return
			check(vals == [3]int{1, 2, 3} && errs[2] == .IO) or_return
			af := [?]Future(int){async(group_partial, 21), async(group_value, 22)}
			i, v, e := await_any(af[:])
			check(i >= 0 && i < 2 && ((i == 0 && v == 21 && e == .IO) || (i == 1 && v == 22 && e == .None))) or_return
			other := 1 - i
			ov, oe := await(af[other])
			return check(ov == 21 + other && (oe == .None || (other == 0 && oe == .IO)))
		}},
		// Empty and duplicate handles.
		{opts = {workers = 2, max_tasks = 32}, app = proc() -> Error {
			_, _, e1 := await_any(([]Future(int))(nil))
			check(e1 == .Invalid && await_all(([]Future(int))(nil), nil, nil) == .Invalid) or_return
			a := async(group_value, 7)
			_, _, e2 := await_any([]Future(int){a, a})
			check(e2 == .Invalid_Future) or_return
			_, e3 := await(a)
			return e3
		}},
		// Timeout leaves handles unconsumed for retry.
		{opts = {workers = 3, max_tasks = 32}, app = proc() -> Error {
			sync.atomic_store(&group_test_gate, 0)
			fs := [?]Future(int){async(group_gate_value, 11), async(group_gate_value, 12)}
			ti, _, te := await_any(fs[:], deadline_after(2 * time.Millisecond))
			check(ti == -1 && te == .Deadline) or_return
			sync.atomic_store(&group_test_gate, 1)
			i, v, e := await_any(fs[:])
			check(e == .None && i >= 0 && v == 11 + i) or_return
			ov, oe := await(fs[1 - i])
			check(oe == .None && ov == 11 + (1 - i)) or_return

			sync.atomic_store(&group_test_gate, 0)
			all := [?]Future(int){async(group_value, 31), async(group_gate_value, 32)}
			vals: [2]int
			errs: [2]Error
			check(await_all(all[:], vals[:], errs[:], deadline_after(2 * time.Millisecond)) == .Deadline) or_return
			sync.atomic_store(&group_test_gate, 1)
			await_all(all[:], vals[:], errs[:]) or_return
			return check(vals == [2]int{31, 32} && errs == [2]Error{.None, .None})
		}},
		// cancel_all and cancelling a parked group waiter.
		{opts = {workers = 2, max_tasks = 8}, app = proc() -> Error {
			fs := [?]Future(int){async(group_cancel_loop), async(group_cancel_loop)}
			cancel_all(fs[:]) or_return
			vals: [2]int
			errs: [2]Error
			await_all(fs[:], vals[:], errs[:]) or_return
			check(errs == [2]Error{.Cancelled, .Cancelled}) or_return

			sync.atomic_store(&group_test_gate, 0)
			waiter := async(proc() -> (int, Error) {
				fs := [?]Future(int){async(group_gate_value, 71), async(group_gate_value, 72)}
				i, v, e := await_any(fs[:])
				if e != .None { return 0, e }
				_, oe := await(fs[1 - i])
				return v, oe
			})
			defer sync.atomic_store(&group_test_gate, 1)
			dl := deadline_after(time.Second)
			parked := false
			for !parked {
				rt := tls_runtime
				if rt == nil { break }
				sync.lock(&rt.mutex)
				if task_valid_locked(rt, waiter.token) {
					rec := &rt.tasks[waiter.token.slot]
					parked = rec.state == .Parked && rec.wait_state == .Parked &&
						rec.wait_reason == .Join && rec.wait_interruptible && rec.wait_generation != 0
				}
				sync.unlock(&rt.mutex)
				if !parked {
					if deadline_now_ns() >= dl { break }
					yield()
				}
			}
			if !parked { sync.atomic_store(&group_test_gate, 1); _, _ = await(waiter); return .Deadline }
			if e := cancel(waiter); e != .None { sync.atomic_store(&group_test_gate, 1); _, _ = await(waiter); return e }
			sync.atomic_store(&group_test_gate, 1)
			_, we := await(waiter)
			return check(we == .Cancelled)
		}},
		// Admission failures under max_tasks=2.
		{opts = {workers = 2, max_tasks = 2}, app = proc() -> Error {
			failed := [?]Future(int){async(group_value, 1), async(group_value, 2)}
			i, _, e := await_any(failed[:])
			vals: [2]int
			errs: [2]Error
			await_all(failed[:], vals[:], errs[:]) or_return
			return check(i >= 0 && e == .Capacity && errs == [2]Error{.Capacity, .Capacity})
		}},
		// Registration race stress.
		{opts = {workers = 4, max_tasks = 64}, app = proc() -> Error {
			for n in 0..<200 {
				fs := [?]Future(int){async(group_value, n), async(group_value, n + 1)}
				i, v, e := await_any(fs[:])
				check(e == .None && (i == 0 || i == 1) && v == n + i) or_return
				ov, oe := await(fs[1 - i])
				check(oe == .None && ov == n + (1 - i)) or_return
			}
			return .None
		}},
		// Large batch and child .Deadline payload.
		{opts = {workers = 4, max_tasks = 2048}, app = proc() -> Error {
			fs := make([]Future(int), 1000)
			vals := make([]int, 1000)
			errs := make([]Error, 1000)
			defer { delete(fs); delete(vals); delete(errs) }
			for i in 0..<len(fs) { fs[i] = async(group_value, i) }
			await_all(fs, vals, errs) or_return
			for i in 0..<len(fs) { check(vals[i] == i && errs[i] == .None) or_return }
			child := [?]Future(int){async(proc() -> (int, Error) { return 42, .Deadline })}
			await_all(child[:], vals[:1], errs[:1]) or_return
			return check(vals[0] == 42 && errs[0] == .Deadline)
		}},
		// Bitmap boundary (4095/4096) and stale handles.
		{opts = {workers = 1, max_tasks = 4102}, app = proc() -> Error {
			fs := make([]Future(int), 4097)
			defer delete(fs)
			for &f, i in fs { f = ready_future(i) }
			for slot in 4095..=4096 {
				f := fs[slot - 2]
				check(f.token.slot == u32(slot)) or_return
				_, _, e := await_any([]Future(int){fs[0], f, f})
				check(e == .Invalid_Future) or_return
			}
			i, v, e := await_any(fs)
			_, _, stale := await_any([]Future(int){fs[1], fs[0]})
			check(i == 0 && e == .None && v == 0 && stale == .Invalid_Future) or_return
			for f, j in fs[1:] {
				val, ce := await(f)
				check(ce == .None && val == j + 1) or_return
			}
			return .None
		}},
		// Deadline at registration preserves ready winner.
		{opts = {workers = 1}, app = proc() -> Error {
			fs := []Future(int){async(group_value, 42)}
			ck := group_validate(fs) or_return
			check(ck.ready < 0) or_return
			for !is_ready(fs[0]) { yield() }
			set_deadline_ns(deadline_now_ns() - 1) or_return
			idx, stop := group_wait_next(fs, 0)
			set_deadline_ns(0) or_return
			val := await(fs[0]) or_return
			return check(stop == .Deadline && idx == -1 && val == 42)
		}},
	}
	for c in cases { run_future_app(t, c.app, c.opts) }
}
