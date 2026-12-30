package consumer

import w "../.."
import "core:testing"

Capture_State :: struct { scale: int }
Capture_Model :: struct { calls, value: int, err: w.Error }
Capture_On :: struct { model: ^Capture_Model, add: int }
Capture_Run :: struct { d: ^w.Dispatcher, model: ^Capture_Model, add, value: int, future_err: w.Error }

capture_callback :: proc(c: Capture_On, value: int, err: w.Error) {
	c.model.calls += 1
	c.model.value = c.add + value
	c.model.err = err
}

capture_on_app :: proc(args: Capture_Run) -> w.Error {
	cap := Capture_On{args.model, args.add}
	e := w.then_on(w.ready_future(args.value, args.future_err), args.d, cap, capture_callback)
	cap.add = 900
	return e
}

capture_bound_app :: proc(args: Capture_Run) -> w.Error {
	c := Capture_State{3}
	bound := w.capture(w.ready_future(14), c)
	c.scale = 0
	scaled := bound->then(proc(x: Capture_State, n: int) -> (int, w.Error) { return x.scale * n, .None })
	id := w.capture(scaled, w.Unit{})->then(proc(_: w.Unit, n: int) -> (int, w.Error) { return n, .None })
	return w.capture(id, Capture_On{model = args.model})->then_on(args.d, capture_callback)
}

capture_scale :: proc(c: Capture_State, v: int) -> (string, w.Error) {
	if v * c.scale != 42 { return "wrong", .Invalid }
	return "scaled", .None
}
capture_unit :: proc(c: int, _: w.Unit) -> (int, w.Error) { return c, .None }

@(test)
capture_then_type_change_and_unit :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(proc() -> w.Error {
		r := w.then(w.ready_future(14), Capture_State{3}, capture_scale)->await() or_return
		u := w.then(w.ready_future(w.Unit{}), 19, capture_unit)->await() or_return
		return .None if r == "scaled" && u == 19 else .Invalid
	}), w.Error.None)
}

@(test)
capture_then_on_capacity_and_bound :: proc(t: ^testing.T) {
	d: w.Dispatcher
	model: Capture_Model
	testing.expect(t, w.dispatcher_init(&d, 2) == .None && w.dispatcher_attach(&d) == .None)
	for c in ([2]struct{add, val: int, err: w.Error, want_calls, want_val: int}{{5, 7, .IO, 1, 12}, {11, 31, .None, 2, 42}}) {
		testing.expect_value(t, w.run_with_data(capture_on_app, Capture_Run{&d, &model, c.add, c.val, c.err}), .None)
		testing.expect_value(t, model.calls, c.want_calls - 1)
		pump_one_batch(t, &d)
		testing.expect(t, model.calls == c.want_calls && model.value == c.want_val && model.err == c.err)
	}
	testing.expect(t, w.dispatcher_close(&d) == .None && w.dispatcher_destroy(&d) == .None)

	testing.expect(t, w.dispatcher_init(&d, 1) == .None && w.dispatcher_attach(&d) == .None)
	testing.expect_value(t, w.dispatcher_post(&d, proc(_: rawptr) {}, nil), .None)
	testing.expect_value(t, w.run_with_data(proc(d: ^w.Dispatcher) -> w.Error {
		f := w.ready_future(23)
		if w.then_on(f, d, 1, proc(_: int, _: int, _: w.Error) {}) != .Capacity { return .Invalid }
		v, e := f->await()
		return .None if e == .None && v == 23 else .Invalid
	}, &d), .None)
	pump_one_batch(t, &d)
	testing.expect(t, w.dispatcher_close(&d) == .None && w.dispatcher_destroy(&d) == .None)

	model = {}
	testing.expect(t, w.dispatcher_init(&d, 1) == .None && w.dispatcher_attach(&d) == .None)
	args := Capture_Run{d = &d, model = &model}
	testing.expect_value(t, w.run_with_data(capture_bound_app, args), .None)
	testing.expect_value(t, model.calls, 0)
	pump_one_batch(t, &d)
	testing.expect_value(t, model.value, 42)
	testing.expect_value(t, w.run_with_data(capture_bound_app, args), .None)
	testing.expect(t, w.dispatcher_close(&d, true) == .None && w.dispatcher_destroy(&d) == .None && model.calls == 1)
}
