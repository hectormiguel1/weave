#+test
#+build linux

package weave

// Linux-only socket checks. They depend on RLIMIT_NOFILE, on per-address ephemeral port
// allocation and on the pid-derived loopback address below. Everything portable is in net_test.odin
// and net_hardening_test.odin, which run on every target.

import "core:fmt"
import stdnet "core:net"
import "core:sys/linux"
import "core:testing"

// Each test process binds the scale test on its own 127.q.r.s address. Linux allocates ephemeral
// ports per local address, so concurrent processes cannot exhaust one another's UDP port range.
// The mapping is injective for pids below 2^22 and never yields 127.0.0.x, so it does not share
// an address with the ordinary loopback tests.
net_scale_endpoint :: proc() -> stdnet.Endpoint {
	v := u32(int(linux.getpid())) + 65536
	q := v / 254
	return {address = stdnet.IP4_Address{127, u8(q >> 8), u8(q & 0xff), u8(v % 254 + 1)}, port = 0}
}

@(test)
net_over_ten_thousand_sockets :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		limit: linux.RLimit
		if linux.getrlimit(.NOFILE, &limit) != .NONE || limit.cur < 12000 + 64 {
			fmt.eprintfln("net_over_ten_thousand_sockets: SKIPPED, RLIMIT_NOFILE soft limit %d is below 12064", limit.cur)
			return .None
		}

		scale := net_scale_endpoint()
		count := 12000
		socks := make([]UDP_Socket, count)
		defer delete(socks)
		for i in 0..<count {
			s, serr := udp_socket(scale)
			if serr != .None { return serr }
			socks[i] = s
			if i > 0 && s.generation <= socks[i-1].generation { return .Invalid }
		}
		if _, full := udp_socket(scale); full != .Capacity { return .Invalid }
		for s in socks { close(s) }

		// Every slot was released, so the table takes a full set again.
		again, aerr := udp_socket(scale)
		if aerr != .None { return aerr }
		close(again)
		return .None
	}, Options{workers = 1, max_tasks = 8, max_sockets = 12000})
	testing.expect_value(t, err, .None)
}

@(test)
net_linux_entry_layout_and_lazy_et_registration :: proc(t: ^testing.T) {
	testing.expect_value(t, align_of(Net_Entry), 64)
	testing.expect_value(t, size_of(Net_Entry) % 64, 0)

	err := run(proc() -> Error {
		r := _net_runtime(runtime_id())
		if r == nil { return .Invalid }

		// A ready UDP exchange never parks, so it never registers in epoll.
		u, uerr := udp_socket(net_loopback_endpoint())
		if uerr != .None { return uerr }
		defer close(u)
		ep, eerr := local_endpoint(u)
		if eerr != .None { return eerr }
		if sent, serr := send_to(u, []u8{1, 2}, ep); serr != .None || sent != 2 { return .Invalid }
		buf: [4]u8
		if n, _, rerr := recv_from(u, buf[:]); rerr != .None || n != 2 { return .Invalid }
		ue := &r.entries[u.generation & NET_SLOT_MASK]
		if ue.registered { return .Invalid }

		// A TCP socket that parks registers once with EPOLLET and advances read_seq across waits.
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)
		se := &r.entries[server.generation & NET_SLOT_MASK]

		for round in 0..<5 {
			fut := async(net_recv_one, server)
			if err := net_wait_parked(server, true); err != .None { _ = cancel_and_join(fut); return err }
			if !se.registered { return .Invalid }
			if sent, serr := send_all(client, []u8{u8(round)}); serr != .None || sent != 1 { return .Invalid }
			if n, rerr := await(fut); rerr != .None || n != 1 { return .Invalid }
		}
		if se.read_seq < 5 { return .Invalid }
		return .None
	}, Options{workers = 2, max_tasks = 16})
	testing.expect_value(t, err, .None)
}
