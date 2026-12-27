package weave

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"

// Focused tests for the two-trip whole-file read in files_whole.odin. They compare it with the staged
// path, check ownership and error mapping, and check that no descriptor is left behind.

@(test)
test_whole_file_matches_staged :: proc(t: ^testing.T) {
	err := whole_file_run(proc() -> Error {
		return whole_file_in_temp_dir(whole_matches_staged_body)
	})
	testing.expect_value(t, err, Error.None)
}

whole_matches_staged_body :: proc(dir: string) -> Error {
	// Sizes around the 512-byte floor, the 4 KiB page, and a file several times the initial capacity.
	sizes := [?]int{0, 1, 511, 512, 4095, 4096, 4097, 64 * 1024, 1024 * 1024 + 3}
	for size, i in sizes {
		path := fmt.tprintf("%s/whole_%d.bin", dir, i)
		body := make([]byte, size)
		defer delete(body)
		for j in 0..<len(body) { body[j] = u8((j * 31 + i * 7) & 255) }
		if werr := os.write_entire_file(path, body); werr != nil {
			return whole_fail("write fixture", .IO)
		}

		before, _ := count_fds_under(dir)
		got, gerr := read_entire_file_until(path, 0)
		want, serr := read_entire_file_staged(path, 0)
		if gerr != .None || serr != .None {
			delete(got)
			delete(want)
			return whole_fail("read whole file", gerr if gerr != .None else serr)
		}
		if len(got) != size || string(got) != string(body) {
			delete(got)
			delete(want)
			return whole_fail("whole file contents")
		}
		if string(got) != string(want) {
			delete(got)
			delete(want)
			return whole_fail("two-trip result differs from staged")
		}
		delete(got)
		delete(want)
		if fd_count_changed(dir, before) {
			return whole_fail("descriptor leaked after whole read")
		}
	}
	return .None
}

@(test)
test_whole_file_missing_matches_staged :: proc(t: ^testing.T) {
	err := whole_file_run(proc() -> Error {
		return whole_file_in_temp_dir(whole_missing_body)
	})
	testing.expect_value(t, err, Error.None)
}

whole_missing_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/absent.bin", dir)
	got, gerr := read_entire_file_until(path, 0)
	defer delete(got)
	want, serr := read_entire_file_staged(path, 0)
	defer delete(want)
	if gerr == .None || got != nil {
		return whole_fail("missing file must fail", gerr)
	}
	if gerr != serr || want != nil {
		return whole_fail("missing file error differs from staged", serr)
	}
	return .None
}

@(test)
test_whole_file_expired_deadline_takes_no_descriptor :: proc(t: ^testing.T) {
	err := whole_file_run(proc() -> Error {
		return whole_file_in_temp_dir(whole_expired_body)
	})
	testing.expect_value(t, err, Error.None)
}

whole_expired_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/expired.bin", dir)
	if werr := os.write_entire_file(path, transmute([]byte)string("deadline payload")); werr != nil {
		return whole_fail("write fixture", .IO)
	}
	before, _ := count_fds_under(dir)
	expired := deadline_now_ns() - 1
	data, derr := read_entire_file_until(path, expired)
	defer delete(data)
	if derr != .Deadline || data != nil {
		return whole_fail("expired whole read", derr)
	}
	if fd_count_changed(dir, before) {
		return whole_fail("descriptor leaked after expired whole read")
	}
	return .None
}

@(test)
test_whole_file_cancelled_caller_takes_no_descriptor :: proc(t: ^testing.T) {
	err := whole_file_run(proc() -> Error {
		return whole_file_in_temp_dir(whole_cancelled_body)
	})
	testing.expect_value(t, err, Error.None)
}

whole_cancelled_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/cancelled.bin", dir)
	if werr := os.write_entire_file(path, transmute([]byte)string("cancel payload")); werr != nil {
		return whole_fail("write fixture", .IO)
	}
	before, _ := count_fds_under(dir)
	if e := task_cancel(current_task()); e != .None {
		return whole_fail("cancel self", e)
	}
	data, derr := read_entire_file_until(path, 0)
	defer delete(data)
	if derr != .Cancelled || data != nil {
		return whole_fail("cancelled whole read", derr)
	}
	if fd_count_changed(dir, before) {
		return whole_fail("descriptor leaked after cancelled whole read")
	}
	return .None
}

@(test)
test_whole_file_uses_callers_allocator :: proc(t: ^testing.T) {
	err := whole_file_run(proc() -> Error {
		return whole_file_in_temp_dir(whole_allocator_body)
	})
	testing.expect_value(t, err, Error.None)
}

// whole_allocator_body reads through a tracking allocator. The result must be owned by that allocator, so a
// delete through it frees the block and leaves nothing tracked. This shows the buffer is not allocated on a worker.
whole_allocator_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/owned.bin", dir)
	payload := make([]byte, 9000)
	defer delete(payload)
	for j in 0..<len(payload) { payload[j] = u8(j & 255) }
	if werr := os.write_entire_file(path, payload); werr != nil {
		return whole_fail("write fixture", .IO)
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	old := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	data, derr := read_entire_file_until(path, 0)
	context.allocator = old

	if derr != .None || string(data) != string(payload) {
		delete(data, mem.tracking_allocator(&track))
		return whole_fail("tracked whole read", derr)
	}
	if len(track.allocation_map) == 0 {
		delete(data, mem.tracking_allocator(&track))
		return whole_fail("result is not owned by the caller's allocator")
	}
	delete(data, mem.tracking_allocator(&track))
	if len(track.allocation_map) != 0 {
		return whole_fail("delete(data) left a tracked allocation")
	}
	if len(track.bad_free_array) != 0 {
		return whole_fail("bad free through the caller's allocator")
	}
	return .None
}

// ---- Helpers ---------------------------------------------------------------------------
// The shared run_lock serialises runtime start and stop across test files.

@(private = "file")
whole_file_run :: proc(app: proc() -> Error) -> Error {
	sync.mutex_lock(&run_lock)
	defer sync.mutex_unlock(&run_lock)
	return run(app)
}

@(private = "file")
whole_fail :: proc(what: string, err: Error = .None, loc := #caller_location) -> Error {
	fmt.eprintfln("weave whole-file test: %s (%v) at %s:%d", what, err, loc.file_path, loc.line)
	if err != .None {
		return err
	}
	return .Invalid
}

@(private)
whole_file_in_temp_dir :: proc(body: proc(dir: string) -> Error) -> Error {
	dir, merr := os.make_directory_temp("", "weave-whole-*", context.allocator)
	if merr != nil {
		return whole_fail("make temp directory", .IO)
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	return body(dir)
}
