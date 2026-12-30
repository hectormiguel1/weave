package weave

// Internal stall detection. The scheduler calls detect_deadlock_locked under rt.mutex when
// rt.detect_deadlock is set and a worker would sleep for lack of work. A stall needs all of:
// rt.live > 0 with every slot Free, Complete or Parked; every parked wait internal (channel,
// select, join, semaphore, wait group), Parked and deadline-free; no pending timer or blocking
// region; no socket, file, pool or external wait. On a stall each interruptible internal wait
// wakes with .Deadlock and the call returns true; noninterruptible joins stay parked. Detection
// cannot see foreign threads, so it stays off unless Options.detect_deadlock enables it.

// True for the reasons whose completion depends only on other tasks of this runtime.
@(private) deadlock_reason_internal :: proc(reason: Wait_Reason) -> bool {
	switch reason {
	case .Channel_Send, .Channel_Receive, .Join, .Select, .Semaphore, .Wait_Group: return true
	case .Other, .Sleep, .Socket_Read, .Socket_Write, .Pool_Job, .File_IO, .Explicit: return false
	}
	return false
}

// True when a timer entry still belongs to the current wait of a parked task. Entries
// left behind by finished waits are stale and do not count.
@(private) deadlock_timer_live_locked :: proc(rt: ^Runtime, e: Timer_Entry) -> bool {
	if e.task_slot == 0 || int(e.task_slot) >= len(rt.tasks) { return false }
	t := &rt.tasks[e.task_slot]
	return t.state == .Parked &&
		t.generation == e.task_generation &&
		t.wait_generation == e.wait_generation
}

// Caller holds rt.mutex. Wakes one parked task with .Deadlock and queues it on its owner.
@(private) deadlock_wake_locked :: proc(rt: ^Runtime, slot: u32) {
	t := &rt.tasks[slot]
	token := Wait_Token{{rt.id, slot, t.generation}, t.wait_generation}
	_ = wait_wake_locked(rt, token, .Deadlock)
}

// Caller holds rt.mutex. Reports and resolves an internal stall. See the file comment.
@(private) detect_deadlock_locked :: proc(rt: ^Runtime) -> bool {
	if !rt.detect_deadlock || rt.stopping || rt.live == 0 || rt.blocked_workers != 0 { return false }

	parked := 0
	for i in 1..<len(rt.tasks) {
		t := &rt.tasks[i]
		switch t.state {
		case .Free, .Complete:
		case .Queued:
			// FIFO-held explicit-scope children await a permit; not runnable, must not mask a stall.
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
