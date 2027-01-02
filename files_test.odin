#+test
package weave

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
@(require)
import "core:sync"
import "core:testing"
import "core:time"

@(test)
test_file_roundtrip :: proc(t: ^testing.T) {
	test_in_dir(t, roundtrip_body)
}

@(test)
test_file_roundtrip_with_runtime_ring :: proc(t: ^testing.T) {
	test_in_dir(t, roundtrip_body, {enable_uring = true})
}

@(private)
roundtrip_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/roundtrip.bin", dir)
	f, err := open_file(path, {.Read, .Write, .Create, .Trunc})
	if err != .None do return fail("open for write", err)

	w1 := write_at(&f, transmute([]byte)string("hello "), 0)
	if w1.err != .None || w1.n != 6 do return fail("write_at head", w1.err)
	w2 := write_at(&f, transmute([]byte)string("weave"), 6)
	if w2.err != .None || w2.n != 5 do return fail("write_at tail", w2.err)

	info, serr := file_stat(&f)
	if serr != .None do return fail("file_stat", serr)
	if info.size != 11 do return fail("file_stat size")
	if e := file_sync(&f); e != .None do return fail("file_sync", e)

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
	if r3.n != 0 || r3.err != .EOF do return fail("read_at at end of file", r3.err)

	// Partial progress is kept when the file ends before the buffer is full.
	r4 := read_full_at(&f, tail[:], 6)
	if r4.n != 5 || r4.err != .EOF do return fail("read_full_at short", r4.err)

	if r5 := read_at(&f, tail[:], -1); r5.err != .Invalid do return fail("negative offset", r5.err)

	// An operation already in flight blocks a second one with .Busy.
	f.busy = 1
	rb := read_at(&f, tail[:], 0)
	f.busy = 0
	if rb.err != .Busy do return fail("busy gate", rb.err)

	if e := close_file(&f); e != .None do return fail("close_file", e)
	if e := close_file(&f); e != .Closed do return fail("second close_file", e)
	if r6 := read_at(&f, buf[:], 0); r6.err != .Closed do return fail("read_at after close", r6.err)

	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .None do return fail("read_entire_file", derr)
	if string(data) != "hello weave" do return fail("read_entire_file contents")
	return .None
}

@(test)
test_file_large_and_empty :: proc(t: ^testing.T) {
	test_in_dir(t, large_body)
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
	if err != .None do return fail("open large file", err)
	w := write_at(&f, content, 0)
	if w.err != .None || w.n != len(content) {
		_ = close_file(&f)
		return fail("write large file", w.err)
	}
	if e := close_file(&f); e != .None do return fail("close large file", e)

	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .None do return fail("read large file", derr)
	if string(data) != string(content) do return fail("large file contents differ")

	empty := fmt.tprintf("%s/empty.bin", dir)
	ef, eerr := open_file(empty, {.Read, .Write, .Create, .Trunc})
	if eerr != .None do return fail("open empty file", eerr)
	if e := close_file(&ef); e != .None do return fail("close empty file", e)
	empty_data, edata_err := read_entire_file(empty)
	defer delete(empty_data)
	if edata_err != .None || len(empty_data) != 0 do return fail("read empty file", edata_err)
	return .None
}

@(test)
test_file_missing_reports_io :: proc(t: ^testing.T) {
	test_in_dir(t, missing_body)
}

@(private)
missing_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/absent.bin", dir)
	if _, oerr := open_file(path); oerr != .IO do return fail("open missing file", oerr)
	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .IO || data != nil do return fail("read_entire_file missing file", derr)
	return .None
}

@(test)
test_file_stream_adapter :: proc(t: ^testing.T) {
	test_in_dir(t, stream_body)
}

@(private)
stream_body :: proc(dir: string) -> Error {
	if file_stream(nil).procedure != nil do return fail("nil file gives a non-nil stream")

	path := fmt.tprintf("%s/stream.bin", dir)
	f, err := open_file(path, {.Read, .Write, .Create, .Trunc})
	if err != .None do return fail("open stream file", err)

	s := file_stream(&f)
	if _, werr := io.write_string(s, "stream "); werr != .None do return fail("stream write 1")
	if _, werr := io.write_string(s, "data"); werr != .None do return fail("stream write 2")
	if pos, serr := io.seek(s, 0, .Start); serr != .None || pos != 0 do return fail("stream seek to start")

	buf: [16]byte
	n, rerr := io.read(s, buf[:])
	if rerr != .None || n != 11 || string(buf[:n]) != "stream data" do return fail("stream read")
	if size, serr := io.size(s); serr != .None || size != 11 do return fail("stream size")
	if n2, rerr2 := io.read(s, buf[:]); n2 != 0 || rerr2 != .EOF do return fail("stream read at end")

	if cerr := io.close(s); cerr != .None do return fail("stream close")
	if e := close_file(&f); e != .Closed do return fail("file already closed by stream close", e)
	if _, werr := io.write_string(s, "x"); werr != .Closed do return fail("write after stream close")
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
	test_in_dir(t, cancelled_caller_body)
}

@(private)
cancelled_caller_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/cancelled.bin", dir)
	seed, serr := open_file(path, {.Read, .Write, .Create, .Trunc})
	if serr != .None do return fail("seed open", serr)
	if e := close_file(&seed); e != .None do return fail("seed close", e)

	before, _ := count_fds_under(dir)
	f, oerr := open_file(path, {.Read, .Write})
	if oerr != .None do return fail("open before cancel", oerr)
	if err := task_cancel(current_task()); err != .None do return fail("cancel self", err)

	// A gated close is refused while cancelled, and the file stays open.
	if e := close_file(&f); e != .Cancelled || f.handle == nil do return fail("cancelled close_file", e)
	// The cleanup release still closes it, even though the caller is cancelled. It reports the
	// cancellation because the close ran while the caller was cancelled.
	if e := close_file_cleanup(&f); e != .Cancelled || f.handle != nil {
		return fail("cleanup release after cancel", e)
	}
	if fd_count_changed(dir, before) do return fail("descriptor leaked after cancelled close")

	// A cancelled caller cannot open or read, and it takes no descriptor.
	if _, e := open_file(path); e != .Cancelled do return fail("cancelled open_file", e)
	data, derr := read_entire_file(path)
	defer delete(data)
	if derr != .Cancelled || data != nil do return fail("cancelled read_entire_file", derr)
	if fd_count_changed(dir, before) do return fail("descriptor leaked after cancelled read")
	return .None
}

// The cancel-during-open test uses a FIFO, which Windows has no equivalent for here. It lives in
// files_posix_test.odin and runs on Linux and Darwin.

// ---- Deadlines ----------------------------------------------------------------------------------

@(test)
test_file_deadlines :: proc(t: ^testing.T) {
	test_in_dir(t, deadline_body)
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
	if fd_count_changed(dir, before) do return fail("descriptor taken by an expired open")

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
	if e := file_sync_until(&f, expired); e != .Deadline do return fail("expired file_sync_until", e)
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
	if fd_count_changed(dir, before) do return fail("descriptor leaked after deadlines")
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
	test_in_dir(t, cleanup_past_deadline_body)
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
	test_in_dir(t, positional_cursor_body)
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
	if n, rerr := io.read(s, tail[:]); n != 0 || rerr != .EOF do return fail("stream read at cursor end")

	if pos, serr := io.seek(s, 0, .Start); serr != .None || pos != 0 do return fail("stream seek to start")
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

// Compare heap and staged reads, including ownership, errors and descriptor cleanup.

@(test)
test_whole_file_matches_staged :: proc(t: ^testing.T) {
	test_in_dir(t, whole_matches_staged_body)
}

whole_matches_staged_body :: proc(dir: string) -> Error {
	// Sizes around the 512-byte floor, the 4 KiB page, and a file several times the initial capacity.
	sizes := [?]int{0, 1, 511, 512, 4095, 4096, 4097, 64 * 1024, 1024 * 1024 + 3}
	for size, i in sizes {
		path := fmt.tprintf("%s/whole_%d.bin", dir, i)
		body := make([]byte, size)
		defer delete(body)
		for j in 0..<len(body) { body[j] = u8((j * 31 + i * 7) & 255) }
		if werr := os.write_entire_file(path, body); werr != nil do return fail("write fixture", .IO)

		before, _ := count_fds_under(dir)
		got, gerr := read_entire_file_until(path, 0)
		want, serr := read_entire_file_staged(path, 0)
		if gerr != .None || serr != .None {
			delete(got)
			delete(want)
			return fail("read whole file", gerr if gerr != .None else serr)
		}
		if len(got) != size || string(got) != string(body) {
			delete(got)
			delete(want)
			return fail("whole file contents")
		}
		if string(got) != string(want) {
			delete(got)
			delete(want)
			return fail("heap result differs from staged")
		}
		delete(got)
		delete(want)
		if fd_count_changed(dir, before) do return fail("descriptor leaked after whole read")
	}
	return .None
}

@(test)
test_whole_file_missing_matches_staged :: proc(t: ^testing.T) {
	test_in_dir(t, whole_missing_body)
}

whole_missing_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/absent.bin", dir)
	got, gerr := read_entire_file_until(path, 0)
	defer delete(got)
	want, serr := read_entire_file_staged(path, 0)
	defer delete(want)
	if gerr == .None || got != nil do return fail("missing file must fail", gerr)
	if gerr != serr || want != nil do return fail("missing file error differs from staged", serr)
	return .None
}

@(test)
test_whole_file_expired_deadline_takes_no_descriptor :: proc(t: ^testing.T) {
	test_in_dir(t, whole_expired_body)
}

whole_expired_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/expired.bin", dir)
	if werr := os.write_entire_file(path, transmute([]byte)string("deadline payload")); werr != nil {
		return fail("write fixture", .IO)
	}
	before, _ := count_fds_under(dir)
	expired := deadline_now_ns() - 1
	data, derr := read_entire_file_until(path, expired)
	defer delete(data)
	if derr != .Deadline || data != nil do return fail("expired whole read", derr)
	if fd_count_changed(dir, before) do return fail("descriptor leaked after expired whole read")
	return .None
}

@(test)
test_whole_file_cancelled_caller_takes_no_descriptor :: proc(t: ^testing.T) {
	test_in_dir(t, whole_cancelled_body)
}

whole_cancelled_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/cancelled.bin", dir)
	if werr := os.write_entire_file(path, transmute([]byte)string("cancel payload")); werr != nil {
		return fail("write fixture", .IO)
	}
	before, _ := count_fds_under(dir)
	if e := task_cancel(current_task()); e != .None do return fail("cancel self", e)
	data, derr := read_entire_file_until(path, 0)
	defer delete(data)
	if derr != .Cancelled || data != nil do return fail("cancelled whole read", derr)
	if fd_count_changed(dir, before) do return fail("descriptor leaked after cancelled whole read")
	return .None
}

@(test)
test_whole_file_uses_callers_allocator :: proc(t: ^testing.T) {
	test_in_dir(t, whole_allocator_body)
}

// whole_allocator_body reads through a tracking allocator. The result must be owned by that allocator, so a
// delete through it frees the block and leaves nothing tracked. This shows the buffer is not allocated on a worker.
whole_allocator_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/owned.bin", dir)
	payload := make([]byte, 9000)
	defer delete(payload)
	for j in 0..<len(payload) { payload[j] = u8(j & 255) }
	if werr := os.write_entire_file(path, payload); werr != nil do return fail("write fixture", .IO)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	old := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	data, derr := read_entire_file_until(path, 0)
	context.allocator = old

	if derr != .None || string(data) != string(payload) {
		delete(data, mem.tracking_allocator(&track))
		return fail("tracked whole read", derr)
	}
	if len(track.allocation_map) == 0 {
		delete(data, mem.tracking_allocator(&track))
		return fail("result is not owned by the caller's allocator")
	}
	delete(data, mem.tracking_allocator(&track))
	if len(track.allocation_map) != 0 do return fail("delete(data) left a tracked allocation")
	if len(track.bad_free_array) != 0 do return fail("bad free through the caller's allocator")
	return .None
}
