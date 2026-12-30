package weave

// Deadline tests for channel and select operations, run through the real scheduler.
// Run with ODIN_TEST_THREADS=1, because run() is process-exclusive.

import "core:sync"
import "core:testing"
import "core:time"

// Closes and destroys a channel. Both calls are best-effort cleanup.
dl_close :: proc(c: ^Chan(int)) {
	_ = close_channel(c)
	_ = chan_destroy(c)
}

// A channel with no registrations and no lock held, as required after any expiry.
dl_idle :: proc(c: ^Chan($T)) -> bool {
	if !sync.mutex_try_lock(&c.mutex) { return false }
	defer sync.mutex_unlock(&c.mutex)
	return c.senders.first == nil && c.receivers.first == nil
}

dl_timeout_recv_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	if _, rerr := chan_recv_deadline(&c, deadline_after(2 * time.Millisecond)); rerr != .Deadline { return .Invalid }
	if !dl_idle(&c) { return .Invalid }
	return .None
}

dl_timeout_send_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	if serr := chan_send_deadline(&c, 9, deadline_after(2 * time.Millisecond)); serr != .Deadline { return .Invalid }
	if !dl_idle(&c) { return .Invalid }
	// The expired send must not have delivered its value, so nothing is waiting.
	if _, terr := chan_try_recv(&c); terr != .Busy { return .Invalid }
	return .None
}

// A deadline already in the past polls once. An empty channel reports .Deadline, and
// a ready buffered channel still completes the operation.
dl_past_deadline_app :: proc() -> Error {
	c, err := chan_make(int, 1)
	if err != .None { return err }
	defer dl_close(&c)
	past := deadline_after(0)
	if _, rerr := chan_recv_deadline(&c, past); rerr != .Deadline { return .Invalid }
	if serr := chan_send_deadline(&c, 5, past); serr != .None { return serr }
	if serr := chan_send_deadline(&c, 6, past); serr != .Deadline { return .Invalid }
	v, rerr := chan_recv_deadline(&c, past)
	if rerr != .None || v != 5 { return .Invalid }
	if !dl_idle(&c) { return .Invalid }
	return .None
}

Dl_Producer :: struct {
	c:     ^Chan(int),
	delay: time.Duration,
	value: int,
}

dl_delayed_send :: proc(p: ^Dl_Producer) -> (int, Error) {
	_ = sleep(p.delay)
	return 0, chan_send(p.c, p.value)
}

// Zero deadline means no timeout: the receive waits for the late sender.
dl_zero_is_no_timeout_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	p := Dl_Producer{c = &c, delay = 3 * time.Millisecond, value = 41}
	f := async(dl_delayed_send, &p)
	v, rerr := chan_recv_deadline(&c, 0)
	_, serr := await(f)
	if rerr != .None { return rerr }
	if v != 41 { return .Invalid }
	return serr
}

// A sender that arrives before the deadline completes the receive normally.
dl_arrives_before_deadline_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	p := Dl_Producer{c = &c, delay = 1 * time.Millisecond, value = 7}
	f := async(dl_delayed_send, &p)
	v, rerr := chan_recv_deadline(&c, deadline_after(2 * time.Second))
	_, serr := await(f)
	if rerr != .None { return rerr }
	if v != 7 { return .Invalid }
	return serr
}

dl_select_timeout_app :: proc() -> Error {
	a, aerr := chan_make(int, 0)
	if aerr != .None { return aerr }
	defer dl_close(&a)
	b, berr := chan_make(int, 0)
	if berr != .None { return berr }
	defer dl_close(&b)
	cases := [2]Select_Case(int){{chan = &a, op = .Recv}, {chan = &b, op = .Send, value = 3}}
	idx, _, err := chan_select(cases[:], false, deadline_after(2 * time.Millisecond))
	if idx != -1 || err != .Deadline { return .Invalid }
	if !dl_idle(&a) || !dl_idle(&b) { return .Invalid }
	return .None
}

// A select whose case is ready at expiry completes that case rather than timing out.
dl_select_ready_at_expiry_app :: proc() -> Error {
	a, aerr := chan_make(int, 0)
	if aerr != .None { return aerr }
	defer dl_close(&a)
	b, berr := chan_make(int, 1)
	if berr != .None { return berr }
	defer dl_close(&b)
	if serr := chan_try_send(&b, 11); serr != .None { return serr }
	cases := [2]Select_Case(int){{chan = &a, op = .Recv}, {chan = &b, op = .Recv}}
	idx, v, err := chan_select(cases[:], false, deadline_after(0))
	if err != .None || idx != 1 || v != 11 { return .Invalid }
	return .None
}

// Each interrupted or expired registration leaves no waiter behind. Repeating the
// timeout many times would accumulate stale records if any were left behind.
dl_repeated_timeouts_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	for _ in 0..<100 {
		if _, rerr := chan_recv_deadline(&c, deadline_after(50 * time.Microsecond)); rerr != .Deadline { return .Invalid }
		if serr := chan_send_deadline(&c, 1, deadline_after(50 * time.Microsecond)); serr != .Deadline { return .Invalid }
	}
	if !dl_idle(&c) { return .Invalid }
	return .None
}

Dl_Stream :: struct {
	c:       ^Chan(int),
	total:   int,
	timeout: time.Duration,
}

// Retries a send that timed out. A send that reports .Deadline must not deliver.
dl_stream_sender :: proc(s: ^Dl_Stream) -> (int, Error) {
	for i in 0..<s.total {
		for {
			err := chan_send_deadline(s.c, i, deadline_after(s.timeout))
			if err == .None { break }
			if err != .Deadline { return i, err }
		}
	}
	return s.total, .None
}

// Under repeated timeouts on both sides, each value arrives exactly once and in order.
dl_stream_no_loss_app :: proc() -> Error {
	c, err := chan_make(int, 2)
	if err != .None { return err }
	defer dl_close(&c)
	s := Dl_Stream{c = &c, total = 300, timeout = 20 * time.Microsecond}
	f := async(dl_stream_sender, &s)
	recv_err: Error
	for i in 0..<s.total {
		for {
			v, rerr := chan_recv_deadline(&c, deadline_after(20 * time.Microsecond))
			if rerr == .Deadline { continue }
			if rerr != .None { recv_err = rerr; break }
			if v != i { recv_err = .Invalid; break }
			break
		}
		if recv_err != .None { break }
	}
	// Closing wakes a sender that is still retrying, so the await below cannot hang.
	if recv_err != .None { _ = close_channel(&c) }
	sent, serr := await(f)
	if recv_err != .None { return recv_err }
	if serr != .None { return serr }
	if sent != s.total { return .Invalid }
	if !dl_idle(&c) { return .Invalid }
	return .None
}

Dl_Closer :: struct {
	c:     ^Chan(int),
	delay: time.Duration,
}

dl_close_later :: proc(p: ^Dl_Closer) -> (int, Error) {
	_ = sleep(p.delay)
	return 0, close_channel(p.c)
}

// Closing the channel wakes a deadline receive with .Closed, not .Deadline.
dl_close_wins_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	p := Dl_Closer{c = &c, delay = 1 * time.Millisecond}
	f := async(dl_close_later, &p)
	_, rerr := chan_recv_deadline(&c, deadline_after(5 * time.Second))
	_, cerr := await(f)
	if rerr != .Closed { return .Invalid }
	if cerr != .None { return cerr }
	if !dl_idle(&c) { return .Invalid }
	return .None
}

dl_send_closed_deadline_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	if cerr := close_channel(&c); cerr != .None { return cerr }
	if serr := chan_send_deadline(&c, 1, deadline_after(5 * time.Second)); serr != .Closed { return .Invalid }
	if !dl_idle(&c) { return .Invalid }
	return .None
}

Dl_Blocked :: struct {
	c:     ^Chan(int),
	delay: time.Duration,
}

dl_blocked_recv :: proc(p: ^Dl_Blocked) -> (int, Error) {
	_, err := chan_recv_deadline(p.c, deadline_after(p.delay))
	return 0, err
}

// Cancelling a task blocked on a deadline receive returns .Cancelled and leaves no
// registration.
dl_cancel_app :: proc() -> Error {
	c, err := chan_make(int, 0)
	if err != .None { return err }
	defer dl_close(&c)
	p := Dl_Blocked{c = &c, delay = 5 * time.Second}
	f := async(dl_blocked_recv, &p)
	_ = sleep(1 * time.Millisecond)
	cerr := cancel(f)
	_, werr := await(f)
	if cerr != .None { return cerr }
	if werr != .Cancelled { return .Invalid }
	if !dl_idle(&c) { return .Invalid }
	return .None
}

// Mutual waits: two tasks block on each other's operations and neither peer can ever
// service the other. The only exit is the shared absolute deadline, so both
// operations must return .Deadline on every interleaving, and no registration may
// remain. The two modes are a receive/receive and a send/send mutual wait.
Dl_Cycle :: struct {
	ch:       ^Chan(int),
	send:     bool,
	deadline: i64,
}

dl_cycle_task :: proc(p: ^Dl_Cycle) -> (int, Error) {
	if p.send {
		return 0, chan_send_deadline(p.ch, 1, p.deadline)
	}
	_, err := chan_recv_deadline(p.ch, p.deadline)
	return 0, err
}

dl_cycle_app :: proc(send: bool) -> Error {
	a, aerr := chan_make(int, 0)
	if aerr != .None { return aerr }
	defer dl_close(&a)
	b, berr := chan_make(int, 0)
	if berr != .None { return berr }
	defer dl_close(&b)
	deadline := deadline_after(3 * time.Millisecond)
	// Left waits on a and right waits on b. Neither channel has a peer on its other end.
	left := Dl_Cycle{ch = &a, send = send, deadline = deadline}
	right := Dl_Cycle{ch = &b, send = send, deadline = deadline}
	fl := async(dl_cycle_task, &left)
	fr := async(dl_cycle_task, &right)
	_, lerr := await(fl)
	_, rerr := await(fr)
	if lerr != .Deadline { return .Invalid }
	if rerr != .Deadline { return .Invalid }
	if !dl_idle(&a) || !dl_idle(&b) { return .Invalid }
	return .None
}

dl_cycle_break_app :: proc() -> Error {
	if err := dl_cycle_app(false); err != .None { return err }
	return dl_cycle_app(true)
}

@(test)
deadline_breaks_mutual_wait_cycle :: proc(t: ^testing.T) {
	testing.expect_value(t, run(dl_cycle_break_app, Options{workers = 2, max_tasks = 16}), Error.None)
}
