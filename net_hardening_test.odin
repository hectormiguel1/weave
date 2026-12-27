package weave

import "core:sync"
import "core:testing"
import "core:time"

// Deterministic checks of partial transfers, concurrent directions, cancellation, deadlines and
// close/reuse. Each assertion depends on the byte sequence and on the error values, never on
// how many bytes one syscall happened to move.

// Receives `total` pattern bytes (net_pattern(seed, i)), requesting at most sizes[k] bytes on the
// k-th call. Returns the bytes verified and the first error.
net_recv_pattern_sizes :: proc(sock: TCP_Socket, total: int, seed: u8, sizes: []int) -> (int, Error) {
	buf := make([]u8, 1 << 16)
	defer delete(buf)
	got, step := 0, 0
	for got < total {
		want := min(min(sizes[step % len(sizes)], total - got), len(buf))
		step += 1
		n, err := recv(sock, buf[:want])
		if n < 0 || n > want { return got, .Invalid }
		for j in 0..<n {
			if buf[j] != net_pattern(seed, got + j) { return got + j, .Invalid }
		}
		got += n
		if err != .None { return got, err }
	}
	return got, .None
}

// Reads pattern bytes, which start at stream index `start`, until the peer's end of stream. Returns
// the bytes verified; the error is .EOF when the stream ended cleanly, the only expected outcome.
net_drain_pattern_until_eof :: proc(sock: TCP_Socket, seed: u8, start: int) -> (int, Error) {
	buf := make([]u8, 1 << 16)
	defer delete(buf)
	got := 0
	for {
		n, err := recv(sock, buf[:])
		for j in 0..<n {
			if buf[j] != net_pattern(seed, start + got + j) { return got + j, .Invalid }
		}
		got += n
		if err != .None { return got, err }
	}
}

Net_Deadline_Send_Args :: struct { sock: TCP_Socket, bytes: int, seed: u8 }

net_send_pattern_deadline :: proc(a: Net_Deadline_Send_Args) -> (int, Error) {
	buf := make([]u8, a.bytes)
	defer delete(buf)
	for i in 0..<len(buf) { buf[i] = net_pattern(a.seed, i) }
	return send_all(a.sock, buf, deadline_after(200 * time.Millisecond))
}

@(test)
net_partial_recv_sizes_preserve_stream :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)

		total := 1 << 20
		sender := async(net_pump_send, Net_Pump_Args{sock = server, bytes = total, seed = 11})
		got, rerr := net_recv_pattern_sizes(client, total, 11, []int{1, 7, 4096, 3, 65537})
		if rerr != .None { close(server) }
		sent, serr := net_wait_future(sender)
		if rerr != .None || got != total { return .Invalid }
		if serr != .None || sent != total { return .Invalid }
		return .None
	}, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

// A send with a deadline stops with a partial count. Every byte it counted must reach the peer, in
// order, and nothing more: the peer reads until end of stream and gets exactly `sent` bytes.
@(test)
net_send_deadline_partial_count_matches_peer :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(client)

		total := 64 << 20
		sender := async(net_send_pattern_deadline, Net_Deadline_Send_Args{sock = server, bytes = total, seed = 13})

		// The helper starts its deadline after filling the payload. The peer does not
		// read until the sender times out, so this check cannot stall waiting for a prefix.
		sent, serr := net_wait_future(sender)
		if serr != .Deadline { close(server); return .Invalid }
		if sent <= 0 || sent >= total { close(server); return .Invalid }

		// Closing after the sender returned delivers everything it counted, then end of stream.
		close(server)
		rest, eerr := net_drain_pattern_until_eof(client, 13, 0)
		if eerr != .EOF { return .Invalid }
		if rest != sent { return .Invalid }
		return .None
	}, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

// Cancelling a parked send keeps the progress already accepted by the kernel. The peer receives
// exactly the counted bytes, verified, and then end of stream.
@(test)
net_cancel_parked_send_keeps_progress :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(client)

		total := 64 << 20
		sender := async(net_pump_send, Net_Pump_Args{sock = server, bytes = total, seed = 17})
		net_wait_parked(server, false)
		sent, cerr := net_cancel_future(sender)
		if cerr != .Cancelled { close(server); return .Invalid }
		if sent <= 0 || sent >= total { close(server); return .Invalid }

		close(server)
		got, eerr := net_drain_pattern_until_eof(client, 17, 0)
		if eerr != .EOF || got != sent { return .Invalid }
		return .None
	}, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

// A parked read and a parked write on one socket are independent. Cancelling the read does not
// disturb the write, which then completes with every byte delivered.
@(test)
net_cancel_read_leaves_parked_write_running :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)

		total := 64 << 20
		reader := async(net_recv_one, server)
		net_wait_parked(server, true)
		writer := async(net_pump_send, Net_Pump_Args{sock = server, bytes = total, seed = 19})
		net_wait_parked(server, false)

		if _, rcerr := net_cancel_future(reader); rcerr != .Cancelled { return .Invalid }

		got, rerr := net_recv_pattern_sizes(client, total, 19, []int{65536})
		if rerr != .None || got != total { return .Invalid }
		sent, werr := net_wait_future(writer)
		if werr != .None || sent != total { return .Invalid }
		return .None
	}, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

Net_Churn_Args :: struct { id, rounds: int }

// Opens, uses, closes and reopens UDP sockets in a tight loop. Each socket sends to itself, so a
// datagram from another task's socket would fail the token check. A closed handle must keep
// returning .Closed even after its slot and descriptor number have been reused.
net_churn_task :: proc(a: Net_Churn_Args) -> Error {
	for round in 0..<a.rounds {
		sock, err := udp_socket(net_loopback_endpoint())
		if err != .None { return err }
		endpoint, eerr := local_endpoint(sock)
		if eerr != .None { close(sock); return eerr }

		token := [4]u8{u8(a.id), u8(round), u8(round >> 8), 0xA5}
		if sent, serr := send_to(sock, token[:], endpoint); serr != .None || sent != 4 { close(sock); return .Invalid }
		buf: [8]u8
		n, _, rerr := recv_from(sock, buf[:])
		if rerr != .None || n != 4 || buf[0] != token[0] || buf[1] != token[1] || buf[3] != 0xA5 { close(sock); return .Invalid }

		stale := sock
		close(sock)
		if _, _, serr := recv_from(stale, buf[:]); serr != .Closed { return .Invalid }
		if _, serr := send_to(stale, token[:], endpoint); serr != .Closed { return .Invalid }
		yield()
	}
	return .None
}

@(test)
net_rapid_close_reuse_across_workers :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		futures: [8]Future(Error)
		for i in 0..<len(futures) {
			futures[i] = async(net_churn_task, Net_Churn_Args{id = i, rounds = 200})
		}
		result := Error.None
		for f in futures {
			value, status := net_wait_future(f)
			if status != .None && result == .None { result = status }
			if value != .None && result == .None { result = value }
		}
		return result
	}, Options{workers = 4, max_tasks = 32})
	testing.expect_value(t, err, .None)
}

// The ticker runs on the same worker as a long transfer. It must get CPU time while the transfer
// is in flight, and the transfer must still deliver every byte in order.
Net_Ticker_Args :: struct { finished: ^i32, ticks: ^int }

net_ticker_task :: proc(a: Net_Ticker_Args) {
	for sync.atomic_load(a.finished) == 0 {
		a.ticks^ += 1
		yield()
	}
}

@(test)
net_send_all_yields_to_other_tasks :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)

		total := 16 << 20
		finished: i32
		ticks := 0
		ticker := async(net_ticker_task, Net_Ticker_Args{finished = &finished, ticks = &ticks})
		sender := async(net_pump_send, Net_Pump_Args{sock = server, bytes = total, seed = 23})
		got, rerr := net_pump_recv(Net_Pump_Args{sock = client, bytes = total, seed = 23})
		if rerr != .None { close(server) }
		sent, serr := net_wait_future(sender)
		sync.atomic_store(&finished, 1)
		_, _ = net_wait_future(ticker)
		if rerr != .None || got != total { return .Invalid }
		if serr != .None || sent != total { return .Invalid }
		if ticks == 0 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

Net_Ping_Args :: struct {
	sock:   TCP_Socket,
	rounds: int,
	server: bool,
	seed:   u8,
}

net_ping_task :: proc(a: Net_Ping_Args) -> Error {
	buf: [16]u8
	for r in 0..<a.rounds {
		tag := u8(r * 13) ~ a.seed
		if a.server {
			got := 0
			for got < len(buf) {
				n, err := recv(a.sock, buf[got:])
				if err != .None { return err }
				got += n
			}
			if buf[0] != tag || buf[15] != ~tag { return .Invalid }
			buf[0] = ~tag
			buf[15] = tag
			if sent, err := send_all(a.sock, buf[:]); err != .None || sent != len(buf) { return err != .None ? err : .IO }
		} else {
			buf[0] = tag
			buf[15] = ~tag
			if sent, err := send_all(a.sock, buf[:]); err != .None || sent != len(buf) { return err != .None ? err : .IO }
			got := 0
			for got < len(buf) {
				n, err := recv(a.sock, buf[got:])
				if err != .None { return err }
				got += n
			}
			if buf[0] != ~tag || buf[15] != tag { return .Invalid }
		}
	}
	return .None
}

// Repeatedly parks and wakes both ends across multiple concurrent pairs and workers.
// Exercises edge-triggered readiness delivery and guards against lost wakeups.
@(test)
net_ping_pong_repeated_edge_waits :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		PAIRS :: 4
		ROUNDS :: 250
		servers: [PAIRS]TCP_Socket
		clients: [PAIRS]TCP_Socket
		opened := 0
		defer for i in 0..<opened {
			close(servers[i])
			close(clients[i])
		}
		for i in 0..<PAIRS {
			s, c, perr := net_connected_pair()
			if perr != .None { return perr }
			servers[i], clients[i] = s, c
			opened += 1
		}
		futs: [PAIRS * 2]Future(Error)
		for i in 0..<PAIRS {
			seed := u8(i + 1)
			futs[i*2] = async(net_ping_task, Net_Ping_Args{sock = servers[i], rounds = ROUNDS, server = true, seed = seed})
			futs[i*2+1] = async(net_ping_task, Net_Ping_Args{sock = clients[i], rounds = ROUNDS, server = false, seed = seed})
		}
		result := Error.None
		for f in futs {
			v, status := net_wait_future(f)
			if status != .None && result == .None { result = status }
			if v != .None && result == .None { result = v }
		}
		return result
	}, Options{workers = 2, max_tasks = 32})
	testing.expect_value(t, err, .None)
}

// After a deadline expiry or a cancelled wait, readiness notifications must still wake
// subsequent parked operations on the same socket.
@(test)
net_deadline_and_cancel_preserve_subsequent_waits :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)

		// 1. Deadline expiry on recv, followed by a parked recv that is woken by peer send.
		buf: [4]u8
		if _, derr := recv(server, buf[:], deadline_after(15 * time.Millisecond)); derr != .Deadline { return .Invalid }
		reader := async(net_recv_one, server)
		net_wait_parked(server, true)
		if sent, serr := send_all(client, []u8{0x11, 0x22, 0x33, 0x44}); serr != .None || sent != 4 { return .Invalid }
		if n, rerr := net_wait_future(reader); rerr != .None || n != 4 { return .Invalid }

		// 2. Cancelled parked recv, followed by another parked recv woken by peer send.
		cancelled_reader := async(net_recv_one, server)
		net_wait_parked(server, true)
		if _, cerr := net_cancel_future(cancelled_reader); cerr != .Cancelled { return .Invalid }
		reader2 := async(net_recv_one, server)
		net_wait_parked(server, true)
		if sent, serr := send_all(client, []u8{0x55, 0x66}); serr != .None || sent != 2 { return .Invalid }
		if n, rerr := net_wait_future(reader2); rerr != .None || n != 2 { return .Invalid }

		// 3. Cancelled parked write, followed by draining peer and a fresh send_all that completes.
		total := 64 << 20
		writer := async(net_pump_send, Net_Pump_Args{sock = server, bytes = total, seed = 29})
		net_wait_parked(server, false)
		sent_before, werr := net_cancel_future(writer)
		if werr != .Cancelled || sent_before <= 0 || sent_before >= total { return .Invalid }
		got_before, gerr := net_recv_pattern_sizes(client, sent_before, 29, []int{65536})
		if gerr != .None || got_before != sent_before { return .Invalid }

		tail := []u8{0xAA, 0xBB, 0xCC, 0xDD}
		if sent_tail, terr := send_all(server, tail); terr != .None || sent_tail != len(tail) { return .Invalid }
		tail_buf: [4]u8
		if n, rerr := recv(client, tail_buf[:]); rerr != .None || n != 4 || tail_buf[0] != 0xAA || tail_buf[3] != 0xDD { return .Invalid }
		return .None
	}, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

Net_Close_Race_Args :: struct { sock: TCP_Socket, ready: ^i32 }

net_close_race_reader :: proc(a: Net_Close_Race_Args) -> Error {
	buf: [4096]u8
	sync.atomic_add(a.ready, 1)
	for {
		_, err := recv(a.sock, buf[:])
		if err != .None {
			if err == .Closed || err == .EOF || err == .IO { return .None }
			return err
		}
	}
}

net_close_race_writer :: proc(a: Net_Close_Race_Args) -> Error {
	buf: [4096]u8
	sync.atomic_add(a.ready, 1)
	for {
		_, err := send(a.sock, buf[:])
		if err != .None {
			if err == .Closed || err == .IO { return .None }
			return err
		}
		yield()
	}
}

net_close_race_local :: proc(a: Net_Close_Race_Args) -> Error {
	sync.atomic_add(a.ready, 1)
	for {
		_, err := local_endpoint(a.sock)
		if err != .None {
			if err == .Closed { return .None }
			return err
		}
		yield()
	}
}

// Races concurrent recv, send, local_endpoint and close across workers, then verifies stale
// handles stay closed even after immediate slot and descriptor reuse.
@(test)
net_concurrent_io_and_close_race :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		for _ in 0..<24 {
			server, client, perr := net_connected_pair()
			if perr != .None { return perr }
			stale_server := server
			ready: i32
			rf := async(net_close_race_reader, Net_Close_Race_Args{sock = server, ready = &ready})
			wf := async(net_close_race_writer, Net_Close_Race_Args{sock = server, ready = &ready})
			lf := async(net_close_race_local, Net_Close_Race_Args{sock = server, ready = &ready})
			// Let the concurrent tasks start touching the handle across workers.
			for sync.atomic_load(&ready) < 3 { yield() }
			_, _ = send(client, []u8{1, 2, 3, 4})
			yield()
			close(server)
			// Re-open a fresh socket immediately to exercise slot + fd recycling.
			fresh, ferr := udp_socket(net_loopback_endpoint())
			if ferr != .None { close(client); return ferr }

			rv, rs := net_wait_future(rf)
			wv, ws := net_wait_future(wf)
			lv, ls := net_wait_future(lf)
			close(client)
			defer close(fresh)
			if rs != .None || ws != .None || ls != .None { return .Invalid }
			if rv != .None || wv != .None || lv != .None { return .Invalid }

			scratch: [4]u8
			if _, serr := recv(stale_server, scratch[:]); serr != .Closed { return .Invalid }
			if _, serr := send(stale_server, scratch[:1]); serr != .Closed { return .Invalid }
			if _, serr := local_endpoint(stale_server); serr != .Closed { return .Invalid }
		}
		return .None
	}, Options{workers = 4, max_tasks = 32})
	testing.expect_value(t, err, .None)
}

// Sequential weave.run calls on the same OS thread must not observe stale cached runtime pointers.
@(test)
net_sequential_runtimes_refresh_lookup :: proc(t: ^testing.T) {
	for _ in 0..<4 {
		err := run(proc() -> Error {
			server, client, perr := net_connected_pair()
			if perr != .None { return perr }
			defer close(server)
			defer close(client)
			if sent, serr := send_all(client, []u8{0x42, 0x43}); serr != .None || sent != 2 { return .Invalid }
			buf: [2]u8
			if n, rerr := recv(server, buf[:]); rerr != .None || n != 2 || buf[0] != 0x42 || buf[1] != 0x43 { return .Invalid }
			return .None
		}, Options{workers = 2, max_tasks = 16})
		testing.expect_value(t, err, .None)
	}
}
