#+test
package consumer

import w "../.."
import "core:testing"

Capture_State :: struct { scale: int }
Capture_Model :: struct { calls: int, value: int, err: w.Error }
Capture_On :: struct { model: ^Capture_Model, add: int }
Capture_Run :: struct { d: ^w.Dispatcher, model: ^Capture_Model, add, value: int, future_err: w.Error }

capture_scale :: proc(c: Capture_State, value: int) -> (string, w.Error) {
	if value*c.scale != 42 { return "wrong", .Invalid }
	return "scaled", .None
}

capture_unit :: proc(c: int, _: w.Unit) -> (int, w.Error) { return c, .None }

capture_callback :: proc(c: Capture_On, value: int, err: w.Error) {
	c.model.calls += 1
	c.model.value = c.add + value
	c.model.err = err
}

capture_app :: proc() -> w.Error {
	c := Capture_State{scale = 3}
	transform := capture_scale
	result := w.then(w.ready_future(14), c, transform)->await() or_return
	if result != "scaled" { return .Invalid }
	unit_result := w.then(w.ready_future(w.Unit{}), 19, capture_unit)->await() or_return
	if unit_result != 19 { return .Invalid }
	return .None
}

capture_on_app :: proc(args: Capture_Run) -> w.Error {
	copy := Capture_On{model = args.model, add = args.add}
	f := w.ready_future(args.value, args.future_err)
	e := w.then_on(f, args.d, copy, capture_callback)
	copy.add = 900
	return e
}

capture_capacity_app :: proc(d: ^w.Dispatcher) -> w.Error {
	f := w.ready_future(23)
	if e := w.then_on(f, d, 1, proc(_: int, _: int, _: w.Error) {}); e != .Capacity { return .Invalid }
	value, await_err := f->await()
	if await_err != .None || value != 23 { return .Invalid }
	return .None
}

@(test)
capture_then_type_change_and_unit :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(capture_app), w.Error.None)
}

@(test)
capture_then_on_pumps_and_delivers_error :: proc(t: ^testing.T) {
	d: w.Dispatcher
	model := Capture_Model{}
	testing.expect_value(t, w.dispatcher_init(&d, 2), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	err := w.run_with_data(capture_on_app, Capture_Run{d = &d, model = &model, add = 5, value = 7, future_err = .IO})
	testing.expect_value(t, err, .None)
	testing.expect_value(t, model.calls, 0)
	run, pump_err := w.dispatcher_pump(&d, 1)
	testing.expect_value(t, pump_err, .None)
	testing.expect_value(t, run, 1)
	testing.expect_value(t, model.calls, 1)
	testing.expect_value(t, model.value, 12)
	testing.expect_value(t, model.err, .IO)
	// A second delivery checks the captured value and updates the model only
	// when the attached thread pumps the dispatcher.
	err = w.run_with_data(capture_on_app, Capture_Run{d = &d, model = &model, add = 11, value = 31})
	testing.expect_value(t, err, .None)
	testing.expect_value(t, model.calls, 1)
	run, pump_err = w.dispatcher_pump(&d, 1)
	testing.expect_value(t, pump_err, .None)
	testing.expect_value(t, run, 1)
	testing.expect_value(t, model.calls, 2)
	testing.expect_value(t, model.value, 42)
	testing.expect_value(t, model.err, .None)
	testing.expect_value(t, w.dispatcher_close(&d), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}

@(test)
capture_then_on_capacity_preserves_future :: proc(t: ^testing.T) {
	d: w.Dispatcher
	testing.expect_value(t, w.dispatcher_init(&d, 1), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	testing.expect_value(t, w.dispatcher_post(&d, proc(_: rawptr) {}, nil), .None)
	err := w.run_with_data(capture_capacity_app, &d)
	testing.expect_value(t, err, .None)
	run, pump_err := w.dispatcher_pump(&d, 1)
	testing.expect_value(t, pump_err, .None)
	testing.expect_value(t, run, 1)
	testing.expect_value(t, w.dispatcher_close(&d), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
}

capture_bound_app :: proc(args: Capture_Run) -> w.Error {
	c := Capture_State{scale = 3}
	bound := w.capture(w.ready_future(14), c)
	c.scale = 0
	scaled := bound->then(proc(x: Capture_State, n: int) -> (int, w.Error) {
		return x.scale * n, .None
	})
	identity := w.capture(scaled, w.Unit{})->then(proc(_: w.Unit, n: int) -> (int, w.Error) {
		return n, .None
	})
	return w.capture(identity, Capture_On{model = args.model})->then_on(args.d, capture_callback)
}

@(test)
capture_bound_future_chains_and_discards :: proc(t: ^testing.T) {
	d: w.Dispatcher
	model: Capture_Model
	testing.expect_value(t, w.dispatcher_init(&d, 1), .None)
	testing.expect_value(t, w.dispatcher_attach(&d), .None)
	args := Capture_Run{d = &d, model = &model}
	testing.expect_value(t, w.run_with_data(capture_bound_app, args), .None)
	testing.expect_value(t, model.calls, 0)
	pump_one_batch(t, &d)
	testing.expect_value(t, model.value, 42)
	testing.expect_value(t, w.run_with_data(capture_bound_app, args), .None)
	testing.expect_value(t, w.dispatcher_close(&d, true), .None)
	testing.expect_value(t, w.dispatcher_destroy(&d), .None)
	testing.expect_value(t, model.calls, 1)
}
