#+test
package weave

import "core:sync"
import "core:testing"
import "core:thread"

// Bounded host-loop regression with max_count=1. Covers ordinary posts,
// plain and captured completions, two streams, wake on empty only, a time
// budget with idle steps, owner-thread pumping, and idle-close shutdown.


Host_Budget_Post :: struct {
	values: ^[dynamic]int,
	value:  int,
}
host_budget_post_thread: int

host_budget_call :: proc(data: rawptr) {
	d := (^Host_Budget_Post)(data)
	host_budget_post_thread = sync.current_thread_id()
	append(d.values, d.value)
}

host_budget_wake :: proc(data: rawptr) {
	sync.atomic_add(cast(^int)data, 1)
}

host_budget_plain_calls, host_budget_plain_value: int
host_budget_plain_err: Error
host_budget_plain_thread: int

host_budget_plain_cb :: proc(value: int, err: Error) {
	host_budget_plain_calls += 1
	host_budget_plain_value = value
	host_budget_plain_err = err
	host_budget_plain_thread = sync.current_thread_id()
}

Host_Budget_Model :: struct {
	calls, value: int,
	err:          Error,
}
Host_Budget_Capture :: struct {
	model: ^Host_Budget_Model,
	add:   int,
}

host_budget_captured_cb :: proc(c: Host_Budget_Capture, value: int, err: Error) {
	c.model.calls += 1
	c.model.value = c.add + value
	c.model.err = err
}

host_budget_plain_app :: proc(d: ^Dispatcher) -> Error {
	f := ready_future(21)
	return then_on(f, d, host_budget_plain_cb)
}

Host_Budget_Captured_Args :: struct {
	d:           ^Dispatcher,
	model:       ^Host_Budget_Model,
	add, value: int,
}

host_budget_captured_app :: proc(args: Host_Budget_Captured_Args) -> Error {
	f := ready_future(args.value)
	cap := Host_Budget_Capture{model = args.model, add = args.add}
	err := then_on(f, args.d, cap, host_budget_captured_cb)
	cap.add = 900
	return err
}

Host_Budget_Stream_Model :: struct {
	values: [dynamic]int,
}

host_budget_stream_cb :: proc(model: ^Host_Budget_Stream_Model, value: int) {
	append(&model.values, value)
}

@(test)
host_budget_max_count_one :: proc(t: ^testing.T) {
	sync.guard(&run_lock)
	host_budget_plain_calls, host_budget_plain_value, host_budget_plain_err = 0, 0, .None
	host_budget_plain_thread, host_budget_post_thread = 0, 0

	d: Dispatcher
	wakes := 0
	testing.expect_value(t, dispatcher_init(&d, 8, host_budget_wake, rawptr(&wakes)), .None)
	testing.expect_value(t, dispatcher_attach(&d), .None)
	owner := sync.current_thread_id()

	Probe :: struct { d: ^Dispatcher, err: Error }
	probe := Probe{d = &d}
	worker := thread.create_and_start_with_data(&probe, proc(data: rawptr) {
		p := cast(^Probe)data
		_, p.err = dispatcher_pump(p.d, 1)
	})
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, probe.err, Error.Invalid)

	values: [dynamic]int
	defer delete(values)
	a := Host_Budget_Post{&values, 1}
	b := Host_Budget_Post{&values, 2}
	testing.expect_value(t, dispatcher_post(&d, host_budget_call, rawptr(&a)), .None)
	testing.expect_value(t, dispatcher_post(&d, host_budget_call, rawptr(&b)), .None)
	testing.expect_value(t, wakes, 1)

	ran, err := dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
	testing.expect_value(t, host_budget_post_thread, owner)

	c := Host_Budget_Post{&values, 3}
	testing.expect_value(t, dispatcher_post(&d, host_budget_call, rawptr(&c)), .None)
	testing.expect_value(t, wakes, 1)

	ran, err = dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
	ran, err = dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
	testing.expect_value(t, len(values), 3)
	testing.expect_value(t, values[0], 1)
	testing.expect_value(t, values[1], 2)
	testing.expect_value(t, values[2], 3)

	ran, err = dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 0)

	e := Host_Budget_Post{&values, 4}
	testing.expect_value(t, dispatcher_post(&d, host_budget_call, rawptr(&e)), .None)
	testing.expect_value(t, wakes, 2)
	ran, err = dispatcher_pump(&d, 1, i64(1))
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
	ran, err = dispatcher_pump(&d, 1, i64(1000))
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 0)

	testing.expect_value(
		t,
		run_with_data(host_budget_plain_app, &d, Options{workers = 1, max_tasks = 16}),
		.None,
	)
	testing.expect_value(t, wakes, 3)
	testing.expect_value(t, host_budget_plain_calls, 0)
	ran, err = dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
	testing.expect_value(t, host_budget_plain_calls, 1)
	testing.expect_value(t, host_budget_plain_value, 21)
	testing.expect_value(t, host_budget_plain_err, .None)
	testing.expect_value(t, host_budget_plain_thread, owner)

	cmodel := Host_Budget_Model{}
	cargs := Host_Budget_Captured_Args{d = &d, model = &cmodel, add = 5, value = 7}
	testing.expect_value(
		t,
		run_with_data(host_budget_captured_app, cargs, Options{workers = 1, max_tasks = 16}),
		.None,
	)
	testing.expect_value(t, wakes, 4)
	ran, err = dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 1)
	testing.expect_value(t, cmodel.calls, 1)
	testing.expect_value(t, cmodel.value, 12)
	testing.expect_value(t, cmodel.err, .None)

	s1, s1err := stream_make(int, 2)
	testing.expect_value(t, s1err, .None)
	s2, s2err := stream_make(int, 2)
	testing.expect_value(t, s2err, .None)
	m1 := Host_Budget_Stream_Model{}
	defer delete(m1.values)
	m2 := Host_Budget_Stream_Model{}
	defer delete(m2.values)
	testing.expect_value(t, listen(source(&s1), &d, &m1, host_budget_stream_cb, batch = 1), .None)
	testing.expect_value(t, listen(source(&s2), &d, &m2, host_budget_stream_cb, batch = 1), .None)
	testing.expect_value(t, wakes, 4)
	testing.expect_value(t, try_emit(sink(&s1), 11), .None)
	testing.expect_value(t, try_emit(sink(&s2), 22), .None)
	testing.expect_value(t, wakes, 5)

	// Two completions and an ordinary post join the backlog without waking it again.
	testing.expect_value(t, dispatcher_post(&d, host_budget_call, rawptr(&a)), .None)
	testing.expect_value(t, run_with_data(host_budget_plain_app, &d, Options{workers = 1, max_tasks = 16}), .None)
	testing.expect_value(t, run_with_data(host_budget_captured_app, cargs, Options{workers = 1, max_tasks = 16}), .None)
	testing.expect_value(t, wakes, 5)
	for _ in 0..<5 {
		ran, err = dispatcher_pump(&d, 1)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, ran, 1)
	}
	testing.expect_value(t, host_budget_plain_calls, 2)
	testing.expect_value(t, cmodel.calls, 2)
	testing.expect_value(t, len(values), 5)
	testing.expect_value(t, len(m1.values), 1)
	testing.expect_value(t, m1.values[0], 11)
	testing.expect_value(t, len(m2.values), 1)
	testing.expect_value(t, m2.values[0], 22)

	ran, err = dispatcher_pump(&d, 1)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, ran, 0)

	testing.expect_value(t, close_stream(&s1), .None)
	testing.expect_value(t, close_stream(&s2), .None)
	testing.expect_value(t, wakes, 7)
	testing.expect_value(t, stream_destroy(&s1), .None)
	testing.expect_value(t, stream_destroy(&s2), .None)
	testing.expect_value(t, dispatcher_close(&d), .None)
	testing.expect_value(t, dispatcher_destroy(&d), .None)
	testing.expect_value(t, dispatcher_post(&d, host_budget_call, nil), .Closed)
}
