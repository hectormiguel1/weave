package weave

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
diag_close :: proc(ch: ^Chan(int)) {
	_ = close_channel(ch)
	_ = chan_destroy(ch)
}

@(private = "file")
diag_recv :: proc(ch: ^Chan(int)) -> (int, Error) { return chan_recv(ch) }

@(private = "file")
diag_timer_sender :: proc(ch: ^Chan(int)) -> (int, Error) {
	if err := sleep(30 * time.Millisecond); err != .None { return 0, err }
	return 0, chan_send(ch, 7)
}

@(private = "file")
diag_pool_slow :: proc(v: int) -> int { time.sleep(30 * time.Millisecond); return v + 1 }

@(private = "file")
diag_pool_sender :: proc(ch: ^Chan(int)) -> (int, Error) {
	v, err := blocking(diag_pool_slow, 4)
	if err != .None { return 0, err }
	return 0, chan_send(ch, v)
}

@(test)
diagnostics_deadlock_detection_and_negatives :: proc(t: ^testing.T) {
	Case :: struct { app: proc() -> Error, want: Error }
	cases := []Case{
		{want = .Deadlock, app = proc() -> Error {
			ch: Chan(int)
			defer diag_close(&ch)
			_, err := chan_recv(&ch)
			return err
		}},
		{want = .Deadlock, app = proc() -> Error {
			ch: Chan(int)
			defer diag_close(&ch)
			_, err := await(async(diag_recv, &ch))
			return .Deadlock if err == .Deadlock else .Invalid
		}},
		{want = .Deadlock, app = proc() -> Error {
			a, b: Chan(int)
			defer { diag_close(&a); diag_close(&b) }
			_, _, err := chan_select([]Select_Case(int){{chan = &a, op = .Recv}, {chan = &b, op = .Recv}})
			return err
		}},
		{want = .None, app = proc() -> Error {
			ch: Chan(int)
			defer diag_close(&ch)
			f := async(diag_timer_sender, &ch)
			v, err := chan_recv(&ch)
			_, serr := await(f)
			return err if err != .None else serr if serr != .None else check(v == 7)
		}},
		{want = .None, app = proc() -> Error {
			ch: Chan(int)
			defer diag_close(&ch)
			f := async(diag_pool_sender, &ch)
			v, err := chan_recv(&ch)
			_, serr := await(f)
			return err if err != .None else serr if serr != .None else check(v == 5)
		}},
	}
	for c in cases {
		testing.expect_value(t, run(c.app, Options{workers = 2, detect_deadlock = true}), c.want)
	}
}

@(test)
diagnostics_snapshot_external_thread_and_unknown :: proc(t: ^testing.T) {
	buf: [1]Task_Info
	_, uerr := runtime_snapshot(0xdead_beef_0000_0001, buf[:])
	testing.expect_value(t, uerr, Error.Invalid)

	Obs :: struct { runtime_id: u64, found, done: bool, task: Task_Info, counts: Runtime_Info }
	obs: Obs
	err := run_with_data(proc(o: ^Obs) -> Error {
		ch: Chan(int)
		defer diag_close(&ch)
		o.runtime_id = runtime_current_id()
		f := async(diag_recv, &ch)
		th := thread.create(proc(th: ^thread.Thread) {
			o := (^Obs)(th.data)
			b: [16]Task_Info
			for _ in 0..<5000 {
				if info, err := runtime_snapshot(o.runtime_id, b[:]); err == .None {
					for item in b[:info.written] {
						if item.status == .Parked && item.wait_reason == .Channel_Receive && item.id.slot != 1 {
							o.task, o.counts, o.found = item, info, true
							break
						}
					}
				}
				if o.found { break }
				time.sleep(time.Millisecond)
			}
			sync.atomic_store(&o.done, true)
		})
		if th == nil { _ = close_channel(&ch); _, _ = await(f); return .Out_Of_Memory }
		th.data = o
		thread.start(th)
		for !sync.atomic_load(&o.done) { if sleep(time.Millisecond) != .None { break } }
		thread.join(th)
		thread.destroy(th)
		_ = close_channel(&ch)
		_, _ = await(f)
		return .None
	}, &obs, Options{workers = 2})
	testing.expect(t, err == .None && obs.found)
	if !obs.found { return }
	testing.expect(t, obs.task.status == .Parked && obs.task.wait_reason == .Channel_Receive &&
		obs.task.interruptible && obs.task.parent.slot == 1 && obs.task.parent.runtime == obs.runtime_id &&
		obs.task.id.runtime == obs.runtime_id && obs.counts.parked >= 1 &&
		obs.counts.tasks_in_use >= 2 && obs.counts.written >= 2)
}

@(private = "file")
diag_trace_root :: proc() -> Error {
	ch: Chan(int)
	defer diag_close(&ch)
	f := async(diag_recv, &ch)
	sleep(2 * time.Millisecond) or_return
	chan_send(&ch, 1) or_return
	v, err := await(f)
	return err if err != .None else check(v == 1)
}

@(test)
diagnostics_trace_all_kinds_wrap_and_off :: proc(t: ^testing.T) {
	Trace_Out :: struct { buf: [TRACE_CAPACITY]Trace_Record, written: int }
	out: Trace_Out
	err := run_with_data(proc(o: ^Trace_Out) -> Error {
		id := runtime_current_id()
		diag_trace_root() or_return
		w, total, terr := runtime_trace_copy(id, o.buf[:])
		if terr != .None { return terr }
		o.written = w
		return check(total > 0)
	}, &out, Options{workers = 2, trace = true})
	testing.expect_value(t, err, Error.None)
	recs := out.buf[:out.written]
	seen: [Trace_Kind]bool
	for r in recs { seen[r.kind] = true }
	for k in Trace_Kind { testing.expect(t, seen[k]) }
	for k in 1..<len(recs) { testing.expect(t, recs[k].seq == recs[k-1].seq + 1) }

	testing.expect_value(t, run(proc() -> Error {
		id := runtime_current_id()
		for _ in 0..<300 { yield() }
		b: [TRACE_CAPACITY]Trace_Record
		w, total, terr := runtime_trace_copy(id, b[:])
		if terr != .None || total < 300 || w != TRACE_CAPACITY || b[w-1].seq != total - 1 { return .Invalid }
		for k in 1..<w { check(b[k].seq == b[k-1].seq + 1) or_return }
		return .None
	}, Options{workers = 1, trace = true}), Error.None)

	testing.expect_value(t, run(proc() -> Error {
		id := runtime_current_id()
		diag_trace_root() or_return
		b: [8]Trace_Record
		_, total, terr := runtime_trace_copy(id, b[:])
		return terr if terr != .None else check(total == 0)
	}, Options{workers = 2}), Error.None)
}
