package weave

// Internal stall detection.
//
// The scheduler calls detect_deadlock_locked under rt.mutex, only when rt.detect_deadlock
// is set and a worker is about to sleep for lack of work. The check reports a stall only
// when no task can make progress by itself or through a producer outside the runtime:
//   - rt.live > 0 and every task slot is Free, Complete or Parked;
//   - every parked task waits on an internal reason (channel, select, join, semaphore
//     or wait group), with its wait state Parked and no deadline;
//   - no timer is pending for a parked wait, and no worker is in a blocking region;
//   - no task waits on a socket, file, pool job or explicit external reason. Those
//     reasons mark work that completes outside the scheduler.
//
// When the stall holds, each interruptible internal wait is woken with .Deadlock by a
// state change under rt.mutex and a queue_push_locked. Noninterruptible joins stay
// parked. The function never calls wait_wake, never frees a stack and never allocates.
// It returns true when it woke at least one task, so the caller should look for work
// again. It returns false otherwise, including when only noninterruptible joins remain.
//
// Detection assumes that every producer is a task of this runtime, or a pool, socket or
// file job that the reasons above already exclude. A foreign thread that could still
// complete a channel is not visible here. Detection is therefore off by default, and
// Options.detect_deadlock enables it.

// True for the reasons whose completion depends only on other tasks of this runtime.
deadlock_reason_internal :: proc(reason: Wait_Reason) -> bool {
	switch reason {
	case .Channel_Send, .Channel_Receive, .Join, .Select, .Semaphore, .Wait_Group: return true
	case .Other, .Sleep, .Socket_Read, .Socket_Write, .Pool_Job, .File_IO, .Explicit: return false
	}
	return false
}

// True when a timer entry still belongs to the current wait of a parked task. Entries
// left behind by finished waits are stale and do not count.
deadlock_timer_live_locked :: proc(rt: ^Runtime, e: Timer_Entry) -> bool {
	if e.task_slot == 0 || int(e.task_slot) >= len(rt.tasks) { return false }
	t := &rt.tasks[e.task_slot]
	return t.state == .Parked &&
		t.generation == e.task_generation &&
		t.wait_generation == e.wait_generation
}

// Caller holds rt.mutex. Wakes one parked task with .Deadlock. The wait state changes
// here, and the task is queued on its owner. The woken wait returns .Deadlock from
// wait_park; the caller of that wait decides how to propagate it.
deadlock_wake_locked :: proc(rt: ^Runtime, slot: u32) {
	t := &rt.tasks[slot]
	token := Wait_Token{{rt.id, slot, t.generation}, t.wait_generation}
	_ = wait_wake_locked(rt, token, .Deadlock)
}

// Caller holds rt.mutex. Reports and resolves an internal stall. See the file comment.
detect_deadlock_locked :: proc(rt: ^Runtime) -> bool {
	if !rt.detect_deadlock || rt.stopping || rt.live == 0 || rt.blocked_workers != 0 { return false }

	parked := 0
	for i in 1..<len(rt.tasks) {
		t := &rt.tasks[i]
		switch t.state {
		case .Free, .Complete:
		case .Queued:
			// Explicit scopes retain accepted children in FIFO-held slots until a
			// concurrency permit opens. They are not runnable yet and must not mask
			// a stall among the currently admitted children.
			if t.scope_parent_held { continue }
			return false
		case .Running: return false
		case .Parked:
			if t.wait_state != .Parked || !deadlock_reason_internal(t.wait_reason) { return false }
			if t.wait_deadline_ns != 0 || effective_deadline_locked(t) != 0 { return false }
			parked += 1
		}
	}
	if parked == 0 { return false }

	for e in rt.timer_heap[:rt.timer_len] {
		if deadlock_timer_live_locked(rt, e) { return false }
	}

	woke := 0
	for i in 1..<len(rt.tasks) {
		t := &rt.tasks[i]
		if t.state != .Parked || !t.wait_interruptible { continue }
		deadlock_wake_locked(rt, u32(i))
		woke += 1
	}
	return woke > 0
}
