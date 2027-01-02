#+test
package weave

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ---- true internal stalls: detection must wake the waits with .Deadlock ----

diagnostics_stall_root :: proc() -> Error {
	ch: Chan(int)
	defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }
	_, err := chan_recv(&ch)
	return err
}

@(test)
diagnostics_stall_root_receive :: proc(t: ^testing.T) {
	err := run(diagnostics_stall_root, Options{workers = 2, detect_deadlock = true})
	testing.expect_value(t, err, Error.Deadlock)
}

diagnostics_stall_child :: proc(ch: ^Chan(int)) -> (int, Error) {
	return chan_recv(ch)
}

// The child waits on a channel that nobody sends to. The root waits noninterruptibly
// in await. Detection wakes only the child, and its .Deadlock reaches the root.
diagnostics_stall_join_root :: proc() -> Error {
	ch: Chan(int)
	defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }
	f := async(diagnostics_stall_child, &ch)
	_, err := await(f)
	if err != .Deadlock { return .Invalid }
	return .Deadlock
}

@(test)
diagnostics_stall_joined_child :: proc(t: ^testing.T) {
	err := run(diagnostics_stall_join_root, Options{workers = 2, detect_deadlock = true})
	testing.expect_value(t, err, Error.Deadlock)
}

diagnostics_stall_select_root :: proc() -> Error {
	a, b: Chan(int)
	defer {
		_ = close_channel(&a); _ = chan_destroy(&a)
		_ = close_channel(&b); _ = chan_destroy(&b)
	}
	cases := [2]Select_Case(int){{chan = &a, op = .Recv}, {chan = &b, op = .Recv}}
	_, _, err := chan_select(cases[:])
	return err
}

@(test)
diagnostics_stall_select :: proc(t: ^testing.T) {
	err := run(diagnostics_stall_select_root, Options{workers = 2, detect_deadlock = true})
	testing.expect_value(t, err, Error.Deadlock)
}

// ---- negatives: work outside the channel graph must suppress detection ----

diagnostics_timer_sender :: proc(ch: ^Chan(int)) -> (int, Error) {
	if err := sleep(30 * time.Millisecond); err != .None { return 0, err }
	return 0, chan_send(ch, 7)
}

// The root waits on a channel. The sender sleeps first, and that timer must keep the
// root from being reported as stalled.
diagnostics_timer_root :: proc() -> Error {
	ch: Chan(int)
	defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }
	f := async(diagnostics_timer_sender, &ch)
	v, err := chan_recv(&ch)
	_, serr := await(f)
	if err != .None { return err }
	if serr != .None { return serr }
	if v != 7 { return .Invalid }
	return .None
}

@(test)
diagnostics_no_false_positive_timer :: proc(t: ^testing.T) {
	err := run(diagnostics_timer_root, Options{workers = 2, detect_deadlock = true})
	testing.expect_value(t, err, Error.None)
}

diagnostics_pool_slow :: proc(v: int) -> int {
	time.sleep(30 * time.Millisecond)
	return v + 1
}

diagnostics_pool_sender :: proc(ch: ^Chan(int)) -> (int, Error) {
	v, err := blocking(diagnostics_pool_slow, 4)
	if err != .None { return 0, err }
	return 0, chan_send(ch, v)
}

// The root waits on a channel while a pool job runs outside the scheduler. The job
// is the only producer, so the stall check must not fire during the job.
diagnostics_pool_root :: proc() -> Error {
	ch: Chan(int)
	defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }
	f := async(diagnostics_pool_sender, &ch)
	v, err := chan_recv(&ch)
	_, serr := await(f)
	if err != .None { return err }
	if serr != .None { return serr }
	if v != 5 { return .Invalid }
	return .None
}

@(test)
diagnostics_no_false_positive_pool :: proc(t: ^testing.T) {
	err := run(diagnostics_pool_root, Options{workers = 2, detect_deadlock = true})
	testing.expect_value(t, err, Error.None)
}

// ---- snapshot from a thread outside the runtime ----

Diagnostics_Observer :: struct {
	runtime_id: u64,
	found:      bool,
	done:       bool,
	task:       Task_Info,
	counts:     Runtime_Info,
}

diagnostics_observer_main :: proc(th: ^thread.Thread) {
	obs := (^Diagnostics_Observer)(th.data)
	buf: [16]Task_Info
	for _ in 0..<5000 {
		info, err := runtime_snapshot(obs.runtime_id, buf[:])
		if err == .None {
			for k in 0..<info.written {
				if buf[k].status == .Parked && buf[k].wait_reason == .Channel_Receive && buf[k].id.slot != 1 {
					obs.task = buf[k]
					obs.counts = info
					obs.found = true
					break
				}
			}
		}
		if obs.found { break }
		time.sleep(time.Millisecond)
	}
	sync.atomic_store(&obs.done, true)
}

diagnostics_snapshot_child :: proc(ch: ^Chan(int)) -> (int, Error) {
	return chan_recv(ch)
}

diagnostics_snapshot_root :: proc(obs: ^Diagnostics_Observer) -> Error {
	ch: Chan(int)
	defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }
	obs.runtime_id = runtime_current_id()
	f := async(diagnostics_snapshot_child, &ch)
	th := thread.create(diagnostics_observer_main)
	if th == nil { _ = close_channel(&ch); _, _ = await(f); return .Out_Of_Memory }
	th.data = rawptr(obs)
	thread.start(th)
	for !sync.atomic_load(&obs.done) {
		if err := sleep(time.Millisecond); err != .None { break }
	}
	thread.join(th)
	thread.destroy(th)
	_ = close_channel(&ch)
	_, _ = await(f)
	return .None
}

// Only this test uses the state below. The root app takes no argument, so it reads it here.
@(private="file")
diagnostics_snapshot_state: Diagnostics_Observer

diagnostics_snapshot_app :: proc() -> Error {
	return diagnostics_snapshot_root(&diagnostics_snapshot_state)
}

@(test)
diagnostics_snapshot_external_thread :: proc(t: ^testing.T) {
	obs := &diagnostics_snapshot_state
	obs^ = {}
	err := run(diagnostics_snapshot_app, Options{workers = 2})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, obs.found, "observer never saw the parked child")
	if !obs.found { return }
	testing.expect_value(t, obs.task.status, Task_Status.Parked)
	testing.expect_value(t, obs.task.wait_reason, Wait_Reason.Channel_Receive)
	testing.expect(t, obs.task.interruptible, "channel receive should be interruptible")
	testing.expect_value(t, obs.task.parent.slot, u32(1))
	testing.expect_value(t, obs.task.parent.runtime, obs.runtime_id)
	testing.expect(t, obs.task.id.runtime == obs.runtime_id, "child id names the runtime")
	testing.expect(t, obs.counts.parked >= 1, "counters report at least one parked task")
	testing.expect(t, obs.counts.tasks_in_use >= 2, "root and child are in use")
	testing.expect(t, obs.counts.written >= 2, "buffer received the in-use slots")
}

// Snapshot of an unknown or finished runtime is an error, not a stale view.
@(test)
diagnostics_snapshot_unknown_runtime :: proc(t: ^testing.T) {
	buf: [1]Task_Info
	_, err := runtime_snapshot(0xdead_beef_0000_0001, buf[:])
	testing.expect_value(t, err, Error.Invalid)
}

// ---- tracing ----

diagnostics_trace_child :: proc(ch: ^Chan(int)) -> (int, Error) {
	return chan_recv(ch)
}

diagnostics_trace_root :: proc() -> Error {
	ch: Chan(int)
	defer { _ = close_channel(&ch); _ = chan_destroy(&ch) }
	f := async(diagnostics_trace_child, &ch)
	if err := sleep(2 * time.Millisecond); err != .None { return err }
	if err := chan_send(&ch, 1); err != .None { return err }
	v, err := await(f)
	if err != .None { return err }
	if v != 1 { return .Invalid }
	return .None
}

diagnostics_trace_kinds_seen :: proc(recs: []Trace_Record) -> (seen: [Trace_Kind]bool) {
	for r in recs { seen[r.kind] = true }
	return
}

// Only this test uses the buffer below. The root app takes no argument.
@(private="file")
diagnostics_trace_buf: [TRACE_CAPACITY]Trace_Record
@(private="file")
diagnostics_trace_written: int

diagnostics_trace_all_kinds_app :: proc() -> Error {
	id := runtime_current_id()
	if err := diagnostics_trace_root(); err != .None { return err }
	written, total, terr := runtime_trace_copy(id, diagnostics_trace_buf[:])
	if terr != .None { return terr }
	diagnostics_trace_written = written
	if total == 0 { return .Invalid }
	return .None
}

@(test)
diagnostics_trace_records_all_kinds :: proc(t: ^testing.T) {
	diagnostics_trace_written = 0
	err := run(diagnostics_trace_all_kinds_app, Options{workers = 2, trace = true})
	testing.expect_value(t, err, Error.None)
	recs := diagnostics_trace_buf[:diagnostics_trace_written]
	seen := diagnostics_trace_kinds_seen(recs)
	for kind in Trace_Kind {
		testing.expect(t, seen[kind], "trace is missing a kind")
	}
	for k in 1..<len(recs) {
		testing.expect(t, recs[k].seq == recs[k-1].seq + 1, "trace records are not contiguous")
	}
}

diagnostics_trace_wrap_root :: proc() -> Error {
	id := runtime_current_id()
	for _ in 0..<300 { yield() }
	buf: [TRACE_CAPACITY]Trace_Record
	written, total, err := runtime_trace_copy(id, buf[:])
	if err != .None { return err }
	if total < 300 || written != TRACE_CAPACITY { return .Invalid }
	if buf[written-1].seq != total - 1 { return .Invalid }
	for k in 1..<written {
		if buf[k].seq != buf[k-1].seq + 1 { return .Invalid }
	}
	return .None
}

// Three hundred yields dispatch the root more than 256 times. The ring keeps the newest
// 256 records, in order, and the total keeps counting past the capacity.
@(test)
diagnostics_trace_ring_wraps :: proc(t: ^testing.T) {
	err := run(diagnostics_trace_wrap_root, Options{workers = 1, trace = true})
	testing.expect_value(t, err, Error.None)
}

diagnostics_trace_off_root :: proc() -> Error {
	id := runtime_current_id()
	if err := diagnostics_trace_root(); err != .None { return err }
	buf: [8]Trace_Record
	_, total, err := runtime_trace_copy(id, buf[:])
	if err != .None { return err }
	if total != 0 { return .Invalid }
	return .None
}

@(test)
diagnostics_trace_disabled_records_nothing :: proc(t: ^testing.T) {
	err := run(diagnostics_trace_off_root, Options{workers = 2})
	testing.expect_value(t, err, Error.None)
}
