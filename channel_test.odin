package weave

import "core:testing"

@(test)
channel_buffered_fifo_and_close :: proc(t: ^testing.T) {
	c, err := chan_make(int, 2)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, chan_try_send(&c, 11), .None)
	testing.expect_value(t, chan_try_send(&c, 22), .None)
	testing.expect_value(t, chan_try_send(&c, 33), .Busy)
	testing.expect_value(t, close_channel(&c), .None)
	v1, e1 := chan_try_recv(&c)
	v2, e2 := chan_try_recv(&c)
	_, e3 := chan_try_recv(&c)
	testing.expect_value(t, v1, 11)
	testing.expect_value(t, v2, 22)
	testing.expect_value(t, e1, .None)
	testing.expect_value(t, e2, .None)
	testing.expect_value(t, e3, .Closed)
	testing.expect_value(t, chan_try_send(&c, 44), .Closed)
	testing.expect_value(t, chan_destroy(&c), .None)
}

@(test)
channel_rendezvous_try_requires_waiter :: proc(t: ^testing.T) {
	c, err := chan_make(string, 0)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, chan_try_send(&c, "value"), .Busy)
	_, recv_err := chan_try_recv(&c)
	testing.expect_value(t, recv_err, .Busy)
	testing.expect_value(t, close_channel(&c), .None)
	_, closed_err := chan_try_recv(&c)
	testing.expect_value(t, closed_err, .Closed)
}

@(test)
fiber_mutex_basic :: proc(t: ^testing.T) {
	m: Fiber_Mutex
	testing.expect_value(t, fiber_mutex_init(&m), .None)
	testing.expect_value(t, fiber_mutex_try_lock(&m), .None)
	testing.expect_value(t, fiber_mutex_try_lock(&m), .Busy)
	testing.expect_value(t, fiber_mutex_unlock(&m), .None)
	testing.expect_value(t, fiber_mutex_try_lock(&m), .None)
}

@(test)
semaphore_and_wait_group_basic :: proc(t: ^testing.T) {
	s: Semaphore
	testing.expect_value(t, semaphore_init(&s, 2, 1), .None)
	testing.expect_value(t, semaphore_try_acquire(&s), .None)
	testing.expect_value(t, semaphore_try_acquire(&s), .Busy)
	testing.expect_value(t, semaphore_release(&s), .None)
	testing.expect_value(t, semaphore_try_acquire(&s), .None)

	wg: Wait_Group
	testing.expect_value(t, wait_group_init(&wg), .None)
	testing.expect_value(t, wait_group_done(&wg), .Invalid)
	testing.expect_value(t, wait_group_add(&wg, 1), .None)
	testing.expect_value(t, wait_group_done(&wg), .None)
	testing.expect_value(t, wait_group_wait(&wg), .None)
}


@(test)
channel_cancel_in_middle_preserves_fifo :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		c, e := chan_make(int, 0)
		if e != .None { return e }
		defer chan_destroy(&c)
		defer close_channel(&c)
		futures: [64]Future(Unit)
		for &f, i in futures {
			f = async(proc(a: struct{c: ^Chan(int), i: int}) -> (Unit, Error) {
				return {}, chan_send(a.c, a.i)
			}, {&c, i})
		}
		defer { for f in futures { _ = cancel_and_join(f) } }
		// Run each sender to its park before unlinking alternating records.
		for _ in 0..<len(futures) { yield() }
		for f, i in futures {
			if i % 2 == 1 && cancel_and_join(f) != .Cancelled { return .Invalid }
		}
		for f, i in futures {
			if i % 2 == 1 { continue }
			if v, recv_err := chan_try_recv(&c); recv_err != .None || v != i { return .Invalid }
			_ = await(f) or_return
		}
		if c.senders.first != nil || c.senders.last != nil { return .Invalid }
		return .None
	}, {workers = 1})
	testing.expect_value(t, err, Error.None)
}

@(test)
semaphore_large_limit_uses_only_count :: proc(t: ^testing.T) {
	s: Semaphore
	testing.expect_value(t, semaphore_init(&s, 1<<30, 1<<30), Error.None)
	testing.expect_value(t, len(s.tokens.buffer), 0)
	testing.expect_value(t, semaphore_release(&s), Error.Busy)
	testing.expect_value(t, semaphore_try_acquire(&s), Error.None)
	testing.expect_value(t, semaphore_release(&s), Error.None)
}
