package weave

import "core:sync"

// Blocking regions are for unavoidable synchronous native calls made directly
// by a scheduler task. While the caller's OS thread is blocked, a reserved
// spare may dispatch unstarted work or resume tasks already pinned to that
// spare. Existing task ownership does not move between workers.

@(thread_local) tls_blocking_region: bool
@(thread_local) tls_blocking_runtime: ^Runtime
@(thread_local) tls_blocking_task: Task_Token

// blocking_region_active lets scheduler park/yield paths reject suspension
// while a task has handed its worker to a synchronous native call.
blocking_region_active :: proc() -> bool { return tls_blocking_region }

enter_blocking :: proc() -> Error {
	rt := tls_runtime
	if rt == nil || tls_task == 0 { return .Invalid }
	if tls_blocking_region { return .Invalid }

	sync.lock(&rt.mutex)
	if rt.stopping || !task_valid_locked(rt, current_task()) {
		sync.unlock(&rt.mutex)
		return .Invalid
	}
	if rt.blocked_workers >= len(rt.workers)-rt.base_workers {
		sync.unlock(&rt.mutex)
		return .Capacity
	}
	rt.blocked_workers += 1
	tls_blocking_region = true
	tls_blocking_runtime = rt
	tls_blocking_task = current_task()
	scheduler_signal_all_locked(rt)
	sync.unlock(&rt.mutex)
	return .None
}

leave_blocking :: proc() {
	if !tls_blocking_region { return }
	rt := tls_blocking_runtime
	owner := tls_blocking_task
	// A blocked region is scoped to the task that entered it. Do not decrement
	// another runtime's accounting if a caller violates that contract.
	if rt == nil || tls_runtime != rt || current_task() != owner { return }
	sync.lock(&rt.mutex)
	if rt.blocked_workers > 0 { rt.blocked_workers -= 1 }
	tls_blocking_region = false
	tls_blocking_runtime = nil
	tls_blocking_task = {}
	scheduler_signal_all_locked(rt)
	sync.unlock(&rt.mutex)
}

// blocking_region_finish_task is called by the scheduler after a task entry
// returns. It releases accidental leaked accounting and reports that the task
// returned without leaving its blocking region so the scheduler can mark the
// task invalid.
@(private) blocking_region_finish_task :: proc() -> bool {
	if !tls_blocking_region { return false }
	leave_blocking()
	return true
}
