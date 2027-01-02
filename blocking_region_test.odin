#+test
package weave

import os_sync "core:sync"
import "core:testing"
import "core:time"

Blocking_Region_Test_Ctx :: struct { gate: ^os_sync.Sema }

blocking_region_native_waiter :: proc(ctx: ^Blocking_Region_Test_Ctx) -> Error {
	if err := enter_blocking(); err != .None { return err }
	os_sync.sema_wait(ctx.gate)
	leave_blocking()
	return .None
}

blocking_region_native_signaler :: proc(ctx: ^Blocking_Region_Test_Ctx) -> Error {
	// This uses the OS sleep too, then releases the waiter through a native
	// semaphore. Both calls execute directly on worker threads.
	time.sleep(5 * time.Millisecond)
	os_sync.sema_post(ctx.gate)
	return .None
}

blocking_region_work :: proc(value: int) -> int { return value * 2 }

blocking_region_capacity_app :: proc() -> Error {
	err := enter_blocking()
	if err == .None { leave_blocking(); return .Invalid }
	return err
}

blocking_region_leak_app :: proc() -> Error {
	if err := enter_blocking(); err != .None { return err }
	return .None
}

blocking_region_nested_app :: proc() -> Error {
	if err := enter_blocking(); err != .None { return err }
	if nested := enter_blocking(); nested != .Invalid { leave_blocking(); return .Invalid }
	leave_blocking()
	return .None
}

blocking_region_native_app :: proc() -> Error {
	gate: os_sync.Sema
	ctx := Blocking_Region_Test_Ctx{gate = &gate}
	waiter := async(blocking_region_native_waiter, &ctx)
	signaler := async(blocking_region_native_signaler, &ctx)
	if _, err := await(waiter); err != .None { return err }
	if _, err := await(signaler); err != .None { return err }
	// Exercise ordinary dispatch after the blocked worker has been returned.
	work: [32]Future(int)
	for i in 0..<len(work) { work[i] = async(blocking_region_work, i) }
	for i in 0..<len(work) {
		value, err := await(work[i])
		if err != .None || value != i*2 { return .Invalid }
	}
	return .None
}

@(test)
blocking_region_rejects_calls_outside_runtime_and_nesting :: proc(t: ^testing.T) {
	testing.expect_value(t, enter_blocking(), Error.Invalid)
	leave_blocking()
	testing.expect_value(t, run(blocking_region_nested_app, Options{workers = 1, spare_workers = 1}), Error.None)
}

@(test)
blocking_region_native_wait_runs_other_work :: proc(t: ^testing.T) {
	// The one base worker is blocked in a real OS semaphore wait while the
	// reserved worker runs a task that releases it after an OS sleep.
	testing.expect_value(t, run(blocking_region_native_app, Options{workers = 1, spare_workers = 1}), Error.None)
}

@(test)
blocking_region_reports_missing_capacity :: proc(t: ^testing.T) {
	testing.expect_value(t, run(blocking_region_capacity_app, Options{workers = 1}), Error.Capacity)
}

@(test)
blocking_region_task_return_cleans_leaked_region :: proc(t: ^testing.T) {
	testing.expect_value(t, run(blocking_region_leak_app, Options{workers = 1, spare_workers = 1}), Error.Invalid)
	testing.expect_value(t, run(blocking_region_nested_app, Options{workers = 1, spare_workers = 1}), Error.None)
}
