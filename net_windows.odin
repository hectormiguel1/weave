#+build windows

package weave

import "core:log"
import stdnet "core:net"
import "core:sync"
import "core:sys/windows"
import "core:time"

win :: windows

@(private) Socket_Fd :: win.SOCKET

NET_RETRY_INTERVAL      :: 2 * time.Millisecond

Net_Runtime :: struct {
	mu:         sync.Mutex,
	stopping:   bool,
	entries:    []Net_Entry,
	free_slots: []u32,
	free_count: int,
	sequence:   u64,
}

Net_Entry :: struct {
	fd:           win.SOCKET,
	generation:   u64,
	used, read_active, write_active: bool,
	read_owner, write_owner: Task_Token,
	read_wait, write_wait: Wait_Token,
}

@(private) _net_close_entries :: proc(r: ^Net_Runtime) {
	closed := 0
	sync.lock(&r.mu)
	r.stopping = true
	for &e in r.entries {
		if !e.used { continue }
		win.closesocket(e.fd)
		_net_wake_dir_locked(&e.read_wait, &e.read_active, .Closed)
		_net_wake_dir_locked(&e.write_wait, &e.write_active, .Closed)
		closed += 1
	}
	sync.unlock(&r.mu)
	if closed > 0 { log.debugf("weave/net: closed %d leaked socket(s) on shutdown", closed) }
}

@(private) _net_direction_locked :: proc(e: ^Net_Entry, read, claim: bool) -> Error {
	owner := current_task()
	active := read ? &e.read_active : &e.write_active
	holder := read ? &e.read_owner : &e.write_owner
	if active^ && holder^ != owner { return .Busy }
	if claim { active^, holder^ = true, owner }
	return .None
}

// Direction ownership lasts across all poll ticks, until the transfer returns.
@(private) _net_release :: proc(r: ^Net_Runtime, fd: Socket_Fd, gen: u64, read: bool) {
	sync.guard(&r.mu)
	e := _net_entry_locked(r, fd, gen)
	if e == nil { return }
	owner := read ? &e.read_owner : &e.write_owner
	if owner^ != current_task() { return }
	owner^ = {}
	if read { e.read_active = false } else { e.write_active = false }
}

@(private) _net_poll_ready :: proc(r: ^Net_Runtime, fd: win.SOCKET, gen: u64, read: bool) -> (bool, Error) {
	requested := win.c_short(win.POLLOUT)
	if read { requested = win.c_short(win.POLLIN) }
	pfd := win.WSA_POLLFD{fd = fd, events = requested}
	sync.lock(&r.mu)
	if _net_entry_locked(r, fd, gen) == nil { sync.unlock(&r.mu); return false, .Closed }
	n := win.WSAPoll(&pfd, 1, 0)
	sync.unlock(&r.mu)
	if n == win.SOCKET_ERROR {
		log.debugf("weave/net: WSAPoll failed (wsa=%d)", win.WSAGetLastError())
		return false, .IO
	}
	if n == 0 { return false, .None }
	ready_mask := win.c_short(win.POLLERR | win.POLLHUP | win.POLLNVAL)
	if read { ready_mask |= win.c_short(win.POLLIN) } else { ready_mask |= win.c_short(win.POLLOUT) }
	return (pfd.revents & ready_mask) != 0, .None
}

@(private) _net_address :: proc(ep: stdnet.Endpoint) -> (win.SOCKADDR_STORAGE_LH, Error) {
	a: win.SOCKADDR_STORAGE_LH
	if ep.port < 0 || ep.port > 65535 { return a, .Invalid }
	switch x in ep.address {
	case stdnet.IP4_Address:
		sockaddr := win.sockaddr_in{
			sin_family = win.ADDRESS_FAMILY(win.AF_INET),
			sin_port = u16be(u16(ep.port)),
			sin_addr = transmute(win.in_addr)x,
		}
		(^win.sockaddr_in)(&a)^ = sockaddr
		return a, .None
	case stdnet.IP6_Address:
		sockaddr := win.sockaddr_in6{
			sin6_family = win.ADDRESS_FAMILY(win.AF_INET6),
			sin6_port = u16be(u16(ep.port)),
			sin6_addr = transmute(win.in6_addr)x,
		}
		(^win.sockaddr_in6)(&a)^ = sockaddr
		return a, .None
	}
	return a, .Invalid
}

@(private) _net_endpoint :: proc(a: win.SOCKADDR_STORAGE_LH) -> stdnet.Endpoint {
	addr := a
	if addr.ss_family == win.ADDRESS_FAMILY(win.AF_INET) {
		ip := cast(^win.sockaddr_in)&addr
		return {address = stdnet.IP4_Address(transmute([4]u8)ip.sin_addr), port = int(ip.sin_port)}
	}
	ip := cast(^win.sockaddr_in6)&addr
	return {address = stdnet.IP6_Address(transmute([8]u16be)ip.sin6_addr), port = int(ip.sin6_port)}
}

@(private) _net_nonblocking :: proc(fd: win.SOCKET) -> bool {
	mode := win.c_ulong(1)
	return win.ioctlsocket(fd, transmute(win.c_long)win.FIONBIO, &mode) == 0
}

@(private) Net_Sockaddr :: win.SOCKADDR_STORAGE_LH
@(private) _net_close_fd :: proc(fd: Socket_Fd) { win.closesocket(fd) }

@(private) _net_address_len :: proc(a: ^Net_Sockaddr) -> (win.c_int, Error) {
	if a == nil { return 0, .Invalid }
	switch a.ss_family {
	case win.ADDRESS_FAMILY(win.AF_INET): return win.c_int(size_of(win.sockaddr_in)), .None
	case win.ADDRESS_FAMILY(win.AF_INET6): return win.c_int(size_of(win.sockaddr_in6)), .None
	}
	return 0, .Invalid
}

@(private) _net_open :: proc(a: ^Net_Sockaddr, tcp, bind: bool, reuse := false) -> (sock: Socket_Fd, err: Error) {
	addr_len := _net_address_len(a) or_return
	kind := tcp ? win.SOCK_STREAM : win.SOCK_DGRAM
	protocol := tcp ? win.IPPROTO_TCP : win.IPPROTO_UDP
	fd := win.socket(win.c_int(a.ss_family), win.c_int(kind), win.c_int(protocol))
	if fd == win.INVALID_SOCKET {
		log.debugf("weave/net: socket failed (tcp=%v wsa=%d)", tcp, win.WSAGetLastError())
		return {}, .IO
	}
	if !_net_nonblocking(fd) {
		log.debugf("weave/net: FIONBIO failed (wsa=%d)", win.WSAGetLastError())
		win.closesocket(fd)
		return {}, .IO
	}
	if bind {
		if reuse { _ = stdnet.set_option(stdnet.TCP_Socket(fd), .Reuse_Address, true) }
		if win.bind(fd, a, addr_len) == win.SOCKET_ERROR {
			log.debugf("weave/net: bind failed (tcp=%v wsa=%d)", tcp, win.WSAGetLastError())
			win.closesocket(fd)
			return {}, .IO
		}
		if tcp && win.listen(fd, 256) == win.SOCKET_ERROR {
			log.debugf("weave/net: listen failed (wsa=%d)", win.WSAGetLastError())
			win.closesocket(fd)
			return {}, .IO
		}
	}
	return fd, .None
}

@(private) _net_try :: proc(
	fd: Socket_Fd, $op: Net_Op, buf: []byte, a: ^Net_Sockaddr, resumed: bool,
) -> (int, Net_Step) {
	ptr, size := raw_data(buf), win.c_int(min(len(buf), int(max(win.c_int))))
	length := win.c_int(size_of(Net_Sockaddr))
	n: win.c_int
	switch op {
	case .Receive: n = win.recv(fd, ptr, size, 0)
	case .Send: n = win.send(fd, ptr, size, 0)
	case .Receive_From: n = win.recvfrom(fd, ptr, size, 0, a, &length)
	case .Send_To:
		addr_len, err := _net_address_len(a)
		if err != .None { return 0, .Failed }
		n = win.sendto(fd, ptr, size, 0, a, addr_len)
	case .Accept:
		child := win.accept(fd, a, &length)
		if child != win.INVALID_SOCKET {
			if _net_nonblocking(child) { return int(child), .Done }
			win.closesocket(child)
			return 0, .Failed
		}
		n = win.SOCKET_ERROR
	case .Connect:
		if resumed {
			code: win.c_int
			len := win.c_int(size_of(code))
			if win.getsockopt(fd, win.SOL_SOCKET, win.SO_ERROR, cast([^]win.c_char)&code, &len) == win.SOCKET_ERROR ||
			   code != 0 {
				return 0, .Failed
			}
			return 0, .Done
		}
		addr_len, err := _net_address_len(a)
		if err != .None { return 0, .Failed }
		if win.connect(fd, a, addr_len) != win.SOCKET_ERROR { return 0, .Done }
		switch win.WSAGetLastError() {
		case win.WSAEISCONN: return 0, .Done
		case win.WSAEWOULDBLOCK, win.WSAEINPROGRESS, win.WSAEALREADY: return 0, .Wait
		case: return 0, .Failed
		}
	}
	if n >= 0 { return int(n), .Done }
	err := win.WSAGetLastError()
	if err == win.WSAEINTR { return 0, .Retry }
	if err == win.WSAEWOULDBLOCK { return 0, .Wait }
	return 0, .Failed
}

@(private) _net_local :: proc(owner: u64, fd: win.SOCKET, gen: u64) -> (ep: stdnet.Endpoint, err: Error) {
	r := _net_scope(owner) or_return
	sync.lock(&r.mu)
	if _net_entry_locked(r, fd, gen) == nil { sync.unlock(&r.mu); return {}, .Closed }
	a: win.SOCKADDR_STORAGE_LH
	a_len := win.c_int(size_of(a))
	result := win.getsockname(fd, &a, &a_len)
	sync.unlock(&r.mu)
	if result == win.SOCKET_ERROR {
		log.debugf("weave/net: getsockname failed (wsa=%d)", win.WSAGetLastError())
		return {}, .IO
	}
	return _net_endpoint(a), .None
}

@(private) _net_close :: proc(owner: u64, fd: win.SOCKET, gen: u64) { _net_close_tracked(owner, fd, gen) }
