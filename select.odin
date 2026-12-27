package weave

import "core:sync"

// Select engine. A blocked select registers one record per case under a single
// Wait_Token. The first peer wake that succeeds claims the operation, and the
// selecting task unlinks all of its records before it reads the winner.
//
// Deadlines are absolute monotonic times from deadline_after. Zero means no
// timeout. A blocked operation whose deadline passes before a case completes
// returns .Deadline. It delivers no item and leaves no registration behind.

Select_Op :: enum { Recv, Send }

// One case of chan_select. All cases share the element type T.
Select_Case :: struct($T: typeid) {
	chan:  ^Chan(T),
	op:    Select_Op,
	value: T, // value offered by a send case; ignored by a receive case
}

// Rotates the starting case of each poll so that ready cases are chosen fairly.
@(private = "file") select_rotation: uint

// Blocking selects with at most this many cases keep their records on the stack.
@(private = "file") SELECT_INLINE_CASES :: 8

// True when a waiter other than self is linked to the list. It decides only whether
// publication must retry. The retry performs the completion through the poll.
chan_peer_linked :: proc(list: Chan_Queue($T), self: Wait_Token) -> bool {
	for w := list.first; w != nil; w = w.next {
		if w.wait != self { return true }
	}
	return false
}

// Caller holds the channel lock. Reports whether the case could complete now, not
// counting registrations that belong to self.
chan_would_complete_locked :: proc(c: ^Chan($T), op: Select_Op, self: Wait_Token) -> bool {
	if op == .Send {
		if c.closed { return true }
		if c.capacity > 0 && c.count < c.capacity { return true }
		return chan_peer_linked(c.receivers, self)
	}
	if c.count > 0 || c.closed { return true }
	return chan_peer_linked(c.senders, self)
}

// The queue a blocked case waits in.
@(private = "file") select_queue :: proc(cs: Select_Case($T)) -> ^Chan_Queue(T) {
	return &cs.chan.senders if cs.op == .Send else &cs.chan.receivers
}

// Polls one case under its channel lock without registering it.
chan_poll_case :: proc(cs: Select_Case($T)) -> (value: T, done: bool, err: Error) {
	chan_lock(cs.chan)
	defer chan_unlock(cs.chan)
	if cs.op == .Send {
		done, err = chan_send_step_locked(cs.chan, cs.value)
		return T{}, done, err
	}
	return chan_recv_step_locked(cs.chan)
}

@(private) deadline_passed :: proc(deadline_ns: i64) -> bool { return deadline_expired(deadline_ns) }

// Reports why a blocking operation must not wait: .Cancelled, or .Deadline when the
// task inherits a deadline that has passed. Otherwise .None, including outside a task.
@(private) blocking_interrupt :: proc() -> Error {
	e := check_cancel()
	if e == .Cancelled || e == .Deadline { return e }
	return .None
}

// Blocks until one case completes, the deadline passes, or the task is cancelled.
// Returns the index of the completed case and, for a receive, its value. The index is
// -1 when no case completed. Cancellation returns .Cancelled and an expired deadline
// returns .Deadline. A default_case select polls once, never blocks, and ignores
// deadline_ns.
chan_select :: proc(cases: []Select_Case($T), default_case: bool = false, deadline_ns: i64 = 0) -> (index: int, value: T, err: Error) {
	return chan_select_reason(cases, default_case, deadline_ns, .Select)
}

// chan_select with the task-diagnostics reason of the calling operation.
chan_select_reason :: proc(cases: []Select_Case($T), default_case: bool, deadline_ns: i64, reason: Wait_Reason) -> (index: int, value: T, err: Error) {
	if len(cases) == 0 {
		if default_case { return -1, T{}, .None }
		return -1, T{}, .Invalid
	}
	for cs in cases {
		if cs.chan == nil { return -1, T{}, .Invalid }
	}
	if default_case {
		if i, v, e, done := chan_poll_all(cases); done { return i, v, e }
		return -1, T{}, .None
	}
	return chan_select_block(cases, deadline_ns, reason)
}

// Polls every case once, starting from a rotating position. Returns the first case
// that completes, or done = false when none can complete now.
chan_poll_all :: proc(cases: []Select_Case($T)) -> (index: int, value: T, err: Error, done: bool) {
	if len(cases) == 1 {
		v, ok, e := chan_poll_case(cases[0])
		if ok { return 0, v, e, true }
		return -1, T{}, .None, false
	}
	start := int(sync.atomic_add(&select_rotation, 1) % uint(len(cases)))
	for k in 0..<len(cases) {
		i := (start + k) % len(cases)
		v, ok, e := chan_poll_case(cases[i])
		if ok { return i, v, e, true }
	}
	return -1, T{}, .None, false
}

// Slow path of chan_select. Each pass checks for cancellation, polls, then begins a
// wait, sets its deadline, publishes every case under its channel lock, parks once,
// and unlinks all records before reading the winner. A pass that ends without a
// winner starts again with the poll, so a peer that was ready during publication is
// completed rather than skipped. A pass that finds the deadline passed reports
// .Deadline only after its poll, so a case that is ready at expiry still completes.
chan_select_block :: proc(cases: []Select_Case($T), deadline_ns: i64, reason: Wait_Reason) -> (index: int, value: T, err: Error) {
	task := current_task()
	inline_records: [SELECT_INLINE_CASES]Chan_Waiter(T)
	heap_records: []Chan_Waiter(T)
	records: []Chan_Waiter(T)
	if len(cases) <= SELECT_INLINE_CASES {
		records = inline_records[:len(cases)]
	} else {
		heap_records = make([]Chan_Waiter(T), len(cases))
		records = heap_records
	}
	defer if heap_records != nil { delete(heap_records) }

	for {
		interrupt := blocking_interrupt()
		if interrupt == .Cancelled { return -1, T{}, .Cancelled }
		if i, v, e, done := chan_poll_all(cases); done { return i, v, e }
		if interrupt == .Deadline || deadline_passed(deadline_ns) { return -1, T{}, .Deadline }

		w, werr := wait_begin(task, reason = reason, deadline = deadline_ns)
		if werr != .None { return -1, T{}, werr }
		// A deadline that passed while the wait was begun is not published. The next
		// pass polls once more and then reports .Deadline.
		if deadline_passed(deadline_ns) {
			wait_abort(w)
			continue
		}

		// Publish in case order. A case that became ready after the poll wakes this
		// registration and leaves the completion to the next poll. That keeps one peer
		// from being completed twice and avoids matching this select's own records.
		for i in 0..<len(cases) {
			cs := cases[i]
			records[i] = Chan_Waiter(T){wait = w, value = cs.value}
			chan_lock(cs.chan)
			ready := chan_would_complete_locked(cs.chan, cs.op, w)
			if !ready {
				// A stack record is borrowed only through the unlink pass
				// below. No path can return while it is still published.
				record := cast(^Chan_Waiter(T))rawptr(&records[i])
				chan_enqueue(select_queue(cs), record)
			}
			chan_unlock(cs.chan)
			if ready {
				_ = wait_wake(w, .None)
				break
			}
		}

		// A cancel or an expired deadline that arrived before this point is not
		// delivered by a park, so the wait is abandoned instead of parked.
		pre_park := blocking_interrupt()
		cancelled := pre_park == .Cancelled
		timed_out := !cancelled && (pre_park == .Deadline || deadline_passed(deadline_ns))
		park_err: Error
		if cancelled || timed_out {
			wait_abort(w)
		} else {
			park_err = wait_park(w)
		}

		// Unlink every record from its own channel, one lock at a time. Once the wait
		// is no longer wakeable, no peer can claim a record after it is read here.
		winner := -1
		for i in 0..<len(cases) {
			cs := cases[i]
			chan_lock(cs.chan)
			chan_unlink(select_queue(cs), &records[i])
			if records[i].claimed && winner < 0 { winner = i }
			chan_unlock(cs.chan)
		}

		// A claimed record means a peer already transferred the value or the close, so
		// the operation completes even if cancellation or expiry arrived at the same time.
		if winner >= 0 {
			if cases[winner].op == .Recv { return winner, records[winner].value, records[winner].outcome }
			return winner, T{}, records[winner].outcome
		}
		if cancelled { return -1, T{}, .Cancelled }
		if timed_out { return -1, T{}, .Deadline }
		if park_err != .None { return -1, T{}, park_err }
		// No winner and no error: a case became ready while publishing, or the wake was
		// not for this operation. The next pass polls and checks the deadline again.
	}
}
