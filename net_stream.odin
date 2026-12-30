package weave

import "core:io"

/*
Returns a `core:io.Stream` over a TCP socket. Read calls recv, Write calls send_all (so it
writes the whole buffer or fails), and Close closes the socket.

Ownership: the stream borrows `s`. `s` must stay at the same address, and the stream must not
outlive the runtime that created the socket. The stream does not own the socket: `io.close`
closes it, the same as `close(s^)`. `io.destroy` does nothing.

Mapping: weave errors with no io.Error equivalent (for example .Busy, .Cancelled, .Deadline)
become io.Error.Unknown. Call the socket API directly when the exact cause matters. Flush is a
no-op because sockets are unbuffered. The stream has no deadline, so use recv/send_all directly
with a deadline_ns for bounded waits.
*/
tcp_stream :: proc(s: ^TCP_Socket) -> io.Stream {
	if s == nil { return {} }
	return io.Stream{procedure = tcp_stream_proc, data = rawptr(s)}
}

@(private)
tcp_stream_proc :: proc(
	data: rawptr, mode: io.Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From,
) -> (n: i64, err: io.Error) {
	s := (^TCP_Socket)(data)
	#partial switch mode {
	case .Read:
		count, rerr := recv(s^, p)
		return i64(count), to_io_error(rerr)
	case .Write:
		count, werr := send_all(s^, p)
		return i64(count), to_io_error(werr)
	case .Close:
		close(s^)
		return 0, .None
	case .Flush, .Destroy: return 0, .None
	case .Query:
		set := io.Stream_Mode_Set{.Close, .Flush, .Read, .Write, .Destroy}
		return transmute(i64)set, .None
	}
	return 0, .Unsupported
}
