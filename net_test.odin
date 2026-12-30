package weave

// Portable socket tests, run on every target. Linux-only checks live in net_linux_test.odin.

import "core:io"
import stdnet "core:net"
import "core:testing"
import "core:time"

net_loopback_endpoint :: proc() -> stdnet.Endpoint {
	return {address = stdnet.IP4_Address{127, 0, 0, 1}, port = 0}
}

@(private = "file")
net_accept_one :: proc(listener: TCP_Socket) -> (TCP_Socket, Error) {
	client, _, err := accept(listener)
	return client, err
}

@(private = "file")
net_dial_one :: proc(endpoint: stdnet.Endpoint) -> (TCP_Socket, Error) { return dial_tcp(endpoint) }

net_recv_one :: proc(sock: TCP_Socket) -> (int, Error) {
	buf: [8]u8
	return recv(sock, buf[:])
}

net_cancel_future :: proc(future: Future($T)) -> (T, Error) {
	if err := cancel(future); err != .None { return T{}, err }
	return await(future)
}

net_wait_parked :: proc(sock: TCP_Socket, read: bool) {
	r := _net_runtime(runtime_id())
	for !_net_is_parked(r, sock.fd, sock.generation, read) { yield() }
}

net_connected_pair :: proc() -> (server, client: TCP_Socket, err: Error) {
	listener := listen_tcp(net_loopback_endpoint()) or_return
	defer close(listener)
	endpoint := local_endpoint(listener) or_return
	af := async(net_accept_one, listener)
	cf := async(net_dial_one, endpoint)
	accepted, aerr := await(af)
	dialed, derr := await(cf)
	if aerr != .None || derr != .None {
		if aerr == .None { close(accepted) }
		if derr == .None { close(dialed) }
		return {}, {}, aerr if aerr != .None else derr
	}
	return accepted, dialed, .None
}

net_pattern :: proc(seed: u8, index: int) -> u8 { return u8(index * 31) ~ seed }

Net_Pump_Args :: struct { sock: TCP_Socket, bytes: int, seed: u8 }

net_pump_send :: proc(a: Net_Pump_Args) -> (int, Error) {
	buf := make([]u8, a.bytes)
	defer delete(buf)
	for i in 0..<len(buf) { buf[i] = net_pattern(a.seed, i) }
	return send_all(a.sock, buf)
}

net_pump_recv :: proc(a: Net_Pump_Args) -> (int, Error) {
	buf := make([]u8, 64 * 1024)
	defer delete(buf)
	total := 0
	for total < a.bytes {
		n, err := recv(a.sock, buf[:min(len(buf), a.bytes - total)])
		for j in 0..<n { if buf[j] != net_pattern(a.seed, total + j) { return total, .Invalid } }
		total += n
		if err != .None { return total, err }
	}
	return total, .None
}

@(private)
net_test_pair :: proc(t: ^testing.T, options: Options, body: proc(TCP_Socket, TCP_Socket) -> Error, loc := #caller_location) {
	err := run_with_data(proc(cb: proc(TCP_Socket, TCP_Socket) -> Error) -> Error {
		server, client := net_connected_pair() or_return
		defer close(server)
		defer close(client)
		return cb(server, client)
	}, body, options)
	testing.expect_value(t, err, Error.None, loc)
}

@(test)
net_tcp_loopback_delayed_client :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener := listen_tcp(net_loopback_endpoint()) or_return
		defer close(listener)
		endpoint := local_endpoint(listener) or_return
		af := async(net_accept_one, listener)
		cf := async(proc(ep: stdnet.Endpoint) -> (n: int, err: Error) {
			sleep(10 * time.Millisecond) or_return
			client := dial_tcp(ep) or_return
			defer close(client)
			return send_all(client, []u8{0x57, 0x65, 0x61, 0x76})
		}, endpoint)
		server, aerr := await(af)
		if aerr != .None { _, _ = await(cf); return aerr }
		defer close(server)
		sent, serr := await(cf)
		check(serr == .None && sent == 4) or_return
		buf: [8]u8
		n, rerr := recv(server, buf[:])
		return check(rerr == .None && n == 4 && string(buf[:4]) == "Weav")
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_tcp_rejects_missing_address :: proc(t: ^testing.T) {
	_, missing_err := _net_address({})
	_, ip4_err := _net_address(net_loopback_endpoint())
	_, ip6_err := _net_address(stdnet.Endpoint{address = stdnet.IP6_Loopback, port = 0})
	testing.expect(t, missing_err == .Invalid && ip4_err == .None && ip6_err == .None)
	errs: [2]Error
	err := run_with_data(proc(out: ^[2]Error) -> Error {
		l, le := listen_tcp({})
		if le == .None { close(l) }
		c, de := dial_tcp({})
		if de == .None { close(c) }
		out^ = {le, de}
		return .None
	}, &errs, Options{workers = 1, max_tasks = 8})
	testing.expect(t, err == .None && errs == [2]Error{.Invalid, .Invalid})
}

@(test)
net_tcp_cancel_and_close_during_wait :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener := listen_tcp(net_loopback_endpoint()) or_return
		defer close(listener)
		endpoint := local_endpoint(listener) or_return
		pair := proc(l: TCP_Socket, ep: stdnet.Endpoint) -> (s, c: TCP_Socket, err: Error) {
			af := async(net_accept_one, l)
			cf := async(net_dial_one, ep)
			aerr, derr: Error
			s, aerr = await(af)
			if aerr != .None { _, _ = await(cf); return {}, {}, aerr }
			c, derr = await(cf)
			if derr != .None { close(s); return {}, {}, derr }
			return s, c, .None
		}
		s1, c1 := pair(listener, endpoint) or_return
		rf := async(net_recv_one, s1)
		if e := sleep(10 * time.Millisecond); e != .None { _, _ = net_cancel_future(rf); close(s1); close(c1); return e }
		_, rerr := net_cancel_future(rf)
		close(s1)
		close(c1)
		check(rerr == .Cancelled) or_return

		s2, c2 := pair(listener, endpoint) or_return
		defer close(c2)
		cr := async(net_recv_one, s2)
		if e := sleep(10 * time.Millisecond); e != .None { _, _ = net_cancel_future(cr); close(s2); return e }
		close(s2)
		_, cerr := await(cr)
		return check(cerr == .Closed)
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_udp_empty_datagram :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		rx := udp_socket(net_loopback_endpoint()) or_return
		defer close(rx)
		ep := local_endpoint(rx) or_return
		tx := udp_socket(net_loopback_endpoint()) or_return
		defer close(tx)
		rf := async(proc(s: UDP_Socket) -> (int, Error) {
			buf: [1]u8
			n, _, err := recv_from(s, buf[:0])
			return n, err
		}, rx)
		if e := sleep(5 * time.Millisecond); e != .None { _, _ = net_cancel_future(rf); return e }
		sent, se := send_to(tx, []u8{}, ep)
		if se != .None || sent != 0 { _, _ = net_cancel_future(rf); return se if se != .None else .Invalid }
		n, re := await(rf)
		return check(re == .None && n == 0)
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_cancel_sticky_deadline_and_busy :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 1, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		// Cancel parked recv keeps handle valid.
		rf := async(net_recv_one, server)
		net_wait_parked(server, true)
		_, ce := net_cancel_future(rf)
		check(ce == .Cancelled) or_return
		sent, se := send_all(client, []u8{1, 2, 3, 4})
		buf: [8]u8
		n, re := recv(server, buf[:])
		check(se == .None && sent == 4 && re == .None && n == 4 && buf[3] == 4) or_return

		// Sticky cancel reports .Cancelled before reading ready data and preserves bytes.
		sent, se = send_all(client, []u8{9, 8, 7, 6})
		check(se == .None && sent == 4) or_return
		Sticky :: struct { first, second, send: Error, data: [4]u8, read_after: int }
		Args :: struct { sock: TCP_Socket, out: ^Sticky }
		res: Sticky
		_, we := await(async(proc(a: Args) {
			task_cancel(current_task())
			n1, e1 := recv(a.sock, a.out.data[:])
			_, e2 := recv(a.sock, a.out.data[:])
			_, e3 := send(a.sock, a.out.data[:1])
			a.out.first, a.out.second, a.out.send, a.out.read_after = e1, e2, e3, n1
		}, Args{server, &res}))
		check(we == .None && res.first == .Cancelled && res.second == .Cancelled &&
			res.send == .Cancelled && res.read_after == 0) or_return
		n, re = recv(server, buf[:4])
		check(re == .None && n == 4 && buf[0] == 9 && buf[3] == 6) or_return

		// Deadlines expire when empty and let ready data win.
		_, de := recv(server, buf[:4], deadline_after(20 * time.Millisecond))
		check(de == .Deadline) or_return
		sent, se = send_all(client, []u8{1, 2, 3, 4})
		n, re = recv(server, buf[:4], deadline_after(10 * time.Second))
		check(se == .None && sent == 4 && re == .None && n == 4) or_return
		DL :: struct { sock: TCP_Socket, dl: i64 }
		_, te := await(async(proc(a: DL) -> (int, Error) {
			b: [4]u8
			return recv(a.sock, b[:], a.dl)
		}, DL{server, deadline_after(15 * time.Millisecond)}))
		check(te == .Deadline) or_return

		// Second reader is .Busy.
		first := async(net_recv_one, server)
		net_wait_parked(server, true)
		_, busy := recv(server, buf[:1])
		sent, se = send_all(client, []u8{1, 2, 3, 4})
		n, re = await(first)
		return check(busy == .Busy && se == .None && sent == 4 && re == .None && n == 4)
	})
}

@(test)
net_stale_and_foreign_handles_rejected :: proc(t: ^testing.T) {
	scratch: [1]u8
	_, no_scope := recv(TCP_Socket{}, scratch[:])
	testing.expect(t, no_scope == .No_Scope && net_init(0, -1) == .Invalid && net_init(0, NET_MAX_SOCKETS_LIMIT + 1) == .Invalid)
	close(TCP_Socket{})

	err := run(proc() -> Error {
		old := udp_socket(net_loopback_endpoint()) or_return
		close(old)
		cur := udp_socket(net_loopback_endpoint()) or_return
		defer close(cur)
		ep := local_endpoint(cur) or_return
		check(cur.generation != old.generation) or_return
		stale := old
		stale.fd = cur.fd
		buf: [4]u8
		_, _, sr := recv_from(stale, buf[:])
		_, ss := send_to(stale, []u8{1}, ep)
		_, sl := local_endpoint(stale)
		close(stale)
		check(sr == .Closed && ss == .Closed && sl == .Closed) or_return

		alien := cur
		alien.runtime = cur.runtime + 1
		_, _, ar := recv_from(alien, buf[:1])
		_, as := send_to(alien, []u8{1}, ep)
		close(alien)
		check(ar == .Invalid && as == .Invalid) or_return

		sent, se := send_to(cur, []u8{7}, ep)
		n, _, re := recv_from(cur, buf[:])
		return check(se == .None && sent == 1 && re == .None && n == 1 && buf[0] == 7)
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_close_eof_refused_and_exhaustion :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		s, c := net_connected_pair() or_return
		defer close(c)
		rf := async(net_recv_one, s)
		net_wait_parked(s, true)
		wf := async(net_pump_send, Net_Pump_Args{sock = s, bytes = 64 << 20, seed = 3})
		net_wait_parked(s, false)
		close(s)
		_, rerr := await(rf)
		sent, werr := await(wf)
		check(rerr == .Closed && werr == .Closed && sent < 64 << 20) or_return

		s2, c2 := net_connected_pair() or_return
		defer close(s2)
		er := async(net_recv_one, s2)
		net_wait_parked(s2, true)
		close(c2)
		_, eof := await(er)
		check(eof == .EOF) or_return

		// Bound non-listening socket guarantees kernel ECONNREFUSED.
		reserve, cerr := stdnet.create_socket(.IP4, .TCP)
		check(cerr == .None) or_return
		defer stdnet.close(reserve)
		check(stdnet.bind(reserve, net_loopback_endpoint()) == .None) or_return
		ep, eerr := stdnet.bound_endpoint(reserve)
		check(eerr == .None && ep.port != 0) or_return
		d, derr := dial_tcp(ep)
		if derr == .None { close(d); return .Invalid }
		return check(derr == .IO)
	}, Options{workers = 1, max_tasks = 16})
	testing.expect_value(t, err, Error.None)

	// Exhaustion at small max_sockets.
	err = run(proc() -> Error {
		l := listen_tcp(net_loopback_endpoint()) or_return
		defer close(l)
		ep := local_endpoint(l) or_return
		c := dial_tcp(ep) or_return
		s, _, aerr := accept(l)
		if aerr != .None { close(c); return aerr }
		defer close(s)
		_, cap_err := udp_socket(net_loopback_endpoint())
		close(c)
		spare, serr := udp_socket(net_loopback_endpoint())
		if serr == .None { close(spare) }
		return check(cap_err == .Capacity && serr == .None)
	}, Options{workers = 1, max_tasks = 8, max_sockets = 3})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_full_duplex_and_stream :: proc(t: ^testing.T) {
	for workers in 1..=2 {
		net_test_pair(t, {workers = workers, max_tasks = 32}, proc(server, client: TCP_Socket) -> Error {
			size := 4 << 20
			ss := async(net_pump_send, Net_Pump_Args{server, size, 1})
			sr := async(net_pump_recv, Net_Pump_Args{server, size, 2})
			cs := async(net_pump_send, Net_Pump_Args{client, size, 2})
			cr := async(net_pump_recv, Net_Pump_Args{client, size, 1})
			n1, e1 := await(ss)
			n2, e2 := await(sr)
			n3, e3 := await(cs)
			n4, e4 := await(cr)
			return check(e1 == .None && e2 == .None && e3 == .None && e4 == .None &&
				n1 == size && n2 == size && n3 == size && n4 == size)
		})
	}
	err := run(proc() -> Error {
		s, c := net_connected_pair() or_return
		defer close(s)
		cs, ss := tcp_stream(&c), tcp_stream(&s)
		buf: [4]u8
		n, we := io.write_full(cs, []u8{'W', 'e', 'a', 'v'})
		check(we == .None && n == 4) or_return
		n2, re := io.read_full(ss, buf[:])
		check(re == .None && n2 == 4 && string(buf[:]) == "Weav") or_return
		n, we = io.write_full(ss, []u8{'o', 'k', '!', '!'})
		check(we == .None && n == 4) or_return
		n, re = io.read_full(cs, buf[:])
		check(re == .None && n == 4 && string(buf[:]) == "ok!!") or_return
		check(io.close(cs) == .None) or_return
		_, eof := io.read(ss, buf[:])
		_, closed := recv(c, buf[:])
		return check(eof == .EOF && closed == .Closed)
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)
}

@(test)
net_deadlines_accept_udp_send_and_inherited :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		l := listen_tcp(net_loopback_endpoint()) or_return
		defer close(l)
		_, _, ae := accept(l, deadline_after(20 * time.Millisecond))
		check(ae == .Deadline) or_return
		u := udp_socket(net_loopback_endpoint()) or_return
		defer close(u)
		UDL :: struct { sock: UDP_Socket, dl: i64 }
		_, ue := await(async(proc(a: UDL) -> (int, Error) {
			b: [4]u8
			n, _, err := recv_from(a.sock, b[:], a.dl)
			return n, err
		}, UDL{u, deadline_after(20 * time.Millisecond)}))
		return check(ue == .Deadline)
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, Error.None)

	net_test_pair(t, {workers = 1, max_tasks = 8}, proc(server, _: TCP_Socket) -> Error {
		Res :: struct { sent: int, err: Error, total: int }
		Args :: struct { sock: TCP_Socket, dl: i64, out: ^Res }
		res := Res{total = 64 << 20}
		_, we := await(async(proc(a: Args) {
			buf := make([]u8, a.out.total)
			defer delete(buf)
			a.out.sent, a.out.err = send_all(a.sock, buf, a.dl)
		}, Args{server, deadline_after(200 * time.Millisecond), &res}))
		check(we == .None && res.err == .Deadline && res.sent > 0 && res.sent < res.total) or_return
		val, st := await(async(proc(s: TCP_Socket) -> Error {
			set_deadline_ns(deadline_after(20 * time.Millisecond)) or_return
			b: [4]u8
			_, err := recv(s, b[:])
			return err
		}, server))
		return check(st == .None && val == .Deadline)
	})
}
