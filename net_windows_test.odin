#+build windows

package weave

import stdnet "core:net"
import "core:io"
import "core:sync"
import "core:testing"
import "core:time"

net_windows_loopback_endpoint :: proc() -> stdnet.Endpoint {
	return {address = stdnet.IP4_Address{127, 0, 0, 1}, port = 0}
}

net_windows_accept_one :: proc(listener: TCP_Socket) -> (TCP_Socket, Error) {
	client, _, err := accept(listener, deadline_after(5 * time.Second))
	return client, err
}

net_windows_dial_one :: proc(endpoint: stdnet.Endpoint) -> (TCP_Socket, Error) {
	return dial_tcp(endpoint, deadline_after(5 * time.Second))
}

net_windows_wait_future :: proc(future: Future($T)) -> (T, Error) {
	if future.failed { return T{}, future.ready_error }
	return await(future)
}

net_windows_cancel_future :: proc(future: Future($T)) -> (T, Error) {
	if future.failed { return T{}, future.ready_error }
	if err := cancel(future); err != .None { return T{}, err }
	return await(future)
}

Net_Windows_Read_Args :: struct { sock: TCP_Socket, out: ^Net_Windows_Read_Result }
Net_Windows_Read_Result :: struct { n: int, err: Error, data: [8]u8 }

net_windows_read_task :: proc(a: Net_Windows_Read_Args) {
	a.out.n, a.out.err = recv(a.sock, a.out.data[:], deadline_after(5 * time.Second))
}

Net_Windows_UDP_Read_Args :: struct { sock: UDP_Socket, out: ^Net_Windows_UDP_Read_Result }
Net_Windows_UDP_Read_Result :: struct { n: int, err: Error, data: [16]u8, from: stdnet.Endpoint }

net_windows_udp_read_task :: proc(a: Net_Windows_UDP_Read_Args) {
	a.out.n, a.out.from, a.out.err = recv_from(a.sock, a.out.data[:], deadline_after(5 * time.Second))
}

// Wait for the wait token to be registered before cancelling or closing the socket.
net_windows_wait_parked :: proc(sock: TCP_Socket, read: bool) -> bool {
	r := _net_runtime(runtime_id())
	if r == nil { return false }
	for _ in 0..<10000 {
		parked := false
		sync.lock(&r.mu)
		if e := _net_entry_locked(r, sock.fd, sock.generation); e != nil {
			if read { parked = e.read_active } else { parked = e.write_active }
		}
		sync.unlock(&r.mu)
		if parked { return true }
		yield()
	}
	return false
}

@(test)
net_windows_tcp_udp_deadlines_cancel_and_handle_safety :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		listener, lerr := listen_tcp(net_windows_loopback_endpoint())
		if lerr != .None { return lerr }
		defer close(listener)
		endpoint, eerr := local_endpoint(listener)
		if eerr != .None { return eerr }

		accept_future := async(net_windows_accept_one, listener)
		dial_future := async(net_windows_dial_one, endpoint)
		server, aerr := net_windows_wait_future(accept_future)
		if aerr != .None { _, _ = net_windows_wait_future(dial_future); return aerr }
		client, derr := net_windows_wait_future(dial_future)
		if derr != .None { close(server); return derr }
		defer close(client)
		defer close(server)

		// The stream adapter uses the same socket implementation.
		stream := tcp_stream(&server)
		if sent, serr := send_all(client, []u8{0x57, 0x56, 0x4E}); serr != .None || sent != 3 { return .Invalid }
		buf: [3]u8
		if n, rerr := io.read_full(stream, buf[:]); rerr != .None || n != 3 || string(buf[:]) != "WVN" { return .Invalid }

		// No data arrives before this deadline.
		deadline_buf: [1]u8
		if _, derr := recv(server, deadline_buf[:], deadline_after(20 * time.Millisecond)); derr != .Deadline { return .Invalid }

		// Cancellation interrupts an active readiness wait and leaves the handle usable.
		read_out := Net_Windows_Read_Result{}
		read_future := async(net_windows_read_task, Net_Windows_Read_Args{sock = server, out = &read_out})
		if !net_windows_wait_parked(server, true) { _, _ = net_windows_cancel_future(read_future); return .Invalid }
		if _, cerr := recv(server, deadline_buf[:]); cerr != .Busy { _, _ = net_windows_cancel_future(read_future); return .Invalid }
		if _, cerr := net_windows_cancel_future(read_future); cerr != .None || read_out.err != .Cancelled { return .Invalid }
		if sent, serr := send_all(client, []u8{0x33}); serr != .None || sent != 1 { return .Invalid }
		if n, rerr := recv(server, deadline_buf[:], deadline_after(time.Second)); rerr != .None || n != 1 || deadline_buf[0] != 0x33 { return .Invalid }

		// Close wakes a parked operation; a copied stale handle stays closed after reuse.
		close_out := Net_Windows_Read_Result{}
		close_future := async(net_windows_read_task, Net_Windows_Read_Args{sock = server, out = &close_out})
		if !net_windows_wait_parked(server, true) { _, _ = net_windows_cancel_future(close_future); return .Invalid }
		stale := server
		close(server)
		_, close_err := net_windows_wait_future(close_future)
		if close_err != .None || close_out.err != .Closed { return .Invalid }
		if _, stale_err := recv(stale, deadline_buf[:]); stale_err != .Closed { return .Invalid }

		// UDP roundtrip with an active receiver, a bounded wait, and generation reuse.
		receiver, rerr := udp_socket(net_windows_loopback_endpoint())
		if rerr != .None { return rerr }
		receiver_ep, reerr := local_endpoint(receiver)
		if reerr != .None { close(receiver); return reerr }
		sender, serr := udp_socket(net_windows_loopback_endpoint())
		if serr != .None { close(receiver); return serr }
		defer close(sender)
		sender_ep, seerr := local_endpoint(sender)
		if seerr != .None { close(receiver); return seerr }

		udp_out := Net_Windows_UDP_Read_Result{}
		udp_future := async(net_windows_udp_read_task, Net_Windows_UDP_Read_Args{sock = receiver, out = &udp_out})
		if sent, sterr := send_to(sender, []u8{}, receiver_ep, deadline_after(time.Second)); sterr != .None || sent != 0 {
			_, _ = net_windows_cancel_future(udp_future)
			close(receiver)
			return .Invalid
		}
		if _, uerr := net_windows_wait_future(udp_future); uerr != .None || udp_out.err != .None || udp_out.n != 0 || udp_out.from != sender_ep { close(receiver); return .Invalid }

		udp_out = {}
		udp_future = async(net_windows_udp_read_task, Net_Windows_UDP_Read_Args{sock = receiver, out = &udp_out})
		if sent, sterr := send_to(sender, []u8{1, 2, 3, 4}, receiver_ep, deadline_after(time.Second)); sterr != .None || sent != 4 {
			_, _ = net_windows_cancel_future(udp_future)
			close(receiver)
			return .Invalid
		}
		if _, uerr := net_windows_wait_future(udp_future); uerr != .None || udp_out.err != .None { close(receiver); return .Invalid }
		if udp_out.n != 4 || udp_out.data[0] != 1 || udp_out.data[3] != 4 || udp_out.from != sender_ep { close(receiver); return .Invalid }
		stale_udp := receiver
		close(receiver)
		new_udp, new_err := udp_socket(net_windows_loopback_endpoint())
		if new_err != .None { return new_err }
		defer close(new_udp)
		if _, _, stale_err := recv_from(stale_udp, udp_out.data[:]); stale_err != .Closed { return .Invalid }
		return .None
	}, Options{workers = 4, max_tasks = 16})
	testing.expect_value(t, err, .None)
}
