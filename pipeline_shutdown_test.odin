#+test
package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private)
Pipeline_Stop :: enum {Before_Start, Waiting, Backpressure, Failure}

@(private)
Pipeline :: struct {
	input, output: Stream(int),
	stop: Pipeline_Stop,
	seen, accepted, disposed, delivered: int,
}

@(private)
pipeline_send :: proc(p: ^Pipeline) -> (int, Error) {
	for i in 0..<8 {
		if err := emit(sink(&p.input), i, deadline_after(3*time.Second)); err != .None { return i, err }
	}
	return 8, .None
}

@(private)
pipeline_transform :: proc(p: ^Pipeline, value: int) -> Error {
	n := sync.atomic_add(&p.seen, 1) + 1
	if n == 2 && p.stop == .Failure { return .IO }
	return emit(sink(&p.output), value*2, deadline_after(3*time.Second))
}

@(private)
pipeline_run :: proc(p: ^Pipeline) -> Error {
	listener := listen(source(&p.input), p, pipeline_transform)
	if p.stop == .Before_Start || p.stop == .Waiting {
		if p.stop == .Waiting { yield() }
		_ = cancel(listener)
		_, err := await(listener)
		return err
	}
	a, b := async(pipeline_send, p), async(pipeline_send, p)
	if p.stop == .Backpressure {
		// No host pump yet. The second send cannot fit in the one-slot output.
		limit := deadline_after(3*time.Second)
		for sync.atomic_load(&p.seen) < 2 && deadline_now_ns() < limit { yield() }
		_ = cancel(listener)
	}
	_, err := await(listener)
	// The application owns the endpoints. Closing input releases both producers.
	_ = close_stream(&p.input)
	for f in ([2]Future(int){a, b}) {
		n, result := await(f)
		p.accepted += n
		if result != .Closed && result != .None { err = result }
	}
	return err
}

@(test)
pipeline_shutdown :: proc(t: ^testing.T) {
	sync.mutex_lock(&run_lock)
	defer sync.mutex_unlock(&run_lock)
	for workers in ([2]int{1, 4}) {
		for mode in Pipeline_Stop {
			p: Pipeline
			p.stop = mode
			d: Dispatcher
			err: Error
			p.input, err = stream_make(int, 2)
			testing.expect_value(t, err, Error.None)
			p.output, err = stream_make(int, 1)
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, dispatcher_init(&d, 1), Error.None)
			testing.expect_value(t, dispatcher_attach(&d), Error.None)
			testing.expect_value(t, listen(source(&p.output), &d, &p, proc(s: ^Pipeline, _: int) { s.delivered += 1 }, 1), Error.None)
			testing.expect_value(t, dispatcher_post(&d, proc(_: rawptr){}, nil), Error.Capacity)
			testing.expect_value(t, dispatcher_close(&d), Error.Busy)
			err = run_with_data(pipeline_run, &p, Options{workers = workers, max_tasks = 16})
			testing.expect_value(t, err, Error.IO if mode == .Failure else Error.Cancelled)
			if mode == .Before_Start || mode == .Waiting {
				testing.expect_value(t, close_stream(&p.input), Error.None)
			}
			for {
				_, e := try_receive(source(&p.input))
				if e != .None { break }
				p.disposed += 1
			}
			testing.expect_value(t, close_stream(&p.output), Error.None)
			n, pumped := dispatcher_pump(&d, 1)
			testing.expect_value(t, pumped, Error.None)
			testing.expect_value(t, n, p.delivered)
			if mode == .Backpressure || mode == .Failure {
				testing.expect_value(t, p.delivered, 1)
				testing.expect_value(t, p.accepted, p.delivered + p.disposed + 1) // one failed transform
			}
			testing.expect_value(t, stream_destroy(&p.input), Error.None)
			testing.expect_value(t, stream_destroy(&p.output), Error.None)
			testing.expect_value(t, dispatcher_close(&d), Error.None)
			testing.expect_value(t, dispatcher_destroy(&d), Error.None)
		}
	}
}
