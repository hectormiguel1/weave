package weave

import "core:sync"

// Diagnostics: a copyable view of every task slot, taken from any thread.
//
// runtime_snapshot fills caller-owned storage. It takes scheduler_registry_mutex and
// then rt.mutex, which is the same order wait_wake and task_cancel use. Under those
// locks it only reads runtime state and copies plain values into the caller buffer.
// It does not allocate, call user code or wait, so the view is consistent for one
// instant and the locks are held for a bounded copy.

Task_Status :: enum { Free, Queued, Running, Parked, Complete }

// Names one task in one runtime. The zero value means no task.
Task_Ref :: struct { runtime: u64, slot: u32, generation: u32 }

Task_Info :: struct {
	id, parent: Task_Ref,
	status:           Task_Status,
	wait_reason:      Wait_Reason, // meaningful when status == .Parked; otherwise .Other
	interruptible:    bool,        // meaningful when status == .Parked
	owner:            int,         // pinned worker index; -1 before the first dispatch
	deadline_ns:      i64,         // effective task deadline on the deadline_now_ns clock; 0 = none
	wait_deadline_ns: i64,         // deadline of the current wait; 0 = none
	cancelled, detached: bool,
}

Runtime_Info :: struct {
	runtime:           u64,
	workers, base_workers, blocked_workers: int,
	stopping, detect_deadlock, trace_enabled: bool,
	// Counters cover every task slot, including tasks that did not fit in the buffer.
	tasks_in_use:      int, // slots that are not Free
	queued, running, parked, complete: int,
	live:              int, // tasks not yet terminal in the scheduler's count
	timers:            int, // timer heap entries; may include entries of finished waits
	stack_allocations, stack_reuses: int,
	trace_records:     u64, // trace records written since the runtime started
	written:           int, // entries copied into the caller buffer, in slot order
}

task_status_of :: proc(state: Task_State) -> Task_Status { return state }

// Caller holds scheduler_registry_mutex.
@(private) scheduler_find_locked :: proc(runtime_id: u64) -> ^Runtime {
	for candidate in scheduler_runtimes {
		if candidate != nil && candidate.id == runtime_id { return candidate }
	}
	return nil
}

// Caller holds rt.mutex. Copies plain fields only.
@(private) task_info_locked :: proc(rt: ^Runtime, slot: u32, t: ^Task_Record) -> Task_Info {
	status := task_status_of(t.state)
	info := Task_Info{
		id          = Task_Ref{runtime = rt.id, slot = slot, generation = t.generation},
		parent      = Task_Ref{t.parent.runtime, t.parent.slot, t.parent.generation},
		status = status, owner = t.owner, deadline_ns = effective_deadline_locked(t),
		cancelled = t.cancelled, detached = t.detached,
	}
	if status == .Parked {
		info.wait_reason = t.wait_reason
		info.interruptible = t.wait_interruptible
		info.wait_deadline_ns = t.wait_deadline_ns
	}
	return info
}

@(private) Task_Counts :: struct {
	tasks_in_use, runnable, held, running: int,
	interruptible_waits, noninterruptible_waits, complete, cancelled, draining: int,
	root_cancelled, caller_cancelled: bool,
}

// Caller holds rt.mutex.
@(private) count_tasks_locked :: proc(rt: ^Runtime, out: []Task_Info = nil) -> (counts: Task_Counts, written: int) {
	for i in 1..<len(rt.tasks) {
		t := &rt.tasks[i]
		switch t.state {
		case .Free: continue
		case .Queued:
			if t.scope_parent_held { counts.held += 1 } else { counts.runnable += 1 }
		case .Running: counts.running += 1
		case .Parked:
			if t.wait_interruptible { counts.interruptible_waits += 1 } else { counts.noninterruptible_waits += 1 }
		case .Complete: counts.complete += 1
		}
		counts.tasks_in_use += 1
		if t.cancelled {
			if i == 1 && t.generation == 1 { counts.root_cancelled = true }
			if i == int(tls_task) && t.generation == tls_generation { counts.caller_cancelled = true }
			counts.cancelled += 1
		}
		explicit_draining := t.explicit_scope_owner && t.explicit_scope != nil && t.explicit_scope.body_done
		if t.state != .Complete && (t.scope_closing || explicit_draining) {
			counts.draining += 1
		}
		if written < len(out) {
			out[written] = task_info_locked(rt, u32(i), t)
			written += 1
		}
	}
	return counts, written
}

// Fills out with the tasks in use, in slot order, and returns the counters.
// Entries past len(out) are counted but not copied. Returns .Invalid when no live
// runtime has the given id, for example before run starts or after it returns.
runtime_snapshot :: proc(runtime_id: u64, out: []Task_Info) -> (info: Runtime_Info, err: Error) {
	sync.guard(&scheduler_registry_mutex)
	rt := scheduler_find_locked(runtime_id)
	if rt == nil { return {}, .Invalid }
	sync.guard(&rt.mutex)
	info = Runtime_Info{
		runtime = rt.id, stopping = rt.stopping, detect_deadlock = rt.detect_deadlock,
		workers = len(rt.workers), base_workers = rt.base_workers, blocked_workers = rt.blocked_workers,
		live = rt.live, timers = rt.timer_len,
		stack_allocations = rt.stack_allocations, stack_reuses = rt.stack_reuses,
		trace_enabled = rt.trace_enabled, trace_records = rt.trace.next,
	}
	counts, written := count_tasks_locked(rt, out)
	info.tasks_in_use = counts.tasks_in_use
	info.queued = counts.runnable + counts.held
	info.running = counts.running
	info.parked = counts.interruptible_waits + counts.noninterruptible_waits
	info.complete = counts.complete
	info.written = written
	return info, .None
}

// Id of the runtime that owns the calling task or worker, or 0 outside a runtime.
// Pass it to runtime_snapshot and runtime_trace_copy from any thread.
runtime_current_id :: proc() -> u64 { return runtime_id() }
