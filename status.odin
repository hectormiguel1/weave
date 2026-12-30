package weave

import "core:sync"

// Ring_Fallback explains why a requested native ring (Options.enable_uring) is not active.
Ring_Fallback :: enum {
	None,                 // Not requested, or the ring is active.
	Unsupported_Platform, // Requested on a platform where POOL_NATIVE_RING_SUPPORTED is false.
	Unavailable,          // Requested on a supported platform, but the pool ring is unavailable (the ring_init error is not retained).
	Unknown,              // Requested on a supported platform, but pool state could not be acquired.
}

// Runtime_Status is a value-only snapshot of the calling runtime. It contains no pointers
// and may become stale as soon as runtime_status returns.
//
// Task slot invariants across slots 1..<len(rt.tasks) (slot 0 is reserved):
//   tasks_in_use = active_tasks + runnable_tasks + held_tasks + waiting_tasks + completed_unconsumed
//   waiting_tasks = interruptible_waits + noninterruptible_waits
//   free_tasks = task_capacity - tasks_in_use
//   queued tasks (Runtime_Info.queued) = runnable_tasks + held_tasks
Runtime_Status :: struct {
	runtime: u64, // Id of the caller's runtime.

	// Lifecycle, draining, and cancellation indicators.
	stopping:         bool, // Runtime.stopping is set (live reached 0 or startup aborted).
	caller_cancelled: bool, // Calling task has cancelled set; false when called from a worker outside a task.
	root_cancelled:   bool, // Root task (slot 1, generation 1) exists and has cancelled set.
	cancelled_tasks:  int,  // Non-Free tasks with cancelled set (includes unconsumed Complete slots).
	draining_tasks:   int,  // Non-Free, non-Complete tasks draining children (scope_closing or explicit scope after body_done).

	// Task slot capacity and state counts, scanned under rt.mutex on call.
	task_capacity:          int, // Usable task slots (len(rt.tasks) - 1; slot 0 is reserved).
	tasks_in_use:           int, // Non-Free task slots.
	free_tasks:             int, // task_capacity - tasks_in_use.
	live_tasks:             int, // Scheduler rt.live count (non-terminal tasks, including held tasks).
	active_tasks:           int, // Slots in .Running.
	runnable_tasks:         int, // Slots in .Queued with !scope_parent_held (eligible to dispatch now).
	held_tasks:             int, // Slots in .Queued with scope_parent_held (waiting for an explicit scope permit).
	waiting_tasks:          int, // Slots in .Parked.
	interruptible_waits:    int, // Slots in .Parked with wait_interruptible == true.
	noninterruptible_waits: int, // Slots in .Parked with wait_interruptible == false.
	completed_unconsumed:   int, // Slots in .Complete retained until released (auto-reaped detached tasks go straight to .Free).
	timers:                 int, // Entries in rt.timer_heap (may include stale entries from finished waits).

	// Worker counts (total workers <= 64).
	workers:         int, // Total worker threads (base_workers + spare_workers).
	base_workers:    int, // Workers always eligible for fresh tasks.
	spare_workers:   int, // Workers reserved for blocking regions (still resume their pinned fibers).
	blocked_workers: int, // Tasks currently inside enter_blocking/leave_blocking.
	idle_workers:    int, // Worker threads currently sleeping on worker.ready.
	active_workers:  int, // workers - idle_workers (awake threads: running, spinning, scheduling, or blocked in native code).

	// Pool capacity (0 if pool state could not be acquired).
	blocking_workers: int, // Threads in the runtime's blocking pool.
	cpu_workers:      int, // Threads in the runtime's CPU pool.
	pool_capacity:    int, // Queue slots per pool (blocking and CPU pools share Options.pool_capacity).

	// Native I/O backend support and state.
	ring_supported:       bool,          // POOL_NATIVE_RING_SUPPORTED (true only on Linux).
	ring_requested:       bool,          // Options.enable_uring passed at runtime startup.
	ring_active:          bool,          // True only when supported, requested, and pools.uring is available and open.
	ring_fallback:        Ring_Fallback, // Why a requested ring is not active, when knowable.
	ring_max_outstanding: int,           // URING_MAX_OUTSTANDING on Linux, 0 elsewhere.
	iocp_supported:       bool,          // True only on Windows (ODIN_OS == .Windows).
	iocp_active:          bool,          // On Windows, true when pools.file_port.port != nil; always false elsewhere.
}

// runtime_status returns a point-in-time, value-only status view of the caller's runtime.
// Returns .Invalid when called outside a runtime worker or task.
//
// Pool and ring state are read before taking rt.mutex so no locks nest across subsystems.
// Task slots are scanned only when this procedure is called.
runtime_status :: proc() -> (Runtime_Status, Error) {
	rt := tls_runtime
	if rt == nil { return {}, .Invalid }

	status := Runtime_Status{
		runtime        = rt.id,
		ring_supported = POOL_NATIVE_RING_SUPPORTED,
		iocp_supported = ODIN_OS == .Windows,
	}
	when POOL_NATIVE_RING_SUPPORTED {
		status.ring_max_outstanding = URING_MAX_OUTSTANDING
	}

	ring_available := false
	p, direct := current_pools()
	pools_found := p != nil
	if pools_found {
		defer release_current_pools(p, direct)
		status.blocking_workers = len(p.blocking.threads)
		status.cpu_workers = len(p.cpu.threads)
		status.pool_capacity = len(p.blocking.jobs)
		when POOL_NATIVE_RING_SUPPORTED {
			sync.guard(&p.uring.lock)
			ring_available = p.uring.available && !p.uring.closing && !p.uring.closed
		}
		when ODIN_OS == .Windows {
			status.iocp_active = p.file_port.port != nil
		}
	}

	ring_enabled := false
	{
		sync.guard(&rt.mutex)
		status.stopping = rt.stopping
		status.live_tasks = rt.live
		status.timers = rt.timer_len
		status.workers = len(rt.workers)
		status.base_workers = rt.base_workers
		status.spare_workers = len(rt.workers) - rt.base_workers
		status.blocked_workers = rt.blocked_workers
		status.idle_workers = rt.idle_workers
		status.active_workers = len(rt.workers) - rt.idle_workers
		status.task_capacity = len(rt.tasks) - 1
		status.ring_requested = rt.ring_requested
		ring_enabled = rt.use_uring

		for i in 1..<len(rt.tasks) {
			t := &rt.tasks[i]
			switch t.state {
			case .Free:
				continue
			case .Queued:
				if t.scope_parent_held {
					status.held_tasks += 1
				} else {
					status.runnable_tasks += 1
				}
			case .Running:
				status.active_tasks += 1
			case .Parked:
				status.waiting_tasks += 1
				if t.wait_interruptible {
					status.interruptible_waits += 1
				} else {
					status.noninterruptible_waits += 1
				}
			case .Complete:
				status.completed_unconsumed += 1
			}
			status.tasks_in_use += 1
			if t.cancelled {
				if i == 1 && t.generation == 1 { status.root_cancelled = true }
				if i == int(tls_task) && t.generation == tls_generation { status.caller_cancelled = true }
				status.cancelled_tasks += 1
			}
			if t.state != .Complete && (t.scope_closing || (t.explicit_scope_owner && t.explicit_scope != nil && t.explicit_scope.body_done)) {
				status.draining_tasks += 1
			}
		}
	}

	status.free_tasks = status.task_capacity - status.tasks_in_use
	status.ring_active = ring_enabled && ring_available
	if status.ring_requested {
		if !POOL_NATIVE_RING_SUPPORTED {
			status.ring_fallback = .Unsupported_Platform
		} else if !pools_found {
			status.ring_fallback = .Unknown
		} else if !ring_available {
			status.ring_fallback = .Unavailable
		}
	}
	return status, .None
}
