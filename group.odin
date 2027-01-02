package weave

@(require)
import "core:log"
@(require)
import "core:sync"

// Validate the entire group before consuming any result. An owner cannot
// release a child while checking its own list, so a slot is sufficient for
// duplicate detection once the generation has been validated. Every malformed
// or duplicate token produces Invalid_Future.
@(private) Group_Check :: struct { ready, failed, first_pending: int }

@(private) group_validate :: proc(futures: []Future($T)) -> (result: Group_Check, err: Error) {
	if len(futures) == 0 || blocking_region_active() {
		log.debugf("weave/group: invalid group (len=%d blocking=%v)", len(futures), blocking_region_active())
		return {}, .Invalid
	}
	rt := tls_runtime
	owner := current_task()
	if rt == nil || owner.slot == 0 {
		log.debug("weave/group: group call rejected (outside task)")
		return {}, .Invalid
	}

	// A fixed bitmap covers the default task table. Large runtimes use
	// sparse storage for higher slot numbers, outside the scheduler lock.
	seen: [64]u64
	limit :: 64 * 64
	if len(rt.tasks) > limit {
		high: map[u32]bool
		defer delete(high)
		for f in futures {
			if f.failed || f.token.slot < limit { continue }
			if high[f.token.slot] {
				log.debugf("weave/group: duplicate future slot=%d", f.token.slot)
				return {}, .Invalid_Future
			}
			high[f.token.slot] = true
		}
	}
	check := Group_Check{-1,-1,-1}
	defer if err == .Invalid_Future {
		log.debugf("weave/group: invalid or duplicate future in group (len=%d)", len(futures))
	}
	sync.guard(&rt.mutex)
	for f,i in futures {
		if f.failed {
			if check.failed < 0 { check.failed = i }
			continue
		}
		if !future_owned_locked(rt, f.token) { return {}, .Invalid_Future }
		slot := f.token.slot
		child := &rt.tasks[slot]
		if slot < limit {
			bit := u64(1) << (slot & 63)
			if seen[slot >> 6] & bit != 0 { return {}, .Invalid_Future }
			seen[slot >> 6] |= bit
		}
		if child.state == .Complete {
			if check.ready < 0 { check.ready = i }
		} else if check.first_pending < 0 {
			check.first_pending = i
		}
	}
	return check, .None
}

// The caller has validated the whole group and owns every child until
// consumption. Check readiness and publish the shared waiter in one lock
// acquisition. No child can complete between the check and registration.
@(private) group_wait_next :: proc(futures: []Future($T), deadline_ns: i64) -> (int, Error) {
	rt := tls_runtime
	owner := current_task()
	sync.guard(&rt.mutex)
	if rt.tasks[owner.slot].cancelled { return -1, .Cancelled }
	if deadline_expired(effective_deadline_locked(&rt.tasks[owner.slot])) { return -1, .Deadline }
	for f, i in futures {
		if rt.tasks[f.token.slot].state == .Complete { return i, .None }
	}
	w, err := wait_register_locked(rt, owner, true, .Join, deadline_ns)
	if err != .None { return -1, err }
	for f in futures {
		child := &rt.tasks[f.token.slot]
		child.join_waiter, child.has_join_waiter = w, true
	}
	err = wait_park_locked(rt, true)
	winner := -1
	for f, i in futures {
		child := &rt.tasks[f.token.slot]
		if child.join_waiter == w { child.has_join_waiter = false }
		if winner < 0 && child.state == .Complete { winner = i }
	}
	if err != .None { return -1, err }
	return winner, .None
}

// await_any consumes and returns the first future that completes. A timeout or
// cancellation leaves all pending futures owned by the caller for a later retry.
await_any :: proc(futures: []Future($T), deadline_ns: i64 = 0) -> (index: int, value: T, err: Error) {
	check, e := group_validate(futures)
	if e != .None { return -1, T{}, e }
	if check.failed >= 0 { return check.failed, T{}, futures[check.failed].ready_error }
	i := check.ready
	if i < 0 {
		i, e = group_wait_next(futures, deadline_ns)
		if e != .None { return -1, T{}, e }
	} else if stop := check_cancel(); stop != .None {
		return -1, T{}, stop
	}
	v, await_err := await(futures[i])
	return i, v, await_err
}

// await_all waits for all futures and writes each value and child error into
// caller-owned buffers. It returns a wait/validation error; child errors remain
// in errors[i]. A timeout or cancellation leaves live handles unconsumed for retry.
await_all :: proc(futures: []Future($T), values: []T, errors: []Error, deadline_ns: i64 = 0) -> Error {
	if len(futures) == 0 || len(values) != len(futures) || len(errors) != len(futures) { return .Invalid }
	check := group_validate(futures) or_return
	// Join sequentially in input order. A non-joined .Deadline is this waiter's
	// deadline; a joined .Deadline is the child's result and must be retained.
	if check.first_pending >= 0 {
		for f in futures[check.first_pending:] {
			if f.failed { continue }
			join_err, joined := task_join_internal(f.token, true, false, deadline_ns)
			if !joined { return join_err }
		}
	}
	// All live tasks are complete before the first result is observed/released.
	for f, i in futures {
		if f.failed {
			values[i], errors[i] = T{}, f.ready_error
		} else {
			values[i], errors[i] = await(f)
		}
	}
	return .None
}

// cancel_all requests cancellation of every valid child and returns the first
// handle/admission error. It does not join or consume any future.
cancel_all :: proc(futures: []Future($T)) -> Error {
	if len(futures) == 0 { return .Invalid }
	group_validate(futures) or_return
	first: Error
	for f in futures {
		e := cancel(f)
		if first == .None && e != .None { first = e }
	}
	return first
}
