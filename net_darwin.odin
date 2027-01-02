#+build darwin

package weave

import "core:log"
import stdnet "core:net"
import "core:c"
import "core:sync"
import posix "core:sys/posix"

Net_Sockaddr :: struct #raw_union { ipv4: posix.sockaddr_in, ipv6: posix.sockaddr_in6 }

_net_address :: proc(ep: stdnet.Endpoint) -> (Net_Sockaddr, Error) {
	a: Net_Sockaddr
	if ep.port < 0 || ep.port > 65535 { return a, .Invalid }
	switch x in ep.address {
	case stdnet.IP4_Address:
		a.ipv4 = posix.sockaddr_in{
			sin_len = u8(size_of(posix.sockaddr_in)), sin_family = .INET,
			sin_port = u16be(u16(ep.port)), sin_addr = posix.in_addr{ s_addr = transmute(u32be)x },
		}
		return a, .None
	case stdnet.IP6_Address:
		a.ipv6 = posix.sockaddr_in6{
			sin6_len = u8(size_of(posix.sockaddr_in6)), sin6_family = .INET6,
			sin6_port = u16be(u16(ep.port)), sin6_addr = transmute(posix.in6_addr)x,
		}
		return a, .None
	}
	return a, .Invalid
}

_net_endpoint :: proc(a: Net_Sockaddr) -> stdnet.Endpoint {
	if a.ipv4.sin_family == .INET {
		return {address = stdnet.IP4_Address(transmute([4]u8)a.ipv4.sin_addr.s_addr), port = int(a.ipv4.sin_port)}
	}
	return {address = stdnet.IP6_Address(transmute([8]u16be)a.ipv6.sin6_addr), port = int(a.ipv6.sin6_port)}
}

// Darwin has no MSG_NOSIGNAL. SO_NOSIGPIPE is set on every socket before it is
// made visible to another task, including accepted sockets.
NET_SO_NOSIGPIPE :: posix.Sock_Option(0x1022)

@(private) _net_prepare_socket :: proc(fd: posix.FD) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, transmute(posix.O_Flags)flags + {.NONBLOCK}) < 0 { return false }
	if posix.fcntl(fd, .SETFD, 1) < 0 { return false }
	no_sigpipe := i32(1)
	no_sigpipe_len := posix.socklen_t(size_of(no_sigpipe))
	return posix.setsockopt(fd, posix.SOL_SOCKET, NET_SO_NOSIGPIPE, &no_sigpipe, no_sigpipe_len) == .OK
}

@(private) _net_close_fd :: proc(fd: Socket_Fd) { _ = posix.close(fd) }

@(private) _net_open :: proc(a: ^Net_Sockaddr, tcp, bind: bool, reuse := false) -> (Socket_Fd, Error) {
	fd := posix.socket(posix.AF(a.ipv4.sin_family), tcp ? .STREAM : .DGRAM, tcp ? .TCP : .UDP)
	if fd < 0 {
		log.debugf("weave/net: socket failed (tcp=%v): %v", tcp, posix.errno())
		return {}, .IO
	}
	if !_net_prepare_socket(fd) {
		log.debugf("weave/net: prepare socket failed (fd=%d): %v", fd, posix.errno())
		_ = posix.close(fd)
		return {}, .IO
	}
	if bind {
		if reuse { _ = stdnet.set_option(stdnet.TCP_Socket(fd), .Reuse_Address, true) }
		if posix.bind(fd, cast(^posix.sockaddr)a, posix.socklen_t(a.ipv4.sin_len)) != .OK {
			log.debugf("weave/net: bind failed (fd=%d tcp=%v): %v", fd, tcp, posix.errno())
			_ = posix.close(fd)
			return {}, .IO
		}
		if tcp && posix.listen(fd, 256) != .OK {
			log.debugf("weave/net: listen failed (fd=%d): %v", fd, posix.errno())
			_ = posix.close(fd)
			return {}, .IO
		}
	}
	return fd, .None
}

@(private) _net_try :: proc(
	fd: Socket_Fd, $op: Net_Op, buf: []byte, a: ^Net_Sockaddr, resumed: bool,
) -> (int, Net_Step) {
	ptr, size := raw_data(buf), c.size_t(len(buf))
	addr, length := cast(^posix.sockaddr)a, posix.socklen_t(size_of(Net_Sockaddr))
	n: c.ssize_t
	switch op {
	case .Receive: n = posix.recv(fd, ptr, size, {})
	case .Send: n = posix.send(fd, ptr, size, {})
	case .Receive_From: n = posix.recvfrom(fd, ptr, size, {}, addr, &length)
	case .Send_To: n = posix.sendto(fd, ptr, size, {}, addr, posix.socklen_t(a.ipv4.sin_len))
	case .Accept:
		child := posix.accept(fd, addr, &length)
		if child >= 0 && !_net_prepare_socket(child) {
			_ = posix.close(child)
			return 0, .Failed
		}
		n = c.ssize_t(child)
	case .Connect:
		if resumed {
			code: i32
			len := posix.socklen_t(size_of(code))
			if posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &code, &len) != .OK || code != 0 { return 0, .Failed }
		}
		if posix.connect(fd, addr, posix.socklen_t(a.ipv4.sin_len)) == .OK { return 0, .Done }
		#partial switch posix.errno() {
		case .EISCONN: return 0, .Done
		case .EINTR, .EALREADY, .EINPROGRESS: return 0, .Wait
		case: return 0, .Failed
		}
	}
	if n >= 0 { return int(n), .Done }
	err := posix.errno()
	if err == .EINTR { return 0, .Retry }
	if err == .EAGAIN || err == .EWOULDBLOCK { return 0, .Wait }
	return 0, .Failed
}

_net_local :: proc(owner: u64, fd: posix.FD, gen: u64) -> (ep: stdnet.Endpoint, err: Error) {
	r := _net_scope(owner) or_return
	sync.lock(&r.mu)
	if _net_entry_locked(r, fd, gen) == nil { sync.unlock(&r.mu); return {}, .Closed }
	a: Net_Sockaddr
	a_len := posix.socklen_t(size_of(a))
	errno := posix.getsockname(fd, cast(^posix.sockaddr)&a, &a_len)
	sync.unlock(&r.mu)
	if errno != .OK {
		log.debugf("weave/net: getsockname failed (fd=%d): %v", fd, posix.errno())
		return {}, .IO
	}
	return _net_endpoint(a), .None
}

_net_close :: proc(owner: u64, fd: posix.FD, gen: u64) { _net_close_tracked(owner, fd, gen) }
