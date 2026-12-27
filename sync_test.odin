package weave

// Wait group tests that block through the real scheduler. Run with
// ODIN_TEST_THREADS=1, because run() is process-exclusive.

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
