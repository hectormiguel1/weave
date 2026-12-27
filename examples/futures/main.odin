package main

import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

work :: proc(value: int) -> int {
	w.yield()
	return value * 2
}

deadline_result :: proc() -> (int, w.Error) {
	return 7, .Deadline
}

on_owner_thread :: proc(value: int, err: w.Error) {
	fmt.println("dispatcher callback:", value, err)
}

app :: proc() -> w.Error {
	// Methods work with named handles and the async(...)->await() chain.
	future := w.async(work, 21)
	if !future->is_ready() {
		fmt.println("work is still running")
	}
	value := future->await() or_return
	fmt.println("value:", value, "status:", future->status())

	// Outcome's bool tells a waiter timeout from a child result of Deadline.
	deadline_child := w.async(deadline_result)
	partial, child_err, completed := deadline_child->await_until_outcome(w.deadline_after(time.Second))
	fmt.println("child result:", partial, child_err, "completed:", completed)

	// A zero duration polls immediately. The future remains usable after timeout.
	slow := w.async(work, 22)
	_, wait_err := slow->await_timeout(0)
	fmt.println("poll:", wait_err)
	answer := slow->await() or_return
	fmt.println("later:", answer)

	chained := w.async(work, 5)->await() or_return
	fmt.println("chain:", chained)

	// then_on consumes the Future in the calling Weave task and queues its
	// callback for the attached dispatcher owner to pump.
	dispatcher: w.Dispatcher
	if err := w.dispatcher_init(&dispatcher, 4); err != .None { return err }
	if err := w.dispatcher_attach(&dispatcher); err != .None { return err }
	queued := w.async(work, 8)
	if err := queued->then_on(&dispatcher, on_owner_thread); err != .None { return err }
	if _, err := w.dispatcher_pump(&dispatcher, 4); err != .None { return err }
	if err := w.dispatcher_close(&dispatcher); err != .None { return err }
	if err := w.dispatcher_destroy(&dispatcher); err != .None { return err }
	return .None
}

main :: proc() {
	if err := w.run(app, w.Options{workers = 1}); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
