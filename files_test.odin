package weave

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:testing"
import "core:time"

// Shared with platform files_*_test.odin and uring_test.odin.
@(private)
fd_count_changed :: proc(dir: string, before: int) -> bool {
	n, ok := count_fds_under(dir)
	return ok && n != before
}

@(private)
file_test_close :: proc(f: ^File) { _ = close_file(f) }

@(private = "file")
roundtrip_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/roundtrip.bin", dir)
	f := open_file(path, {.Read, .Write, .Create, .Trunc}) or_return
	w1 := write_at(&f, transmute([]byte)string("hello "), 0)
	w2 := write_at(&f, transmute([]byte)string("weave"), 6)
	check(w1.err == .None && w1.n == 6 && w2.err == .None && w2.n == 5) or_return
	info := file_stat(&f) or_return
	check(info.size == 11) or_return
	file_sync(&f) or_return

	buf: [11]byte
	r1 := read_at(&f, buf[:], 0)
	check(r1.err == .None && r1.n == 11 && string(buf[:]) == "hello weave") or_return
	tail: [20]byte
	r2 := read_at(&f, tail[:], 6)
	r3 := read_at(&f, tail[:], 11)
	r4 := read_full_at(&f, tail[:], 6)
	check(r2.err == .EOF && r2.n == 5 && string(tail[:5]) == "weave") or_return
	check(r3.n == 0 && r3.err == .EOF && r4.n == 5 && r4.err == .EOF) or_return
	check(read_at(&f, tail[:], -1).err == .Invalid) or_return

	f.busy = 1
	rb := read_at(&f, tail[:], 0)
	f.busy = 0
	check(rb.err == .Busy) or_return
	close_file(&f) or_return
	check(close_file(&f) == .Closed && read_at(&f, buf[:], 0).err == .Closed) or_return
	data, derr := read_entire_file(path)
	defer delete(data)
	return check(derr == .None && string(data) == "hello weave")
}

@(test)
test_file_roundtrip :: proc(t: ^testing.T) {
	test_in_dir(t, roundtrip_body)
	test_in_dir(t, roundtrip_body, {enable_uring = true})
}

@(test)
test_file_large_empty_missing_and_stream :: proc(t: ^testing.T) {
	test_in_dir(t, proc(dir: string) -> Error {
		content := make([]byte, 100_000)
		defer delete(content)
		for i in 0..<len(content) { content[i] = byte(i % 251) }
		path := fmt.tprintf("%s/large.bin", dir)
		f := open_file(path, {.Read, .Write, .Create, .Trunc}) or_return
		w := write_at(&f, content, 0)
		if w.err != .None || w.n != len(content) { _ = close_file(&f); return fail("write large", w.err) }
		close_file(&f) or_return
		data, derr := read_entire_file(path)
		defer delete(data)
		check(derr == .None && string(data) == string(content)) or_return

		empty := fmt.tprintf("%s/empty.bin", dir)
		ef := open_file(empty, {.Read, .Write, .Create, .Trunc}) or_return
		close_file(&ef) or_return
		ed, eerr := read_entire_file(empty)
		defer delete(ed)
		check(eerr == .None && len(ed) == 0) or_return

		absent := fmt.tprintf("%s/absent.bin", dir)
		_, oerr := open_file(absent)
		md, mderr := read_entire_file(absent)
		defer delete(md)
		check(oerr == .IO && mderr == .IO && md == nil) or_return

		check(file_stream(nil).procedure == nil) or_return
		sf := open_file(fmt.tprintf("%s/stream.bin", dir), {.Read, .Write, .Create, .Trunc}) or_return
		s := file_stream(&sf)
		_, we1 := io.write_string(s, "stream ")
		_, we2 := io.write_string(s, "data")
		pos, se := io.seek(s, 0, .Start)
		buf: [16]byte
		n, re := io.read(s, buf[:])
		sz, sze := io.size(s)
		n2, re2 := io.read(s, buf[:])
		ce := io.close(s)
		_, we3 := io.write_string(s, "x")
		check(we1 == .None && we2 == .None && se == .None && pos == 0) or_return
		check(re == .None && n == 11 && string(buf[:n]) == "stream data") or_return
		return check(sze == .None && sz == 11 && n2 == 0 && re2 == .EOF &&
			ce == .None && close_file(&sf) == .Closed && we3 == .Closed)
	})
}

@(test)
test_file_cancel_deadlines_cleanup_and_cursor :: proc(t: ^testing.T) {
	test_in_dir(t, proc(dir: string) -> Error {
		// Cancelled caller takes no descriptor; cleanup release still closes.
		path := fmt.tprintf("%s/cancelled.bin", dir)
		seed := open_file(path, {.Read, .Write, .Create, .Trunc}) or_return
		close_file(&seed) or_return
		before, _ := count_fds_under(dir)
		f := open_file(path, {.Read, .Write}) or_return
		task_cancel(current_task()) or_return
		check(close_file(&f) == .Cancelled && f.handle != nil) or_return
		check(close_file_cleanup(&f) == .Cancelled && f.handle == nil && !fd_count_changed(dir, before)) or_return
		_, oe := open_file(path)
		cd, cde := read_entire_file(path)
		defer delete(cd)
		return check(oe == .Cancelled && cde == .Cancelled && cd == nil && !fd_count_changed(dir, before))
	})
	test_in_dir(t, proc(dir: string) -> Error {
		// Deadlines refuse expired operations without touching descriptors or buffers.
		path := fmt.tprintf("%s/deadline.bin", dir)
		before, _ := count_fds_under(dir)
		expired := deadline_now_ns() - 1
		_, eoe := open_file_until(path, expired, {.Read, .Write, .Create, .Trunc})
		check(eoe == .Deadline && !fd_count_changed(dir, before)) or_return
		f := open_file_until(path, deadline_after(10 * time.Second), {.Read, .Write, .Create, .Trunc}) or_return
		defer file_test_close(&f)
		data := transmute([]byte)string("deadline data")
		_, est := file_stat_until(&f, expired)
		check(write_at_until(&f, data, 0, expired).err == .Deadline && est == .Deadline &&
			file_sync_until(&f, expired) == .Deadline) or_return
		w := write_at_until(&f, data, 0, deadline_after(10 * time.Second))
		check(w.err == .None && w.n == len(data)) or_return
		buf := make([]byte, len(data), context.temp_allocator)
		for &b in buf { b = 0xEE }
		er := read_at_until(&f, buf, 0, expired)
		check(er.n == 0 && er.err == .Deadline) or_return
		for b in buf { check(b == 0xEE) or_return }
		check(read_full_at_until(&f, buf, 0, expired).err == .Deadline) or_return
		whole, rerr := read_entire_file_until(path, deadline_after(10 * time.Second))
		defer delete(whole)
		exp_d, eerr := read_entire_file_until(path, expired)
		defer delete(exp_d)
		close_file(&f) or_return
		return check(rerr == .None && string(whole) == string(data) &&
			eerr == .Deadline && exp_d == nil && !fd_count_changed(dir, before))
	})
	test_in_dir(t, proc(dir: string) -> Error {
		// Cleanup runs past an expired task deadline without leaking descriptors.
		path := fmt.tprintf("%s/cleanup.bin", dir)
		seed := open_file(path, {.Read, .Write, .Create, .Trunc}) or_return
		close_file(&seed) or_return
		before, _ := count_fds_under(dir)
		ok, err := await(async(proc(p: string) -> (res: int, err: Error) {
			f := open_file(p) or_return
			if serr := set_deadline_ns(deadline_now_ns() - 1); serr != .None { _ = close_file_cleanup(&f); return 0, serr }
			if _, oerr := open_file_until(p, 0); oerr != .Deadline { _ = close_file_cleanup(&f); return 0, .Invalid }
			_ = close_file_cleanup(&f)
			return 1 if f.handle == nil else 0, .None if f.handle == nil else .Invalid
		}, path))
		return check(err == .None && ok == 1 && !fd_count_changed(dir, before))
	})
	test_in_dir(t, proc(dir: string) -> Error {
		// Positional calls leave the stream cursor unchanged.
		f := open_file(fmt.tprintf("%s/cursor.bin", dir), {.Read, .Write, .Create, .Trunc}) or_return
		defer file_test_close(&f)
		s := file_stream(&f)
		_, we := io.write_string(s, "abcdef")
		check(we == .None && write_at(&f, transmute([]byte)string("XY"), 0).n == 2) or_return
		mid: [4]byte
		rm := read_at(&f, mid[:], 1)
		pos, se := io.seek(s, 0, .Current)
		tail: [8]byte
		far := read_at(&f, tail[:], 100)
		full := read_full_at(&f, tail[:], 4)
		ne, ree := io.read(s, tail[:])
		pos0, se0 := io.seek(s, 0, .Start)
		whole: [6]byte
		nw, rwe := io.read(s, whole[:])
		return check(rm.err == .None && rm.n == 4 && string(mid[:]) == "Ycde" && se == .None && pos == 6 &&
			far.n == 0 && far.err == .EOF && full.n == 2 && full.err == .EOF && string(tail[:2]) == "ef" &&
			ne == 0 && ree == .EOF && se0 == .None && pos0 == 0 && rwe == .None && nw == 6 && string(whole[:]) == "XYcdef")
	})
}

@(test)
test_map_os_error_categories :: proc(t: ^testing.T) {
	Case :: struct { src: os.Error, want: Error }
	cases := []Case{
		{nil, .None},
		{io.Error.EOF, .EOF}, {io.Error.Unexpected_EOF, .EOF}, {io.Error.Closed, .Closed},
		{io.Error.Unsupported, .Unsupported}, {io.Error.Invalid_Offset, .Invalid}, {io.Error.Unknown, .IO},
		{os.General_Error.Timeout, .Deadline}, {os.General_Error.Invalid_File, .Invalid},
		{os.General_Error.Invalid_Path, .Invalid}, {os.General_Error.Not_Exist, .IO},
		{runtime.Allocator_Error.Out_Of_Memory, .Out_Of_Memory},
		{runtime.Allocator_Error.Mode_Not_Implemented, .Unsupported},
	}
	for c in cases { testing.expect_value(t, map_os_error(c.src), c.want) }
}

@(test)
test_whole_file_matches_staged_and_ownership :: proc(t: ^testing.T) {
	test_in_dir(t, proc(dir: string) -> Error {
		sizes := [?]int{0, 1, 511, 512, 4095, 4096, 4097, 64 * 1024, 1024 * 1024 + 3}
		for size, i in sizes {
			path := fmt.tprintf("%s/whole_%d.bin", dir, i)
			body := make([]byte, size)
			defer delete(body)
			for j in 0..<len(body) { body[j] = u8((j * 31 + i * 7) & 255) }
			if os.write_entire_file(path, body) != nil { return fail("write fixture", .IO) }
			before, _ := count_fds_under(dir)
			got, gerr := read_entire_file_until(path, 0)
			want, serr := read_entire_file_staged(path, 0)
			ok := gerr == .None && serr == .None && len(got) == size &&
				string(got) == string(body) && string(got) == string(want)
			delete(got)
			delete(want)
			check(ok && !fd_count_changed(dir, before)) or_return
		}
		absent := fmt.tprintf("%s/absent.bin", dir)
		got, gerr := read_entire_file_until(absent, 0)
		defer delete(got)
		want, serr := read_entire_file_staged(absent, 0)
		defer delete(want)
		check(gerr != .None && got == nil && gerr == serr && want == nil) or_return

		exp_path := fmt.tprintf("%s/expired.bin", dir)
		if os.write_entire_file(exp_path, transmute([]byte)string("deadline payload")) != nil { return .IO }
		before, _ := count_fds_under(dir)
		ed, ede := read_entire_file_until(exp_path, deadline_now_ns() - 1)
		defer delete(ed)
		check(ede == .Deadline && ed == nil && !fd_count_changed(dir, before)) or_return

		// Result is owned by caller's context.allocator.
		own_path := fmt.tprintf("%s/owned.bin", dir)
		payload := make([]byte, 9000)
		defer delete(payload)
		for j in 0..<len(payload) { payload[j] = u8(j & 255) }
		if os.write_entire_file(own_path, payload) != nil { return .IO }
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		old := context.allocator
		context.allocator = mem.tracking_allocator(&track)
		od, oerr := read_entire_file_until(own_path, 0)
		context.allocator = old
		owned_ok := oerr == .None && string(od) == string(payload) && len(track.allocation_map) > 0
		delete(od, mem.tracking_allocator(&track))
		check(owned_ok && len(track.allocation_map) == 0 && len(track.bad_free_array) == 0) or_return

		// Cancelled caller takes no descriptor.
		can_path := fmt.tprintf("%s/cancelled.bin", dir)
		if os.write_entire_file(can_path, transmute([]byte)string("cancel payload")) != nil { return .IO }
		before, _ = count_fds_under(dir)
		task_cancel(current_task()) or_return
		cd, cde := read_entire_file_until(can_path, 0)
		defer delete(cd)
		return check(cde == .Cancelled && cd == nil && !fd_count_changed(dir, before))
	})
}
