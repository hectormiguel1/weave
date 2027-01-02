#+test
package consumer

import w "../.."
import "core:testing"

Stream_Test_Model :: struct {
	stream: ^w.Stream(int),
	values: [dynamic]int,
	reenter_emit: bool,
	close_on_call: bool,
	reentered: w.Error,
	closed: w.Error,
}

stream_test_callback :: proc(model: ^Stream_Test_Model, value: int) {
	append(&model.values, value)
	if model.reenter_emit {
		model.reenter_emit = false
		model.reentered = w.try_emit(w.sink(model.stream), 99)
	}
	if model.close_on_call {
		model.close_on_call = false
		model.closed = w.close_stream(model.stream)
	}
}

stream_test_noop :: proc(data: rawptr) { _ = data }

pump_one_batch :: proc(t: ^testing.T, d: ^w.Dispatcher) {
	ran, err := w.dispatcher_pump(d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
}

@(test)
stream_listener_coalesces_in_order_across_pumps :: proc(t: ^testing.T) {
	s, se := w.stream_make(int, 2)
	d: w.Dispatcher
	model := Stream_Test_Model{stream = &s}
	if se != .None { testing.expect_value(t, se, .None); return }
	defer delete(model.values)
	testing.expect_value(t, w.try_emit(w.sink(&s), 1), .None)
	testing.expect_value(t, w.try_emit(w.sink(&s), 2), .None)
	testing.expect_value(t, w.dispatcher_init(&d, 1), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	testing.expect_value(t, w.listen(w.source(&s), &d, &model, stream_test_callback, batch = 2), .None)
	testing.expect_value(t, w.stream_destroy(&s), .Busy)
	testing.expect_value(t, w.try_emit(w.sink(&s), 3), .Busy)
	pump_one_batch(t, &d)
	testing.expect_value(t, len(model.values), 2)
	testing.expect_value(t, model.values[0], 1)
	testing.expect_value(t, model.values[1], 2)
	testing.expect_value(t, w.try_emit(w.sink(&s), 3), .None)
	pump_one_batch(t, &d)
	testing.expect_value(t, len(model.values), 3)
	testing.expect_value(t, model.values[2], 3)
	testing.expect_value(t, w.close_stream(&s), .None)
	testing.expect_value(t, w.dispatcher_close(&d), .None)
	testing.expect_value(t, w.stream_destroy(&s), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}

@(test)
stream_listener_callback_reentry_and_close_release_slot :: proc(t: ^testing.T) {
	s, se := w.stream_make(int, 4)
	d: w.Dispatcher
	model := Stream_Test_Model{stream = &s, reenter_emit = true}
	if se != .None { testing.expect_value(t, se, .None); return }
	defer delete(model.values)
	testing.expect_value(t, w.dispatcher_init(&d, 1), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	testing.expect_value(t, w.listen(w.source(&s), &d, &model, stream_test_callback, batch = 1), .None)
	testing.expect_value(t, w.try_emit(w.sink(&s), 7), .None)
	pump_one_batch(t, &d)
	testing.expect_value(t, model.reentered, .None)
	pump_one_batch(t, &d)
	testing.expect_value(t, len(model.values), 2)
	testing.expect_value(t, model.values[0], 7)
	testing.expect_value(t, model.values[1], 99)
	model.close_on_call = true
	testing.expect_value(t, w.try_emit(w.sink(&s), 8), .None)
	pump_one_batch(t, &d)
	testing.expect_value(t, model.closed, .None)
	testing.expect_value(t, w.dispatcher_close(&d), .None)
	testing.expect_value(t, w.stream_destroy(&s), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}

@(test)
stream_listener_rejects_invalid_or_full_registration :: proc(t: ^testing.T) {
	zero, ze := w.stream_make(int, 0)
	s, se := w.stream_make(int, 1)
	s2, s2e := w.stream_make(int, 1)
	d: w.Dispatcher
	model := Stream_Test_Model{stream = &s}
	if ze != .None || se != .None || s2e != .None { testing.expect_value(t, ze, .None); testing.expect_value(t, se, .None); testing.expect_value(t, s2e, .None); return }
	defer delete(model.values)
	testing.expect_value(t, w.dispatcher_init(&d, 2), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	testing.expect_value(t, w.listen(w.source(&zero), &d, &model, stream_test_callback, batch = 2), .Invalid)
	testing.expect_value(t, w.try_emit(w.sink(&s), 5), .None)
	testing.expect_value(t, w.listen(w.source(&s), &d, &model, stream_test_callback, batch = 2), .None)
	testing.expect_value(t, w.listen(w.source(&s), &d, &model, stream_test_callback, batch = 2), .Busy)
	testing.expect_value(t, w.dispatcher_post(&d, stream_test_noop, nil), .None)
	testing.expect_value(t, w.listen(w.source(&s2), &d, &model, stream_test_callback, batch = 2), .Capacity)
	testing.expect_value(t, w.dispatcher_close(&d, true), .Busy)
	testing.expect_value(t, w.stream_destroy(&s), .Busy)
	testing.expect_value(t, w.close_stream(&s), .None)
	pump_one_batch(t, &d)
	testing.expect_value(t, w.dispatcher_close(&d, true), .None)
	testing.expect_value(t, w.stream_destroy(&s), .None)
	testing.expect_value(t, w.close_stream(&s2), .None)
	testing.expect_value(t, w.stream_destroy(&s2), .None)
	testing.expect_value(t, w.close_stream(&zero), .None)
	testing.expect_value(t, w.stream_destroy(&zero), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}
