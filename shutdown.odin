package weave

import "core:time"
import "core:sync"

// request_shutdown marks the runtime root and all of its descendants cancelled.
// It is safe to call from a host thread or from a task in any runtime. Cancellation
// wakes interruptible waits; running code and non-interruptible pool jobs keep their
// stacks until they return cooperatively. The root run result is the root task's
// ordinary result: it is .Cancelled only when the root returns that error (usually
// after an interruptible operation or check_cancel observes cancellation).
request_shutdown :: proc(runtime_id: u64) -> Error {

	if runtime_id == 0 { return .Invalid_Future }
	root := Task_Token{runtime = runtime_id, slot = 1, generation = 1}
	return task_cancel(root)
}

// wait_shutdown_until waits for the runtime to leave the registry. `deadline_ns`
// is an absolute deadline from deadline_after/deadline_now_ns; zero is invalid.
// This host-only function refuses calls from any Weave task or worker, and never
// holds a runtime pointer between registry checks. On timeout the runtime may still
// be running; inspect it with runtime_snapshot. It never kills workers or frees stacks.
wait_shutdown_until :: proc(runtime_id: u64, deadline_ns: i64) -> Error {
	if runtime_id == 0 || deadline_ns == 0 { return .Invalid }
	if tls_runtime != nil { return .Invalid }
	for {
		// Sample time before the lookup so a retirement at the deadline wins.
		now := deadline_now_ns()
		{
			sync.guard(&scheduler_registry_mutex)
			if scheduler_find_locked(runtime_id) == nil { return .None }
		}
		if now >= deadline_ns { return .Deadline }
		time.sleep(time.Duration(min(deadline_ns-now, i64(time.Millisecond))))
	}
}
