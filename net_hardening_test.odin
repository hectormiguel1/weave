package weave

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
net_recv_sizes :: proc(sock: TCP_Socket, total: int, seed: u8, sizes: []int) -> (int, Error) {
	buf := make([]u8, 1 << 16)
	defer delete(buf)
	got, step := 0, 0
	for got < total {
		want := min(min(sizes[step % len(sizes)], total - got), len(buf))
		step += 1
		n, err := recv(sock, buf[:want])
		if n < 0 || n > want { return got, .Invalid }
		for j in 0..<n { if buf[j] != net_pattern(seed, got + j) { return got + j, .Invalid } }
		got += n
		if err != .None { return got, err }
	}
	return got, .None
}

@(private = "file")
net_drain_eof :: proc(sock: TCP_Socket, seed: u8) -> (int, Error) {
	buf := make([]u8, 1 << 16)
	defer delete(buf)
	got := 0
	for {
		n, err := recv(sock, buf[:])
		for j in 0..<n { if buf[j] != net_pattern(seed, got + j) { return got + j, .Invalid } }
		got += n
		if err != .None { return got, err }
	}
}

@(test)
net_partial_recv_and_send_yields :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 2, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		total := 1 << 20
		sender := async(net_pump_send, Net_Pump_Args{server, total, 11})
		got, re := net_recv_sizes(client, total, 11, []int{1, 7, 4096, 3, 65537})
		if re != .None { close(server) }
		sent, se := await(sender)
		return check(re == .None && got == total && se == .None && sent == total)
	})
	net_test_pair(t, {workers = 1, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		total := 16 << 20
		Tick :: struct { done: ^i32, ticks: ^int }
		done: i32
		ticks := 0
		ticker := async(proc(a: Tick) {
			for sync.atomic_load(a.done) == 0 { a.ticks^ += 1; yield() }
		}, Tick{&done, &ticks})
		sender := async(net_pump_send, Net_Pump_Args{server, total, 23})
		got, re := net_pump_recv(Net_Pump_Args{client, total, 23})
		if re != .None { close(server) }
		sent, se := await(sender)
		sync.atomic_store(&done, 1)
		_, _ = await(ticker)
		return check(re == .None && got == total && se == .None && sent == total && ticks > 0)
	})
}

@(test)
net_send_deadline_and_cancel_preserve_bytes :: proc(t: ^testing.T) {
	for is_cancel in ([2]bool{false, true}) {
		run_case :: proc(do_cancel: bool) -> Error {
			server, client := net_connected_pair() or_return
			defer close(client)
			total := 64 << 20
			seed := u8(17 if do_cancel else 13)
			sent: int
			se: Error
			if do_cancel {
				sender := async(net_pump_send, Net_Pump_Args{server, total, seed})
				net_wait_parked(server, false)
				sent, se = net_cancel_future(sender)
			} else {
				sender := async(proc(a: Net_Pump_Args) -> (int, Error) {
					buf := make([]u8, a.bytes)
					defer delete(buf)
					for i in 0..<len(buf) { buf[i] = net_pattern(a.seed, i) }
					return send_all(a.sock, buf, deadline_after(200 * time.Millisecond))
				}, Net_Pump_Args{server, total, seed})
				sent, se = await(sender)
			}
			want := Error.Cancelled if do_cancel else Error.Deadline
			if se != want || sent <= 0 || sent >= total { close(server); return .Invalid }
			close(server)
			got, ee := net_drain_eof(client, seed)
			return check(ee == .EOF && got == sent)
		}
		res := run_with_data(run_case, is_cancel, Options{workers = 2, max_tasks = 16})
		testing.expect_value(t, res, Error.None)
	}
}

@(test)
net_cancel_and_deadline_preserve_waits :: proc(t: ^testing.T) {
	net_test_pair(t, {workers = 2, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
		// Cancelling parked read leaves parked write running to completion.
		total := 64 << 20
		reader := async(net_recv_one, server)
		net_wait_parked(server, true)
		writer := async(net_pump_send, Net_Pump_Args{server, total, 19})
		net_wait_parked(server, false)
		_, rce := net_cancel_future(reader)
		check(rce == .Cancelled) or_return
		got, re := net_recv_sizes(client, total, 19, []int{65536})
		sent, we := await(writer)
		check(re == .None && got == total && we == .None && sent == total) or_return

		// Subsequent waits after deadline expiry, cancelled recv, and cancelled write still wake.
		buf: [4]u8
		_, de := recv(server, buf[:], deadline_after(15 * time.Millisecond))
		check(de == .Deadline) or_return
		r1 := async(net_recv_one, server)
		net_wait_parked(server, true)
		se: Error
		sent, se = send_all(client, []u8{0x11, 0x22, 0x33, 0x44})
		n, r1e := await(r1)
		check(se == .None && sent == 4 && r1e == .None && n == 4) or_return

		cr := async(net_recv_one, server)
		net_wait_parked(server, true)
		_, ce := net_cancel_future(cr)
		r2 := async(net_recv_one, server)
		net_wait_parked(server, true)
		sent, se = send_all(client, []u8{0x55, 0x66})
		n2, r2e := await(r2)
		check(ce == .Cancelled && se == .None && sent == 2 && r2e == .None && n2 == 2) or_return

		cw := async(net_pump_send, Net_Pump_Args{server, total, 29})
		net_wait_parked(server, false)
		before, cwe := net_cancel_future(cw)
		check(cwe == .Cancelled && before > 0 && before < total) or_return
		got, re = net_recv_sizes(client, before, 29, []int{65536})
		check(re == .None && got == before) or_return
		sent, se = send_all(server, []u8{0xAA, 0xBB, 0xCC, 0xDD})
		n, re = recv(client, buf[:])
		return check(se == .None && sent == 4 && re == .None && n == 4 && buf[0] == 0xAA && buf[3] == 0xDD)
	})
}

@(test)
net_churn_ping_close_race_and_sequential :: proc(t: ^testing.T) {
	// Rapid close/reuse across workers.
	err := run(proc() -> Error {
		Churn :: struct { id, rounds: int }
		futs: [8]Future(Error)
		for i in 0..<len(futs) {
			futs[i] = async(proc(a: Churn) -> Error {
				for round in 0..<a.rounds {
					s := udp_socket(net_loopback_endpoint()) or_return
					ep, ee := local_endpoint(s)
					if ee != .None { close(s); return ee }
					tok := [4]u8{u8(a.id), u8(round), u8(round >> 8), 0xA5}
					if sent, se := send_to(s, tok[:], ep); se != .None || sent != 4 { close(s); return .Invalid }
					buf: [8]u8
					n, _, re := recv_from(s, buf[:])
					if re != .None || n != 4 || buf[0] != tok[0] || buf[1] != tok[1] || buf[3] != 0xA5 {
						close(s)
						return .Invalid
					}
					stale := s
					close(s)
					_, _, sr := recv_from(stale, buf[:])
					_, ss := send_to(stale, tok[:], ep)
					if sr != .Closed || ss != .Closed { return .Invalid }
					yield()
				}
				return .None
			}, Churn{i, 200})
		}
		res := Error.None
		for f in futs {
			v, st := await(f)
			if st != .None && res == .None { res = st }
			if v != .None && res == .None { res = v }
		}
		return res
	}, Options{workers = 4, max_tasks = 32})
	testing.expect_value(t, err, Error.None)

	// Ping-pong repeated edge waits.
	err = run(proc() -> Error {
		PAIRS :: 4
		Ping :: struct { sock: TCP_Socket, rounds: int, server: bool, seed: u8 }
		servers, clients: [PAIRS]TCP_Socket
		opened := 0
		defer for i in 0..<opened { close(servers[i]); close(clients[i]) }
		for i in 0..<PAIRS {
			servers[i], clients[i] = net_connected_pair() or_return
			opened += 1
		}
		ping_fn := proc(a: Ping) -> Error {
			buf: [16]u8
			for r in 0..<a.rounds {
				tag := u8(r * 13) ~ a.seed
				if !a.server {
					buf[0], buf[15] = tag, ~tag
					if sent, e := send_all(a.sock, buf[:]); e != .None || sent != len(buf) { return e if e != .None else .IO }
				}
				got := 0
				for got < len(buf) {
					n, e := recv(a.sock, buf[got:])
					if e != .None { return e }
					got += n
				}
				want0 := tag if a.server else ~tag
				want15 := ~tag if a.server else tag
				if buf[0] != want0 || buf[15] != want15 { return .Invalid }
				if a.server {
					buf[0], buf[15] = ~tag, tag
					if sent, e := send_all(a.sock, buf[:]); e != .None || sent != len(buf) { return e if e != .None else .IO }
				}
			}
			return .None
		}
		futs: [PAIRS * 2]Future(Error)
		for i in 0..<PAIRS {
			futs[i * 2] = async(ping_fn, Ping{servers[i], 250, true, u8(i + 1)})
			futs[i * 2 + 1] = async(ping_fn, Ping{clients[i], 250, false, u8(i + 1)})
		}
		res := Error.None
		for f in futs {
			v, st := await(f)
			if st != .None && res == .None { res = st }
			if v != .None && res == .None { res = v }
		}
		return res
	}, Options{workers = 2, max_tasks = 32})
	testing.expect_value(t, err, Error.None)

	// Concurrent recv/send/local_endpoint/close race.
	err = run(proc() -> Error {
		Race :: struct { sock: TCP_Socket, ready: ^i32 }
		for _ in 0..<24 {
			server, client := net_connected_pair() or_return
			stale := server
			ready: i32
			rf := async(proc(a: Race) -> Error {
				buf: [4096]u8
				sync.atomic_add(a.ready, 1)
				for {
					_, e := recv(a.sock, buf[:])
					if e != .None { return .None if e == .Closed || e == .EOF || e == .IO else e }
				}
			}, Race{server, &ready})
			wf := async(proc(a: Race) -> Error {
				buf: [4096]u8
				sync.atomic_add(a.ready, 1)
				for {
					_, e := send(a.sock, buf[:])
					if e != .None { return .None if e == .Closed || e == .IO else e }
					yield()
				}
			}, Race{server, &ready})
			lf := async(proc(a: Race) -> Error {
				sync.atomic_add(a.ready, 1)
				for {
					_, e := local_endpoint(a.sock)
					if e != .None { return .None if e == .Closed else e }
					yield()
				}
			}, Race{server, &ready})
			for sync.atomic_load(&ready) < 3 { yield() }
			_, _ = send(client, []u8{1, 2, 3, 4})
			yield()
			close(server)
			fresh, fe := udp_socket(net_loopback_endpoint())
			if fe != .None { close(client); return fe }
			rv, rs := await(rf)
			wv, ws := await(wf)
			lv, ls := await(lf)
			close(client)
			defer close(fresh)
			check(rs == .None && ws == .None && ls == .None && rv == .None && wv == .None && lv == .None) or_return
			scratch: [4]u8
			_, sr := recv(stale, scratch[:])
			_, ss := send(stale, scratch[:1])
			_, sl := local_endpoint(stale)
			check(sr == .Closed && ss == .Closed && sl == .Closed) or_return
		}
		return .None
	}, Options{workers = 4, max_tasks = 32})
	testing.expect_value(t, err, Error.None)

	// Sequential runtimes refresh lookup.
	for _ in 0..<4 {
		net_test_pair(t, {workers = 2, max_tasks = 16}, proc(server, client: TCP_Socket) -> Error {
			sent, se := send_all(client, []u8{0x42, 0x43})
			buf: [2]u8
			n, re := recv(server, buf[:])
			return check(se == .None && sent == 2 && re == .None && n == 2 && buf[0] == 0x42 && buf[1] == 0x43)
		})
	}
}
