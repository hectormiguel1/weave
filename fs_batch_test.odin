package weave

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
batch_sentinel :: Transfer{n = -1, err = .Closed}

@(private = "file")
batch_untouched :: proc(tr: Transfer) -> bool { return tr == batch_sentinel }

@(private = "file")
Batch_Fake :: struct {
	calls:     int,
	paths:     [8]string,
	offsets:   [8]i64,
	cancel_at: int,
	expire_at: int,
	caller:    Task_Token,
	rt:        ^Runtime,
}

@(private = "file")
batch_fake_read_at :: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer {
	f := (^Batch_Fake)(data)
	f.calls += 1
	n := f.calls
	if n <= len(f.paths) { f.paths[n-1], f.offsets[n-1] = path, offset }
	if f.cancel_at == n { _ = task_cancel(f.caller) }
	if f.expire_at == n {
		sync.lock(&f.rt.mutex)
		f.rt.tasks[f.caller.slot].task_deadline_ns = 1
		sync.unlock(&f.rt.mutex)
	}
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

@(private = "file")
Batch_Case :: struct {
	fake:      Batch_Fake,
	use_fake:  bool,
	requests:  []Read_Range,
	results:   []Transfer,
	deadline:  i64,
	completed: int,
	err:       Error,
}

@(private = "file")
batch_in_task :: proc(c: ^Batch_Case) -> Error {
	_, err := await(async(proc(c: ^Batch_Case) -> (int, Error) {
		c.fake.caller, c.fake.rt = current_task(), tls_runtime
		fs := FS{data = &c.fake, read_at = batch_fake_read_at} if c.use_fake else FS{}
		c.completed, c.err = read_files_at(c.requests, c.results, fs, c.deadline)
		return 0, .None
	}, c))
	return err
}

// Shared with io_async_test.odin.
@(private)
batch_test_wait_count :: proc() -> u32 {
	rt := tls_runtime
	sync.lock(&rt.mutex)
	defer sync.unlock(&rt.mutex)
	return rt.tasks[tls_task].wait_generation
}

@(test)
batch_test_argument_checks :: proc(t: ^testing.T) {
	fake: Batch_Fake
	fs := FS{data = &fake, read_at = batch_fake_read_at}
	n, err := read_files_at(nil, nil)
	testing.expect(t, n == 0 && err == .None)
	n, err = read_files_at(nil, nil, fs)
	testing.expect(t, n == 0 && err == .None && fake.calls == 0)

	reqs2 := [2]Read_Range{{path = "full"}, {path = "full"}}
	res1: [1]Transfer
	n, err = read_files_at(reqs2[:], res1[:], fs)
	testing.expect(t, n == 0 && err == .Invalid && fake.calls == 0)

	buf: [4]byte
	one := [1]Read_Range{{path = "full", dst = buf[:]}}
	for pfs in ([2]FS{{data = &fake}, {load = proc(_: rawptr, _: string, _: runtime.Allocator) -> ([]byte, Error) { return nil, .Unsupported }}}) {
		res1[0] = batch_sentinel
		n, err = read_files_at(one[:], res1[:], pfs)
		testing.expect(t, n == 0 && err == .Unsupported && fake.calls == 0 && batch_untouched(res1[0]))
	}

	res1[0] = batch_sentinel
	n, err = read_files_at(one[:], res1[:], fs)
	testing.expect(t, n == 0 && err == .No_Scope && fake.calls == 0 && batch_untouched(res1[0]))
	n, err = read_files_at(one[:], res1[:])
	testing.expect(t, n == 0 && err == .No_Scope)
}

@(test)
batch_test_runtime_cases :: proc(t: ^testing.T) {
	testing.expect_value(t, run_serialised(proc() -> Error {
		// Ordered with partial, missing, invalid offset, and trailing sentinel.
		b0, b1, b2, b3, b4: [8]byte
		reqs := [5]Read_Range{
			{"full", b0[:4], 3}, {"partial", b1[:6], 0}, {"missing", b2[:2], 0},
			{"full", b3[:2], -1}, {"full", b4[:2], 10},
		}
		results: [6]Transfer
		for &r in results { r = batch_sentinel }
		c := Batch_Case{use_fake = true, requests = reqs[:], results = results[:]}
		batch_in_task(&c) or_return
		check(c.completed == 5 && c.err == .None &&
			results[0] == {n = 4} && b0[0] == 3 && b0[3] == 6 &&
			results[1] == {n = 3, err = .EOF} && results[2] == {err = .IO} &&
			results[3] == {err = .Invalid} && results[4] == {n = 2} && b4[0] == 10 &&
			batch_untouched(results[5]) && c.fake.calls == 4) or_return
		want_p := [4]string{"full", "partial", "missing", "full"}
		want_o := [4]i64{3, 0, 0, 10}
		for i in 0..<4 { check(c.fake.paths[i] == want_p[i] && c.fake.offsets[i] == want_o[i]) or_return }

		// Cancel and live-deadline expiry after first callback.
		r3 := [3]Read_Range{{path = "full"}, {path = "full"}, {path = "full"}}
		for is_deadline in ([2]bool{false, true}) {
			res3: [3]Transfer
			for &r in res3 { r = batch_sentinel }
			cc := Batch_Case{use_fake = true, requests = r3[:], results = res3[:]}
			if is_deadline { cc.fake.expire_at = 1 } else { cc.fake.cancel_at = 1 }
			batch_in_task(&cc) or_return
			want := Error.Deadline if is_deadline else Error.Cancelled
			check(cc.completed == 1 && cc.err == want && cc.fake.calls == 1 &&
				batch_untouched(res3[1]) && batch_untouched(res3[2])) or_return
		}

		// Expired before queue.
		res2: [2]Transfer
		for &r in res2 { r = batch_sentinel }
		ec := Batch_Case{use_fake = true, requests = r3[:2], results = res2[:], deadline = deadline_now_ns() - 1}
		batch_in_task(&ec) or_return
		check(ec.completed == 0 && ec.err == .Deadline && ec.fake.calls == 0 &&
			batch_untouched(res2[0]) && batch_untouched(res2[1])) or_return

		// Host fallback + partial FS does not touch host.
		return in_temp_dir(proc(dir: string) -> Error {
			fp := fmt.tprintf("%s/data.bin", dir)
			if os.write_entire_file(fp, transmute([]byte)string("0123456789")) != nil { return .IO }
			b0, b1, b2: [4]byte
			reqs := [3]Read_Range{{fp, b0[:], 2}, {fmt.tprintf("%s/missing.bin", dir), b1[:], 0}, {fp, b2[:], -5}}
			res: [3]Transfer
			c := Batch_Case{requests = reqs[:], results = res[:]}
			batch_in_task(&c) or_return
			check(c.completed == 3 && c.err == .None && res[0] == {n = 4} && string(b0[:]) == "2345" &&
				res[1].err != .None && res[2] == {err = .Invalid}) or_return
			sbuf := [4]byte{'#', '#', '#', '#'}
			one := [1]Read_Range{{fp, sbuf[:], 0}}
			fake: Batch_Fake
			n, err := read_files_at(one[:], res[:1], FS{data = &fake})
			return check(n == 0 && err == .Unsupported && fake.calls == 0 && string(sbuf[:]) == "####")
		})
	}), Error.None)

	// Queued and expired while the sole blocking worker is held.
	testing.expect_value(t, run_serialised(proc() -> Error {
		Hold :: struct { started: int, until: i64 }
		dl := deadline_after(30 * time.Millisecond)
		hold := Hold{until = dl + i64(5 * time.Millisecond)}
		h := async(proc(h: ^Hold) -> (int, Error) {
			_, err := blocking(proc(h: ^Hold) -> int {
				sync.atomic_store(&h.started, 1)
				for guard := 0; deadline_now_ns() < h.until && guard < 4000; guard += 1 { time.sleep(time.Millisecond) }
				return 0
			}, h)
			return 0, err
		}, &hold)
		for sync.atomic_load(&hold.started) == 0 { yield() }
		reqs := [2]Read_Range{{path = "full"}, {path = "full"}}
		res := [2]Transfer{batch_sentinel, batch_sentinel}
		c := Batch_Case{use_fake = true, requests = reqs[:], results = res[:], deadline = dl}
		be := batch_in_task(&c)
		_, he := await(h)
		return check(be == .None && he == .None && c.completed == 0 && c.err == .Deadline &&
			c.fake.calls == 0 && batch_untouched(res[0]) && batch_untouched(res[1]))
	}, Options{blocking_workers = 1}), Error.None)
}

@(test)
batch_native_pool_and_ring :: proc(t: ^testing.T) {
	body := proc(dir: string) -> Error {
		path := fmt.tprintf("%s/ranges.bin", dir)
		if os.write_entire_file(path, transmute([]byte)string("abcdef")) != nil { return .IO }
		missing := fmt.tprintf("%s/missing.bin", dir)
		before, count_ok := count_fds_under(dir)
		a, b, c: [3]byte
		reqs := [?]Read_Range{
			{path, a[:], 4}, {missing, b[:], 0}, {path, b[:], 1},
			{path, nil, 0}, {path, c[:], -1}, {path, c[:], 3},
		}
		res: [len(reqs)]Transfer
		start := batch_test_wait_count()
		n, err := read_files_at(reqs[:], res[:])
		check(err == .None && n == len(reqs)) or_return
		check(whole_file_ring_enabled() || batch_test_wait_count() - start == 1) or_return
		check(res[0].err == .EOF && res[0].n == 2 && string(a[:2]) == "ef") or_return
		check(res[1].err != .None && res[1].n == 0 && res[2].err == .None && res[2].n == 3 && string(b[:]) == "bcd") or_return
		check(res[3].err == .None && res[3].n == 0 && res[4].err == .Invalid && res[5].err == .None && string(c[:]) == "def") or_return
		start = batch_test_wait_count()
		tr := read_file_at(path, b[:], 2)
		check(tr.err == .None && tr.n == 3 && string(b[:]) == "cde") or_return
		check(whole_file_ring_enabled() || batch_test_wait_count() - start == 1) or_return
		res[0] = batch_sentinel
		n, err = read_files_at(reqs[:1], res[:1], {}, deadline_now_ns() - 1)
		check(n == 0 && err == .Deadline && batch_untouched(res[0])) or_return
		if after, ok := count_fds_under(dir); count_ok && ok && after != before { return fail("native fd leak") }
		return .None
	}
	batch_native_body = body
	for ring in ([2]bool{false, true}) {
		testing.expect_value(t, run_serialised(proc() -> Error { return in_temp_dir(batch_native_body) }, Options{workers = 1, enable_uring = ring}), Error.None)
	}
}

@(private = "file")
batch_native_body: proc(dir: string) -> Error
