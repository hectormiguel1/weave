package weave

// Scheduler-backed select tests run through run(). Run with ODIN_TEST_THREADS=1:
// run() is process-exclusive, so concurrent test procedures would report .Busy.

import "core:testing"
import "core:time"

Select_Ctx :: struct {
	c:    ^Chan(int),
	n:    int,
	base: int,
}

// Sends base, base+1, ... base+n-1 on ctx.c. Returns the count sent.
select_test_producer :: proc(ctx: ^Select_Ctx) -> (int, Error) {
	for i in 0..<ctx.n {
		if err := chan_send(ctx.c, ctx.base + i); err != .None { return i, err }
	}
	return ctx.n, .None
}

// Blocks once in a receive-only select on ctx.c and returns the chosen index.
select_test_recv_once :: proc(ctx: ^Select_Ctx) -> (int, Error) {
	cases := [1]Select_Case(int){{chan = ctx.c, op = .Recv}}
	idx, _, err := chan_select(cases[:])
	return idx, err
}

// A send and a receive on the same unbuffered channel, with no peer. A select that
// matched its own registrations would complete here. The correct result is a block.
select_test_self_pair :: proc(ctx: ^Select_Ctx) -> (int, Error) {
	cases := [2]Select_Case(int){{chan = ctx.c, op = .Send, value = 7}, {chan = ctx.c, op = .Recv}}
	idx, _, err := chan_select(cases[:])
	return idx, err
}

select_test_close_all :: proc(c: ^Chan(int)) {
	_ = close_channel(c)
	_ = chan_destroy(c)
}

select_test_unbuffered_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer select_test_close_all(&c)
	ctx := Select_Ctx{c = &c, n = 200}
	f := async(select_test_producer, &ctx)
	for i in 0..<200 {
		v, rerr := chan_recv(&c)
		if rerr != .None { return rerr }
		if v != i { return .Invalid }
	}
	sent, perr := await(f)
	if perr != .None { return perr }
	if sent != 200 { return .Invalid }
	return .None
}

select_test_two_channels_app :: proc() -> Error {
	a, _ := chan_make(int, 0)
	b, _ := chan_make(int, 0)
	defer select_test_close_all(&a)
	defer select_test_close_all(&b)
	ctx := Select_Ctx{c = &b, n = 1, base = 40}
	f := async(select_test_producer, &ctx)
	cases := [2]Select_Case(int){{chan = &a, op = .Recv}, {chan = &b, op = .Recv}}
	idx, v, err := chan_select(cases[:])
	if err != .None { return err }
	if idx != 1 || v != 40 { return .Invalid }
	if _, perr := await(f); perr != .None { return perr }
	return .None
}

// Two identical cases on one channel. Each value must arrive exactly once.
select_test_duplicate_app :: proc() -> Error {
	c, _ := chan_make(int, 0)
	defer select_test_close_all(&c)
	ctx := Select_Ctx{c = &c, n = 100}
	f := async(select_test_producer, &ctx)
	cases := [2]Select_Case(int){{chan = &c, op = .Recv}, {chan = &c, op = .Recv}}
	seen: [100]int
	for _ in 0..<100 {
		idx, v, err := chan_select(cases[:])
		if err != .None { return err }
		if idx < 0 || idx > 1 || v < 0 || v >= 100 { return .Invalid }
		seen[v] += 1
	}
	if _, perr := await(f); perr != .None { return perr }
	for count in seen {
		if count != 1 { return .Invalid }
	}
	return .None
}

// Cancels the blocked self-pair at many offsets: before the child starts, while it
// publishes, and after it parks. Every run must end Cancelled with no registration.
select_test_cancel_app :: proc() -> Error {
	c, _ := chan_make(int, 0)
	defer select_test_close_all(&c)
	ctx := Select_Ctx{c = &c}
	for step in 0..<24 {
		f := async(select_test_self_pair, &ctx)
		if err := sleep(time.Duration(step) * 15 * time.Microsecond); err != .None { return err }
		if err := cancel(f); err != .None { return err }
		_, err := await(f)
		if err != .Cancelled { return .Invalid }
		// The cancelled select must leave no registration behind.
		chan_lock(&c)
		left := c.senders.first != nil || c.receivers.first != nil
		chan_unlock(&c)
		if left { return .Invalid }
	}
	return .None
}

select_test_closed_app :: proc() -> Error {
	c, _ := chan_make(int, 0)
	defer select_test_close_all(&c)
	ctx := Select_Ctx{c = &c}
	f := async(select_test_recv_once, &ctx)
	if err := sleep(5 * time.Millisecond); err != .None { return err }
	if err := close_channel(&c); err != .None { return err }
	idx, err := await(f)
	// A receive woken by close reports Closed. Its case index is still the winner.
	if err != .Closed { return .Invalid }
	if idx != 0 { return .Invalid }
	return .None
}

// Buffered FIFO through a select consumer that blocks when the buffer is empty.
select_test_buffered_app :: proc() -> Error {
	c, err := chan_make(int, 3)
	if err != .None { return err }
	defer select_test_close_all(&c)
	ctx := Select_Ctx{c = &c, n = 100}
	f := async(select_test_producer, &ctx)
	cases := [1]Select_Case(int){{chan = &c, op = .Recv}}
	for i in 0..<100 {
		idx, v, rerr := chan_select(cases[:])
		if rerr != .None { return rerr }
		if idx != 0 || v != i { return .Invalid }
	}
	if _, perr := await(f); perr != .None { return perr }
	return .None
}

// Several producers feed one unbuffered and one buffered channel. One consumer
// selects over both. Each value is delivered once and the total is checked.
select_test_stress_app :: proc() -> Error {
	const_per_producer :: 150
	producers :: 3
	unb, _ := chan_make(int, 0)
	buf, _ := chan_make(int, 4)
	defer select_test_close_all(&unb)
	defer select_test_close_all(&buf)

	ctxs: [producers]Select_Ctx
	futures: [producers]Future(int)
	for p in 0..<producers {
		target := &unb if p % 2 == 0 else &buf
		ctxs[p] = Select_Ctx{c = target, n = const_per_producer, base = p * 1000}
		futures[p] = async(select_test_producer, &ctxs[p])
	}

	cases := [2]Select_Case(int){{chan = &unb, op = .Recv}, {chan = &buf, op = .Recv}}
	total := producers * const_per_producer
	sum, received := 0, 0
	for received < total {
		idx, v, err := chan_select(cases[:])
		if err != .None { return err }
		if idx < 0 || idx > 1 { return .Invalid }
		sum += v
		received += 1
	}
	for p in 0..<producers {
		if _, err := await(futures[p]); err != .None { return err }
	}

	expected := 0
	for p in 0..<producers {
		for i in 0..<const_per_producer { expected += p * 1000 + i }
	}
	if sum != expected { return .Invalid }
	return .None
}

@(test)
select_unbuffered_rendezvous_single_and_multi_worker :: proc(t: ^testing.T) {
	for workers in 1..=2 {
		err := run(select_test_unbuffered_app, Options{workers = workers, max_tasks = 16})
		testing.expect_value(t, err, Error.None)
	}
}

@(test)
select_receives_from_the_ready_channel :: proc(t: ^testing.T) {
	err := run(select_test_two_channels_app, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, Error.None)
}

@(test)
select_duplicate_channel_cases_deliver_each_value_once :: proc(t: ^testing.T) {
	for workers in 1..=2 {
		err := run(select_test_duplicate_app, Options{workers = workers, max_tasks = 16})
		testing.expect_value(t, err, Error.None)
	}
}

@(test)
select_cancel_while_blocked_leaves_no_registration :: proc(t: ^testing.T) {
	for workers in 1..=2 {
		err := run(select_test_cancel_app, Options{workers = workers, max_tasks = 16})
		testing.expect_value(t, err, Error.None)
	}
}

@(test)
select_close_wakes_blocked_select :: proc(t: ^testing.T) {
	err := run(select_test_closed_app, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, Error.None)
}

@(test)
select_buffered_channel_keeps_fifo_order :: proc(t: ^testing.T) {
	err := run(select_test_buffered_app, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, Error.None)
}

@(test)
select_stress_across_workers_delivers_every_value :: proc(t: ^testing.T) {
	for workers in 1..=4 {
		err := run(select_test_stress_app, Options{workers = workers, max_tasks = 64})
		testing.expect_value(t, err, Error.None)
	}
}

@(test)
select_default_and_closed_outside_run :: proc(t: ^testing.T) {
	c, _ := chan_make(int, 0)
	cases := [1]Select_Case(int){{chan = &c, op = .Recv}}
	idx, _, err := chan_select(cases[:], true)
	testing.expect_value(t, idx, -1)
	testing.expect_value(t, err, Error.None)

	b, _ := chan_make(int, 1)
	testing.expect_value(t, chan_try_send(&b, 5), Error.None)
	buffered := [1]Select_Case(int){{chan = &b, op = .Recv}}
	bidx, value, rerr := chan_select(buffered[:], true)
	testing.expect_value(t, bidx, 0)
	testing.expect_value(t, value, 5)
	testing.expect_value(t, rerr, Error.None)

	testing.expect_value(t, close_channel(&c), Error.None)
	send := [1]Select_Case(int){{chan = &c, op = .Send, value = 1}}
	idx, _, err = chan_select(send[:])
	testing.expect_value(t, idx, 0)
	testing.expect_value(t, err, Error.Closed)
	testing.expect_value(t, chan_destroy(&c), Error.None)

	testing.expect_value(t, close_channel(&b), Error.None)
	testing.expect_value(t, chan_destroy(&b), Error.None)
}

@(test)
select_rejects_empty_and_nil_cases :: proc(t: ^testing.T) {
	empty: []Select_Case(int)
	idx, _, err := chan_select(empty)
	testing.expect_value(t, idx, -1)
	testing.expect_value(t, err, Error.Invalid)

	nil_case := [1]Select_Case(int){{chan = nil, op = .Recv}}
	idx, _, err = chan_select(nil_case[:], true)
	testing.expect_value(t, idx, -1)
	testing.expect_value(t, err, Error.Invalid)
}
