package weave

import "core:sync"
import "core:testing"

Integration_Probe :: struct {
	lock: sync.Mutex,
	parked: bool,
	parent_wait: Wait_Token,
}

integration_churn_task :: proc(value: int) -> int {
	yield()
	return value
}

integration_pool_task :: proc(value: int) -> int { return value * 2 }

integration_park_task :: proc(probe: ^Integration_Probe) -> int {
	wait, err := wait_begin(current_task())
	if err != .None { return -1 }
	sync.lock(&probe.lock)
	probe.parked = true
	parent_wait := probe.parent_wait
	sync.unlock(&probe.lock)
	_ = wait_wake(parent_wait, .None)
	result := wait_park(wait)
	if result == .Cancelled { return 1 }
	return 0
}

integration_churn_app :: proc() -> Error {
	for i in 0..<128 {
		future := async(integration_churn_task, i)
		alias := future
		value, err := await(future)
		if err != .None { return err }
		if value != i { return .Invalid }
		_, stale_err := await(alias)
		if stale_err != .Invalid_Future { return .Invalid_Future }
	}
	pooled, pool_err := cpu(integration_pool_task, 21)
	if pool_err != .None { return pool_err }
	if pooled != 42 { return .Invalid }
	return .None
}

integration_cancel_app :: proc() -> Error {
	probe: Integration_Probe
	parent_wait, wait_err := wait_begin(current_task())
	if wait_err != .None { return wait_err }
	probe.parent_wait = parent_wait
	future := async(integration_park_task, &probe)
	if future.failed { wait_abort(parent_wait); return future.ready_error }
	// The child wakes this registration immediately before it parks itself.
	if err := wait_park(parent_wait); err != .None { return err }
	sync.lock(&probe.lock)
	parked := probe.parked
	sync.unlock(&probe.lock)
	if !parked { _ = cancel_and_join(future); return .Invalid }
	if err := cancel(future); err != .None { return err }
	value, err := await(future)
	if err != .None { return err }
	if value != 1 { return .Invalid }
	return .None
}

@(test)
integration_restarts_workers_and_reuses_slots :: proc(t: ^testing.T) {
	for workers in 1..<5 {
		for _ in 0..<3 {
			options := Options{workers = workers, max_tasks = 4}
			err := run(integration_churn_app, options)
			testing.expect_value(t, err, .None)
		}
	}
}

@(test)
integration_cancel_wakes_parked_child :: proc(t: ^testing.T) {
	for _ in 0..<4 {
		err := run(integration_cancel_app, Options{workers = 1, max_tasks = 4})
		testing.expect_value(t, err, .None)
	}
}
