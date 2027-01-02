#+test
// Tests for the UI-thread host in examples/host_loop/host.
//
// Run from the repository root. Each test keeps its state on its own stack or
// heap, so the runner may use any thread count:
//   odin test tests/host_loop -define:ODIN_TEST_THREADS=16
package host_loop_test

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import host "../../examples/host_loop/host"
import w "../.."

// Per-test observer state, passed through Config.observe_data. Nothing is shared
// between tests, so tests may run on any number of threads.
Observed :: struct {
	ui_thread: int,
	calls:     int,
	off_ui:    int,
	seen:      [16]int,
}

observe :: proc(data: rawptr, id, value: int, err: w.Error) {
	o := (^Observed)(data)
	o.calls += 1
	if sync.current_thread_id() != o.ui_thread { o.off_ui += 1 }
	if id >= 0 && id < len(o.seen) { o.seen[id] += 1 }
}

@(test)
test_exactly_once_on_ui_thread_with_overlap :: proc(t: ^testing.T) {
	obs := Observed{ui_thread = sync.current_thread_id()}
	report, err := host.run(host.Config{
		workers = 4, jobs = 16, channel_capacity = 2, dispatch_capacity = 3,
		work_duration = 5 * time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
		observe = observe, observe_data = &obs,
	})
	defer host.destroy_report(&report)

	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, report.delivered, 16)
	testing.expect_value(t, report.failed, 0)
	testing.expect_value(t, report.unsubmitted, 0)
	testing.expect_value(t, report.ui_thread, obs.ui_thread)
	testing.expect_value(t, obs.off_ui, 0)
	testing.expect_value(t, obs.calls, 16)
	for i in 0..<16 {
		testing.expectf(t, obs.seen[i] == 1, "job %d observed %d times", i, obs.seen[i])
	}
	testing.expect(t, report.max_in_flight >= 2, "jobs 0 and 1 did not overlap")
	testing.expect(t, report.work_threads >= 1, "no worker thread recorded")
	testing.expectf(t, host.verify(report) == "", "verify: %s", host.verify(report))
}

@(test)
test_busy_backpressure_delivers_everything :: proc(t: ^testing.T) {
	report, err := host.run(host.Config{
		workers = 2, jobs = 16, channel_capacity = 1, dispatch_capacity = 8,
		receive_delay = 2 * time.Millisecond, work_duration = time.Millisecond,
		timeout = 10 * time.Second, grace = time.Second,
	})
	defer host.destroy_report(&report)

	testing.expect_value(t, err, w.Error.None)
	testing.expect(t, report.busy_retries > 0, "a capacity-1 channel with a slow receiver never returned Busy")
	testing.expect_value(t, report.submitted, 16)
	testing.expect_value(t, report.delivered, 16)
	testing.expectf(t, host.verify(report) == "", "verify: %s", host.verify(report))
}

@(test)
test_repeated_startup_and_teardown :: proc(t: ^testing.T) {
	for round in 0..<12 {
		jobs := 1 + round%7
		cfg := host.Config{
			workers = 1 + round%3, jobs = jobs, channel_capacity = 1 + round%2,
			dispatch_capacity = 1 + round%4, work_duration = time.Duration(round%3) * time.Millisecond,
			timeout = 10 * time.Second, grace = time.Second,
		}
		report, err := host.run(cfg)
		testing.expectf(t, err == .None, "round %d: err %v", round, err)
		testing.expectf(t, report.delivered == jobs, "round %d: delivered %d of %d", round, report.delivered, jobs)
		testing.expectf(t, host.verify(report) == "", "round %d: verify: %s", round, host.verify(report))
		host.destroy_report(&report)
	}
}

@(test)
test_deadline_aborts_and_shuts_down_boundedly :: proc(t: ^testing.T) {
	start := time.tick_now()
	report, err := host.run(host.Config{
		workers = 2, jobs = 6, channel_capacity = 2, dispatch_capacity = 2,
		work_duration = 5 * time.Second, timeout = 30 * time.Millisecond, grace = 2 * time.Second,
	})
	defer host.destroy_report(&report)
	elapsed := time.tick_since(start)

	testing.expect_value(t, err, w.Error.Deadline)
	testing.expect(t, report.timed_out, "deadline did not mark the report as timed out")
	testing.expect_value(t, report.unaccounted, 0)
	testing.expectf(t, host.verify(report) == "", "verify: %s", host.verify(report))
	// Aborted work returns within about a millisecond, so shutdown must not wait out the 5 s body.
	testing.expectf(t, elapsed < 2*time.Second, "shutdown took %v", elapsed)
}

// Task slots are exhausted, so some spawns and async launches fail. Failed
// launches must be reported as failures, never delivered as zero values.
@(test)
test_launch_failures_are_reported_not_delivered :: proc(t: ^testing.T) {
	obs := Observed{ui_thread = sync.current_thread_id()}
	report, err := host.run(host.Config{
		workers = 2, max_tasks = 3, jobs = 8, channel_capacity = 2, dispatch_capacity = 2,
		work_duration = time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
		observe = observe, observe_data = &obs,
	})
	defer host.destroy_report(&report)

	if !testing.expect_value(t, err, w.Error.None) do return
	testing.expect_value(t, report.run_error, w.Error.None)
	testing.expect(t, report.failed > 0, "task slots were not exhausted; the launch-failure path was not exercised")
	testing.expect_value(t, obs.calls, report.delivered)
	testing.expect_value(t, obs.off_ui, 0)
	testing.expectf(t, host.verify(report) == "", "verify: %s", host.verify(report))
	for i in 0..<8 {
		if report.outcomes[i].state == .Failed {
			testing.expectf(t, report.outcomes[i].err != .None, "job %d failed without an error", i)
		}
	}
}

@(test)
test_invalid_configs_are_rejected_without_starting :: proc(t: ^testing.T) {
	base := host.Config{workers = 2, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second}
	bad := [?]host.Config{
		{workers = 0, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second},
		{workers = 65, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second},
		{workers = 2, jobs = 0, channel_capacity = 1, dispatch_capacity = 1, timeout = time.Second},
		{workers = 2, jobs = 2, channel_capacity = 0, dispatch_capacity = 1, timeout = time.Second},
		{workers = 2, jobs = 2, channel_capacity = 1, dispatch_capacity = 0, timeout = time.Second},
		{workers = 2, jobs = 2, channel_capacity = 1, dispatch_capacity = 1, timeout = 0},
	}
	for c, i in bad {
		report, err := host.run(c)
		testing.expectf(t, err == .Invalid, "config %d: err %v", i, err)
		testing.expectf(t, report.outcomes == nil, "config %d: started a session", i)
	}
	// The valid base config still works after the rejections.
	report, err := host.run(base)
	defer host.destroy_report(&report)
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, report.delivered, 2)
}

Concurrent_Result :: struct {
	err:    w.Error,
	report: host.Report,
	ui_ok:  bool,
}

concurrent_session :: proc(data: rawptr) {
	res := (^Concurrent_Result)(data)
	res.report, res.err = host.run(host.Config{
		workers = 2, jobs = 8, channel_capacity = 2, dispatch_capacity = 4,
		work_duration = 2 * time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
	})
	res.ui_ok = res.report.ui_thread == sync.current_thread_id()
}

@(test)
test_two_hosts_run_concurrently :: proc(t: ^testing.T) {
	results: [2]Concurrent_Result
	threads: [2]^thread.Thread
	for i in 0..<2 {
		threads[i] = thread.create_and_start_with_data(&results[i], concurrent_session, context)
	}
	for i in 0..<2 { thread.join(threads[i]); thread.destroy(threads[i]) }
	for i in 0..<2 {
		testing.expectf(t, results[i].err == .None, "host %d: err %v", i, results[i].err)
		testing.expectf(t, results[i].ui_ok, "host %d: UI thread mismatch", i)
		testing.expectf(t, host.verify(results[i].report) == "", "host %d: verify: %s", i, host.verify(results[i].report))
		host.destroy_report(&results[i].report)
	}
}
