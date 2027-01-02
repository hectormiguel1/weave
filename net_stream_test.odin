#+test
package weave

import "core:io"
import "core:testing"

// Edge cases of the tcp_stream adapter: zero-length calls, unsupported modes, peer close on the
// write side, and cancellation mapped to io.Error.Unknown as documented in net_stream.odin.

@(test)
net_stream_zero_length_and_query :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)

		ss := tcp_stream(&server)
		cs := tcp_stream(&client)
		empty: [0]u8
		if n, rerr := io.read(ss, empty[:]); rerr != .None || n != 0 { return .Invalid }
		if n, werr := io.write(cs, empty[:]); werr != .None || n != 0 { return .Invalid }

		set := io.query(cs)
		if .Read not_in set || .Write not_in set || .Close not_in set { return .Invalid }
		if .Seek in set || .Size in set { return .Invalid }
		if _, serr := io.seek(cs, 0, .Start); serr != .Unsupported { return .Invalid }

		// Nothing was consumed by the zero-length read, so the next bytes arrive intact.
		if sent, serr := send_all(client, []u8{4, 2}); serr != .None || sent != 2 { return .Invalid }
		buf: [2]u8
		if n, rerr := io.read_full(ss, buf[:]); rerr != .None || n != 2 || buf[0] != 4 || buf[1] != 2 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

// A write after the peer has closed fails with an error once the kernel reports the reset. The
// bound is generous, so a stream that never fails is reported rather than looping forever.
@(test)
net_stream_write_after_peer_close_fails :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		close(client)

		ss := tcp_stream(&server)
		chunk := make([]u8, 64 << 10)
		defer delete(chunk)
		for _ in 0..<256 {
			_, werr := io.write(ss, chunk)
			if werr != .None {
				if werr == .Unknown { return .None }
				return .Invalid
			}
		}
		return .Invalid
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}

Net_Stream_Read_Result :: struct { sock: ^TCP_Socket, n: int, err: io.Error }

net_stream_read_task :: proc(out: ^Net_Stream_Read_Result) {
	buf: [4]u8
	out.n, out.err = io.read(tcp_stream(out.sock), buf[:])
}

// A parked stream read cancelled by its task reports io.Error.Unknown, the documented mapping for
// weave errors with no io equivalent. The socket stays usable afterwards.
@(test)
net_stream_cancelled_read_maps_to_unknown :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		server, client, perr := net_connected_pair()
		if perr != .None { return perr }
		defer close(server)
		defer close(client)

		out := Net_Stream_Read_Result{sock = &server}
		future := async(net_stream_read_task, &out)
		if err := net_wait_parked(server, true); err != .None { _ = cancel_and_join(future); return err }
		if _, cerr := net_cancel_future(future); cerr != .None { return .Invalid }
		if out.err != .Unknown || out.n != 0 { return .Invalid }

		if sent, serr := send_all(client, []u8{7}); serr != .None || sent != 1 { return .Invalid }
		buf: [1]u8
		if n, rerr := recv(server, buf[:]); rerr != .None || n != 1 || buf[0] != 7 { return .Invalid }
		return .None
	}, Options{workers = 1, max_tasks = 8})
	testing.expect_value(t, err, .None)
}
