package main

// A host UI loop can pump this bounded dispatcher once per frame. A Weave task
// owns and joins its future; the UI callback only pumps and never awaits work.
// Every wait is bounded: a refused post, a failed pump or a missed completion
// ends the run with an error, and the process exits nonzero.
import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

// Upper bound for the whole run. A healthy run completes in about 25 ms.
RUN_BUDGET :: 5 * time.Second

completion_done: bool

work :: proc() -> int {
	_ = w.sleep(25 * time.Millisecond) // simulated background I/O
	return 42
}

on_result :: proc(value: int, err: w.Error) {
	// In a real host, this callback updates UI state on the attached thread.
	fmt.println("completion:", value, err)
	completion_done = true
}

// Returns the admission error as the task error. A refused admission leaves
// the future unconsumed, so the task joins it before it returns.
background :: proc(queue: ^w.Dispatcher) -> (w.Unit, w.Error) {
	future := w.async(work)
	if err := w.then_on(future, queue, on_result); err != .None {
		_, _ = w.await(future)
		return w.Unit{}, err
	}
	return w.Unit{}, .None
}

// Pumps until the completion runs or the task finishes, within RUN_BUDGET.
// The task is joined on every path, so the caller can close the queue after
// this returns.
pump_until_done :: proc(queue: ^w.Dispatcher, task: w.Future(w.Unit)) -> w.Error {
	start := time.tick_now()
	for !completion_done && !w.is_ready(task) {
		if _, pump_err := w.dispatcher_pump(queue, 16, 2_000_000); pump_err != .None {
			_ = w.cancel_and_join(task)
			return pump_err
		}
		if time.tick_diff(start, time.tick_now()) > RUN_BUDGET {
			_ = w.cancel_and_join(task)
			return .Deadline
		}
		// In an actual host, return to its native event loop here. This example
		// yields to the Weave worker while keeping the pump nonblocking.
		w.yield()
	}
	if _, task_err := w.await(task); task_err != .None { return task_err }
	// background publishes before it returns, so a completion is already queued.
	if _, pump_err := w.dispatcher_pump(queue, 16); pump_err != .None { return pump_err }
	if !completion_done { return .Invalid }
	return .None
}

app :: proc() -> w.Error {
	queue: w.Dispatcher
	if err := w.dispatcher_init(&queue, 32); err != .None { return err }
	if err := w.dispatcher_attach(&queue); err != .None {
		_ = w.dispatcher_destroy(&queue) // never attached: storage is idle
		return err
	}
	completion_done = false
	task := w.async(background, &queue)
	run_err := pump_until_done(&queue, task)
	// Close discards anything still queued and runs its cleanup. Destroy then
	// releases the storage. Both report failures.
	close_err := w.dispatcher_close(&queue, true)
	destroy_err := w.dispatcher_destroy(&queue)
	for err in ([]w.Error{run_err, close_err, destroy_err}) {
		if err != .None { return err }
	}
	return .None
}

main :: proc() {
	if err := w.run(app, w.Options{workers = 2}); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
