package consumer

import w "../.."
import "core:testing"

Stream_Task_Model :: struct { count, sum: int }
Stream_Task_Capture :: struct { model: ^Stream_Task_Model, add: int }

stream_task_count :: proc(_: int) {}
stream_task_capture :: proc(c: Stream_Task_Capture, value: int) {
	c.model.count += 1
	c.model.sum += c.add + value
}
stream_task_fail :: proc(c: Stream_Task_Capture, value: int) -> w.Error {
	c.model.count += 1
	return .IO if value == 2 else .None
}

@(test)
stream_task_drain_failure_and_cancel :: proc(t: ^testing.T) {
	opts := w.Options{workers = 1, max_tasks = 16}
	testing.expect_value(t, w.run(proc() -> w.Error {
		s := w.stream_make(int, 1) or_return
		defer w.stream_destroy(&s)
		model: Stream_Task_Model
		cap := Stream_Task_Capture{&model, 10}
		worker := w.listen(w.source(&s), cap, stream_task_capture)
		cap.add = 900
		for i in 0..<40 { w.emit(w.sink(&s), i) or_return }
		w.close_stream(&s) or_return
		n, e := worker->await()
		return .None if e == .None && n == 40 && model.count == 40 && model.sum == 1180 else .Invalid
	}, opts), w.Error.None)
	testing.expect_value(t, w.run(proc() -> w.Error {
		s := w.stream_make(int, 3) or_return
		defer w.stream_destroy(&s)
		defer w.close_stream(&s)
		model: Stream_Task_Model
		worker := w.listen(w.source(&s), Stream_Task_Capture{model = &model}, stream_task_fail)
		for v in 1..=3 { w.try_emit(w.sink(&s), v) or_return }
		n, e := worker->await()
		if n != 1 || e != .IO || model.count != 2 { return .Invalid }
		w.try_emit(w.sink(&s), 4) or_return
		w.close_stream(&s) or_return
		v1 := w.receive(w.source(&s)) or_return
		v2 := w.receive(w.source(&s)) or_return
		return .None if v1 == 3 && v2 == 4 else .Invalid
	}, opts), w.Error.None)
	testing.expect_value(t, w.run(proc() -> w.Error {
		s := w.stream_make(int, 1) or_return
		defer w.stream_destroy(&s)
		defer w.close_stream(&s)
		worker := w.listen(w.source(&s), stream_task_count)
		w.yield()
		worker->cancel() or_return
		n, e := worker->await()
		if n != 0 || e != .Cancelled { return .Invalid }
		w.try_emit(w.sink(&s), 7) or_return
		return .None if (w.receive(w.source(&s)) or_return) == 7 else .Invalid
	}, opts), w.Error.None)
}

@(test)
stream_host_capture_wake_and_pipeline :: proc(t: ^testing.T) {
	d: w.Dispatcher
	s, err := w.stream_make(int, 1)
	testing.expect_value(t, err, .None)
	wakes := 0
	testing.expect_value(t, w.dispatcher_init(&d, 1, proc(p: rawptr) { (cast(^int)p)^ += 1 }, &wakes), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	model: Stream_Task_Model
	cap := Stream_Task_Capture{&model, 5}
	testing.expect_value(t, w.listen(w.source(&s), &d, cap, stream_task_capture), .None)
	cap.add = 1
	testing.expect_value(t, w.try_emit(w.sink(&s), 37), .None)
	testing.expect_value(t, model.count, 0)
	pump_one_batch(t, &d)
	testing.expect(t, model.sum == 42 && wakes == 1)
	testing.expect_value(t, w.close_stream(&s), .None)
	testing.expect(t, wakes == 2 && w.stream_destroy(&s) == .None)
	testing.expect(t, w.dispatcher_close(&d) == .None && w.dispatcher_destroy(&d) == .None)

	s, err = w.stream_make(int, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, w.dispatcher_init(&d, 1), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	model = {}
	testing.expect_value(t, w.listen(w.source(&s), &d, Stream_Task_Capture{&model, 0}, stream_task_capture), .None)
	testing.expect_value(t, w.run_with_data(proc(out: w.Sink(int)) -> w.Error {
		inner := w.stream_make(int, 0) or_return
		defer w.stream_destroy(&inner)
		worker := w.listen(w.source(&inner), out, proc(o: w.Sink(int), v: int) -> w.Error { return w.emit(o, v * 2) })
		w.emit(w.sink(&inner), 21) or_return
		w.close_stream(&inner) or_return
		if (worker->await() or_return) != 1 { return .Invalid }
		finished := w.listen(w.source(&inner), proc(_: int) -> w.Error { return .Invalid })
		return .None if (finished->await() or_return) == 0 else .Invalid
	}, w.sink(&s), {workers = 1}), .None)
	testing.expect_value(t, w.close_stream(&s), .None)
	testing.expect_value(t, model.count, 0)
	pump_one_batch(t, &d)
	testing.expect(t, model.sum == 42 && w.stream_destroy(&s) == .None)
	plain, pe := w.stream_make(int, 1)
	testing.expect(t, pe == .None && w.listen(w.source(&plain), &d, stream_task_count) == .None)
	testing.expect(t, w.close_stream(&plain) == .None && w.stream_destroy(&plain) == .None)
	testing.expect(t, w.dispatcher_close(&d) == .None && w.dispatcher_destroy(&d) == .None)
}
