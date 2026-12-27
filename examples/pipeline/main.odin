package main

// Three-stage bounded pipeline: produce -> transform -> sink.
//
// Lifetimes: the channels and the Pipeline live in the app's frame. The app awaits
// every stage before it drains and destroys the channels, so no stage can touch
// them after they are gone.
//
// Ownership: produce sends ints by value. transform allocates each string and passes
// ownership through cooked. Whoever holds a string when it leaves the pipeline frees
// it: sink frees delivered strings, transform frees a string whose send failed, and
// the app frees strings still buffered when the stages stop.
//
// Error paths: every stage closes both of its channels when it returns. A failure in
// one stage therefore wakes its neighbours with .Closed, and no stage waits forever.
// Every blocking step uses a deadline, so a stalled stage surfaces as .Deadline.

import "core:fmt"
import "core:os"
import "core:time"
import w "../.."

PIPELINE_ITEMS :: 32
PIPELINE_CAPACITY :: 4

Pipeline :: struct {
	raw:           w.Chan(int),
	cooked:        w.Chan(string),
	stage_timeout: time.Duration,
	stall_after:   int,           // sink pauses after this many items; 0 never pauses
	stall_for:     time.Duration,
}

// Stage 1: sends the integers 0..<PIPELINE_ITEMS and closes its output.
produce :: proc(p: ^Pipeline) -> (int, w.Error) {
	defer { _ = w.close_channel(&p.raw) }
	for i in 0..<PIPELINE_ITEMS {
		if err := w.chan_send_deadline(&p.raw, i, w.deadline_after(p.stage_timeout)); err != .None {
			return i, err
		}
	}
	return PIPELINE_ITEMS, .None
}

// Stage 2: squares each value and sends it as a heap string.
transform :: proc(p: ^Pipeline) -> (int, w.Error) {
	defer {
		_ = w.close_channel(&p.cooked)
		_ = w.close_channel(&p.raw)
	}
	count := 0
	for {
		v, rerr := w.chan_recv_deadline(&p.raw, w.deadline_after(p.stage_timeout))
		if rerr == .Closed { return count, .None }
		if rerr != .None { return count, rerr }

		text := fmt.aprintf("square %d", v * v)
		if serr := w.chan_send_deadline(&p.cooked, text, w.deadline_after(p.stage_timeout)); serr != .None {
			delete(text) // not delivered, so this stage still owns it
			return count, serr
		}
		count += 1
	}
}

// Stage 3: receives strings, frees each one, and may pause to exercise backpressure.
sink :: proc(p: ^Pipeline) -> (int, w.Error) {
	defer {
		_ = w.close_channel(&p.cooked)
		_ = w.close_channel(&p.raw)
	}
	count := 0
	for {
		text, rerr := w.chan_recv_deadline(&p.cooked, w.deadline_after(p.stage_timeout))
		if rerr == .Closed { return count, .None }
		if rerr != .None { return count, rerr }
		delete(text)
		count += 1
		if p.stall_after > 0 && count == p.stall_after {
			_ = w.sleep(p.stall_for)
		}
	}
}

// Returns the first error that is neither .None nor .Closed. A .Closed result only
// reports that a neighbouring stage stopped first, so the root cause wins.
primary_error :: proc(errs: ..w.Error) -> w.Error {
	for err in errs {
		if err != .None && err != .Closed { return err }
	}
	return .None
}

// Frees strings still buffered when the stages stopped, then destroys the channels.
// Runs only after every stage has been awaited, so nothing else can use them.
pipeline_teardown :: proc(p: ^Pipeline) {
	for {
		text, err := w.chan_try_recv(&p.cooked)
		if err != .None { break }
		delete(text)
	}
	for {
		if _, err := w.chan_try_recv(&p.raw); err != .None { break }
	}
	_ = w.chan_destroy(&p.raw)
	_ = w.chan_destroy(&p.cooked)
}

// Runs the pipeline to completion and returns the first primary error, if any.
pipeline_run :: proc(p: ^Pipeline) -> (delivered: int, err: w.Error) {
	raw, rerr := w.chan_make(int, PIPELINE_CAPACITY)
	if rerr != .None { return 0, rerr }
	cooked, cerr := w.chan_make(string, PIPELINE_CAPACITY)
	if cerr != .None {
		// chan_destroy refuses an open channel, so close the first one before freeing it.
		_ = w.close_channel(&raw)
		_ = w.chan_destroy(&raw)
		return 0, cerr
	}
	p.raw, p.cooked = raw, cooked
	defer pipeline_teardown(p)

	produced_f := w.async(produce, p)
	transformed_f := w.async(transform, p)
	sunk_f := w.async(sink, p)

	// Await every stage before returning, so none is left holding the channels.
	sunk, sink_err := w.await(sunk_f)
	_, transform_err := w.await(transformed_f)
	_, produce_err := w.await(produced_f)
	err = primary_error(transform_err, produce_err, sink_err)
	return sunk, err
}

app_normal :: proc() -> w.Error {
	p := Pipeline{stage_timeout = 2 * time.Second}
	delivered, err := pipeline_run(&p)
	if err != .None { return err }
	if delivered != PIPELINE_ITEMS { return .Invalid }
	fmt.println("normal run delivered", delivered, "items")
	return .None
}

// The sink pauses longer than the stage timeout, so the transform stage gives up with
// .Deadline. Every stage still returns, and the buffered strings are freed.
app_stalled_sink :: proc() -> w.Error {
	p := Pipeline{
		stage_timeout = 30 * time.Millisecond,
		stall_after   = 8,
		stall_for     = 300 * time.Millisecond,
	}
	delivered, err := pipeline_run(&p)
	fmt.println("stalled run delivered", delivered, "items before stopping")
	return err
}

main :: proc() {
	if err := w.run(app_normal); err != .None {
		fmt.eprintln("normal run failed:", err)
		os.exit(1)
	}
	err := w.run(app_stalled_sink)
	if err != .Deadline {
		fmt.eprintln("stalled run expected Deadline, got", err)
		os.exit(1)
	}
	fmt.println("stalled run stopped with:", err)
}
