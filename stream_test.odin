#+test
package weave

import "core:testing"
import "core:time"

@(test)
stream_batches_wrap_and_close_drain :: proc(t: ^testing.T) {
	s, err := stream_make(int, 3)
	testing.expect_value(t, err, .None)
	sk, src := sink(&s), source(&s)
	for v in ([3]int{10, 11, 12}) { testing.expect_value(t, try_emit(sk, v), .None) }
	testing.expect_value(t, try_emit(sk, 13), .Busy)
	testing.expect_value(t, stream_destroy(&s), .Busy)

	batch: [2]int
	n: int
	n, err = try_receive_many(src, batch[:])
	testing.expect_value(t, err, .None)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, batch[0], 10)
	testing.expect_value(t, batch[1], 11)
	testing.expect_value(t, try_emit(sk, 13), .None) // ring wrap after two reads
	testing.expect_value(t, close_stream(&s), .None)
	testing.expect_value(t, try_emit(sk, 14), .Closed)
	testing.expect_value(t, stream_destroy(&s), .Busy)
	n, err = try_receive_many(src, batch[:])
	testing.expect_value(t, err, .None)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, batch[0], 12)
	testing.expect_value(t, batch[1], 13)
	_, err = try_receive(src)
	testing.expect_value(t, err, .Closed)
	testing.expect_value(t, stream_destroy(&s), .None)
}

@(test)
stream_nil_handles_are_invalid :: proc(t: ^testing.T) {
	sk := Sink(int){}
	src := Source(int){}
	testing.expect_value(t, emit(sk, 1), .Invalid)
	testing.expect_value(t, try_emit(sk, 1), .Invalid)
	_, err := receive(src)
	testing.expect_value(t, err, .Invalid)
	_, err = try_receive(src)
	testing.expect_value(t, err, .Invalid)
	buf: [1]int
	_, err = receive_many(src, buf[:])
	testing.expect_value(t, err, .Invalid)
	testing.expect_value(t, close_stream(cast(^Stream(int))nil), .Invalid)
	testing.expect_value(t, stream_destroy(cast(^Stream(int))nil), .Invalid)
}

Stream_Producer_Test :: struct { sk: Sink(int), id: int }
stream_test_produce :: proc(p: ^Stream_Producer_Test) -> (int, Error) {
	for i in 0..<100 {
		if err := emit(p.sk, p.id*100+i, deadline_after(3*time.Second)); err != .None { return i, err }
	}
	return 100, .None
}

Stream_Consumer_Test :: struct { src: Source(int), values: ^[150]int }
stream_test_consume :: proc(c: ^Stream_Consumer_Test) -> (int, Error) {
	for i in 0..<150 {
		v, err := receive(c.src, deadline_after(3*time.Second))
		if err != .None { return i, err }
		c.values[i] = v
	}
	return 150, .None
}

stream_concurrent_exactly_once_app :: proc() -> Error {
	s, err := stream_make(int, 8)
	if err != .None { return err }
	defer stream_destroy(&s)
	pctx: [3]Stream_Producer_Test
	cvalues: [2][150]int
	cctx: [2]Stream_Consumer_Test
	pf: [3]Future(int)
	cf: [2]Future(int)
	for &f, i in pf {
		pctx[i] = {sink(&s), i}
		f = async(stream_test_produce, &pctx[i])
	}
	for &f, i in cf {
		cctx[i] = {source(&s), &cvalues[i]}
		f = async(stream_test_consume, &cctx[i])
	}
	ok := true
	for f in pf {
		n, e := await(f)
		ok &&= e == .None && n == 100
	}
	close_stream(&s)
	for f in cf {
		n, e := await(f)
		ok &&= e == .None && n == 150
	}
	if !ok { return .Invalid }
	seen: [300]bool
	for values in cvalues {
		for v in values {
			if v < 0 || v >= 300 || seen[v] { return .Invalid }
			seen[v] = true
		}
	}
	return .None
}

@(test)
stream_real_concurrent_producers_and_consumers :: proc(t: ^testing.T) {
	testing.expect_value(t, run(stream_concurrent_exactly_once_app, Options{workers = 4, max_tasks = 32}), Error.None)
}

Stream_Parked_Producer_Test :: struct { sk: Sink(int) }
stream_test_parked_producer :: proc(p: ^Stream_Parked_Producer_Test) -> (int, Error) {
	return 0, emit(p.sk, 2, deadline_after(time.Second))
}

stream_one_worker_admits_parked_producer_app :: proc() -> Error {
	s, err := stream_make(int, 1)
	if err != .None { return err }
	defer { _ = close_stream(&s); _ = stream_destroy(&s) }
	sk, src := sink(&s), source(&s)
	if err = emit(sk, 1); err != .None { return err }
	p := Stream_Parked_Producer_Test{sk}
	f := async(stream_test_parked_producer, &p)
	defer cancel_and_join(f)
	yield()
	if s.channel.senders.first == nil { return .Invalid }
	v: int
	v, err = receive(src, deadline_after(time.Second))
	if err != .None || v != 1 { return .Invalid }
	// The waiting event gets the freed slot before its producer runs again.
	if try_emit(sk, 3) != .Busy { return .Invalid }
	n: int
	n, err = await(f)
	if err != .None || n != 0 { return .Invalid }
	buf: [3]int
	count, recv_err := receive_many(src, buf[:], deadline_after(time.Second))
	if count != 1 || recv_err != .None || buf[0] != 2 { return .Invalid }
	return .None
}

@(test)
stream_one_worker_admits_parked_producer_fifo :: proc(t: ^testing.T) {
	testing.expect_value(t, run(stream_one_worker_admits_parked_producer_app, Options{workers = 1, max_tasks = 8}), Error.None)
}

@(test)
stream_failed_sends_leave_no_events :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		s := stream_make(int, 1) or_return
		defer stream_destroy(&s)
		defer close_stream(&s)
		out := sink(&s)
		emit(out, 1) or_return
		if emit(out, 2, deadline_now_ns()) != .Deadline { return .Invalid }
		p := Stream_Parked_Producer_Test{out}
		f := async(stream_test_parked_producer, &p)
		yield()
		if cancel_and_join(f) != .Cancelled { return .Invalid }
		if v, e := try_receive(source(&s)); e != .None || v != 1 { return .Invalid }
		if _, e := try_receive(source(&s)); e != .Busy { return .Invalid }
		return .None
	}, {workers = 1})
	testing.expect_value(t, err, Error.None)
}
