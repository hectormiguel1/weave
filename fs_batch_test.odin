package weave

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// The test runner runs tests on several threads, and a runtime cannot overlap another start or stop.
// Every batch test runs its app under this lock. Each app owns its state, so no globals are shared.
@(private)
batch_test_lock: sync.Mutex

@(private)
batch_test_run :: proc(app: proc() -> Error, options: Options = {}) -> Error {
	sync.mutex_lock(&batch_test_lock)
	defer sync.mutex_unlock(&batch_test_lock)
	return run(app, options)
}

// batch_test_fail logs a failed check and returns .Invalid, so an app can return it directly.
@(private)
batch_test_fail :: proc(what: string, loc := #caller_location) -> Error {
	fmt.eprintfln("weave batch test: %s at %s:%d", what, loc.file_path, loc.line)
	return .Invalid
}

// Sentinel for a result slot that must stay untouched.
@(private)
batch_test_sentinel :: Transfer{n = -1, err = .Closed}

@(private)
batch_test_untouched :: proc(t: Transfer) -> bool {
	return t.n == batch_test_sentinel.n && t.err == batch_test_sentinel.err
}

// Batch_Test_Fake is a virtual FS. Every call records its path and offset, and the callbacks run on the
// pool worker, so the counters are read only after the batch returns.
@(private)
Batch_Test_Fake :: struct {
	calls:     int,
	paths:     [8]string,
	offsets:   [8]i64,
	cancel_at: int,           // cancel the caller task from inside this call number (1-based), 0 = never
	caller:    Task_Token,
	rt:        ^Runtime,      // the caller's runtime, to change the caller's live deadline from the callback
	expire_at: int,           // set the caller task's own deadline to the past inside this call number (1-based), 0 = never
}

// batch_test_expire_caller sets the caller task's own deadline to the past, under the runtime lock. The worker
// re-reads that live deadline before its next callback, so the batch can stop only because of a deadline that
// changed after the first call had started. Nothing depends on the clock.
@(private)
batch_test_expire_caller :: proc(f: ^Batch_Test_Fake) {
	sync.lock(&f.rt.mutex)
	f.rt.tasks[f.caller.slot].task_deadline_ns = 1 // 1 is nonzero and long past on the deadline_now_ns clock
	sync.unlock(&f.rt.mutex)
}

@(private)
batch_test_fake_read_at :: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer {
	f := (^Batch_Test_Fake)(data)
	f.calls += 1
	n := f.calls
	if n <= len(f.paths) {
		f.paths[n-1] = path
		f.offsets[n-1] = offset
	}
	if f.cancel_at == n { _ = task_cancel(f.caller) }
	if f.expire_at == n { batch_test_expire_caller(f) }
	switch path {
	case "full":
		for i in 0..<len(dst) { dst[i] = byte(offset) + byte(i) }
		return {n = len(dst)}
	case "partial":
		half := len(dst) / 2
		for i in 0..<half { dst[i] = 0xEE }
		return {n = half, err = .EOF}
	case "missing":
		return {err = .IO}
	}
	return {err = .Invalid}
}

// Batch_Test_Case carries one batch through a child task, so a cancel of the child stays inside that child.
@(private)
Batch_Test_Case :: struct {
	fake:      Batch_Test_Fake,
	use_fake:  bool,
	requests:  []Read_Range,
	results:   []Transfer,
	deadline:  i64,
	completed: int,
	err:       Error,
}

@(private)
batch_test_child :: proc(c: ^Batch_Test_Case) -> (int, Error) {
	c.fake.caller = current_task()
	c.fake.rt = tls_runtime
	fs := FS{}
	if c.use_fake {
		fs = FS{data = &c.fake, read_at = batch_test_fake_read_at}
	}
	c.completed, c.err = read_files_at(c.requests, c.results, fs, c.deadline)
	return 0, .None
}

// batch_test_in_task runs the batch in a child task, and returns the child's own error.
@(private)
batch_test_in_task :: proc(c: ^Batch_Test_Case) -> Error {
	f := async(batch_test_child, c)
	_, err := await(f)
	return err
}

// ---- Argument checks: these return before any task or pool is touched ----------------------------

@(test)
batch_test_zero_ops :: proc(t: ^testing.T) {
	completed, err := read_files_at(nil, nil)
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.None)

	// A zero-op batch with a custom FS calls nothing, and does not need a task.
	fake: Batch_Test_Fake
	completed, err = read_files_at(nil, nil, FS{data = &fake, read_at = batch_test_fake_read_at})
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
batch_test_results_too_short :: proc(t: ^testing.T) {
	reqs := [2]Read_Range{{path = "full", dst = nil}, {path = "full", dst = nil}}
	results: [1]Transfer
	fake: Batch_Test_Fake
	completed, err := read_files_at(reqs[:], results[:], FS{data = &fake, read_at = batch_test_fake_read_at})
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.Invalid)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
batch_test_partial_fs_unsupported :: proc(t: ^testing.T) {
	// read_at missing while data or load is set: never the host, and never a callback.
	path_buf: [4]byte
	reqs := [1]Read_Range{{path = "full", dst = path_buf[:]}}
	results: [1]Transfer
	results[0] = batch_test_sentinel
	fake: Batch_Test_Fake

	completed, err := read_files_at(reqs[:], results[:], FS{data = &fake})
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.Unsupported)
	testing.expect_value(t, fake.calls, 0)
	testing.expect(t, batch_test_untouched(results[0]), "partial FS (data) wrote a result")

	results[0] = batch_test_sentinel
	completed, err = read_files_at(reqs[:], results[:], FS{load = batch_test_load_stub})
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.Unsupported)
	testing.expect(t, batch_test_untouched(results[0]), "partial FS (load) wrote a result")
}

@(private)
batch_test_load_stub :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error) {
	return nil, .Unsupported
}

@(test)
batch_test_no_scope :: proc(t: ^testing.T) {
	// Outside a task, work that needs a task is refused, and nothing is invoked.
	fake: Batch_Test_Fake
	reqs := [1]Read_Range{{path = "full", dst = nil}}
	results: [1]Transfer
	results[0] = batch_test_sentinel
	completed, err := read_files_at(reqs[:], results[:], FS{data = &fake, read_at = batch_test_fake_read_at})
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.No_Scope)
	testing.expect_value(t, fake.calls, 0)
	testing.expect(t, batch_test_untouched(results[0]), "no-scope wrote a result")

	completed, err = read_files_at(reqs[:], results[:])
	testing.expect_value(t, completed, 0)
	testing.expect_value(t, err, Error.No_Scope)
}

// ---- Batches inside a runtime ---------------------------------------------------------------------

// Ordered, with partial, missing, and invalid entries. Every entry is counted, and the invalid one never
// reaches the callback. The batch finishes with err None, because no dispatch error occurred.
@(private)
batch_test_ordered_app :: proc() -> Error {
	buf0, buf1, buf2, buf3, buf4: [8]byte
	reqs := [5]Read_Range{
		{path = "full",    dst = buf0[:4], offset = 3},
		{path = "partial", dst = buf1[:6], offset = 0},
		{path = "missing", dst = buf2[:2], offset = 0},
		{path = "full",    dst = buf3[:2], offset = -1}, // invalid offset: refused, no callback
		{path = "full",    dst = buf4[:2], offset = 10},
	}
	results: [6]Transfer
	for i in 0..<len(results) { results[i] = batch_test_sentinel }
	c := Batch_Test_Case{use_fake = true, requests = reqs[:], results = results[:]}
	if err := batch_test_in_task(&c); err != .None { return err }

	if c.completed != len(reqs) || c.err != .None { return batch_test_fail("ordered: completed or err") }
	if results[0] != (Transfer{n = 4}) || buf0[0] != 3 || buf0[3] != 6 { return batch_test_fail("ordered: full read") }
	if results[1] != (Transfer{n = 3, err = .EOF}) { return batch_test_fail("ordered: partial read") }
	if results[2] != (Transfer{err = .IO}) { return batch_test_fail("ordered: missing read") }
	if results[3] != (Transfer{err = .Invalid}) { return batch_test_fail("ordered: invalid offset") }
	if results[4] != (Transfer{n = 2}) || buf4[0] != 10 { return batch_test_fail("ordered: offset 10") }
	// results[5] was never assigned in reqs, so it keeps its sentinel. The batch is shorter than results.
	if !batch_test_untouched(results[5]) { return batch_test_fail("ordered: result past the batch") }

	// Four callbacks in request order: full@3, partial@0, missing@0, full@10 (the invalid one is skipped).
	if batch_test_fake_calls_check(&c) != .None { return .Invalid }
	return .None
}

// batch_test_fake_calls_check checks the callback order of the ordered test. The fake is in c.
@(private)
batch_test_fake_calls_check :: proc(c: ^Batch_Test_Case) -> Error {
	f := &c.fake
	if f.calls != 4 { return batch_test_fail("ordered: callback count") }
	expect_paths := [4]string{"full", "partial", "missing", "full"}
	expect_offsets := [4]i64{3, 0, 0, 10}
	for i in 0..<4 {
		if f.paths[i] != expect_paths[i] || f.offsets[i] != expect_offsets[i] {
			return batch_test_fail("ordered: callback order")
		}
	}
	return .None
}

@(test)
batch_test_ordered_partial_missing_invalid :: proc(t: ^testing.T) {
	err := batch_test_run(batch_test_ordered_app)
	testing.expect_value(t, err, Error.None)
}

// Host fallback: a zero FS reads real files through read_file_at. Partial FS never reaches the host.
@(private)
batch_test_host_app :: proc() -> Error {
	dir, merr := os.make_directory_temp("", "weave-batch-*", context.allocator)
	if merr != nil { return batch_test_fail("make temp directory") }
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	file_path := fmt.tprintf("%s/data.bin", dir)
	if werr := os.write_entire_file(file_path, transmute([]byte)string("0123456789")); werr != nil {
		return batch_test_fail("write fixture")
	}

	buf0, buf1, buf2: [4]byte
	reqs := [3]Read_Range{
		{path = file_path, dst = buf0[:], offset = 2},
		{path = fmt.tprintf("%s/missing.bin", dir), dst = buf1[:], offset = 0},
		{path = file_path, dst = buf2[:], offset = -5},
	}
	results: [3]Transfer
	c := Batch_Test_Case{use_fake = false, requests = reqs[:], results = results[:]}
	if err := batch_test_in_task(&c); err != .None { return err }

	if c.completed != 3 || c.err != .None { return batch_test_fail("host: completed or err") }
	if results[0] != (Transfer{n = 4}) || string(buf0[:]) != "2345" { return batch_test_fail("host: read content") }
	if results[1].err == .None { return batch_test_fail("host: missing file gave no error") }
	if results[2] != (Transfer{err = .Invalid}) { return batch_test_fail("host: invalid offset") }

	// A partial FS with the same real file: nothing is read, and the buffer is not touched.
	sentinel_buf: [4]byte
	for i in 0..<len(sentinel_buf) { sentinel_buf[i] = '#' }
	one := [1]Read_Range{{path = file_path, dst = sentinel_buf[:], offset = 0}}
	one_results: [1]Transfer
	fake: Batch_Test_Fake
	completed, err := read_files_at(one[:], one_results[:], FS{data = &fake})
	if completed != 0 || err != .Unsupported || fake.calls != 0 { return batch_test_fail("host: partial FS") }
	if string(sentinel_buf[:]) != "####" { return batch_test_fail("host: partial FS touched the file buffer") }
	return .None
}

@(test)
batch_test_host_fallback :: proc(t: ^testing.T) {
	err := batch_test_run(batch_test_host_app)
	testing.expect_value(t, err, Error.None)
}

// A cancel from inside the first callback takes effect before the second. Only the first result is written,
// and the aggregate err is .Cancelled.
@(private)
batch_test_cancel_app :: proc() -> Error {
	reqs := [3]Read_Range{{path = "full", dst = nil}, {path = "full", dst = nil}, {path = "full", dst = nil}}
	results: [3]Transfer
	for i in 0..<len(results) { results[i] = batch_test_sentinel }
	c := Batch_Test_Case{use_fake = true, requests = reqs[:], results = results[:]}
	c.fake.cancel_at = 1
	if err := batch_test_in_task(&c); err != .None { return err }

	if c.completed != 1 || c.err != .Cancelled { return batch_test_fail("cancel: completed or err") }
	if c.fake.calls != 1 { return batch_test_fail("cancel: callbacks after cancel") }
	if results[0] != (Transfer{}) { return batch_test_fail("cancel: first result") }
	if !batch_test_untouched(results[1]) || !batch_test_untouched(results[2]) { return batch_test_fail("cancel: result past prefix") }
	return .None
}

@(test)
batch_test_cancel_after_first_call :: proc(t: ^testing.T) {
	err := batch_test_run(batch_test_cancel_app)
	testing.expect_value(t, err, Error.None)
}

// The caller's own deadline expires during the first callback, which sets it to the past on the live task.
// The worker re-reads that deadline before the second callback, so the batch stops after one call. The
// deadline is set only after the first call has started, so the test does not depend on how long the child
// task takes to start. No explicit deadline is passed, so the live task deadline is the only one.
@(private)
batch_test_deadline_app :: proc() -> Error {
	reqs := [3]Read_Range{{path = "full", dst = nil}, {path = "full", dst = nil}, {path = "full", dst = nil}}
	results: [3]Transfer
	for i in 0..<len(results) { results[i] = batch_test_sentinel }
	c := Batch_Test_Case{use_fake = true, requests = reqs[:], results = results[:]}
	c.fake.expire_at = 1
	if err := batch_test_in_task(&c); err != .None { return err }

	if c.completed != 1 || c.err != .Deadline { return batch_test_fail("deadline: completed or err") }
	if c.fake.calls != 1 { return batch_test_fail("deadline: callbacks after deadline") }
	if !batch_test_untouched(results[1]) || !batch_test_untouched(results[2]) { return batch_test_fail("deadline: result past prefix") }
	return .None
}

@(test)
batch_test_deadline_after_first_call :: proc(t: ^testing.T) {
	err := batch_test_run(batch_test_deadline_app)
	testing.expect_value(t, err, Error.None)
}

// A deadline that has already passed is refused before anything is queued.
@(private)
batch_test_expired_app :: proc() -> Error {
	reqs := [2]Read_Range{{path = "full", dst = nil}, {path = "full", dst = nil}}
	results: [2]Transfer
	for i in 0..<len(results) { results[i] = batch_test_sentinel }
	c := Batch_Test_Case{use_fake = true, requests = reqs[:], results = results[:]}
	c.deadline = deadline_now_ns() - 1
	if err := batch_test_in_task(&c); err != .None { return err }

	if c.completed != 0 || c.err != .Deadline || c.fake.calls != 0 { return batch_test_fail("expired: completed, err or calls") }
	if !batch_test_untouched(results[0]) || !batch_test_untouched(results[1]) { return batch_test_fail("expired: wrote a result") }
	return .None
}

@(test)
batch_test_expired_before_queue :: proc(t: ^testing.T) {
	err := batch_test_run(batch_test_expired_app)
	testing.expect_value(t, err, Error.None)
}

// Queued and expired: one blocking worker is held by a job that keeps running until the batch's deadline
// has passed. The batch is then dequeued (or refused, if it was submitted late), and it does not run.
@(private)
Batch_Test_Hold :: struct {
	started: int,
	until:   i64, // the worker holds until this absolute time
}

@(private)
batch_test_hold_job :: proc(h: ^Batch_Test_Hold) -> int {
	sync.atomic_store(&h.started, 1)
	guard := 0
	for deadline_now_ns() < h.until && guard < 4000 {
		time.sleep(time.Millisecond)
		guard += 1
	}
	return 0
}

@(private)
batch_test_hold_child :: proc(h: ^Batch_Test_Hold) -> (int, Error) {
	_, err := blocking(batch_test_hold_job, h)
	return 0, err
}

@(private)
batch_test_queued_app :: proc() -> Error {
	deadline := deadline_after(30 * time.Millisecond)
	hold := Batch_Test_Hold{until = deadline + i64(5 * time.Millisecond)}
	h := async(batch_test_hold_child, &hold)
	for sync.atomic_load(&hold.started) == 0 { yield() }

	reqs := [2]Read_Range{{path = "full", dst = nil}, {path = "full", dst = nil}}
	results: [2]Transfer
	for i in 0..<len(results) { results[i] = batch_test_sentinel }
	c := Batch_Test_Case{use_fake = true, requests = reqs[:], results = results[:], deadline = deadline}
	batch_err := batch_test_in_task(&c)
	_, hold_err := await(h)
	if batch_err != .None || hold_err != .None { return batch_test_fail("queued: child error") }

	if c.completed != 0 || c.err != .Deadline || c.fake.calls != 0 { return batch_test_fail("queued: completed, err or calls") }
	if !batch_test_untouched(results[0]) || !batch_test_untouched(results[1]) { return batch_test_fail("queued: wrote a result") }
	return .None
}

@(test)
batch_test_queued_expired :: proc(t: ^testing.T) {
	err := batch_test_run(batch_test_queued_app, Options{blocking_workers = 1})
	testing.expect_value(t, err, Error.None)
}

// Each pool submission registers exactly one wait, even if its worker wins
// before the fiber parks. Count registrations instead of timing the worker.
@(private)
batch_test_wait_count :: proc() -> u32 {
	rt := tls_runtime
	sync.lock(&rt.mutex)
	defer sync.unlock(&rt.mutex)
	return rt.tasks[tls_task].wait_generation
}

@(private)
batch_native_ranges :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/ranges.bin", dir)
	if os.write_entire_file(path, transmute([]byte)string("abcdef")) != nil { return .IO }
	missing := fmt.tprintf("%s/missing.bin", dir)
	before, count_ok := count_fds_under(dir)
	a, b, c: [3]byte
	reqs := [?]Read_Range{
		{path, a[:], 4}, {missing, b[:], 0}, {path, b[:], 1},
		{path, nil, 0}, {path, c[:], -1}, {path, c[:], 3},
	}
	results: [len(reqs)]Transfer
	start := batch_test_wait_count()
	n, err := read_files_at(reqs[:], results[:])
	if err != .None || n != len(reqs) { return batch_test_fail("native prefix") }
	if !whole_file_ring_enabled() && batch_test_wait_count() - start != 1 { return batch_test_fail("native batch pool trips") }
	if results[0].err != .EOF || results[0].n != 2 || string(a[:2]) != "ef" { return batch_test_fail("native short read") }
	if results[1].err == .None || results[1].n != 0 || results[2].err != .None || results[2].n != 3 || string(b[:]) != "bcd" {
		return batch_test_fail("native continue after missing file")
	}
	if results[3].err != .None || results[3].n != 0 || results[4].err != .Invalid || results[5].err != .None || string(c[:]) != "def" {
		return batch_test_fail("native empty or invalid request")
	}
	start = batch_test_wait_count()
	tr := read_file_at(path, b[:], 2)
	if tr.err != .None || tr.n != 3 || string(b[:]) != "cde" { return batch_test_fail("single native read") }
	if !whole_file_ring_enabled() && batch_test_wait_count() - start != 1 { return batch_test_fail("single native pool trips") }
	results[0] = batch_test_sentinel
	n, err = read_files_at(reqs[:1], results[:1], {}, deadline_now_ns()-1)
	if n != 0 || err != .Deadline || !batch_test_untouched(results[0]) { return batch_test_fail("expired native prefix") }
	if after, ok := count_fds_under(dir); count_ok && ok && after != before { return batch_test_fail("native descriptor leak") }
	return .None
}

@(test)
batch_native_pool_and_ring :: proc(t: ^testing.T) {
	for ring in ([2]bool{false, true}) {
		err := batch_test_run(proc() -> Error { return in_temp_dir(batch_native_ranges) }, Options{workers = 1, enable_uring = ring})
		testing.expect_value(t, err, Error.None)
	}
}
