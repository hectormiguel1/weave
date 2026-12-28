// Two tasks report progress to the application's main thread.
package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import w "../.."

Event :: struct { producer, sequence: int }
Worker :: struct { out: w.Sink(Event), id: int }
Session :: struct {
	events: w.Stream(Event),
	wake: sync.Sema,
	err: w.Error,
}

produce :: proc(worker: Worker) -> (int, w.Error) {
	for i in 0..<100 {
		if err := w.emit(worker.out, Event{worker.id, i}); err != .None { return i, err }
	}
	return 100, .None
}

jobs :: proc(out: w.Sink(Event)) -> w.Error {
	first := w.async(produce, Worker{out, 0})
	second := w.async(produce, Worker{out, 1})
	_, a := w.await(first)
	_, b := w.await(second)
	return a if a != .None else b
}

runner :: proc(data: rawptr) {
	s := cast(^Session)data
	s.err = w.run_with_data(jobs, w.sink(&s.events), {workers = 2})
	w.close_stream(&s.events)
	sync.sema_post(&s.wake) // Wake the host even if it already drained the last event.
}

wake_host :: proc(data: rawptr) { sync.sema_post(cast(^sync.Sema)data) }

Progress :: struct {
	count: [2]int,
	owner: int,
}

on_event :: proc(p: ^Progress, event: Event) {
	if sync.current_thread_id() != p.owner || event.sequence != p.count[event.producer] {
		panic("unexpected callback thread or event order")
	}
	p.count[event.producer] += 1
}

run :: proc() -> w.Error {
	s: Session
	s.events = w.stream_make(Event, 4) or_return
	defer w.stream_destroy(&s.events)
	d: w.Dispatcher
	defer w.close_stream(&s.events)
	w.dispatcher_init(&d, 1, wake_host, &s.wake) or_return
	defer w.dispatcher_destroy(&d)
	defer w.dispatcher_close(&d)
	w.dispatcher_attach(&d) or_return
	progress := Progress{owner = sync.current_thread_id()}
	w.listen(w.source(&s.events), &d, &progress, on_event, batch = 4) or_return
	th := thread.create_and_start_with_data(&s, runner, context)
	if th == nil {
		w.close_stream(&s.events)
		return .Out_Of_Memory
	}

	// Closing stays busy until the runner closes the stream and all events arrive.
	for w.dispatcher_close(&d) == .Busy {
		sync.sema_wait(&s.wake)
		w.dispatcher_pump(&d, 1)
	}
	thread.join(th)
	thread.destroy(th)
	if s.err != .None { return s.err }
	if progress.count != ([2]int{100, 100}) { return .Invalid }
	fmt.println("Events delivered per producer", progress.count)
	return .None
}

main :: proc() {
	if err := run(); err != .None {
		fmt.eprintln("events example failed", err)
		os.exit(1)
	}
}
