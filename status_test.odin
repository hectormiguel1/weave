#+test
package weave

import "core:sync"
import "core:testing"
import "core:time"

@(test)
status_outside_runtime :: proc(t: ^testing.T) {
	st, err := runtime_status()
	testing.expect_value(t, err, Error.Invalid)
	testing.expect_value(t, st, Runtime_Status{})
}

status_done_value :: proc() -> int { return 7 }

status_recv_child :: proc(ch: ^Chan(int)) -> (int, Error) {
	return chan_recv(ch)
}

status_join_child :: proc(ch: ^Chan(int)) -> (int, Error) {
	inner := async(status_recv_child, ch)
	return await(inner)
}

status_invariants_ok :: proc(st: Runtime_Status) -> bool {
	if st.runtime == 0 || st.workers <= 0 || st.task_capacity <= 0 { return false }
	if st.tasks_in_use != st.active_tasks + st.runnable_tasks + st.held_tasks + st.waiting_tasks + st.completed_unconsumed {
		return false
	}
	if st.waiting_tasks != st.interruptible_waits + st.noninterruptible_waits { return false }
	if st.free_tasks != st.task_capacity - st.tasks_in_use { return false }
	if st.active_workers != st.workers - st.idle_workers { return false }
	if st.ring_supported != POOL_NATIVE_RING_SUPPORTED { return false }
	if st.iocp_supported != (ODIN_OS == .Windows) { return false }
	return true
}

@(test)
status_running_and_completed_vs_consumed :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		base, serr := runtime_status()
		if serr != .None { return fail("runtime_status baseline failed", serr, "status test") }
		if !status_invariants_ok(base) { return fail("baseline invariants failed", .Invalid, "status test") }
		if base.active_tasks < 1 || base.active_workers < 1 {
			return fail("expected running caller task and active worker", .Invalid, "status test")
		}
		if base.tasks_in_use != 1 || base.completed_unconsumed != 0 {
			return fail("unexpected baseline task counts", .Invalid, "status test")
		}
		if base.ring_requested || base.ring_active || base.ring_fallback != .None {
			return fail("default runtime should not request or activate ring", .Invalid, "status test")
		}

		f := async(status_done_value)
		deadline := deadline_after(100 * time.Millisecond)
		for !is_ready(f) {
			if deadline_expired(deadline) { _, _ = await(f); return .Deadline }
			yield()
		}

		retained, rerr := runtime_status()
		if rerr != .None { _, _ = await(f); return fail("runtime_status retained failed", rerr, "status test") }
		if !status_invariants_ok(retained) { _, _ = await(f); return fail("retained invariants failed", .Invalid, "status test") }
		if retained.completed_unconsumed != 1 || retained.tasks_in_use != 2 || retained.free_tasks != base.free_tasks - 1 {
			_, _ = await(f)
			return fail("retained completion not counted before await", .Invalid, "status test")
		}
		if retained.live_tasks != 1 {
			_, _ = await(f)
			return fail("completed unconsumed task must not count as live", .Invalid, "status test")
		}

		v, aerr := await(f)
		if aerr != .None || v != 7 { return fail("child await failed", aerr, "status test") }

		after, oerr := runtime_status()
		if oerr != .None { return fail("runtime_status after consume failed", oerr, "status test") }
		if !status_invariants_ok(after) { return fail("after invariants failed", .Invalid, "status test") }
		if after.completed_unconsumed != 0 || after.tasks_in_use != 1 || after.free_tasks != base.free_tasks {
			return fail("consumed task was not released from counts", .Invalid, "status test")
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
status_waiter_and_noninterruptible_wait :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		ch: Chan(int)
		defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }

		mid := async(status_join_child, &ch)
		saw_both := false
		for _ in 0..<5000 {
			st, serr := runtime_status()
			if serr != .None {
				_ = close_channel(&ch)
				_, _ = await(mid)
				return fail("runtime_status waiter failed", serr, "status test")
			}
			if !status_invariants_ok(st) {
				_ = close_channel(&ch)
				_, _ = await(mid)
				return fail("waiter invariants failed", .Invalid, "status test")
			}
			if st.interruptible_waits >= 1 && st.noninterruptible_waits >= 1 {
				saw_both = true
				break
			}
			if err := sleep(time.Millisecond); err != .None { break }
		}
		if !saw_both {
			_ = close_channel(&ch)
			_, _ = await(mid)
			return fail("did not observe both interruptible and noninterruptible waits", .Invalid, "status test")
		}

		if cerr := cancel(mid); cerr != .None {
			_ = close_channel(&ch)
			_, _ = await(mid)
			return fail("cancel failed", cerr, "status test")
		}
		cancelled, serr := runtime_status()
		if serr != .None {
			_ = close_channel(&ch)
			_, _ = await(mid)
			return fail("runtime_status after cancel failed", serr, "status test")
		}
		if cancelled.cancelled_tasks < 1 {
			_ = close_channel(&ch)
			_, _ = await(mid)
			return fail("expected cancelled_tasks >= 1 after cancel", .Invalid, "status test")
		}

		_ = close_channel(&ch)
		_, _ = await(mid)
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
status_ring_requested_vs_active :: proc(t: ^testing.T) {
	sync.guard(&run_lock)
	err := run(proc() -> Error {
		st, serr := runtime_status()
		if serr != .None { return fail("runtime_status ring failed", serr, "status test") }
		if !status_invariants_ok(st) { return fail("ring invariants failed", .Invalid, "status test") }
		if st.workers != 2 || st.task_capacity != 15 {
			return fail("unexpected worker or task capacity", .Invalid, "status test")
		}
		if !st.ring_requested {
			return fail("expected ring_requested == true", .Invalid, "status test")
		}
		when POOL_NATIVE_RING_SUPPORTED {
			if st.ring_max_outstanding != URING_MAX_OUTSTANDING {
				return fail("unexpected ring_max_outstanding on Linux", .Invalid, "status test")
			}
			valid := (st.ring_active && st.ring_fallback == .None) || (!st.ring_active && st.ring_fallback == .Unavailable)
			if !valid {
				return fail("inconsistent ring_active and ring_fallback on Linux", .Invalid, "status test")
			}
		} else {
			if st.ring_active || st.ring_fallback != .Unsupported_Platform || st.ring_max_outstanding != 0 {
				return fail("unexpected ring fallback state on non-Linux", .Invalid, "status test")
			}
		}
		return .None
	}, Options{workers = 2, max_tasks = 16, enable_uring = true})
	testing.expect_value(t, err, Error.None)
}
