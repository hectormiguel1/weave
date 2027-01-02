#+test
package consumer

import w "../.."
import "core:testing"

Stream_Task_Model :: struct { count: int, sum: int }
Stream_Task_Capture :: struct { model: ^Stream_Task_Model, add: int }

stream_task_count :: proc(value: int) {
	_ = value
}

stream_task_capture :: proc(c: Stream_Task_Capture, value: int) {
	c.model.count += 1
	c.model.sum += c.add + value
}

stream_task_fail :: proc(c: Stream_Task_Capture, value: int) -> w.Error {
	c.model.count += 1
	if value == 2 { return .IO }
	return .None
}

stream_task_drain_app :: proc() -> w.Error {
	s, err := w.stream_make(int, 1)
	if err != .None { return err }
	defer w.stream_destroy(&s)
	model := Stream_Task_Model{}
	capture := Stream_Task_Capture{model = &model, add = 10}
	worker := w.listen(w.source(&s), capture, stream_task_capture)
	capture.add = 900
	for i in 0..<40 {
		if err = w.emit(w.sink(&s), i); err != .None { return err }
	}
	if err = w.close_stream(&s); err != .None { return err }
	count, worker_err := worker->await()
	if worker_err != .None || count != 40 { return .Invalid }
	if model.count != 40 || model.sum != 1180 { return .Invalid }
	return .None
}

stream_task_failure_app :: proc() -> w.Error {
	s, err := w.stream_make(int, 3)
	if err != .None { return err }
	defer w.stream_destroy(&s)
	defer w.close_stream(&s)
	model := Stream_Task_Model{}
	worker := w.listen(w.source(&s), Stream_Task_Capture{model = &model}, stream_task_fail)
	for value in 1..=3 {
		if err = w.try_emit(w.sink(&s), value); err != .None { return err }
	}
	count, worker_err := worker->await()
	if count != 1 || worker_err != .IO || model.count != 2 { return .Invalid }
	if err = w.try_emit(w.sink(&s), 4); err != .None { return err }
	if err = w.close_stream(&s); err != .None { return err }
	value, recv_err := w.receive(w.source(&s))
	if recv_err != .None || value != 3 { return .Invalid }
	value, recv_err = w.receive(w.source(&s))
	if recv_err != .None || value != 4 { return .Invalid }
	return .None
}

stream_task_cancel_app :: proc() -> w.Error {
	s, err := w.stream_make(int, 1)
	if err != .None { return err }
	defer w.stream_destroy(&s)
	defer w.close_stream(&s)
	worker := w.listen(w.source(&s), stream_task_count)
	w.yield()
	if err = worker->cancel(); err != .None { return err }
	count, worker_err := worker->await()
	if count != 0 || worker_err != .Cancelled { return .Invalid }
	if err = w.try_emit(w.sink(&s), 7); err != .None { return err }
	value, recv_err := w.receive(w.source(&s))
	if recv_err != .None || value != 7 { return .Invalid }
	return .None
}

@(test)
stream_task_listener_drains_more_than_batch :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(stream_task_drain_app, w.Options{workers = 1, max_tasks = 16}), w.Error.None)
}

@(test)
stream_task_listener_failure_leaves_input_open :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(stream_task_failure_app, w.Options{workers = 1, max_tasks = 16}), w.Error.None)
}

@(test)
stream_task_listener_cancels_while_parked :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(stream_task_cancel_app, w.Options{workers = 1, max_tasks = 16}), w.Error.None)
}

@(test)
stream_host_copies_capture_and_wakes_on_idle_close :: proc(t: ^testing.T) {
	d: w.Dispatcher
	s, err := w.stream_make(int, 1)
	testing.expect_value(t, err, .None)
	wakes := 0
	wake := proc(data: rawptr) { (cast(^int)data)^ += 1 }
	testing.expect_value(t, w.dispatcher_init(&d, 1, wake, &wakes), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	model: Stream_Task_Model
	capture := Stream_Task_Capture{&model, 5}
	cb := stream_task_capture
	testing.expect_value(t, w.listen(w.source(&s), &d, capture, cb), .None)
	capture.add = 1
	testing.expect_value(t, w.try_emit(w.sink(&s), 37), .None)
	testing.expect_value(t, model.count, 0)
	pump_one_batch(t, &d)
	testing.expect_value(t, model.sum, 42)
	testing.expect_value(t, wakes, 1)
	testing.expect_value(t, w.close_stream(&s), .None)
	testing.expect_value(t, wakes, 2)
	testing.expect_value(t, w.stream_destroy(&s), .None)
	testing.expect_value(t, w.dispatcher_close(&d), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}

stream_task_forward :: proc(out: w.Sink(int), value: int) -> w.Error {
	return w.emit(out, value * 2)
}

stream_task_pipeline :: proc(out: w.Sink(int)) -> w.Error {
	s := w.stream_make(int, 0) or_return
	defer w.stream_destroy(&s)
	worker := w.listen(w.source(&s), out, stream_task_forward)
	w.emit(w.sink(&s), 21) or_return
	w.close_stream(&s) or_return
	count := worker->await() or_return
	if count != 1 { return .Invalid }
	finished := w.listen(w.source(&s), proc(_: int) -> w.Error { return .Invalid })
	empty := finished->await() or_return
	if empty != 0 { return .Invalid }
	return .None
}

@(test)
stream_task_forwards_to_host_pump :: proc(t: ^testing.T) {
	d: w.Dispatcher
	s, err := w.stream_make(int, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, w.dispatcher_init(&d, 1), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	model: Stream_Task_Model
	testing.expect_value(t, w.listen(w.source(&s), &d, Stream_Task_Capture{&model, 0}, stream_task_capture), .None)
	testing.expect_value(t, w.run_with_data(stream_task_pipeline, w.sink(&s), {workers = 1}), .None)
	testing.expect_value(t, w.close_stream(&s), .None)
	testing.expect_value(t, model.count, 0)
	pump_one_batch(t, &d)
	testing.expect_value(t, model.sum, 42)
	testing.expect_value(t, w.stream_destroy(&s), .None)
	plain, plain_err := w.stream_make(int, 1)
	testing.expect_value(t, plain_err, .None)
	testing.expect_value(t, w.listen(w.source(&plain), &d, stream_task_count), .None)
	testing.expect_value(t, w.close_stream(&plain), .None)
	testing.expect_value(t, w.stream_destroy(&plain), .None)
	testing.expect_value(t, w.dispatcher_close(&d), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}
