package weave

import "core:io"
import "core:os"

/*
Returns a `core:io.Stream` that reads and writes the file through the same blocking jobs as the
positional API. The stream has its own cursor, which starts at the file's current position.

Ownership: the stream borrows `f`. `f` must stay at the same address and open for as long as the
stream is used, and the caller still owns it. `io.close(stream)` closes the underlying file, the
same as `close_file(f)`. `io.destroy` does nothing.

Mapping: weave errors that have no io.Error equivalent (for example .Busy, .Cancelled or .Capacity)
become io.Error.Unknown. Call the File API directly when the exact cause matters.
Flush is a no-op because File is unbuffered. Use `file_sync` for durability.
*/
file_stream :: proc(f: ^File) -> io.Stream {
	if f == nil { return {} }
	return io.Stream{procedure = file_stream_proc, data = rawptr(f)}
}

@(private)
file_stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	f := (^File)(data)
	switch mode {
	case .Read, .Read_At, .Write, .Write_At:
		positional := mode == .Read_At || mode == .Write_At
		write := mode == .Write || mode == .Write_At
		t := file_transfer(f, p, positional ? offset : 0, positional, write, 0)
		return i64(t.n), to_io_error(t.err)
	case .Seek:
		pos, serr := file_seek(f, offset, whence)
		return pos, to_io_error(serr)
	case .Size:
		info, serr := file_stat(f)
		return info.size, to_io_error(serr)
	case .Flush, .Destroy: return 0, .None
	case .Close: return 0, to_io_error(close_file(f))
	case .Query:
		set := io.Stream_Mode_Set{.Close, .Flush, .Read, .Read_At, .Write, .Write_At, .Seek, .Size, .Destroy}
		return transmute(i64)set, .None
	}
	return 0, .Unsupported
}

// Moves the file cursor. Used only by the stream adapter.
@(private) file_seek :: proc(f: ^File, offset: i64, whence: io.Seek_From) -> (i64, Error) {
	if err := file_begin_op(f); err != .None { return 0, err }
	defer file_end_op(f)

	// The cursor may have moved before a cancellation was observed, so the new position is
	// returned with the error whenever the seek ran.
	res, ran, berr := pool_run(.Blocking, seek_job, Seek_Args{handle = f.handle, offset = offset, whence = whence}, true)
	if !ran { return 0, berr }
	if res.err != .None { return res.value, res.err }
	return res.value, berr
}

@(private) Seek_Args :: struct { handle: ^os.File, offset: i64, whence: io.Seek_From }

@(private) seek_job :: proc(a: Seek_Args) -> Value_Result(i64) {
	pos, err := os.seek(a.handle, a.offset, a.whence)
	return {value = pos, err = map_os_error(err)}
}

@(private) to_io_error :: proc(err: Error) -> io.Error {
	switch err {
	case .None: return .None
	case .EOF: return .EOF
	case .Closed: return .Closed
	case .Unsupported: return .Unsupported
	case .Cancelled, .Deadline, .Invalid, .Invalid_Future, .Busy, .Capacity, .No_Scope, .IO, .Out_Of_Memory, .Deadlock:
		return .Unknown
	}
	return .Unknown
}
