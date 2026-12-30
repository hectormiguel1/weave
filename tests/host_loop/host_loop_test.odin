// Tests for examples/host_loop/host. Run with -define:ODIN_TEST_THREADS=16.
package host_loop_test

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import host "../../examples/host_loop/host"
import w "../.."

Observed :: struct { ui_thread, calls, off_ui: int, seen: [16]int }

observe :: proc(data: rawptr, id, _: int, _: w.Error) {
	o := (^Observed)(data)
	o.calls += 1
	if sync.current_thread_id() != o.ui_thread { o.off_ui += 1 }
	if id >= 0 && id < len(o.seen) { o.seen[id] += 1 }
}

check_report :: proc(t: ^testing.T, r: host.Report, loc := #caller_location) {
	v := host.verify(r)
	testing.expectf(t, v == "", "verify: %s", v, loc = loc)
}

@(test)
test_host_loop_delivery_backpressure_and_cycles :: proc(t: ^testing.T) {
	obs := Observed{ui_thread = sync.current_thread_id()}
	r1, e1 := host.run({
		workers = 4, jobs = 16, channel_capacity = 2, dispatch_capacity = 3,
		work_duration = 5 * time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
		observe = observe, observe_data = &obs,
	})
	defer host.destroy_report(&r1)
	testing.expect(t, e1 == .None && r1.delivered == 16 && r1.failed == 0 && r1.unsubmitted == 0 &&
		r1.ui_thread == obs.ui_thread && obs.off_ui == 0 && obs.calls == 16 &&
		r1.max_in_flight >= 2 && r1.work_threads >= 1)
	for c in obs.seen { testing.expect_value(t, c, 1) }
	check_report(t, r1)

	r2, e2 := host.run({
		workers = 2, jobs = 16, channel_capacity = 1, dispatch_capacity = 8,
		receive_delay = 2 * time.Millisecond, work_duration = time.Millisecond,
		timeout = 10 * time.Second, grace = time.Second,
	})
	defer host.destroy_report(&r2)
	testing.expect(t, e2 == .None && r2.busy_retries > 0 && r2.submitted == 16 && r2.delivered == 16)
	check_report(t, r2)

	for round in 0..<12 {
		jobs := 1 + round % 7
		r, e := host.run({
			workers = 1 + round % 3, jobs = jobs, channel_capacity = 1 + round % 2,
			dispatch_capacity = 1 + round % 4, work_duration = time.Duration(round % 3) * time.Millisecond,
			timeout = 10 * time.Second, grace = time.Second,
		})
		testing.expect(t, e == .None && r.delivered == jobs)
		check_report(t, r)
		host.destroy_report(&r)
	}
}

@(test)
test_host_loop_deadline_failures_invalid_and_concurrent :: proc(t: ^testing.T) {
	start := time.tick_now()
	rd, ed := host.run({
		workers = 2, jobs = 6, channel_capacity = 2, dispatch_capacity = 2,
		work_duration = 5 * time.Second, timeout = 30 * time.Millisecond, grace = 2 * time.Second,
	})
	defer host.destroy_report(&rd)
	testing.expect(t, ed == .Deadline && rd.timed_out && rd.unaccounted == 0 && time.tick_since(start) < 2 * time.Second)
	check_report(t, rd)

	obs := Observed{ui_thread = sync.current_thread_id()}
	rf, ef := host.run({
		workers = 2, max_tasks = 3, jobs = 8, channel_capacity = 2, dispatch_capacity = 2,
		work_duration = time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
		observe = observe, observe_data = &obs,
	})
	defer host.destroy_report(&rf)
	if !testing.expect_value(t, ef, w.Error.None) { return }
	testing.expect(t, rf.run_error == .None && rf.failed > 0 && obs.calls == rf.delivered && obs.off_ui == 0)
	check_report(t, rf)
	for o in rf.outcomes {
		if o.state == .Failed { testing.expect(t, o.err != .None) }
	}

	base := host.Config{workers = 2, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second}
	bad := [?]host.Config{
		{workers = 0, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second},
		{workers = 65, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second},
		{workers = 2, jobs = 0, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second},
		{workers = 2, jobs = 2, channel_capacity = 0, dispatch_capacity = 1, timeout = time.Second},
		{workers = 2, jobs = 2, channel_capacity = 1, dispatch_capacity = 0, timeout = time.Second},
		{workers = 2, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = 0},
	}
	for c in bad {
		r, e := host.run(c)
		testing.expect(t, e == .Invalid && r.outcomes == nil)
	}
	rv, ev := host.run(base)
	defer host.destroy_report(&rv)
	testing.expect(t, ev == .None && rv.delivered == 2)

	Res :: struct { err: w.Error, report: host.Report, ui_ok: bool }
	results: [2]Res
	threads: [2]^thread.Thread
	for i in 0..<2 {
		threads[i] = thread.create_and_start_with_data(&results[i], proc(data: rawptr) {
			res := (^Res)(data)
			res.report, res.err = host.run({
				workers = 2, jobs = 8, channel_capacity = 2, dispatch_capacity = 4,
				work_duration = 2 * time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
			})
			res.ui_ok = res.report.ui_thread == sync.current_thread_id()
		}, context)
	}
	for th in threads { thread.join(th); thread.destroy(th) }
	for &r in results {
		testing.expect(t, r.err == .None && r.ui_ok)
		check_report(t, r.report)
		host.destroy_report(&r.report)
	}
}
