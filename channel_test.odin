#+test
package weave

import "base:runtime"
import "core:mem"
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

@(test)
channel_destroy_uses_creation_allocator :: proc(t: ^testing.T) {
	saved := context.allocator
	defer { context.allocator = saved }

	create_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&create_track, runtime.heap_allocator(), saved)
	create_track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&create_track)

	other_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&other_track, runtime.heap_allocator(), saved)
	other_track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&other_track)

	create_alloc := mem.tracking_allocator(&create_track)
	other_alloc := mem.tracking_allocator(&other_track)

	context.allocator = create_alloc
	c, err := chan_make(int, 4)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, c.allocator == create_alloc)
	testing.expect_value(t, create_track.total_allocation_count, i64(1))
	testing.expect_value(t, create_track.current_memory_allocated, i64(4 * size_of(int)))

	context.allocator = saved
	testing.expect_value(t, chan_try_send(&c, 7), Error.None)
	v, recv_err := chan_try_recv(&c)
	testing.expect_value(t, recv_err, Error.None)
	testing.expect_value(t, v, 7)

	context.allocator = other_alloc
	testing.expect_value(t, close_channel(&c), Error.None)
	testing.expect_value(t, chan_destroy(&c), Error.None)
	testing.expect_value(t, chan_destroy(&c), Error.None)
	context.allocator = saved

	testing.expect(t, c.buffer == nil)
	testing.expect(t, c.allocator == runtime.Allocator{})
	testing.expect_value(t, c.capacity, 0)
	testing.expect_value(t, c.head, 0)
	testing.expect_value(t, c.count, 0)

	testing.expect_value(t, len(create_track.allocation_map), 0)
	testing.expect_value(t, create_track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(create_track.bad_free_array), 0)
	testing.expect_value(t, create_track.total_allocation_count, i64(1))
	testing.expect_value(t, create_track.total_free_count, i64(1))
	testing.expect_value(t, create_track.total_memory_freed, create_track.total_memory_allocated)

	testing.expect_value(t, other_track.total_allocation_count, i64(0))
	testing.expect_value(t, other_track.total_free_count, i64(0))
	testing.expect_value(t, len(other_track.bad_free_array), 0)
}

@(test)
channel_no_buffer_and_overflow_skip_allocator :: proc(t: ^testing.T) {
	saved := context.allocator
	defer { context.allocator = saved }

	create_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&create_track, runtime.heap_allocator(), saved)
	create_track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&create_track)

	other_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&other_track, runtime.heap_allocator(), saved)
	other_track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&other_track)

	create_alloc := mem.tracking_allocator(&create_track)
	other_alloc := mem.tracking_allocator(&other_track)

	context.allocator = create_alloc
	rv, rv_err := chan_make(int, 0)
	testing.expect_value(t, rv_err, Error.None)
	testing.expect(t, rv.buffer == nil)
	testing.expect(t, rv.allocator == runtime.Allocator{})

	u, u_err := chan_make(Unit, 4)
	testing.expect_value(t, u_err, Error.None)
	testing.expect(t, u.buffer == nil)
	testing.expect(t, u.allocator == runtime.Allocator{})
	testing.expect_value(t, u.capacity, 4)

	ovf, ovf_err := chan_make(i64, max(int)/size_of(i64)+1)
	testing.expect_value(t, ovf_err, Error.Out_Of_Memory)
	testing.expect(t, ovf.buffer == nil)
	testing.expect(t, ovf.allocator == runtime.Allocator{})

	context.allocator = other_alloc
	testing.expect_value(t, close_channel(&rv), Error.None)
	testing.expect_value(t, chan_destroy(&rv), Error.None)
	testing.expect_value(t, close_channel(&u), Error.None)
	testing.expect_value(t, chan_destroy(&u), Error.None)
	context.allocator = saved

	testing.expect_value(t, create_track.total_allocation_count, i64(0))
	testing.expect_value(t, create_track.total_free_count, i64(0))
	testing.expect_value(t, len(create_track.bad_free_array), 0)
	testing.expect_value(t, other_track.total_allocation_count, i64(0))
	testing.expect_value(t, other_track.total_free_count, i64(0))
	testing.expect_value(t, len(other_track.bad_free_array), 0)
}
