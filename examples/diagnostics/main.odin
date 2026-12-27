package main

import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

// A child waits on a channel that the root closes later.
wait_for_value :: proc(ch: ^w.Chan(int)) -> (int, w.Error) {
	return w.chan_recv(ch)
}

// Parks one child, polls the runtime from its own task, prints what it sees, then
// releases the child. The snapshot is taken from the runtime's id, so the same call
// works from any thread that knows the id.
healthy_app :: proc() -> w.Error {
	id := w.runtime_current_id()
	ch: w.Chan(int)
	defer { _ = w.close_channel(&ch); _ = w.chan_destroy(&ch) }

	child := w.async(wait_for_value, &ch)
	defer w.cancel_and_join(child)

	buf: [8]w.Task_Info
	info: w.Runtime_Info
	for _ in 0..<1000 {
		snap, err := w.runtime_snapshot(id, buf[:])
		if err != .None { return err }
		info = snap
		if info.parked >= 1 { break }
		_ = w.sleep(time.Millisecond)
	}

	fmt.printfln("runtime %d: %d workers, %d tasks in use, %d queued, %d running, %d parked, %d complete",
		info.runtime, info.workers, info.tasks_in_use, info.queued, info.running, info.parked, info.complete)
	for k in 0..<info.written {
		t := buf[k]
		if t.status == .Parked {
			fmt.printfln("  task slot %d gen %d: %v, wait %v, interruptible %v, parent slot %d",
				t.id.slot, t.id.generation, t.status, t.wait_reason, t.interruptible, t.parent.slot)
		} else {
			fmt.printfln("  task slot %d gen %d: %v, parent slot %d", t.id.slot, t.id.generation, t.status, t.parent.slot)
		}
	}

	_ = w.close_channel(&ch)
	value, err := w.await(child)
	if err != .Closed { return .Invalid }
	fmt.printfln("child result: value %d, error %v", value, err)

	trace: [w.TRACE_CAPACITY]w.Trace_Record
	written, total, terr := w.runtime_trace_copy(id, trace[:])
	if terr != .None { return terr }
	fmt.printfln("trace: %d records total, last %d shown", total, written)
	for k in 0..<written {
		r := trace[k]
		fmt.printfln("  #%d %v slot %d gen %d worker %d", r.seq, r.kind, r.slot, r.generation, r.worker)
	}
	return .None
}

// The root waits on a channel that nothing will ever send to. With detection on, the
// scheduler wakes the wait with .Deadlock, and run returns that error.
stalled_app :: proc() -> w.Error {
	ch: w.Chan(int)
	defer { _ = w.close_channel(&ch); _ = w.chan_destroy(&ch) }
	_, err := w.chan_recv(&ch)
	fmt.printfln("stalled receive returned: %v", err)
	return err
}

main :: proc() {
	fmt.println("-- healthy run: snapshot, counters and trace --")
	if err := w.run(healthy_app, w.Options{workers = 2, detect_deadlock = true, trace = true}); err != .None {
		fmt.eprintln("healthy run failed:", err)
		os.exit(1)
	}

	fmt.println("-- stalled run: internal deadlock detection --")
	err := w.run(stalled_app, w.Options{workers = 2, detect_deadlock = true})
	fmt.println("run returned:", err)
	if err != .Deadlock { os.exit(1) }
}
