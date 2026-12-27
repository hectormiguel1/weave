// Standalone demo of a UI-thread host driving a Weave runtime on a native thread.
//
//   odin run examples/host_loop        (or: odin build examples/host_loop)
//
// The main thread owns a Dispatcher and pumps it. It feeds a bounded Chan(Job)
// with chan_try_send, retrying on Busy. A native thread runs w.run, which
// spawns overlapping async -> then_on jobs. Each completion is delivered to
// the main thread, where the observer prints it. Nothing touches the network.
package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:time"

import w "../.."
import host "host"

// The observer runs on the UI thread, inside dispatcher_pump.
observe :: proc(_: rawptr, id, value: int, err: w.Error) {
	if id < 4 || id % 8 == 0 {
		fmt.printfln("    completion job=%2d value=%3d err=%v (delivered on UI thread)", id, value, err)
	}
}

Case :: struct {
	name:   string,
	config: host.Config,
}

cases := [?]Case{
	{
		name = "overlap, small dispatcher (Capacity retries)",
		config = host.Config{
			workers = 4, jobs = 24, channel_capacity = 4, dispatch_capacity = 3,
			work_duration = 5 * time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
			observe = observe,
		},
	},
	{
		name = "backpressure: slow receiver, capacity 1 (Busy retries)",
		config = host.Config{
			workers = 2, jobs = 16, channel_capacity = 1, dispatch_capacity = 8,
			receive_delay = 2 * time.Millisecond, work_duration = 1 * time.Millisecond,
			timeout = 10 * time.Second, grace = time.Second,
		},
	},
	{
		name = "repeated startup and teardown (third session)",
		config = host.Config{
			workers = 3, jobs = 6, channel_capacity = 2, dispatch_capacity = 2,
			work_duration = 2 * time.Millisecond, timeout = 10 * time.Second, grace = time.Second,
		},
	},
}

main :: proc() {
	ui := sync.current_thread_id()
	fmt.printfln("UI thread: %d (the thread that calls host.run and pumps the Dispatcher)", ui)

	failed := false
	for c, index in cases {
		fmt.printfln("\n== session %d: %s", index+1, c.name)
		start := time.tick_now()
		report, err := host.run(c.config)
		elapsed := time.tick_since(start)
		defer host.destroy_report(&report)

		fmt.printfln("  jobs=%d submitted=%d busy_retries=%d", report.jobs, report.submitted, report.busy_retries)
		fmt.printfln("  delivered=%d (with error %d) failed=%d unsubmitted=%d", report.delivered, report.delivered_with_error, report.failed, report.unsubmitted)
		fmt.printfln("  work ran on %d OS threads, max jobs in flight at once=%d", report.work_threads, report.max_in_flight)
		fmt.printfln("  callbacks off UI thread=%d, work on UI thread=%d, duplicates=%d", report.callbacks_off_main, report.work_on_main, report.duplicate_deliveries)
		fmt.printfln("  run error=%v, shutdown=%v, elapsed=%.1f ms", report.run_error, err, time.duration_milliseconds(elapsed))

		if msg := host.verify(report); err != .None || msg != "" {
			fmt.eprintfln("  FAILED: %s (session error %v)", msg, err)
			failed = true
		} else {
			fmt.println("  verified: every job completed exactly once, on the UI thread")
		}
	}

	if failed { os.exit(1) }
}
