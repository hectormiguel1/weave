package weave

import "core:log"
import "core:sync"

// Semaphore counts tokens in a bounded channel. Acquire takes one token and release
// returns one. Blocking acquires report the .Semaphore wait reason.
Semaphore :: struct { tokens: Chan(Unit), limit: int }

semaphore_init :: proc(s: ^Semaphore, limit, initial: int) -> Error {
	if limit < 0 || initial < 0 || initial > limit {
		log.debugf("weave/sync: invalid semaphore_init (limit=%d initial=%d)", limit, initial)
		return .Invalid
	}
	ch := chan_make(Unit, limit) or_return
	s.tokens, s.limit = ch, limit
	// No waiter can observe the semaphore until init returns.
	s.tokens.count = initial
	return .None
}

semaphore_acquire :: proc(s: ^Semaphore) -> Error { return semaphore_acquire_deadline(s, 0) }

// Like semaphore_acquire, but gives up at the absolute monotonic deadline_ns (zero
// waits without a timeout). On .Deadline no token was taken.
semaphore_acquire_deadline :: proc(s: ^Semaphore, deadline_ns: i64) -> Error {
	_, err := chan_recv_reason(&s.tokens, deadline_ns, .Semaphore)
	return err
}

semaphore_try_acquire :: proc(s: ^Semaphore) -> Error {
	_, err := chan_try_recv(&s.tokens)
	return err
}

semaphore_release :: proc(s: ^Semaphore) -> Error { return chan_try_send(&s.tokens, Unit{}) }

Fiber_Mutex :: struct { semaphore: Semaphore }

fiber_mutex_init :: proc(m: ^Fiber_Mutex) -> Error { return semaphore_init(&m.semaphore, 1, 1) }

fiber_mutex_lock :: proc(m: ^Fiber_Mutex) -> Error { return semaphore_acquire(&m.semaphore) }

// Like fiber_mutex_lock, with the same absolute deadline rule as
// semaphore_acquire_deadline.
fiber_mutex_lock_deadline :: proc(m: ^Fiber_Mutex, deadline_ns: i64) -> Error {
	return semaphore_acquire_deadline(&m.semaphore, deadline_ns)
}

fiber_mutex_try_lock :: proc(m: ^Fiber_Mutex) -> Error { return semaphore_try_acquire(&m.semaphore) }

fiber_mutex_unlock :: proc(m: ^Fiber_Mutex) -> Error { return semaphore_release(&m.semaphore) }

// Wait_Group blocks tasks until count returns to zero. Waiters park on their own
// wait tokens, kept under the group lock. The group owns no channel, so a
// zero-to-positive transition never replaces storage that a waiter still uses.
// Use the zero value, or wait_group_init, before the first wait.
Wait_Group :: struct { mutex: sync.Mutex, count: int, waiters: Chan_Queue(Unit) }

wait_group_lock :: #force_inline proc(wg: ^Wait_Group) { sync.mutex_lock(&wg.mutex) }
wait_group_unlock :: #force_inline proc(wg: ^Wait_Group) { sync.mutex_unlock(&wg.mutex) }

wait_group_init :: proc(wg: ^Wait_Group) -> Error {
	wg^ = {}
	return .None
}

// Checks that all waiters have been released. Busy while a count is outstanding or a task still waits.
wait_group_destroy :: proc(wg: ^Wait_Group) -> Error {
	wait_group_lock(wg)
	busy := wg.count != 0 || wg.waiters.first != nil
	count := wg.count
	wait_group_unlock(wg)
	if busy {
		log.debugf("weave/sync: wait_group_destroy busy (count=%d)", count)
		return .Busy
	}
	return .None
}

// Adds delta to the count. Reaching zero wakes every waiter. Going below zero is
// Invalid and leaves the count unchanged.
wait_group_add :: proc(wg: ^Wait_Group, delta: int) -> Error {
	wait_group_lock(wg)
	if delta == 0 {
		wait_group_unlock(wg)
		return .None
	}
	if wg.count + delta < 0 {
		count := wg.count
		wait_group_unlock(wg)
		log.debugf("weave/sync: wait_group_add negative result (count=%d delta=%d)", count, delta)
		return .Invalid
	}
	wg.count += delta
	if wg.count == 0 {
		for chan_claim(&wg.waiters) != nil {}
	}
	wait_group_unlock(wg)
	return .None
}

// Blocks the calling task until the count is zero. Returns .Cancelled if the task
// is cancelled while it waits. Returns immediately when the count is already zero.
wait_group_wait :: proc(wg: ^Wait_Group) -> Error { return wait_group_wait_deadline(wg, 0) }

// Like wait_group_wait, but gives up at the absolute monotonic deadline_ns (zero
// waits without a timeout). On .Deadline the task is no longer in the waiter list.
// A count that reaches zero at the same time still returns .None.
wait_group_wait_deadline :: proc(wg: ^Wait_Group, deadline_ns: i64) -> Error {
	task := current_task()
	for {
		// Cancellation is reported before the count is read, so an immediate return
		// also honours it.
		if check_cancel() == .Cancelled { return .Cancelled }
		wait_group_lock(wg)
		if wg.count == 0 {
			wait_group_unlock(wg)
			return .None
		}
		if deadline_expired(deadline_ns) || check_cancel() == .Deadline {
			wait_group_unlock(wg)
			return .Deadline
		}
		w, err := wait_begin(task, reason = .Wait_Group, deadline = deadline_ns)
		if err != .None {
			wait_group_unlock(wg)
			return err
		}
		// The record remains on this fiber until the unlink below.
		record := Chan_Waiter(Unit){wait = w}
		chan_enqueue(&wg.waiters, cast(^Chan_Waiter(Unit))rawptr(&record))
		wait_group_unlock(wg)

		park_err := wait_park(w)

		// Leave the list in every case. A waiter that is still listed was not released
		// by a zero transition, so it was woken by its deadline or a spurious wake.
		wait_group_lock(wg)
		listed := record.linked
		chan_unlink(&wg.waiters, &record)
		wait_group_unlock(wg)

		if !listed && (park_err == .None || park_err == .Deadline) { return .None }
		if park_err != .None { return park_err }
		// Listed with no error: a wake that is not a zero transition. Check again.
	}
}

// Marks one unit complete. Returns .Invalid if the count is already zero.
wait_group_done :: proc(wg: ^Wait_Group) -> Error { return wait_group_add(wg, -1) }
