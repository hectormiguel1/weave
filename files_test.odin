package weave

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// The test runner executes tests on several threads. `run` is serialised here so these tests
// never overlap a runtime start and stop. Every test's app builds its own state, so no globals are shared.
@(private)
run_lock: sync.Mutex

@(private)
run_serialised :: proc(app: proc() -> Error) -> Error {
	sync.mutex_lock(&run_lock)
	defer sync.mutex_unlock(&run_lock)
	return run(app)
}

// fail logs a failed check and returns the error it was given, or .Invalid when there was none.
@(private)
fail :: proc(what: string, err: Error = .None, loc := #caller_location) -> Error {
	fmt.eprintfln("weave test: %s (%v) at %s:%d", what, err, loc.file_path, loc.line)
	if err != .None {
		return err
	}
	return .Invalid
}

// in_temp_dir creates a fresh directory, runs `body` inside it, and removes the directory afterwards.
@(private)
in_temp_dir :: proc(body: proc(dir: string) -> Error) -> Error {
	dir, merr := os.make_directory_temp("", "weave-test-*", context.allocator)
	if merr != nil {
		return fail("make temp directory", .IO)
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	return body(dir)
}

@(test)
test_file_roundtrip :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(roundtrip_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_file_roundtrip_with_runtime_ring :: proc(t: ^testing.T) {
	sync.mutex_lock(&run_lock)
	err := run(proc() -> Error { return in_temp_dir(roundtrip_body) }, Options{enable_uring = true})
	sync.mutex_unlock(&run_lock)
	testing.expect_value(t, err, Error.None)
}

@(private)
roundtrip_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/roundtrip.bin", dir)
	f, err := open_file(path, {.Read, .Write, .Create, .Trunc})
	if err != .None {
		return fail("open for write", err)
	}

	w1 := write_at(&f, transmute([]byte)string("hello "), 0)
	if w1.err != .None || w1.n != 6 {
		return fail("write_at head", w1.err)
	}
	w2 := write_at(&f, transmute([]byte)string("weave"), 6)
	if w2.err != .None || w2.n != 5 {
		return fail("write_at tail", w2.err)
	}

	info, serr := file_stat(&f)
	if serr != .None {
		return fail("file_stat", serr)
	}
	if info.size != 11 {
		return fail("file_stat size")
	}
	if e := file_sync(&f); e != .None {
		return fail("file_sync", e)
	}

	buf: [11]byte
	r1 := read_at(&f, buf[:], 0)
	if r1.err != .None || r1.n != 11 || string(buf[:]) != "hello weave" {
		return fail("read_at full", r1.err)
	}

	tail: [20]byte
	r2 := read_at(&f, tail[:], 6)
	if r2.err != .EOF || r2.n != 5 || string(tail[:r2.n]) != "weave" {
		return fail("read_at short", r2.err)
	}

	r3 := read_at(&f, tail[:], 11)
	if r3.n != 0 || r3.err != .EOF {
		return fail("read_at at end of file", r3.err)
	}

	// Partial progress is kept when the file ends before the buffer is full.
	r4 := read_full_at(&f, tail[:], 6)
	if r4.n != 5 || r4.err != .EOF {
		return fail("read_full_at short", r4.err)
	}

	if r5 := read_at(&f, tail[:], -1); r5.err != .Invalid {
		return fail("negative offset", r5.err)
	}

	// An operation already in flight blocks a second one with .Busy.
	f.busy = 1
	rb := read_at(&f, tail[:], 0)
	f.busy = 0
	if rb.err != .Busy {
		return fail("busy gate", rb.err)
	}

	if e := close_file(&f); e != .None {
		return fail("close_file", e)
	}
	if e := close_file(&f); e != .Closed {
		return fail("second close_file", e)
	}
	if r6 := read_at(&f, buf[:], 0); r6.err != .Closed {
		return fail("read_at after close", r6.err)
	}

	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .None {
		return fail("read_entire_file", derr)
	}
	if string(data) != "hello weave" {
		return fail("read_entire_file contents")
	}
	return .None
}

@(test)
test_file_large_and_empty :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(large_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(private)
large_body :: proc(dir: string) -> Error {
	content := make([]byte, 100_000)
	defer delete(content)
	for i in 0 ..< len(content) {
		content[i] = byte(i % 251)
	}

	path := fmt.tprintf("%s/large.bin", dir)
	f, err := open_file(path, {.Read, .Write, .Create, .Trunc})
	if err != .None {
		return fail("open large file", err)
	}
	w := write_at(&f, content, 0)
	if w.err != .None || w.n != len(content) {
		_ = close_file(&f)
		return fail("write large file", w.err)
	}
	if e := close_file(&f); e != .None {
		return fail("close large file", e)
	}

	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .None {
		return fail("read large file", derr)
	}
	if string(data) != string(content) {
		return fail("large file contents differ")
	}

	empty := fmt.tprintf("%s/empty.bin", dir)
	ef, eerr := open_file(empty, {.Read, .Write, .Create, .Trunc})
	if eerr != .None {
		return fail("open empty file", eerr)
	}
	if e := close_file(&ef); e != .None {
		return fail("close empty file", e)
	}
	empty_data, edata_err := read_entire_file(empty)
	defer delete(empty_data)
	if edata_err != .None || len(empty_data) != 0 {
		return fail("read empty file", edata_err)
	}
	return .None
}

@(test)
test_file_missing_reports_io :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(missing_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(private)
missing_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/absent.bin", dir)
	if _, oerr := open_file(path); oerr != .IO {
		return fail("open missing file", oerr)
	}
	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .IO || data != nil {
		return fail("read_entire_file missing file", derr)
	}
	return .None
}

@(test)
test_file_stream_adapter :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(stream_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(private)
stream_body :: proc(dir: string) -> Error {
	if file_stream(nil).procedure != nil {
		return fail("nil file gives a non-nil stream")
	}

	path := fmt.tprintf("%s/stream.bin", dir)
	f, err := open_file(path, {.Read, .Write, .Create, .Trunc})
	if err != .None {
		return fail("open stream file", err)
	}

	s := file_stream(&f)
	if _, werr := io.write_string(s, "stream "); werr != .None {
		return fail("stream write 1")
	}
	if _, werr := io.write_string(s, "data"); werr != .None {
		return fail("stream write 2")
	}
	if pos, serr := io.seek(s, 0, .Start); serr != .None || pos != 0 {
		return fail("stream seek to start")
	}

	buf: [16]byte
	n, rerr := io.read(s, buf[:])
	if rerr != .None || n != 11 || string(buf[:n]) != "stream data" {
		return fail("stream read")
	}
	if size, serr := io.size(s); serr != .None || size != 11 {
		return fail("stream size")
	}
	if n2, rerr2 := io.read(s, buf[:]); n2 != 0 || rerr2 != .EOF {
		return fail("stream read at end")
	}

	if cerr := io.close(s); cerr != .None {
		return fail("stream close")
	}
	if e := close_file(&f); e != .Closed {
		return fail("file already closed by stream close", e)
	}
	if _, werr := io.write_string(s, "x"); werr != .Closed {
		return fail("write after stream close")
	}
	return .None
}

// count_fds_under is per platform: files_linux_test.odin counts this process's descriptors that name a
// file in dir, files_darwin_test.odin does the same through F_GETPATH, and files_windows_test.odin reports
// ok=false because it cannot count them by path.
// fd_count_changed reports a descriptor leak under dir. It is false wherever counting is unsupported.
@(private)
fd_count_changed :: proc(dir: string, before: int) -> bool {
	n, ok := count_fds_under(dir)
	return ok && n != before
}

// file_test_close releases f in a test body, ignoring the result.
@(private)
file_test_close :: proc(f: ^File) { _ = close_file(f) }

@(test)
test_file_cancelled_caller_takes_no_descriptor :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(cancelled_caller_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(private)
cancelled_caller_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/cancelled.bin", dir)
	seed, serr := open_file(path, {.Read, .Write, .Create, .Trunc})
	if serr != .None {
		return fail("seed open", serr)
	}
	if e := close_file(&seed); e != .None {
		return fail("seed close", e)
	}

	before, _ := count_fds_under(dir)
	f, oerr := open_file(path, {.Read, .Write})
	if oerr != .None {
		return fail("open before cancel", oerr)
	}
	if err := task_cancel(current_task()); err != .None {
		return fail("cancel self", err)
	}

	// A gated close is refused while cancelled, and the file stays open.
	if e := close_file(&f); e != .Cancelled || f.handle == nil {
		return fail("cancelled close_file", e)
	}
	// The cleanup release still closes it, even though the caller is cancelled. It reports the
	// cancellation because the close ran while the caller was cancelled.
	if e := close_file_cleanup(&f); e != .Cancelled || f.handle != nil {
		return fail("cleanup release after cancel", e)
	}
	if fd_count_changed(dir, before) {
		return fail("descriptor leaked after cancelled close")
	}

	// A cancelled caller cannot open or read, and it takes no descriptor.
	if _, e := open_file(path); e != .Cancelled {
		return fail("cancelled open_file", e)
	}
	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .Cancelled || data != nil {
		return fail("cancelled read_entire_file", derr)
	}
	if fd_count_changed(dir, before) {
		return fail("descriptor leaked after cancelled read")
	}
	return .None
}

// The cancel-during-open test uses a FIFO, which Windows has no equivalent for here. It lives in
// files_posix_test.odin and runs on Linux and Darwin.

// ---- Deadlines ----------------------------------------------------------------------------------

@(test)
test_file_deadlines :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(deadline_body)
	})
	testing.expect_value(t, err, Error.None)
}

// An expired deadline refuses each operation before any I/O, so no descriptor, byte or size changes.
// A generous deadline behaves as the plain call does.
@(private)
deadline_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/deadline.bin", dir)
	before, _ := count_fds_under(dir)
	expired := deadline_now_ns() - 1

	if _, e := open_file_until(path, expired, {.Read, .Write, .Create, .Trunc}); e != .Deadline {
		return fail("expired open_file_until", e)
	}
	if fd_count_changed(dir, before) {
		return fail("descriptor taken by an expired open")
	}

	f, err := open_file_until(path, deadline_after(10 * time.Second), {.Read, .Write, .Create, .Trunc})
	if err != .None { return fail("open with deadline", err) }
	defer file_test_close(&f)

	data := transmute([]byte)string("deadline data")
	if t := write_at_until(&f, data, 0, expired); t.n != 0 || t.err != .Deadline {
		return fail("expired write_at_until", t.err)
	}
	if info, e := file_stat_until(&f, expired); e != .Deadline || info.size != 0 {
		return fail("expired file_stat_until", e)
	}
	if e := file_sync_until(&f, expired); e != .Deadline {
		return fail("expired file_sync_until", e)
	}
	if w := write_at_until(&f, data, 0, deadline_after(10 * time.Second)); w.err != .None || w.n != len(data) {
		return fail("write_at_until with deadline", w.err)
	}

	buf := make([]byte, len(data), context.temp_allocator)
	for i in 0..<len(buf) { buf[i] = 0xEE }
	if r := read_at_until(&f, buf, 0, expired); r.n != 0 || r.err != .Deadline {
		return fail("expired read_at_until", r.err)
	}
	for b in buf { if b != 0xEE { return fail("expired read touched the buffer") } }
	if r := read_full_at_until(&f, buf, 0, expired); r.n != 0 || r.err != .Deadline {
		return fail("expired read_full_at_until", r.err)
	}

	whole, rerr := read_entire_file_until(path, deadline_after(10 * time.Second))
	defer delete(whole)
	if rerr != .None || string(whole) != string(data) { return fail("read_entire_file_until", rerr) }

	expired_data, eerr := read_entire_file_until(path, expired)
	defer delete(expired_data)
	if eerr != .Deadline || expired_data != nil { return fail("expired read_entire_file_until", eerr) }

	if e := close_file(&f); e != .None { return fail("close after deadlines", e) }
	if fd_count_changed(dir, before) {
		return fail("descriptor leaked after deadlines")
	}
	return .None
}

// Cleanup runs under a task whose deadline has already passed. The descriptor is released. The deadline
// still applies to the calls that carry it: an open under the inherited expired deadline is refused.
@(private)
cleanup_past_deadline_child :: proc(path: string) -> (int, Error) {
	f, err := open_file(path)
	if err != .None { return 0, err }
	if serr := set_deadline_ns(deadline_now_ns() - 1); serr != .None { _ = close_file_cleanup(&f); return 0, serr }
	if _, oerr := open_file_until(path, 0); oerr != .Deadline { _ = close_file_cleanup(&f); return 0, .Invalid }
	_ = close_file_cleanup(&f)
	if f.handle != nil { return 0, .Invalid }
	return 1, .None
}

@(test)
test_file_cleanup_runs_past_deadline :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(cleanup_past_deadline_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(private)
cleanup_past_deadline_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/cleanup.bin", dir)
	seed, serr := open_file(path, {.Read, .Write, .Create, .Trunc})
	if serr != .None { return fail("seed open", serr) }
	if e := close_file(&seed); e != .None { return fail("seed close", e) }

	before, _ := count_fds_under(dir)
	fut := async(cleanup_past_deadline_child, path)
	ok, err := await(fut)
	if err != .None || ok != 1 { return fail("cleanup under a past deadline", err) }
	if fd_count_changed(dir, before) { return fail("descriptor leaked under a past deadline") }
	return .None
}

// ---- Positional and stream semantics ------------------------------------------------------------

// Positional calls never move the stream cursor. A read past the end reports EOF and returns at once,
// and a partial read keeps the bytes it found.
@(test)
test_file_positional_leaves_cursor :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(positional_cursor_body)
	})
	testing.expect_value(t, err, Error.None)
}

@(private)
positional_cursor_body :: proc(dir: string) -> Error {
	f, err := open_file(fmt.tprintf("%s/cursor.bin", dir), {.Read, .Write, .Create, .Trunc})
	if err != .None { return fail("open cursor file", err) }
	defer file_test_close(&f)

	s := file_stream(&f)
	if _, werr := io.write_string(s, "abcdef"); werr != .None { return fail("stream seed write") }

	// The stream cursor is now at 6. Positional calls must leave it there.
	if w := write_at(&f, transmute([]byte)string("XY"), 0); w.err != .None || w.n != 2 {
		return fail("write_at head", w.err)
	}
	mid: [4]byte
	if r := read_at(&f, mid[:], 1); r.err != .None || r.n != 4 || string(mid[:]) != "Ycde" {
		return fail("read_at middle", r.err)
	}
	if pos, serr := io.seek(s, 0, .Current); serr != .None || pos != 6 {
		return fail("positional calls moved the stream cursor")
	}

	tail: [8]byte
	if r := read_at(&f, tail[:], 100); r.n != 0 || r.err != .EOF {
		return fail("read_at far past end", r.err)
	}
	if r := read_full_at(&f, tail[:], 4); r.n != 2 || r.err != .EOF || string(tail[:r.n]) != "ef" {
		return fail("read_full_at across end", r.err)
	}

	// The stream cursor is still at the end, so a stream read there reports EOF.
	if n, rerr := io.read(s, tail[:]); n != 0 || rerr != .EOF {
		return fail("stream read at cursor end")
	}

	if pos, serr := io.seek(s, 0, .Start); serr != .None || pos != 0 {
		return fail("stream seek to start")
	}
	whole: [6]byte
	if n, rerr := io.read(s, whole[:]); rerr != .None || n != 6 || string(whole[:]) != "XYcdef" {
		return fail("stream read after positional writes")
	}
	return .None
}

// The portable part of the error mapping. Platform codes are mapped in the per-platform test files.
@(test)
test_map_os_error_categories :: proc(t: ^testing.T) {
	testing.expect_value(t, map_os_error(nil), Error.None)
	testing.expect_value(t, map_os_error(io.Error.EOF), Error.EOF)
	testing.expect_value(t, map_os_error(io.Error.Unexpected_EOF), Error.EOF)
	testing.expect_value(t, map_os_error(io.Error.Closed), Error.Closed)
	testing.expect_value(t, map_os_error(io.Error.Unsupported), Error.Unsupported)
	testing.expect_value(t, map_os_error(io.Error.Invalid_Offset), Error.Invalid)
	testing.expect_value(t, map_os_error(io.Error.Unknown), Error.IO)
	testing.expect_value(t, map_os_error(os.General_Error.Timeout), Error.Deadline)
	testing.expect_value(t, map_os_error(os.General_Error.Invalid_File), Error.Invalid)
	testing.expect_value(t, map_os_error(os.General_Error.Invalid_Path), Error.Invalid)
	testing.expect_value(t, map_os_error(os.General_Error.Not_Exist), Error.IO)
	testing.expect_value(t, map_os_error(runtime.Allocator_Error.Out_Of_Memory), Error.Out_Of_Memory)
	testing.expect_value(t, map_os_error(runtime.Allocator_Error.Mode_Not_Implemented), Error.Unsupported)
}
