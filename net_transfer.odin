package weave

import "core:log"
import stdnet "core:net"
import "core:sync"

@(private) Net_Op :: enum { Connect, Accept, Receive, Send, Receive_From, Send_To }
@(private) Net_Step :: enum { Done, Retry, Wait, Failed }

// Specialize by operation. Each syscall runs with a live handle. Drop the pin
// or table lock before parking and validate the generation again on every retry.
@(private)
_net_transfer :: proc(
	r: ^Net_Runtime, sock: $S, $op: Net_Op, buf: []byte, a: ^Net_Sockaddr, deadline_ns: i64,
) -> (n: int, parked: bool, err: Error) {
	read :: op == .Receive || op == .Receive_From || op == .Accept
	fd, gen := sock.fd, sock.generation
	when ODIN_OS == .Windows { defer _net_release(r, fd, gen, read) }
	resumed := false
	for {
		check_cancel() or_return
		when ODIN_OS == .Linux { seq: u64 }
		step: Net_Step
		{
			when ODIN_OS == .Linux {
				e := _net_pin(r, fd, gen)
				if e == nil { return 0, parked, .Closed }
				defer _net_unpin(e)
				// Snapshot before the syscall to catch an edge during registration.
				seq = sync.atomic_load_explicit(read ? &e.read_seq : &e.write_seq, .Acquire)
			} else {
				sync.guard(&r.mu)
				e := _net_entry_locked(r, fd, gen)
				if e == nil { return 0, parked, .Closed }
				when ODIN_OS == .Windows { _net_direction_locked(e, read, false) or_return }
			}
			if op == .Receive && len(buf) == 0 { return 0, parked, .None }
			n, step = _net_try(fd, op, buf, a, resumed)
			when ODIN_OS == .Windows {
				if step == .Wait { _net_direction_locked(e, read, true) or_return }
			}
		}
		switch step {
		case .Done:
			if op == .Receive && n == 0 { return 0, parked, .EOF }
			return n, parked, .None
		case .Retry: continue
		case .Failed:
			when ODIN_OS != .Linux { log.debugf("weave/net: %v failed (gen=%d)", op, gen) }
			return 0, parked, .IO
		case .Wait:
			when ODIN_OS == .Linux {
				did_park := _net_wait(r, fd, gen, read, seq, deadline_ns) or_return
				parked = parked || did_park
			} else {
				for {
					_net_wait(r, fd, gen, read, deadline_ns) or_return
					when ODIN_OS == .Windows && op == .Connect {
						ready := _net_poll_ready(r, fd, gen, false) or_return
						if !ready { continue }
					}
					break
				}
			}
			resumed = true
		}
	}
}

@(private) _net_adopt :: proc($T: typeid, r: ^Net_Runtime, fd: Socket_Fd) -> (T, Error) {
	gen, err := _net_track(r, fd)
	if err != .None {
		log.debugf("weave/net: failed to track socket fd (%v)", err)
		_net_close_fd(fd)
		return {}, err
	}
	return {runtime = runtime_id(), fd = fd, generation = gen}, .None
}

@(private) _net_bound :: proc($T: typeid, endpoint: stdnet.Endpoint, reuse := false) -> (sock: T, err: Error) {
	r := _net_scope(runtime_id()) or_return
	a := _net_address(endpoint) or_return
	fd := _net_open(&a, T == TCP_Socket, true, reuse) or_return
	return _net_adopt(T, r, fd)
}

// `reuse_address` frees the port right after a server stops. On Windows it would also let another program take a port in use.
listen_tcp :: proc(endpoint: stdnet.Endpoint, reuse_address := ODIN_OS != .Windows) -> (TCP_Socket, Error) {
	return _net_bound(TCP_Socket, endpoint, reuse_address)
}

udp_socket :: proc(endpoint: stdnet.Endpoint) -> (UDP_Socket, Error) {
	return _net_bound(UDP_Socket, endpoint)
}

// Deadlines bound time spent waiting for readiness. Zero means no deadline.
dial_tcp :: proc(endpoint: stdnet.Endpoint, deadline_ns: i64 = 0) -> (result: TCP_Socket, err: Error) {
	r := _net_scope(runtime_id()) or_return
	a := _net_address(endpoint) or_return
	fd := _net_open(&a, true, false) or_return
	sock := _net_adopt(TCP_Socket, r, fd) or_return
	defer if err != .None { close(sock) }
	_, _ = _net_transfer(r, sock, .Connect, nil, &a, deadline_ns) or_return
	return sock, .None
}

accept :: proc(sock: TCP_Socket, deadline_ns: i64 = 0) -> (child: TCP_Socket, peer: stdnet.Endpoint, err: Error) {
	r := _net_scope(sock.runtime) or_return
	a: Net_Sockaddr
	fd, _ := _net_transfer(r, sock, .Accept, nil, &a, deadline_ns) or_return
	child = _net_adopt(TCP_Socket, r, Socket_Fd(fd)) or_return
	return child, _net_endpoint(a), .None
}

recv :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (n: int, err: Error) {
	r := _net_scope(sock.runtime) or_return
	n, _ = _net_transfer(r, sock, .Receive, buf, nil, deadline_ns) or_return
	return
}

send :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (n: int, err: Error) {
	r := _net_scope(sock.runtime) or_return
	n, _ = _net_transfer(r, sock, .Send, buf, nil, deadline_ns) or_return
	return
}

recv_from :: proc(sock: UDP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (n: int, peer: stdnet.Endpoint, err: Error) {
	r := _net_scope(sock.runtime) or_return
	a: Net_Sockaddr
	n, _ = _net_transfer(r, sock, .Receive_From, buf, &a, deadline_ns) or_return
	return n, _net_endpoint(a), .None
}

send_to :: proc(sock: UDP_Socket, buf: []u8, endpoint: stdnet.Endpoint, deadline_ns: i64 = 0) -> (n: int, err: Error) {
	r := _net_scope(sock.runtime) or_return
	a := _net_address(endpoint) or_return
	n, _ = _net_transfer(r, sock, .Send_To, buf, &a, deadline_ns) or_return
	return
}

// Bound uninterrupted progress without yielding again after a Linux reactor park.
send_all :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (done: int, err: Error) {
	if len(buf) == 0 { return }
	r := _net_scope(sock.runtime) or_return
	since_yield := 0
	for done < len(buf) {
		end := min(len(buf), done + NET_SEND_CHUNK)
		n, parked := _net_transfer(r, sock, .Send, buf[done:end], nil, deadline_ns) or_return
		if n == 0 { return done, .IO }
		done += n
		since_yield = parked ? 0 : since_yield + n
		if done < len(buf) && (ODIN_OS != .Linux || since_yield >= NET_SEND_CHUNK) {
			since_yield = 0
			yield()
		}
	}
	return
}
