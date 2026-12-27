package weave

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// Tests for fs.odin: the native fallback, custom FS callbacks, partial progress, deadlines and cancellation,
// allocator transfer, and the release of async results. The runner is serialised, because the
// unclaimed-release counter is process-wide.

@(private)
fs_test_lock: sync.Mutex

@(private)
fs_run :: proc(app: proc() -> Error) -> Error {
	sync.mutex_lock(&fs_test_lock)
	defer sync.mutex_unlock(&fs_test_lock)
	return run(app, Options{workers = 2, blocking_workers = 1, cpu_workers = 1, pool_capacity = 16})
}

@(private)
fs_fail :: proc(what: string, err: Error = .None, loc := #caller_location) -> Error {
	fmt.eprintfln("weave fs test: %s (%v) at %s:%d", what, err, loc.file_path, loc.line)
	if err != .None {
		return err
	}
	return .Invalid
}

@(private)
fs_in_temp_dir :: proc(body: proc(dir: string) -> Error) -> Error {
	dir, merr := os.make_directory_temp("", "weave-fs-*", context.allocator)
	if merr != nil {
		return fs_fail("make temp directory", .IO)
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	return body(dir)
}

// Fs_Probe is shared between a test and its callbacks. The atomic fields are written from workers.
@(private)
Fs_Probe :: struct {
	loads:    int,     // atomic: load calls
	reads:    int,     // atomic: read_at calls
	started:  int,     // atomic: a slow load has begun
	release:  int,     // atomic: a slow load may return
	heap_ok:  int,     // atomic: calls that received the heap allocator
	returned: rawptr,  // the pointer a load returned
}

@(private)
fs_ok_text :: "custom payload"

@(private)
fs_make_text :: proc(text: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	out, merr := make([]byte, len(text), allocator)
	if merr != nil {
		return nil, .Out_Of_Memory
	}
	copy(out, text)
	return out, .None
}

@(private)
fs_ok_load :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	p := (^Fs_Probe)(data)
	_ = sync.atomic_add(&p.loads, 1)
	if allocator == runtime.heap_allocator() {
		_ = sync.atomic_add(&p.heap_ok, 1)
	}
	out, err := fs_make_text(fs_ok_text, allocator)
	p.returned = rawptr(raw_data(out))
	return out, err
}

// fs_slow_load holds its worker until the test releases it, or until a bound, then returns "partial".
@(private)
fs_slow_load :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	p := (^Fs_Probe)(data)
	_ = sync.atomic_add(&p.loads, 1)
	sync.atomic_store(&p.started, 1)
	for i := 0; i < 5000 && sync.atomic_load(&p.release) == 0; i += 1 {
		time.sleep(time.Millisecond)
	}
	return fs_make_text("partial", allocator)
}

// fs_partial_load allocates bytes and then reports an error, so the caller sees progress with the failure.
@(private)
fs_partial_load :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	out, _ := fs_make_text("abcd", allocator)
	return out, .IO
}

@(private)
fs_read_at_custom :: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer {
	p := (^Fs_Probe)(data)
	_ = sync.atomic_add(&p.reads, 1)
	return {n = copy(dst, fs_ok_text)}
}

@(private)
fs_read_at_partial :: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer {
	return {n = copy(dst, "xyz"), err = .EOF}
}

// fs_wait_flag polls an atomic flag through weave's sleep, for a bounded time.
@(private)
fs_wait_flag :: proc(flag: ^int) -> bool {
	for _ in 0..<5000 {
		if sync.atomic_load(flag) != 0 {
			return true
		}
		if err := sleep(time.Millisecond); err != .None {
			return false
		}
	}
	return false
}

@(private)
fs_wait_ready :: proc(f: Future([]byte)) -> bool {
	for _ in 0..<5000 {
		if is_ready(f) {
			return true
		}
		if err := sleep(time.Millisecond); err != .None {
			return false
		}
	}
	return false
}

@(private)
fs_owned_by :: proc(track: ^mem.Tracking_Allocator, data: []byte) -> bool {
	_, ok := track.allocation_map[rawptr(raw_data(data))]
	return ok
}

// ---- Native fallback --------------------------------------------------------

@(test)
test_fs_native_fallback :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(proc() -> Error { return fs_in_temp_dir(fs_native_body) }), Error.None)
}

@(private)
fs_native_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/native.bin", dir)
	payload := make([]byte, 100 * 1024 + 3)
	defer delete(payload)
	for i in 0..<len(payload) {
		payload[i] = u8((i * 13) & 255)
	}
	if werr := os.write_entire_file(path, payload); werr != nil {
		return fs_fail("write fixture", .IO)
	}

	got, gerr := read_file(path)
	defer delete(got)
	want, serr := read_entire_file(path)
	defer delete(want)
	if gerr != .None || serr != .None {
		return fs_fail("native read_file", gerr if gerr != .None else serr)
	}
	if string(got) != string(payload) || string(want) != string(payload) {
		return fs_fail("native read_file contents")
	}

	buf := make([]byte, 16)
	defer delete(buf)
	t := read_file_at(path, buf, 5)
	if t.err != .None || t.n != len(buf) || string(buf) != string(payload[5:21]) {
		return fs_fail("native read_file_at", t.err)
	}
	end := read_file_at(path, buf, i64(len(payload)))
	if end.n != 0 || end.err != .EOF {
		return fs_fail("native read_file_at at end of file", end.err)
	}
	return .None
}

@(test)
test_fs_native_missing_and_invalid :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(proc() -> Error { return fs_in_temp_dir(fs_missing_body) }), Error.None)
}

@(private)
fs_missing_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/absent.bin", dir)
	data, err := read_file(path)
	defer delete(data)
	if err == .None || data != nil {
		return fs_fail("missing native read must fail", err)
	}
	buf := make([]byte, 4)
	defer delete(buf)
	if t := read_file_at(path, buf, 0); t.err == .None || t.n != 0 {
		return fs_fail("missing native read_file_at must fail", t.err)
	}
	if t := read_file_at(path, buf, -1); t.err != .Invalid {
		return fs_fail("negative offset must be Invalid", t.err)
	}
	return .None
}

// ---- Custom callbacks -------------------------------------------------------

@(test)
test_fs_custom_load_never_touches_host :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_custom_load_app), Error.None)
}

@(private)
fs_custom_load_app :: proc() -> Error {
	p: Fs_Probe
	data, err := read_file("virtual/never-on-disk.txt", FS{data = &p, load = fs_ok_load})
	defer delete(data)
	if err != .None || string(data) != fs_ok_text {
		return fs_fail("custom load result", err)
	}
	if sync.atomic_load(&p.loads) != 1 || sync.atomic_load(&p.heap_ok) != 1 {
		return fs_fail("custom load must run once and receive the heap allocator")
	}
	return .None
}

// Custom FS with no load or read_at is Unsupported, even when the host file exists.
@(test)
test_fs_invalid_and_missing_procs :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(proc() -> Error { return fs_in_temp_dir(fs_invalid_body) }), Error.None)
}

@(private)
fs_invalid_body :: proc(dir: string) -> Error {
	host := fmt.tprintf("%s/host.txt", dir)
	if werr := os.write_entire_file(host, transmute([]byte)string("host bytes")); werr != nil {
		return fs_fail("write fixture", .IO)
	}
	p: Fs_Probe
	buf := make([]byte, 4)
	defer delete(buf)

	empty := FS{data = &p}
	if data, err := read_file(host, empty); err != .Unsupported || data != nil {
		return fs_fail("empty custom FS read_file must be Unsupported", err)
	}
	if t := read_file_at(host, buf, 0, empty); t.err != .Unsupported || t.n != 0 {
		return fs_fail("empty custom FS read_file_at must be Unsupported", t.err)
	}
	read_only := FS{data = &p, read_at = fs_read_at_custom}
	if data, err := read_file(host, read_only); err != .Unsupported || data != nil {
		return fs_fail("read_at-only FS read_file must be Unsupported", err)
	}
	load_only := FS{data = &p, load = fs_ok_load}
	if t := read_file_at(host, buf, 0, load_only); t.err != .Unsupported || t.n != 0 {
		return fs_fail("load-only FS read_file_at must be Unsupported", t.err)
	}
	if t := read_file_at(host, buf, -1, read_only); t.err != .Invalid {
		return fs_fail("negative offset with custom FS must be Invalid", t.err)
	}
	if sync.atomic_load(&p.loads) != 0 || sync.atomic_load(&p.reads) != 0 {
		return fs_fail("refused custom calls must not reach a callback")
	}
	return .None
}

// Partial progress from a load and from read_at is kept with the error.
@(test)
test_fs_partial_progress :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_partial_app), Error.None)
}

@(private)
fs_partial_app :: proc() -> Error {
	p: Fs_Probe
	data, err := read_file("virtual.txt", FS{data = &p, load = fs_partial_load})
	defer delete(data)
	if err != .IO || string(data) != "abcd" {
		return fs_fail("partial load must keep its bytes with the error", err)
	}

	buf := make([]byte, 8)
	defer delete(buf)
	t := read_file_at("virtual.txt", buf, 0, FS{read_at = fs_read_at_partial})
	if t.err != .EOF || t.n != 3 || string(buf[:3]) != "xyz" {
		return fs_fail("partial read_at must report n with EOF", t.err)
	}
	return .None
}

// ---- Deadlines and cancellation --------------------------------------------

@(test)
test_fs_expired_deadline_skips_callbacks :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_deadline_app), Error.None)
}

@(private)
fs_deadline_app :: proc() -> Error {
	p: Fs_Probe
	fs := FS{data = &p, load = fs_ok_load, read_at = fs_read_at_custom}
	expired := deadline_now_ns() - 1
	data, err := read_file("virtual.txt", fs, expired)
	defer delete(data)
	if err != .Deadline || data != nil {
		return fs_fail("expired custom read_file", err)
	}
	buf := make([]byte, 4)
	defer delete(buf)
	if t := read_file_at("virtual.txt", buf, 0, fs, expired); t.err != .Deadline || t.n != 0 {
		return fs_fail("expired custom read_file_at", t.err)
	}
	if sync.atomic_load(&p.loads) != 0 || sync.atomic_load(&p.reads) != 0 {
		return fs_fail("expired calls must not run a callback")
	}
	return .None
}

// One blocking worker: a slow callback holds it, and a queued read whose deadline passes is never invoked.
@(test)
test_fs_slow_callback_one_worker_queued_deadline :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_queued_deadline_app), Error.None)
}

@(private)
fs_queued_deadline_app :: proc() -> Error {
	p: Fs_Probe
	slow := async_read_file("virtual.txt", FS{data = &p, load = fs_slow_load})
	if !fs_wait_flag(&p.started) {
		_, _ = await(slow)
		return fs_fail("slow callback never started")
	}
	queued := async_read_file("virtual.txt", FS{data = &p, load = fs_ok_load}, deadline_after(10 * time.Millisecond))
	if err := sleep(50 * time.Millisecond); err != .None {
		_, _ = await(slow)
		return err
	}
	sync.atomic_store(&p.release, 1)

	slow_data, slow_err := await(slow)
	defer delete(slow_data, runtime.heap_allocator())
	_, queued_err := await(queued)
	if slow_err != .None || string(slow_data) != "partial" {
		return fs_fail("slow callback result", slow_err)
	}
	if queued_err != .Deadline {
		return fs_fail("queued read past its deadline must be Deadline", queued_err)
	}
	if sync.atomic_load(&p.loads) != 1 {
		return fs_fail("queued callback ran after its deadline")
	}
	return .None
}

// Cancellation while the callback runs keeps what the callback returned, reported with .Cancelled.
@(test)
test_fs_cancel_keeps_partial_progress :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_cancel_app), Error.None)
}

@(private)
fs_cancel_app :: proc() -> Error {
	p: Fs_Probe
	f := async_read_file("virtual.txt", FS{data = &p, load = fs_slow_load})
	if !fs_wait_flag(&p.started) {
		_, _ = await(f)
		return fs_fail("slow callback never started")
	}
	if cerr := cancel(f); cerr != .None {
		return fs_fail("cancel request", cerr)
	}
	sync.atomic_store(&p.release, 1)
	data, err := await(f)
	defer delete(data, runtime.heap_allocator())
	if err != .Cancelled || string(data) != "partial" {
		return fs_fail("cancelled read must keep partial bytes", err)
	}
	return .None
}

// ---- Allocators -------------------------------------------------------------

// read_file allocates the result from the caller's context.allocator, not the heap.
@(test)
test_fs_custom_allocator_from_context :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_context_allocator_app), Error.None)
}

@(private)
fs_context_allocator_app :: proc() -> Error {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	p: Fs_Probe
	data, err := read_file("virtual.txt", FS{data = &p, load = fs_ok_load})
	if err != .None || string(data) != fs_ok_text || !fs_owned_by(&track, data) {
		return fs_fail("result must come from the context allocator", err)
	}
	delete(data)
	if len(track.allocation_map) != 0 {
		return fs_fail("context allocator result leaked")
	}
	return .None
}

// The scratch buffer is freed even when the callback errs, and the partial result is copied out.
@(test)
test_fs_scratch_freed_on_error :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_scratch_app), Error.None)
}

@(private)
fs_scratch_app :: proc() -> Error {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	heap := runtime.heap_allocator()

	p: Fs_Probe
	data, err := fs_read_file_with("virtual.txt", FS{data = &p, load = fs_partial_load}, 0, heap, mem.tracking_allocator(&track))
	defer delete(data, heap)
	if err != .IO || string(data) != "abcd" {
		return fs_fail("partial scratch result", err)
	}
	if len(track.allocation_map) != 0 {
		return fs_fail("scratch buffer leaked after error")
	}
	return .None
}

// With the same destination and scratch allocator the callback's bytes are handed over without a copy.
@(test)
test_fs_no_copy_when_allocators_match :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_no_copy_app), Error.None)
}

@(private)
fs_no_copy_app :: proc() -> Error {
	heap := runtime.heap_allocator()
	p: Fs_Probe
	data, err := fs_read_file_with("virtual.txt", FS{data = &p, load = fs_ok_load}, 0, heap, heap)
	defer delete(data, heap)
	if err != .None || string(data) != fs_ok_text {
		return fs_fail("copy-free result", err)
	}
	if p.returned != rawptr(raw_data(data)) {
		return fs_fail("matching allocators must not copy the bytes")
	}
	if sync.atomic_load(&p.heap_ok) != 1 {
		return fs_fail("callback must receive the scratch (heap) allocator")
	}
	return .None
}

// ---- Future chaining and release of async results -------------------------------

@(test)
test_fs_async_chaining :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(proc() -> Error { return fs_in_temp_dir(fs_chain_body_dir) }), Error.None)
}

@(private)
fs_chain_body_dir :: proc(dir: string) -> Error {
	b_path := fmt.tprintf("%s/b.bin", dir)
	a_path := fmt.tprintf("%s/a.txt", dir)
	b := make([]byte, 3000)
	defer delete(b)
	for i in 0..<len(b) {
		b[i] = u8(i & 255)
	}
	if werr := os.write_entire_file(b_path, b); werr != nil {
		return fs_fail("write b", .IO)
	}
	if werr := os.write_entire_file(a_path, transmute([]byte)b_path); werr != nil {
		return fs_fail("write a", .IO)
	}
	f := async(fs_chain_app, a_path)
	n, err := await(f)
	if err != .None || n != len(b) {
		return fs_fail("chained async reads", err)
	}
	return .None
}

// fs_chain_app reads a file that names a second file, then reads that one: each step awaits the last.
@(private)
fs_chain_app :: proc(a_path: string) -> (int, Error) {
	heap := runtime.heap_allocator()
	name, nerr := await(async_read_file(a_path))
	defer delete(name, heap)
	if nerr != .None {
		return 0, nerr
	}
	body, berr := await(async_read_file(string(name)))
	defer delete(body, heap)
	return len(body), berr
}

// Awaited results are claimed: the cleanup must not free them again.
@(test)
test_fs_release_paths :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_release_app), Error.None)
}

@(private)
fs_release_app :: proc() -> Error {
	heap := runtime.heap_allocator()
	p: Fs_Probe
	fs := FS{data = &p, load = fs_ok_load}

	// cancel_and_join on an unawaited, finished result frees it exactly once.
	f := async_read_file("virtual.txt", fs)
	if !fs_wait_ready(f) {
		_ = cancel_and_join(f)
		return fs_fail("unawaited read never finished")
	}
	before := fs_unclaimed_count()
	if err := cancel_and_join(f); err != .None {
		return fs_fail("cancel_and_join", err)
	}
	if fs_unclaimed_count() != before + 1 {
		return fs_fail("cancel_and_join must free the unclaimed result once")
	}

	// An awaited result is claimed and must not be counted or freed by the cleanup.
	g := async_read_file("virtual.txt", fs)
	data, err := await(g)
	defer delete(data, heap)
	if err != .None || string(data) != fs_ok_text {
		return fs_fail("awaited read", err)
	}
	if fs_unclaimed_count() != before + 1 {
		return fs_fail("awaited result was treated as unclaimed")
	}
	return .None
}

@(test)
test_fs_unobserved_result_released_with_owner :: proc(t: ^testing.T) {
	testing.expect_value(t, fs_run(fs_unobserved_app), Error.None)
}

@(private)
fs_unobserved_app :: proc() -> Error {
	p: Fs_Probe
	before := fs_unclaimed_count()
	f := async(fs_dropping_parent, &p)
	if _, err := await(f); err != .None {
		return fs_fail("dropping parent", err)
	}
	if fs_unclaimed_count() != before + 1 {
		return fs_fail("unobserved result must be freed when its owner finishes")
	}
	return .None
}

// fs_dropping_parent launches a read and never awaits it. The scheduler releases the child when this task ends.
@(private)
fs_dropping_parent :: proc(p: ^Fs_Probe) -> (int, Error) {
	_ = async_read_file("virtual.txt", FS{data = p, load = fs_ok_load})
	return 0, .None
}
