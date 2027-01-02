#+test
#+build windows amd64

package weave

import "core:testing"
import "core:time"

Windows_Fiber_Probe :: struct {
	seed: u64,
	checksum: u64,
	worker: int,
	stable: bool,
}

windows_fiber_checksum :: proc(seed: u64, rounds: int) -> u64 {
	value := seed
	for i in 0..<rounds {
		value = value * 6364136223846793005 + u64(i + 1442695040888963407)
	}
	return value
}

windows_fiber_task :: proc(data: rawptr) -> Error {
	probe := (^Windows_Fiber_Probe)(data)
	owner := current_worker()
	temp_owner := context.temp_allocator.data
	value := probe.seed
	for i in 0..<64 {
		value = value * 6364136223846793005 + u64(i + 1442695040888963407)
		yield()
		if current_worker() != owner || context.temp_allocator.data != temp_owner {
			return .Invalid
		}
	}
	if err := sleep(time.Millisecond); err != .None { return err }
	probe.checksum = value
	probe.worker = current_worker()
	probe.stable = current_worker() == owner && context.temp_allocator.data == temp_owner
	return .None
}

windows_fiber_app :: proc() -> Error {
	probes := [2]Windows_Fiber_Probe{
		{seed = 1, worker = -1},
		{seed = 0x12345678, worker = -1},
	}
	first, err := task_submit(windows_fiber_task, rawptr(&probes[0]))
	if err != .None { return err }
	second: Task_Token
	second, err = task_submit(windows_fiber_task, rawptr(&probes[1]))
	if err != .None { _ = task_cancel(first); _ = task_join(first, false); _ = task_release(first); return err }
	if err = task_join(first, false); err != .None { return err }
	if err = task_join(second, false); err != .None { return err }
	if err = task_release(first); err != .None { return err }
	if err = task_release(second); err != .None { return err }
	for probe in probes {
		if probe.worker != 0 || !probe.stable || probe.checksum != windows_fiber_checksum(probe.seed, 64) {
			return .Invalid
		}
	}
	return .None
}

@(test)
windows_scheduler_creates_resumes_and_tears_down_native_fibers :: proc(t: ^testing.T) {
	// Repeated runs exercise ConvertThreadToFiberEx and ConvertFiberToThread on
	// fresh worker threads, including task fibers suspended by yield and sleep.
	for _ in 0..<2 {
		err := run(windows_fiber_app, Options{workers = 1, max_tasks = 8})
		testing.expect_value(t, err, Error.None)
	}
}
