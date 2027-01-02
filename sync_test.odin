#+test
package weave

// Wait group tests that block through the real scheduler. Run with
// ODIN_TEST_THREADS=1, because run() is process-exclusive.

import "core:sync"
import "core:testing"
import "core:time"

Wait_Test_Ctx :: struct {
	wg:    ^Wait_Group,
	delay: time.Duration,
}

// Sleeps, then marks one unit done. The sleep forces an overlap with the waiter.
wait_test_child :: proc(ctx: ^Wait_Test_Ctx) -> (int, Error) {
	_ = sleep(ctx.delay)
	return 0, wait_group_done(ctx.wg)
}

// Reuses one group across rounds. Each round takes the count from zero to positive
// and back again while earlier waiters have already returned.
wait_test_reuse_app :: proc() -> Error {
	wg: Wait_Group
	ctxs: [3]Wait_Test_Ctx
	futures: [3]Future(int)
	for round in 0..<3 {
		if err := wait_group_add(&wg, 3); err != .None { return err }
		for i in 0..<3 {
			ctxs[i] = Wait_Test_Ctx{wg = &wg, delay = time.Duration(i + 1 + round) * time.Millisecond}
			futures[i] = async(wait_test_child, &ctxs[i])
		}
		if err := wait_group_wait(&wg); err != .None { return err }
		if wg.count != 0 { return .Invalid }
		for i in 0..<3 {
			if _, err := await(futures[i]); err != .None { return err }
		}
	}
	return wait_group_destroy(&wg)
}

wait_test_waiter :: proc(wg: ^Wait_Group) -> (int, Error) {
	return 0, wait_group_wait(wg)
}

// A waiter that is cancelled must leave the group's waiter list, so the later
// zero transition and destroy see no stale token.
wait_test_cancel_app :: proc() -> Error {
	wg: Wait_Group
	if err := wait_group_add(&wg, 1); err != .None { return err }
	f := async(wait_test_waiter, &wg)
	if err := sleep(5 * time.Millisecond); err != .None { return err }
	if err := cancel(f); err != .None { return err }
	_, err := await(f)
	if err != .Cancelled { return .Invalid }
	wait_group_lock(&wg)
	left := wg.waiters.first != nil || wg.waiters.last != nil
	wait_group_unlock(&wg)
	if left { return .Invalid }
	wait_group_done(&wg) or_return
	return wait_group_destroy(&wg)
}

@(test)
wait_group_reuse_across_workers :: proc(t: ^testing.T) {
	for workers in 1..=2 {
		err := run(wait_test_reuse_app, Options{workers = workers, max_tasks = 16})
		testing.expect_value(t, err, Error.None)
	}
}

@(test)
wait_group_cancelled_waiter_is_unlinked :: proc(t: ^testing.T) {
	err := run(wait_test_cancel_app, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, Error.None)
}

@(test)
wait_group_counts_and_destroy_outside_run :: proc(t: ^testing.T) {
	wg: Wait_Group
	testing.expect_value(t, wait_group_init(&wg), Error.None)
	testing.expect_value(t, wait_group_done(&wg), Error.Invalid)
	testing.expect_value(t, wait_group_add(&wg, 2), Error.None)
	testing.expect_value(t, wait_group_add(&wg, -3), Error.Invalid)
	testing.expect_value(t, wait_group_destroy(&wg), Error.Busy)
	testing.expect_value(t, wait_group_done(&wg), Error.None)
	testing.expect_value(t, wait_group_wait(&wg), Error.Invalid)
	testing.expect_value(t, wait_group_destroy(&wg), Error.Busy)
	testing.expect_value(t, wait_group_done(&wg), Error.None)
	testing.expect_value(t, wait_group_done(&wg), Error.Invalid)
	testing.expect_value(t, wait_group_destroy(&wg), Error.None)
}

// Deadline tests for wait groups, semaphores and fiber mutexes, run through the
// scheduler. Run with ODIN_TEST_THREADS=1, because run() is process-exclusive.
wg_deadline_timeout_app :: proc() -> Error {
	wg: Wait_Group
	if err := wait_group_add(&wg, 1); err != .None { return err }
	if werr := wait_group_wait_deadline(&wg, deadline_after(2 * time.Millisecond)); werr != .Deadline { return .Invalid }
	if !sync.mutex_try_lock(&wg.mutex) { return .Invalid }
	idle := wg.waiters.first == nil && wg.waiters.last == nil
	sync.mutex_unlock(&wg.mutex)
	if !idle { return .Invalid }
	if wg.count != 1 { return .Invalid }
	// The count is still outstanding, so the group cannot be destroyed yet.
	if derr := wait_group_destroy(&wg); derr != .Busy { return .Invalid }
	if derr := wait_group_done(&wg); derr != .None { return derr }
	if werr := wait_group_wait_deadline(&wg, deadline_after(time.Second)); werr != .None { return werr }
	return wait_group_destroy(&wg)
}

// A zero transition that arrives before the deadline releases the waiter with .None.
wg_child_done :: proc(wg: ^Wait_Group) -> (int, Error) {
	_ = sleep(1 * time.Millisecond)
	return 0, wait_group_done(wg)
}

wg_deadline_release_app :: proc() -> Error {
	wg: Wait_Group
	if err := wait_group_add(&wg, 1); err != .None { return err }
	f := async(wg_child_done, &wg)
	werr := wait_group_wait_deadline(&wg, deadline_after(5 * time.Second))
	_, ferr := await(f)
	if werr != .None { return werr }
	if ferr != .None { return ferr }
	if wg.waiters.first != nil || wg.waiters.last != nil { return .Invalid }
	return wait_group_destroy(&wg)
}

// Repeated expiries must not accumulate waiters in the group.
wg_repeated_timeouts_app :: proc() -> Error {
	wg: Wait_Group
	if err := wait_group_add(&wg, 1); err != .None { return err }
	for _ in 0..<50 {
		if werr := wait_group_wait_deadline(&wg, deadline_after(50 * time.Microsecond)); werr != .Deadline { return .Invalid }
		if wg.waiters.first != nil || wg.waiters.last != nil { return .Invalid }
	}
	if err := wait_group_done(&wg); err != .None { return err }
	return wait_group_destroy(&wg)
}

sem_deadline_app :: proc() -> Error {
	s: Semaphore
	if err := semaphore_init(&s, 1, 0); err != .None { return err }
	defer { _ = close_channel(&s.tokens); _ = chan_destroy(&s.tokens) }
	if aerr := semaphore_acquire_deadline(&s, deadline_after(2 * time.Millisecond)); aerr != .Deadline { return .Invalid }
	if !dl_idle(&s.tokens) { return .Invalid }
	if rerr := semaphore_release(&s); rerr != .None { return rerr }
	return semaphore_acquire_deadline(&s, deadline_after(time.Second))
}

fiber_mutex_deadline_app :: proc() -> Error {
	m: Fiber_Mutex
	if err := fiber_mutex_init(&m); err != .None { return err }
	defer { _ = close_channel(&m.semaphore.tokens); _ = chan_destroy(&m.semaphore.tokens) }
	if err := fiber_mutex_lock(&m); err != .None { return err }
	if lerr := fiber_mutex_lock_deadline(&m, deadline_after(2 * time.Millisecond)); lerr != .Deadline { return .Invalid }
	if uerr := fiber_mutex_unlock(&m); uerr != .None { return uerr }
	return fiber_mutex_lock_deadline(&m, deadline_after(time.Second))
}

@(test)
wait_group_deadline_times_out_and_unlinks :: proc(t: ^testing.T) {
	testing.expect_value(t, run(wg_deadline_timeout_app, Options{workers = 2, max_tasks = 16}), Error.None)
}

@(test)
wait_group_zero_transition_beats_deadline :: proc(t: ^testing.T) {
	testing.expect_value(t, run(wg_deadline_release_app, Options{workers = 2, max_tasks = 16}), Error.None)
}

@(test)
wait_group_repeated_deadlines_leave_no_waiters :: proc(t: ^testing.T) {
	testing.expect_value(t, run(wg_repeated_timeouts_app, Options{workers = 2, max_tasks = 16}), Error.None)
}

@(test)
semaphore_and_fiber_mutex_deadline_times_out :: proc(t: ^testing.T) {
	testing.expect_value(t, run(sem_deadline_app, Options{workers = 2, max_tasks = 16}), Error.None)
	testing.expect_value(t, run(fiber_mutex_deadline_app, Options{workers = 2, max_tasks = 16}), Error.None)
}
