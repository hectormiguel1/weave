#+test
package weave

// Portable socket tests, run on every target. Linux-only checks (RLIMIT_NOFILE, pid-derived
// addresses, the 12000-socket table) live in net_linux_test.odin.

import "core:io"
import stdnet "core:net"
import "core:testing"
import "core:time"

net_loopback_endpoint :: proc() -> stdnet.Endpoint {
	return {address = stdnet.IP4_Address{127, 0, 0, 1}, port = 0}
}

net_accept_one :: proc(listener: TCP_Socket) -> (TCP_Socket, Error) {
	client, _, err := accept(listener)
	return client, err
}

net_dial_one :: proc(endpoint: stdnet.Endpoint) -> (TCP_Socket, Error) {
	return dial_tcp(endpoint)
}

net_recv_one :: proc(sock: TCP_Socket) -> (int, Error) {
	buf: [8]u8
	return recv(sock, buf[:])
}

net_recv_empty_udp :: proc(sock: UDP_Socket) -> (int, Error) {
	buf: [1]u8
	n, _, err := recv_from(sock, buf[:0])
	return n, err
}

net_cancel_future :: proc(future: Future($T)) -> (T, Error) {
	if err := cancel(future); err != .None { return T{}, err }
	return await(future)
}

// The token is stored under the entry lock before the waiter parks, so this is the parked state for tests.
// Bound the poll so a broken wait reports .Deadline instead of hanging the suite.
net_wait_parked :: proc(sock: TCP_Socket, read: bool) -> Error {
	return net_wait_socket_parked(sock.runtime, sock.fd, sock.generation, read)
}

@(private)
net_wait_socket_parked :: proc(runtime: u64, fd: Socket_Fd, generation: u64, read: bool) -> Error {
	r := _net_runtime(runtime)
	deadline := deadline_after(time.Second)
	for {
		if _net_is_parked(r, fd, generation, read) { return .None }
		if deadline_now_ns() >= deadline { return .Deadline }
		yield()
	}
}

net_connected_pair :: proc() -> (server, client: TCP_Socket, err: Error) {
	listener, lerr := listen_tcp(net_loopback_endpoint())
	if lerr != .None { return {}, {}, lerr }
	defer close(listener)
	endpoint, eerr := local_endpoint(listener)
	if eerr != .None { return {}, {}, eerr }
	accept_future := async(net_accept_one, listener)
	client_future := async(net_dial_one, endpoint)
	accepted, aerr := await(accept_future)
	dialed, derr := await(client_future)
	if aerr != .None || derr != .None {
		if aerr == .None { close(accepted) }
		if derr == .None { close(dialed) }
		if aerr != .None { return {}, {}, aerr }
		return {}, {}, derr
	}
	return accepted, dialed, .None
}

net_pattern :: proc(seed: u8, index: int) -> u8 {
	return u8(index * 31) ~ seed
}

Net_Pump_Args :: struct { sock: TCP_Socket, bytes: int, seed: u8 }

// Sends `bytes` pattern bytes in one send_all call. The whole payload is one buffer, so a large
// transfer parks once the socket buffers fill.
net_pump_send :: proc(a: Net_Pump_Args) -> (int, Error) {
	buf := make([]u8, a.bytes)
	defer delete(buf)
	for i in 0..<len(buf) { buf[i] = net_pattern(a.seed, i) }
	return send_all(a.sock, buf)
}

// Receives and verifies `bytes` pattern bytes that the peer generated with seed a.seed.
net_pump_recv :: proc(a: Net_Pump_Args) -> (int, Error) {
	buf := make([]u8, 64 * 1024)
	defer delete(buf)
	total := 0
	for total < a.bytes {
		want := min(len(buf), a.bytes - total)
		n, err := recv(a.sock, buf[:want])
		for j in 0..<n {
			if buf[j] != net_pattern(a.seed, total + j) { return total, .Invalid }
		}
		total += n
		if err != .None { return total, err }
	}
	return total, .None
}

Net_Sticky_Result :: struct { first, second, send: Error, data: [4]u8, read_after: int }
Net_Sticky_Args :: struct { sock: TCP_Socket, out: ^Net_Sticky_Result }

// Runs as its own task. It cancels itself while bytes are already waiting, so the cancel must
// be reported before any data is read, and it stays set for every later call.
net_sticky_cancel_child :: proc(a: Net_Sticky_Args) {
	task_cancel(current_task())
	n1, e1 := recv(a.sock, a.out.data[:])
	_, e2 := recv(a.sock, a.out.data[:])
	_, e3 := send(a.sock, a.out.data[:1])
	a.out.first, a.out.second, a.out.send = e1, e2, e3
	a.out.read_after = n1
}

Net_Deadline_Args :: struct { sock: TCP_Socket, deadline_ns: i64 }

// Parked recv with a deadline and nothing to read. Returns .Deadline after the deadline passes.
net_recv_deadline :: proc(a: Net_Deadline_Args) -> (int, Error) {
	buf: [4]u8
	return recv(a.sock, buf[:], a.deadline_ns)
}

// Only for cases that own both endpoints until the test body returns.
@(private)
net_test_pair :: proc(t: ^testing.T, options: Options, body: proc(TCP_Socket, TCP_Socket) -> Error, loc := #caller_location) {
	err := run_with_data(proc(check: proc(TCP_Socket, TCP_Socket) -> Error) -> Error {
		server, client := net_connected_pair() or_return
		defer close(server)
		defer close(client)
		return check(server, client)
	}, body, options)
	testing.expect_value(t, err, Error.None, loc)
}

@(test)
net_tcp_loopback_delayed_client :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener, listen_err := listen_tcp(net_loopback_endpoint())
		if listen_err != .None { return listen_err }
		defer close(listener)
		endpoint, endpoint_err := local_endpoint(listener)
		if endpoint_err != .None { return endpoint_err }

		accept_future := async(net_accept_one, listener)
		if err := net_wait_parked(listener, true); err != .None { _ = cancel_and_join(accept_future); return err }
		client, dial_err := dial_tcp(endpoint)
		if dial_err != .None { _, _ = await(accept_future); return dial_err }
		defer close(client)
		server, accept_err := await(accept_future)
		if accept_err != .None { return accept_err }
		defer close(server)
		sent, send_err := send_all(client, []u8{0x57, 0x65, 0x61, 0x76})
		if send_err != .None { return send_err }
		if sent != 4 { return .Invalid }
		buf: [8]u8
		count, recv_err := recv(server, buf[:])
		if recv_err != .None { return recv_err }
		if count != 4 || string(buf[:4]) != "Weav" { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_tcp_listener_gets_its_port_back :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		endpoint := net_loopback_endpoint()
		for _ in 0 ..< 2 { // the first takes a free port, the second the same one
			listener := listen_tcp(endpoint) or_return
			defer close(listener)
			endpoint = local_endpoint(listener) or_return
			client := dial_tcp(endpoint) or_return
			defer close(client)
			server, _ := accept(listener) or_return
			close(server) // the side that closes first keeps the port for a minute
		}
		when ODIN_OS == .Linux { // without it the port is still taken
			if _, refused := listen_tcp(endpoint, reuse_address = false); refused != .IO { return .Invalid }
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_tcp_rejects_missing_address :: proc(t: ^testing.T) {
	_, missing_err := _net_address({})
	testing.expect_value(t, missing_err, Error.Invalid)
	_, ip4_err := _net_address(net_loopback_endpoint())
	testing.expect_value(t, ip4_err, Error.None)
	_, ip6_err := _net_address(stdnet.Endpoint{address = stdnet.IP6_Loopback, port = 0})
	testing.expect_value(t, ip6_err, Error.None)

	errs: [2]Error
	err := run_with_data(proc(out: ^[2]Error) -> Error {
		listener, listen_err := listen_tcp({})
		if listen_err == .None {
			close(listener)
		}
		client, dial_err := dial_tcp({})
		if dial_err == .None {
			close(client)
		}
		out^ = {listen_err, dial_err}
		return .None
	}, &errs, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, errs[0], Error.Invalid)
	testing.expect_value(t, errs[1], Error.Invalid)
}

@(test)
net_tcp_cancel_and_close_during_wait :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener, listen_err := listen_tcp(net_loopback_endpoint())
		if listen_err != .None { return listen_err }
		defer close(listener)
		endpoint, endpoint_err := local_endpoint(listener)
		if endpoint_err != .None { return endpoint_err }

		accept_future := async(net_accept_one, listener)
		client_future := async(net_dial_one, endpoint)
		server, accept_err := await(accept_future)
		if accept_err != .None { _, _ = await(client_future); return accept_err }
		client, dial_err := await(client_future)
		if dial_err != .None { close(server); return dial_err }
		defer close(server)
		defer close(client)

		read_future := async(net_recv_one, server)
		if err := sleep(10 * time.Millisecond); err != .None { _, _ = net_cancel_future(read_future); return err }
		_, read_err := net_cancel_future(read_future)
		if read_err != .Cancelled { return .Invalid }
		close(server)
		close(client)

		// Use a fresh connection for close-during-read so each operation owns
		// an independent readiness registration.
		accept_again := async(net_accept_one, listener)
		client_again_future := async(net_dial_one, endpoint)
		server_again, accept_again_err := await(accept_again)
		if accept_again_err != .None { _, _ = await(client_again_future); return accept_again_err }
		client_again, client_again_err := await(client_again_future)
		if client_again_err != .None { close(server_again); return client_again_err }
		defer close(client_again)
		close_read := async(net_recv_one, server_again)
		if err := sleep(10 * time.Millisecond); err != .None { _, _ = net_cancel_future(close_read); return err }
		close(server_again)
		_, close_err := await(close_read)
		if close_err != .Closed { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_udp_empty_datagram :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		receiver, recv_err := udp_socket(net_loopback_endpoint())
		if recv_err != .None { return recv_err }
		defer close(receiver)
		receiver_endpoint, endpoint_err := local_endpoint(receiver)
		if endpoint_err != .None { return endpoint_err }
		sender, send_err := udp_socket(net_loopback_endpoint())
		if send_err != .None { return send_err }
		defer close(sender)

		read_future := async(net_recv_empty_udp, receiver)
		if err := net_wait_socket_parked(receiver.runtime, receiver.fd, receiver.generation, true); err != .None {
			_, _ = net_cancel_future(read_future)
			return err
		}
		sent, send_to_err := send_to(sender, []u8{}, receiver_endpoint)
		if send_to_err != .None { _, _ = net_cancel_future(read_future); return send_to_err }
		if sent != 0 { _, _ = net_cancel_future(read_future); return .Invalid }
		count, read_err := await(read_future)
		if read_err != .None { return read_err }
		if count != 0 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_cancel_parked_recv_keeps_handle_valid :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		read_future := async(net_recv_one, server)
		if err := net_wait_parked(server, true); err != .None { _ = cancel_and_join(read_future); return err }
		if _, cerr := net_cancel_future(read_future); cerr != .Cancelled { return .Invalid }

		// The cancelled task did not close the socket, so a later exchange still works.
		if sent, serr := send_all(client, []u8{1, 2, 3, 4}); serr != .None || sent != 4 { return .Invalid }
		buf: [8]u8
		n, rerr := recv(server, buf[:])
		if rerr != .None || n != 4 || buf[3] != 4 { return .Invalid }
		return .None
	})
}

@(test)
net_cancel_is_sticky_on_ready_recv :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		if sent, serr := send_all(client, []u8{9, 8, 7, 6}); serr != .None || sent != 4 { return .Invalid }
		// Data is already waiting, so the only thing that can stop recv is the cancel.
		result: Net_Sticky_Result
		child := async(net_sticky_cancel_child, Net_Sticky_Args{sock = server, out = &result})
		if _, werr := await(child); werr != .None { return werr }
		if result.first != .Cancelled || result.second != .Cancelled || result.send != .Cancelled { return .Invalid }
		if result.read_after != 0 { return .Invalid }

		// The data was never consumed, so an uncancelled task still receives it.
		buf: [4]u8
		n, rerr := recv(server, buf[:])
		if rerr != .None || n != 4 || buf[0] != 9 || buf[3] != 6 { return .Invalid }
		return .None
	})
}

@(test)
net_deadline_expires_and_ready_data_beats_future_deadline :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		scratch: [4]u8
		_, derr := recv(server, scratch[:], deadline_after(20 * time.Millisecond))
		if derr != .Deadline { return .Invalid }

		if sent, serr := send_all(client, []u8{1, 2, 3, 4}); serr != .None || sent != 4 { return .Invalid }
		buf: [4]u8
		n, rerr := recv(server, buf[:], deadline_after(10 * time.Second))
		if rerr != .None || n != 4 { return .Invalid }

		// A deadline on an operation that is still parked must fire on its own.
		timed := async(net_recv_deadline, Net_Deadline_Args{sock = server, deadline_ns = deadline_after(15 * time.Millisecond)})
		_, terr := await(timed)
		if terr != .Deadline { return .Invalid }
		return .None
	})
}

@(test)
net_stale_handle_cannot_touch_reused_descriptor :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		old, oerr := udp_socket(net_loopback_endpoint())
		if oerr != .None { return oerr }
		close(old)

		current, cerr := udp_socket(net_loopback_endpoint())
		if cerr != .None { return cerr }
		defer close(current)
		endpoint, eerr := local_endpoint(current)
		if eerr != .None { return eerr }
		if current.generation == old.generation { return .Invalid }

		// Same descriptor number as `current`, but the generation of the closed socket.
		stale := old
		stale.fd = current.fd
		scratch: [4]u8
		if _, _, rerr := recv_from(stale, scratch[:]); rerr != .Closed { return .Invalid }
		if _, serr := send_to(stale, []u8{1}, endpoint); serr != .Closed { return .Invalid }
		if _, lerr := local_endpoint(stale); lerr != .Closed { return .Invalid }
		close(stale) // must not close `current`

		if sent, serr := send_to(current, []u8{5}, endpoint); serr != .None || sent != 1 { return .Invalid }
		buf: [4]u8
		n, _, rerr := recv_from(current, buf[:])
		if rerr != .None || n != 1 || buf[0] != 5 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_foreign_runtime_handle_rejected :: proc(t: ^testing.T) {
	// No runtime: every operation fails with .No_Scope and close is a no-op.
	scratch: [1]u8
	_, no_scope := recv(TCP_Socket{}, scratch[:])
	testing.expect_value(t, no_scope, Error.No_Scope)
	testing.expect_value(t, net_init(0, -1), Error.Invalid)
	testing.expect_value(t, net_init(0, NET_MAX_SOCKETS_LIMIT + 1), Error.Invalid)
	close(TCP_Socket{})

	err := run(proc() -> Error {
		sock, open_err := udp_socket(net_loopback_endpoint())
		if open_err != .None { return open_err }
		defer close(sock)
		endpoint, eerr := local_endpoint(sock)
		if eerr != .None { return eerr }

		alien := sock
		alien.runtime = sock.runtime + 1
		scratch: [1]u8
		if _, _, rerr := recv_from(alien, scratch[:]); rerr != .Invalid { return .Invalid }
		if _, serr := send_to(alien, []u8{1}, endpoint); serr != .Invalid { return .Invalid }
		close(alien) // no-op for the owner runtime's socket

		if sent, serr := send_to(sock, []u8{7}, endpoint); serr != .None || sent != 1 { return .Invalid }
		buf: [2]u8
		n, _, rerr := recv_from(sock, buf[:])
		if rerr != .None || n != 1 || buf[0] != 7 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_close_wakes_parked_read_and_write :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(client)

		read_future := async(net_recv_one, server)
		if err := net_wait_parked(server, true); err != .None { _ = cancel_and_join(read_future); return err }

		// The client never reads, so this 64 MiB send parks once the socket buffers are full.
		write_future := async(net_pump_send, Net_Pump_Args{sock = server, bytes = 64 << 20, seed = 3})
		if err := net_wait_parked(server, false); err != .None {
			_ = cancel_and_join(read_future)
			_ = cancel_and_join(write_future)
			return err
		}

		close(server)
		if _, rerr := await(read_future); rerr != .Closed { return .Invalid }
		sent, werr := await(write_future)
		if werr != .Closed || sent >= 64 << 20 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 16})
	testing.expect_value(t, err, .None)
}

@(test)
net_peer_close_reads_eof :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)

		read_future := async(net_recv_one, server)
		if err := net_wait_parked(server, true); err != .None { _ = cancel_and_join(read_future); return err }
		close(client)
		if _, rerr := await(read_future); rerr != .EOF { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_second_reader_is_busy :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 8}, proc(server, client: TCP_Socket) -> Error {
		first := async(net_recv_one, server)
		if err := net_wait_parked(server, true); err != .None { _ = cancel_and_join(first); return err }
		scratch: [1]u8
		if _, busy := recv(server, scratch[:]); busy != .Busy { return .Invalid }

		if sent, serr := send_all(client, []u8{1, 2, 3, 4}); serr != .None || sent != 4 { return .Invalid }
		n, rerr := await(first)
		if rerr != .None || n != 4 { return .Invalid }
		return .None
	})
}

// Reserves a loopback port with a real OS socket that is bound but never listens. The reservation
// stays open until the caller closes it, so no other socket in any process can take the port, and
// a connect to it is refused by the kernel. Closing a listener and then dialing its old port is
// racy: another socket can take the port in between and the dial succeeds.
net_reserve_refused_endpoint :: proc() -> (stdnet.Endpoint, stdnet.Any_Socket, Error) {
	reserve, cerr := stdnet.create_socket(.IP4, .TCP)
	if cerr != .None { return {}, nil, .IO }
	if berr := stdnet.bind(reserve, net_loopback_endpoint()); berr != .None { stdnet.close(reserve); return {}, nil, .IO }
	endpoint, eerr := stdnet.bound_endpoint(reserve)
	if eerr != .None || endpoint.port == 0 { stdnet.close(reserve); return {}, nil, .IO }
	return endpoint, reserve, .None
}

@(test)
net_refused_dial_is_io :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		endpoint, reserve, rerr := net_reserve_refused_endpoint()
		if rerr != .None { return rerr }
		defer stdnet.close(reserve)

		client, derr := dial_tcp(endpoint)
		if derr == .None { close(client); return .Invalid }
		if derr != .IO { return derr }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

net_duplex_run :: proc(t: ^testing.T, workers: int) {
	net_test_pair(t, {workers = workers, max_tasks = 32}, proc(server, client: TCP_Socket) -> Error {
		size := 4 << 20
		server_send := async(net_pump_send, Net_Pump_Args{sock = server, bytes = size, seed = 1})
		server_recv := async(net_pump_recv, Net_Pump_Args{sock = server, bytes = size, seed = 2})
		client_send := async(net_pump_send, Net_Pump_Args{sock = client, bytes = size, seed = 2})
		client_recv := async(net_pump_recv, Net_Pump_Args{sock = client, bytes = size, seed = 1})

		// Wait for all four before reporting, so no task is left using the sockets.
		s_sent, e1 := await(server_send)
		r_got, e2 := await(server_recv)
		c_sent, e3 := await(client_send)
		c_got, e4 := await(client_recv)
		if e1 != .None || e2 != .None || e3 != .None || e4 != .None { return .Invalid }
		if s_sent != size || r_got != size || c_sent != size || c_got != size { return .Invalid }
		return .None
	})
}

@(test)
net_full_duplex_pressure_one_worker :: proc(t: ^testing.T) {
	net_duplex_run(t, 1)
}

@(test)
net_full_duplex_pressure_two_workers :: proc(t: ^testing.T) {
	net_duplex_run(t, 2)
}

@(test)
net_tcp_stream_round_trip :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)

		client_stream := tcp_stream(&client)
		server_stream := tcp_stream(&server)
		if n, werr := io.write_full(client_stream, []u8{'W', 'e', 'a', 'v'}); werr != .None || n != 4 { return .Invalid }
		buf: [4]u8
		if n, rerr := io.read_full(server_stream, buf[:]); rerr != .None || n != 4 || string(buf[:]) != "Weav" { return .Invalid }
		if n, werr := io.write_full(server_stream, []u8{'o', 'k', '!', '!'}); werr != .None || n != 4 { return .Invalid }
		if n, rerr := io.read_full(client_stream, buf[:]); rerr != .None || n != 4 || string(buf[:]) != "ok!!" { return .Invalid }

		// io.close closes the socket through the stream, so later calls through the handle fail.
		if cerr := io.close(client_stream); cerr != .None { return .Invalid }
		if _, rerr := io.read(server_stream, buf[:]); rerr != .EOF { return .Invalid }
		if _, rerr := recv(client, buf[:]); rerr != .Closed { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

@(test)
net_exhaustion_at_small_max_sockets :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener, lerr := listen_tcp(net_loopback_endpoint())
		if lerr != .None { return lerr }
		endpoint, eerr := local_endpoint(listener)
		if eerr != .None { close(listener); return eerr }
		client, derr := dial_tcp(endpoint)
		if derr != .None { close(listener); return derr }
		server, _, aerr := accept(listener)
		if aerr != .None { close(client); close(listener); return aerr }

		// Three slots are in use: listener, client, server.
		_, cap_err := udp_socket(net_loopback_endpoint())
		if cap_err != .Capacity { return .Invalid }

		close(client)
		spare, spare_err := udp_socket(net_loopback_endpoint())
		if spare_err != .None { return spare_err }
		close(spare)
		close(server)
		close(listener)
		return .None
	}, Options{workers = 1, max_tasks = 8, max_sockets = 3})
	testing.expect_value(t, err, .None)
}

@(test)
net_accept_deadline_expires :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener, lerr := listen_tcp(net_loopback_endpoint())
		if lerr != .None { return lerr }
		defer close(listener)
		_, _, aerr := accept(listener, deadline_after(20 * time.Millisecond))
		if aerr != .Deadline { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

Net_UDP_Deadline_Args :: struct { sock: UDP_Socket, deadline_ns: i64 }

net_recv_from_deadline :: proc(a: Net_UDP_Deadline_Args) -> (int, Error) {
	buf: [4]u8
	n, _, err := recv_from(a.sock, buf[:], a.deadline_ns)
	return n, err
}

@(test)
net_recv_from_deadline_expires :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		sock, serr := udp_socket(net_loopback_endpoint())
		if serr != .None { return serr }
		defer close(sock)
		// The parked recv_from is woken by the deadline alone, with no datagram sent.
		future := async(net_recv_from_deadline, Net_UDP_Deadline_Args{sock = sock, deadline_ns = deadline_after(20 * time.Millisecond)})
		if _, rerr := await(future); rerr != .Deadline { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

Net_Send_Deadline_Result :: struct { sent: int, err: Error, total: int }
Net_Send_Deadline_Args :: struct { sock: TCP_Socket, deadline_ns: i64, out: ^Net_Send_Deadline_Result }

// The peer never reads, so the send parks once the socket buffers are full, and the deadline
// stops it with a partial count.
net_send_all_deadline :: proc(a: Net_Send_Deadline_Args) {
	buf := make([]u8, a.out.total)
	defer delete(buf)
	a.out.sent, a.out.err = send_all(a.sock, buf, a.deadline_ns)
}

@(test)
net_parked_send_all_deadline_returns_partial_count :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 8}, proc(server, client: TCP_Socket) -> Error {
		total := 64 << 20
		result := Net_Send_Deadline_Result{total = total}
		future := async(net_send_all_deadline, Net_Send_Deadline_Args{sock = server, deadline_ns = deadline_after(200 * time.Millisecond), out = &result})
		if _, werr := await(future); werr != .None { return .Invalid }
		if result.err != .Deadline { return .Invalid }
		// Socket buffers absorb some bytes, but nowhere near the whole 64 MiB without a reader.
		if result.sent <= 0 || result.sent >= total { return .Invalid }
		return .None
	})
}

Net_Inherited_Args :: struct { sock: TCP_Socket }

// The deadline is set on the task, not on the call. recv itself passes no deadline, so only the
// inherited deadline can end the park.
net_recv_inherited_deadline :: proc(a: Net_Inherited_Args) -> Error {
	if err := set_deadline_ns(deadline_after(20 * time.Millisecond)); err != .None { return err }
	buf: [4]u8
	_, err := recv(a.sock, buf[:])
	return err
}

@(test)
net_inherited_deadline_ends_parked_recv :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 8}, proc(server, client: TCP_Socket) -> Error {
		// The child returns the recv error as its value; the second result is the task's own status.
		future := async(net_recv_inherited_deadline, Net_Inherited_Args{sock = server})
		value, status := await(future)
		if status != .None || value != .Deadline { return .Invalid }
		return .None
	})
}
