#+build linux

package weave

import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:time"

Uring_Test_Script :: struct {
	eintr:             int,
	fatal:             linux.Errno,
	zero:              bool,
	cap:               u32,
	fail_after_accept: bool,
	hold:              bool,
	calls:             int,
	accepted:          int,
	in_kernel:         int,
	release:           int,
}

@(private = "file")
uring_test_script: Uring_Test_Script

@(private = "file")
uring_test_enter :: proc(fd: linux.Fd, to_submit: u32) -> (u32, linux.Errno) {
	s := &uring_test_script
	s.calls += 1
	if s.eintr > 0 { s.eintr -= 1; return 0, .EINTR }
	if s.fail_after_accept && s.accepted > 0 { return 0, .EIO }
	if s.fatal != .NONE { return 0, s.fatal }
	if s.zero { return 0, nil }
	n := min(to_submit, s.cap) if s.cap != 0 else to_submit
	accepted, err := uring_enter_kernel(fd, n)
	if err != nil { return 0, err }
	s.accepted += int(accepted)
	if s.hold && accepted > 0 {
		s.hold = false
		sync.atomic_store(&s.in_kernel, 1)
		for sync.atomic_load(&s.release) == 0 { time.sleep(time.Millisecond) }
	}
	return accepted, nil
}

@(private = "file")
uring_test_run :: proc(app: proc() -> Error) -> Error {
	sync.guard(&run_lock)
	uring_test_script = {}
	uring_enter = uring_test_enter
	defer uring_enter = uring_enter_kernel
	return run(app, Options{enable_uring = true})
}

@(private = "file")
uring_native :: proc() -> bool {
	rt := pools_find(runtime_id())
	return rt != nil && rt.uring.available
}

@(private = "file")
uring_open :: proc(dir: string) -> (File, Error) {
	return open_file(fmt.tprintf("%s/ring.bin", dir), {.Read, .Write, .Create, .Trunc})
}

@(private = "file")
uring_pattern :: proc(n: int, seed: u8) -> []byte {
	p := make([]byte, n, context.temp_allocator)
	for i in 0..<n { p[i] = seed + u8(i) }
	return p
}

@(private = "file")
uring_expect_zero :: proc(f: ^File, offset: i64, n: int) -> Error {
	buf := make([]byte, n, context.temp_allocator)
	tr := read_at(f, buf, offset)
	if tr.err != .None && tr.err != .EOF { return fail("read back region", tr.err) }
	for b in buf[:tr.n] { if b != 0 { return fail("region changed") } }
	return .None
}

@(private = "file")
uring_expect_bytes :: proc(f: ^File, offset: i64, want: []byte) -> Error {
	buf := make([]byte, len(want), context.temp_allocator)
	tr := read_at(f, buf, offset)
	if tr.err != .None || tr.n != len(want) { return fail("read back bytes", tr.err) }
	for i in 0..<len(want) { if buf[i] != want[i] { return fail("byte mismatch") } }
	return .None
}

@(private = "file")
Uring_Write :: struct { f: ^File, p: []byte, offset: i64 }
@(private = "file")
uring_write_child :: proc(a: Uring_Write) -> Transfer { return write_at(a.f, a.p, a.offset) }

@(test)
uring_reads_native_or_fallback :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		return in_temp_dir(proc(dir: string) -> Error {
			path := fmt.tprintf("%s/fallback.bin", dir)
			fd, errno := linux.open(fmt.ctprintf("%s", path), {.CREAT, .RDWR, .TRUNC}, {.IRUSR, .IWUSR})
			if errno != nil { return fail("open fallback file", .IO) }
			defer linux.close(fd)
			buf := make([]u8, 16, context.temp_allocator)
			roundtrip := proc(r: ^Ring, fd: linux.Fd, b: []u8, off: i64) -> Error {
				for i in 0..<len(b) { b[i] = u8(i + 1) }
				n, e := ring_write(r, fd, b, off)
				check(e == .None && n == len(b)) or_return
				for i in 0..<len(b) { b[i] = 0 }
				n, e = ring_read(r, fd, b, off)
				check(e == .None && n == len(b)) or_return
				for i in 0..<len(b) { check(int(b[i]) == i + 1) or_return }
				return .None
			}
			fallback: Ring
			roundtrip(&fallback, fd, buf, 0) or_return
			ring_close(&fallback)
			_, cerr := ring_read(&fallback, fd, buf, 0)
			check(cerr == .Closed) or_return

			native: Ring
			if e := ring_init(&native); e != .None {
				fmt.eprintfln("weave uring: native setup unavailable (%v), blocking fallback used", e)
				return .None
			}
			defer ring_close(&native)
			roundtrip(&native, fd, buf, 16) or_return
			ring_close(&native)
			return ring_init(&native)
		})
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
uring_fallback_refused_reports_minus_one :: proc(t: ^testing.T) {
	test_in_dir(t, proc(dir: string) -> Error {
		path := fmt.tprintf("%s/refused.bin", dir)
		fd, errno := linux.open(fmt.ctprintf("%s", path), {.CREAT, .RDWR, .TRUNC}, {.IRUSR, .IWUSR})
		if errno != nil { return fail("open refused file", .IO) }
		defer linux.close(fd)
		hold: Pool_Test_Gate
		holder := async(pools_test_cancel_child, &hold)
		dl := deadline_after(10 * time.Second)
		for sync.atomic_load(&hold.started) == 0 {
			if deadline_expired(dl) {
				sync.atomic_store(&hold.release, 1)
				_, _ = await(holder)
				return fail("holder never started")
			}
			yield()
		}
		queued: Pool_Test_Gate
		qc := async(pools_test_cancel_child, &queued)
		defer {
			sync.atomic_store(&hold.release, 1)
			sync.atomic_store(&queued.release, 1)
			_, _ = await(holder)
			_, _ = await(qc)
		}
		pool := pools_find(runtime_id())
		if pool == nil { return fail("find pools") }
		if _, ok := pools_test_wait_queued(&pool.blocking); !ok { return fail("queue fallback job") }
		fb: Ring
		buf := make([]byte, 8, context.temp_allocator)
		rn, re := ring_read(&fb, fd, buf, 0)
		wn, we := ring_write(&fb, fd, buf, 0)
		return check(re == .Capacity && rn == -1 && we == .Capacity && wn == -1)
	}, {blocking_workers = 1, pool_capacity = 1})
}

@(test)
uring_fault_injection_cases :: proc(t: ^testing.T) {
	cases := []proc(dir: string) -> Error{
		// Short ops reach kernel (or report fallback).
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			native := uring_native()
			if !native { fmt.eprintfln("weave uring: native io_uring unavailable, short ops use fallback") }
			p := []byte{1, 2, 3}
			tr := write_at(&f, p, 0)
			check(tr.err == .None && tr.n == 3) or_return
			uring_expect_bytes(&f, 0, p) or_return
			s := &uring_test_script
			return check((s.calls == 2 && s.accepted == 2) if native else (s.calls == 0))
		},
		// Transient EINTR retried.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			if !uring_native() { return .None }
			s := &uring_test_script
			s.eintr = 3
			data := uring_pattern(16, 0x40)
			tr := write_at(&f, data, 0)
			check(tr.err == .None && tr.n == 16 && s.calls == 4 && s.accepted == 1) or_return
			return uring_expect_bytes(&f, 0, data)
		},
		// Refused entry fails and never replays.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			if !uring_native() { return .None }
			s := &uring_test_script
			s.fatal = .EINVAL
			tr := write_at(&f, uring_pattern(16, 0x10), 0)
			check(tr.err == .IO && tr.n == 0) or_return
			s.fatal = .NONE
			tr = write_at(&f, []byte{9, 9, 9, 9}, 32)
			check(tr.err == .None && tr.n == 4 && s.accepted == 1) or_return
			return uring_expect_zero(&f, 0, 16)
		},
		// Zero progress is bounded.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			if !uring_native() { return .None }
			s := &uring_test_script
			s.zero = true
			tr := write_at(&f, uring_pattern(16, 0x20), 0)
			s.zero = false
			check(tr.err == .IO && tr.n == 0 && s.calls == URING_ENTER_RETRY_LIMIT + 1) or_return
			return uring_expect_zero(&f, 0, 16)
		},
		// Persistent EAGAIN reports .Busy.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			if !uring_native() { return .None }
			s := &uring_test_script
			s.fatal = .EAGAIN
			tr := write_at(&f, uring_pattern(16, 0x30), 0)
			return check(tr.err == .Busy && tr.n == 0 && s.accepted == 0)
		},
		// Partial accept fails only the unaccepted op.
		proc(dir: string) -> Error {
			f1 := uring_open(dir) or_return
			defer file_test_close(&f1)
			f2 := open_file(fmt.tprintf("%s/ring.bin", dir), {.Read, .Write}) or_return
			defer file_test_close(&f2)
			if !uring_native() { return .None }
			s := &uring_test_script
			s.cap, s.fail_after_accept = 1, true
			a := async(uring_write_child, Uring_Write{&f1, uring_pattern(8, 0x50), 0})
			b := async(uring_write_child, Uring_Write{&f2, uring_pattern(8, 0x60), 8})
			ta, ea := await(a)
			tb, eb := await(b)
			s.cap, s.fail_after_accept = 0, false
			check(ea == .None && eb == .None) or_return
			won := int(ta.err == .None && ta.n == 8) + int(tb.err == .None && tb.n == 8)
			lost := int(ta.err == .IO && ta.n == 0) + int(tb.err == .IO && tb.n == 0)
			check(won == 1 && lost == 1) or_return
			if ta.err == .None {
				uring_expect_bytes(&f1, 0, uring_pattern(8, 0x50)) or_return
				return uring_expect_zero(&f1, 8, 8)
			}
			uring_expect_zero(&f1, 0, 8) or_return
			return uring_expect_bytes(&f1, 8, uring_pattern(8, 0x60))
		},
		// Cancel after accept drains and keeps count.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			if !uring_native() { return .None }
			s := &uring_test_script
			s.hold = true
			data := uring_pattern(16, 0x70)
			fut := async(uring_write_child, Uring_Write{&f, data, 0})
			for sync.atomic_load(&s.in_kernel) == 0 { _ = sleep(time.Millisecond) }
			cerr := cancel(fut)
			sync.atomic_store(&s.release, 1)
			tr, werr := await(fut)
			check(cerr == .None && werr == .None && tr.n == 16 && tr.err == .Cancelled) or_return
			return uring_expect_bytes(&f, 0, data)
		},
		// Queued request expires before reaching kernel.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer file_test_close(&f)
			calls := uring_test_script.calls
			buf := make([]byte, 8, context.temp_allocator)
			exp := read_at_until(&f, buf, 0, deadline_now_ns() - 1)
			check(exp.n == 0 && exp.err == .Deadline && uring_test_script.calls == calls) or_return
			if !uring_native() { return .None }
			known := uring_pattern(16, 0x5A)
			w := write_at(&f, known, 100)
			check(w.err == .None && w.n == len(known)) or_return
			s := &uring_test_script
			s.hold = true
			data := uring_pattern(16, 0x70)
			held := async(uring_write_child, Uring_Write{&f, data, 0})
			for sync.atomic_load(&s.in_kernel) == 0 { _ = sleep(time.Millisecond) }
			g := open_file(fmt.tprintf("%s/ring.bin", dir)) or_return
			defer file_test_close(&g)
			qb := make([]byte, 16, context.temp_allocator)
			for &b in qb { b = 0xEE }
			Read :: struct { f: ^File, p: []byte, off, dl: i64 }
			queued := async(proc(a: Read) -> Transfer { return read_at_until(a.f, a.p, a.off, a.dl) },
				Read{&g, qb, 100, deadline_after(10 * time.Millisecond)})
			sleep(40 * time.Millisecond) or_return
			sync.atomic_store(&s.release, 1)
			qt, qe := await(queued)
			check(qe == .None && qt.n == 0 && qt.err == .Deadline) or_return
			for b in qb { check(b == 0xEE) or_return }
			ht, he := await(held)
			check(he == .None && ht.n == len(data) && ht.err == .None) or_return
			return uring_expect_bytes(&f, 0, data)
		},
		// Disjoint range waves.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer close_file_cleanup(&f)
			src: [64]byte
			for &v, i in src { v = byte(i + 1) }
			if write_at(&f, src[:], 0).err != .None { return .IO }
			dst: [40]byte
			req: [40]File_Range
			res: [40]Transfer
			for &q, i in req { q = {dst[i:i+1], i64(63 - i)} }
			req[38].offset, req[39].offset = 90, -1
			uring_test_script.calls = 0
			n, err := read_ranges_concurrent_at(&f, req[:], res[:])
			check(err == .None && n == 40 && res[38].err == .EOF && res[39].err == .Invalid) or_return
			for v, i in dst[:38] { check(v == byte(64 - i) && res[i].n == 1 && res[i].err == .None) or_return }
			if !uring_native() { return .None }
			check(uring_test_script.calls < 39) or_return
			uring_test_script.cap, uring_test_script.accepted, uring_test_script.fail_after_accept = 1, 0, true
			n, err = read_ranges_concurrent_at(&f, req[:5], res[:])
			check(n == 5 && err == .None && res[0].n == 1) or_return
			for x in res[1:5] { check(x.err == .IO && x.n == 0) or_return }
			return .None
		},
		// Small queue and overlapping ranges.
		proc(dir: string) -> Error {
			f := uring_open(dir) or_return
			defer close_file_cleanup(&f)
			src := uring_pattern(32, 10)
			if write_at(&f, src, 0).err != .None { return .IO }
			r: Ring
			if e := ring_init(&r, 4); e != .None { return .None if e == .Unsupported else e }
			defer ring_close(&r)
			dst: [16]byte
			req: [18]File_Range
			results: [18]Transfer
			for _, i in dst { req[i] = {dst[i:i+1], i64(i)} }
			req[16], req[17] = {dst[2:5], 20}, {dst[4:6], 30}
			n := ring_read_ranges(&r, {handle = f.handle, ranges = req[:], results = results[:], rt = tls_runtime, slot = tls_task}) or_return
			check(n == len(req)) or_return
			for res, i in results { check(res.err == .None && res.n == len(req[i].buffer)) or_return }
			copy(src[2:5], src[20:23])
			copy(src[4:6], src[30:32])
			for b, i in dst { check(b == src[i]) or_return }
			return .None
		},
	}
	for c in cases {
		// Wrap proc(dir) in a global slot because Odin closures cannot capture locals.
		uring_case_body = c
		err := uring_test_run(proc() -> Error { return in_temp_dir(uring_case_body) })
		testing.expect_value(t, err, Error.None)
	}
}

@(private = "file")
uring_case_body: proc(dir: string) -> Error

@(test)
uring_pipe_positional_is_refused_promptly :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error {
		r, w, pe := os.pipe()
		if pe != nil { return fail("pipe", .IO) }
		rf, wf := File{handle = r}, File{handle = w}
		defer file_test_close(&rf)
		defer file_test_close(&wf)
		buf := make([]byte, 8, context.temp_allocator)
		rt := read_at(&rf, buf, 0)
		wt := write_at(&wf, buf, 0)
		return check(rt.err == .Unsupported && rt.n == 0 && wt.err == .Unsupported && wt.n == 0 && uring_test_script.calls == 0)
	})
	testing.expect_value(t, err, Error.None)
}
