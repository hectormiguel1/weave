#+test
#+build linux

package weave

import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:time"

// Uring_Test_Script drives the enter seam. The ring worker reads it, and the test thread sets it
// before run starts and reads it after run has joined the worker, so no field needs a lock except
// the two atomics the test and worker signal through.
Uring_Test_Script :: struct {
	eintr:             int,         // leading enter calls fail with EINTR and consume nothing
	fatal:             linux.Errno, // later enter calls fail with this errno and consume nothing
	zero:              bool,        // later enter calls consume nothing and report no error
	cap:               u32,         // when nonzero, the kernel is asked for at most cap entries
	fail_after_accept: bool,        // once the kernel has accepted an entry, later calls fail with EIO
	hold:              bool,        // the first accepted entry is held, with its completion undelivered, until release
	calls:             int,
	accepted:          int,
	in_kernel:         int,         // atomic: set once a held entry has been accepted
	release:           int,         // atomic: set by the test to let the held entry complete
}

@(private)
uring_test_script: Uring_Test_Script

@(private)
uring_test_enter :: proc(fd: linux.Fd, to_submit: u32) -> (u32, linux.Errno) {
	s := &uring_test_script
	s.calls += 1
	if s.eintr > 0 {
		s.eintr -= 1
		return 0, .EINTR
	}
	if s.fail_after_accept && s.accepted > 0 { return 0, .EIO }
	if s.fatal != .NONE { return 0, s.fatal }
	if s.zero { return 0, nil }
	n := to_submit
	if s.cap != 0 && s.cap < n { n = s.cap }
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

// uring_test_run runs app with the native ring enabled and the enter seam installed. It holds the
// shared run lock, so no other test overlaps this runtime, and it restores the kernel enter afterwards.
@(private)
uring_test_run :: proc(app: proc() -> Error) -> Error {
	sync.mutex_lock(&run_lock)
	defer sync.mutex_unlock(&run_lock)
	uring_test_script = {}
	uring_enter = uring_test_enter
	defer uring_enter = uring_enter_kernel
	return run(app, Options{enable_uring = true})
}

@(private)
uring_native :: proc() -> bool {
	rt := pools_find(runtime_id())
	return rt != nil && rt.uring.available
}

@(private)
uring_test_open :: proc(dir: string) -> (File, Error) {
	return open_file(fmt.tprintf("%s/ring.bin", dir), {.Read, .Write, .Create, .Trunc})
}

@(private)
Uring_Write :: struct { f: ^File, p: []byte, offset: i64 }

@(private)
uring_test_write_child :: proc(a: Uring_Write) -> Transfer {
	return write_at(a.f, a.p, a.offset)
}

@(private)
uring_test_pattern :: proc(n: int, seed: u8) -> []byte {
	p := make([]byte, n, context.temp_allocator)
	for i in 0..<n { p[i] = seed + u8(i) }
	return p
}

@(private)
uring_test_expect_zero :: proc(f: ^File, offset: i64, n: int) -> Error {
	// Past end of file nothing was ever written, so EOF is the zero case. Every byte read must be zero.
	buf := make([]byte, n, context.temp_allocator)
	t := read_at(f, buf, offset)
	if t.err != .None && t.err != .EOF { return fail("read back region", t.err) }
	for b in buf[:t.n] { if b != 0 { return fail("region changed") } }
	return .None
}

@(private)
uring_test_expect_bytes :: proc(f: ^File, offset: i64, want: []byte) -> Error {
	buf := make([]byte, len(want), context.temp_allocator)
	t := read_at(f, buf, offset)
	if t.err != .None || t.n != len(want) { return fail("read back bytes", t.err) }
	for i in 0..<len(want) { if buf[i] != want[i] { return fail("byte mismatch") } }
	return .None
}

// The zero Ring uses the blocking fallback, and a native ring serves the same data. Close and
// re-init must create a fresh kernel ring. Setup denial is reported, not treated as success.
@(private)
uring_fallback_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/fallback.bin", dir)
	fd, errno := linux.open(fmt.ctprintf("%s", path), {.CREAT, .RDWR, .TRUNC}, {.IRUSR, .IWUSR})
	if errno != nil { return fail("open fallback file", .IO) }
	defer linux.close(fd)

	buffer := make([]u8, 16, context.temp_allocator)
	for i in 0..<len(buffer) { buffer[i] = u8(i + 1) }

	fallback: Ring
	n, err := ring_write(&fallback, fd, buffer, 0)
	if err != .None || n != len(buffer) { return fail("fallback write", err) }
	for i in 0..<len(buffer) { buffer[i] = 0 }
	n, err = ring_read(&fallback, fd, buffer, 0)
	if err != .None || n != len(buffer) { return fail("fallback read", err) }
	for i in 0..<len(buffer) { if int(buffer[i]) != i + 1 { return fail("fallback data") } }
	ring_close(&fallback)
	if _, err = ring_read(&fallback, fd, buffer, 0); err != .Closed { return fail("closed fallback ring") }

	native: Ring
	if err = ring_init(&native); err != .None {
		fmt.eprintfln("weave uring: native setup unavailable (%v), ring_read and ring_write use the blocking fallback", err)
		return .None
	}
	defer ring_close(&native)
	for i in 0..<len(buffer) { buffer[i] = u8(i + 1) }
	if n, err = ring_write(&native, fd, buffer, 16); err != .None || n != len(buffer) { return fail("native write", err) }
	for i in 0..<len(buffer) { buffer[i] = 0 }
	if n, err = ring_read(&native, fd, buffer, 16); err != .None || n != len(buffer) { return fail("native read", err) }
	for i in 0..<len(buffer) { if int(buffer[i]) != i + 1 { return fail("native data") } }
	ring_close(&native)
	// Close and reuse must create a fresh kernel ring and worker.
	if err = ring_init(&native); err != .None { return fail("re-init after close", err) }
	return .None
}

@(test)
uring_reads_native_or_fallback :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error { return in_temp_dir(uring_fallback_body) })
	testing.expect_value(t, err, Error.None)
}

// A refused fallback reports -1: with the only blocking worker held and its single queue slot
// taken, the fallback job never runs, so ring_read and ring_write return -1 with .Capacity,
// like every other refused ring_io path.
@(private)
uring_fallback_refused_body :: proc(dir: string) -> Error {
	path := fmt.tprintf("%s/refused.bin", dir)
	fd, errno := linux.open(fmt.ctprintf("%s", path), {.CREAT, .RDWR, .TRUNC}, {.IRUSR, .IWUSR})
	if errno != nil { return fail("open refused file", .IO) }
	defer linux.close(fd)

	hold: Pool_Test_Gate
	holder := async(pools_test_cancel_child, &hold)
	start_deadline := deadline_after(10 * time.Second)
	for sync.atomic_load(&hold.started) == 0 {
		if deadline_expired(start_deadline) {
			sync.atomic_store(&hold.release, 1)
			_, _ = await(holder)
			return fail("holder never started")
		}
		yield()
	}

	queued: Pool_Test_Gate
	queued_child := async(pools_test_cancel_child, &queued)
	// One teardown releases both gates before joining either child. The queued job cannot
	// start while the holder spins, so separate defers would deadlock in LIFO order.
	defer {
		sync.atomic_store(&hold.release, 1)
		sync.atomic_store(&queued.release, 1)
		_, _ = await(holder)
		_, _ = await(queued_child)
	}
	pool := pools_find(runtime_id())
	if pool == nil { return fail("find pools") }
	if _, ok := pools_test_wait_queued(&pool.blocking); !ok { return fail("queue fallback job") }

	fallback: Ring
	buffer := make([]byte, 8, context.temp_allocator)
	if n, err := ring_read(&fallback, fd, buffer, 0); err != .Capacity || n != -1 {
		return fail("refused fallback read", err)
	}
	if n, err := ring_write(&fallback, fd, buffer, 0); err != .Capacity || n != -1 {
		return fail("refused fallback write", err)
	}
	return .None
}

@(test)
uring_fallback_refused_reports_minus_one :: proc(t: ^testing.T) {
	test_in_dir(t, uring_fallback_refused_body, {blocking_workers = 1, pool_capacity = 1})
}

// Reads the kernel path without any fault. A native ring must use the kernel for each short op.
// Without native setup the ring falls back to the pool, and the test reports that.
@(private)
uring_short_ops_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)

	native := uring_native()
	if !native { fmt.eprintfln("weave uring: native io_uring unavailable, short ops use the blocking fallback") }
	p := []byte{1, 2, 3}
	if t := write_at(&f, p, 0); t.err != .None || t.n != 3 { return fail("short write", t.err) }
	if verr := uring_test_expect_bytes(&f, 0, p); verr != .None { return verr }

	s := &uring_test_script
	if native {
		if s.calls != 2 || s.accepted != 2 { return fail("short ops did not reach the kernel") }
	} else if s.calls != 0 {
		return fail("fallback reached the enter seam")
	}
	return .None
}

@(test)
uring_short_ops_reach_kernel_or_report_fallback :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_short_ops_body) })
	testing.expect_value(t, err, Error.None)
}

// A transient EINTR consumes nothing. The same entry is retried until the kernel accepts it.
@(private)
uring_eintr_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)
	if !uring_native() { return .None }

	s := &uring_test_script
	s.eintr = 3
	data := uring_test_pattern(16, 0x40)
	if t := write_at(&f, data, 0); t.err != .None || t.n != 16 { return fail("write after EINTR", t.err) }
	if s.calls != 4 || s.accepted != 1 { return fail("EINTR retry count") }
	return uring_test_expect_bytes(&f, 0, data)
}

@(test)
uring_eintr_is_retried :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_eintr_body) })
	testing.expect_value(t, err, Error.None)
}

// A refused entry fails with the error. Its SQE is withdrawn, so a later successful op must not
// replay the refused write into the region the caller already gave up.
@(private)
uring_refused_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)
	if !uring_native() { return .None }

	s := &uring_test_script
	s.fatal = .EINVAL
	data := uring_test_pattern(16, 0x10)
	if t := write_at(&f, data, 0); t.err != .IO || t.n != 0 { return fail("refused write", t.err) }

	s.fatal = .NONE
	tail := []byte{9, 9, 9, 9}
	if t := write_at(&f, tail, 32); t.err != .None || t.n != 4 { return fail("write after refusal", t.err) }
	if s.accepted != 1 { return fail("refused entry reached the kernel") }
	return uring_test_expect_zero(&f, 0, 16)
}

@(test)
uring_refused_entry_fails_and_never_replays :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_refused_body) })
	testing.expect_value(t, err, Error.None)
}

// Zero progress from the kernel is retried a bounded number of times, then fails. It never blocks the worker.
@(private)
uring_zero_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)
	if !uring_native() { return .None }

	s := &uring_test_script
	s.zero = true
	data := uring_test_pattern(16, 0x20)
	if t := write_at(&f, data, 0); t.err != .IO || t.n != 0 { return fail("zero progress", t.err) }
	if s.calls != URING_ENTER_RETRY_LIMIT + 1 { return fail("zero progress retry bound") }
	s.zero = false
	return uring_test_expect_zero(&f, 0, 16)
}

@(test)
uring_zero_progress_is_bounded :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_zero_body) })
	testing.expect_value(t, err, Error.None)
}

// Persistent EAGAIN exhausts the bounded retries and reports .Busy. Nothing is accepted.
@(private)
uring_eagain_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)
	if !uring_native() { return .None }

	s := &uring_test_script
	s.fatal = .EAGAIN
	data := uring_test_pattern(16, 0x30)
	if t := write_at(&f, data, 0); t.err != .Busy || t.n != 0 { return fail("persistent EAGAIN", t.err) }
	if s.accepted != 0 { return fail("EAGAIN accepted an entry") }
	return .None
}

@(test)
uring_persistent_eagain_reports_busy :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_eagain_body) })
	testing.expect_value(t, err, Error.None)
}

// Two ops are queued at once. The kernel accepts one, and then refuses the rest. Exactly one op
// succeeds with its data written. The refused op fails, and its region must stay untouched.
@(private)
uring_partial_body :: proc(dir: string) -> Error {
	f1, e1 := open_file(fmt.tprintf("%s/ring.bin", dir), {.Read, .Write, .Create, .Trunc})
	if e1 != .None { return fail("open first", e1) }
	defer file_test_close(&f1)
	f2, e2 := open_file(fmt.tprintf("%s/ring.bin", dir), {.Read, .Write})
	if e2 != .None { return fail("open second", e2) }
	defer file_test_close(&f2)
	if !uring_native() { return .None }

	s := &uring_test_script
	s.cap = 1
	s.fail_after_accept = true
	a := async(uring_test_write_child, Uring_Write{f = &f1, p = uring_test_pattern(8, 0x50), offset = 0})
	b := async(uring_test_write_child, Uring_Write{f = &f2, p = uring_test_pattern(8, 0x60), offset = 8})
	ta, ea := await(a)
	tb, eb := await(b)
	if ea != .None || eb != .None { return fail("await partial writes") }

	won, lost := 0, 0
	if ta.err == .None && ta.n == 8 { won += 1 } else if ta.err == .IO && ta.n == 0 { lost += 1 }
	if tb.err == .None && tb.n == 8 { won += 1 } else if tb.err == .IO && tb.n == 0 { lost += 1 }
	if won != 1 || lost != 1 { return fail("partial accept outcome") }
	// The fault applies only to the writes above. Clear it before the read-back.
	s.cap = 0
	s.fail_after_accept = false

	if ta.err == .None {
		if err := uring_test_expect_bytes(&f1, 0, uring_test_pattern(8, 0x50)); err != .None { return err }
		return uring_test_expect_zero(&f1, 8, 8)
	}
	if err := uring_test_expect_zero(&f1, 0, 8); err != .None { return err }
	return uring_test_expect_bytes(&f1, 8, uring_test_pattern(8, 0x60))
}

@(test)
uring_partial_accept_fails_only_the_unaccepted :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_partial_body) })
	testing.expect_value(t, err, Error.None)
}

// Cancellation after acceptance. The kernel has the entry and its completion is undelivered when the
// caller is cancelled. The caller must wait for the completion, keep the count, and then report .Cancelled.
@(private)
uring_cancel_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)
	if !uring_native() { return .None }

	s := &uring_test_script
	s.hold = true
	data := uring_test_pattern(16, 0x70)
	fut := async(uring_test_write_child, Uring_Write{f = &f, p = data, offset = 0})
	for sync.atomic_load(&s.in_kernel) == 0 { _ = sleep(time.Millisecond) }
	cerr := cancel(fut)
	sync.atomic_store(&s.release, 1)
	if cerr != .None { return fail("cancel accepted op", cerr) }
	t, werr := await(fut)
	if werr != .None || t.n != 16 || t.err != .Cancelled { return fail("cancelled accepted op", t.err) }
	return uring_test_expect_bytes(&f, 0, data)
}

@(test)
uring_cancel_after_accept_keeps_count :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_cancel_body) })
	testing.expect_value(t, err, Error.None)
}

// A pipe has no offset, so positional I/O on it fails at once with .Unsupported. It never reaches the
// ring, and it never blocks, even when the ring is enabled.
@(private)
uring_pipe_body :: proc() -> Error {
	r, w, perr := os.pipe()
	if perr != nil { return fail("pipe", .IO) }
	rf := File{handle = r}
	wf := File{handle = w}
	defer file_test_close(&rf)
	defer file_test_close(&wf)

	buf := make([]byte, 8, context.temp_allocator)
	if t := read_at(&rf, buf, 0); t.err != .Unsupported || t.n != 0 { return fail("pipe read_at", t.err) }
	if t := write_at(&wf, buf, 0); t.err != .Unsupported || t.n != 0 { return fail("pipe write_at", t.err) }
	if uring_test_script.calls != 0 { return fail("pipe reached the ring") }
	return .None
}

@(test)
uring_pipe_positional_is_refused_promptly :: proc(t: ^testing.T) {
	err := uring_test_run(uring_pipe_body)
	testing.expect_value(t, err, Error.None)
}

// A read whose deadline passes while its request is still queued behind a held submission is failed by
// the ring worker before the kernel sees it. Its buffer stays untouched. The accepted write drains.
Uring_Read :: struct { f: ^File, p: []byte, offset: i64, deadline: i64 }

@(private)
uring_test_read_child :: proc(a: Uring_Read) -> Transfer {
	return read_at_until(a.f, a.p, a.offset, a.deadline)
}

@(private)
uring_deadline_body :: proc(dir: string) -> Error {
	f, err := uring_test_open(dir)
	if err != .None { return fail("open", err) }
	defer file_test_close(&f)

	// An expired deadline is refused before the ring is involved.
	calls := uring_test_script.calls
	buf := make([]byte, 8, context.temp_allocator)
	if r := read_at_until(&f, buf, 0, deadline_now_ns() - 1); r.n != 0 || r.err != .Deadline { return fail("expired ring read", r.err) }
	if uring_test_script.calls != calls { return fail("expired ring read reached the ring") }
	if !uring_native() { return .None }

	known := uring_test_pattern(16, 0x5A)
	if w := write_at(&f, known, 100); w.err != .None || w.n != len(known) { return fail("seed write", w.err) }

	s := &uring_test_script
	s.hold = true
	data := uring_test_pattern(16, 0x70)
	held := async(uring_test_write_child, Uring_Write{f = &f, p = data, offset = 0})
	for sync.atomic_load(&s.in_kernel) == 0 { _ = sleep(time.Millisecond) }

	// A second descriptor: one File allows one operation at a time, and the held write owns the first.
	g, gerr := open_file(fmt.tprintf("%s/ring.bin", dir))
	if gerr != .None { return fail("open second descriptor", gerr) }
	defer file_test_close(&g)

	queued_buf := make([]byte, 16, context.temp_allocator)
	for i in 0..<len(queued_buf) { queued_buf[i] = 0xEE }
	queued := async(uring_test_read_child, Uring_Read{f = &g, p = queued_buf, offset = 100, deadline = deadline_after(10 * time.Millisecond)})
	if err = sleep(40 * time.Millisecond); err != .None { return fail("sleep past queued deadline", err) }
	sync.atomic_store(&s.release, 1)

	qt, qerr := await(queued)
	if qerr != .None || qt.n != 0 || qt.err != .Deadline { return fail("queued read past its deadline", qt.err) }
	for b in queued_buf { if b != 0xEE { return fail("expired queued read touched its buffer") } }

	ht, herr := await(held)
	if herr != .None || ht.n != len(data) || ht.err != .None { return fail("accepted write drained", ht.err) }
	return uring_test_expect_bytes(&f, 0, data)
}

@(test)
uring_queued_request_expires_before_kernel :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error { return in_temp_dir(uring_deadline_body) })
	testing.expect_value(t, err, Error.None)
}

@(test)
uring_disjoint_range_waves :: proc(t: ^testing.T) {
	testing.expect_value(t,uring_test_run(proc()->Error{
		return in_temp_dir(proc(dir:string)->Error{
			f,e:=uring_test_open(dir)
			if e!=.None {return e}
			defer close_file_cleanup(&f)
			src:[64]byte
			for &v,i in src {v=byte(i+1)}
			if write_at(&f,src[:],0).err!=.None {return .IO}
			dst:[40]byte
			req:[40]File_Range
			res:[40]Transfer
			for &q,i in req {q={dst[i:i+1],i64(63-i)}}
			req[38].offset=90
			req[39].offset=-1
			uring_test_script.calls=0
			n,err:=read_ranges_concurrent_at(&f,req[:],res[:])
			if err!=.None || n!=40 || res[38].err!=.EOF || res[39].err!=.Invalid {return .Invalid}
			for v,i in dst[:38] {if v!=byte(64-i) || res[i].n!=1 || res[i].err!=.None {return .Invalid}}
			if !uring_native() {return .None}
			if uring_test_script.calls>=39 {return .Invalid}
			uring_test_script.cap=1
			uring_test_script.accepted=0
			uring_test_script.fail_after_accept=true
			n,err=read_ranges_concurrent_at(&f,req[:5],res[:])
			if n!=5 || err!=.None || res[0].n!=1 {return .Invalid}
			for x in res[1:5] {if x.err!=.IO || x.n!=0 {return .Invalid}}
			return .None
		})
	}), Error.None)
}

// A wave can exceed the kernel SQ size. Later ranges may also overwrite
// earlier destinations, but only after the earlier reads have drained.
@(test)
uring_small_queue_and_overlapping_ranges :: proc(t: ^testing.T) {
	err := uring_test_run(proc() -> Error {
		return in_temp_dir(proc(dir: string) -> Error {
			f := uring_test_open(dir) or_return
			defer close_file_cleanup(&f)
			src := uring_test_pattern(32, 10)
			write_at(&f, src, 0).err or_return
			r: Ring
			if e := ring_init(&r, 4); e != .None {
				if e == .Unsupported { return .None }
				return e
			}
			defer ring_close(&r)
			dst: [16]byte
			req: [18]File_Range
			results: [18]Transfer
			for _, i in dst { req[i] = {dst[i:i+1], i64(i)} }
			req[16] = {dst[2:5], 20}
			req[17] = {dst[4:6], 30}
			n := ring_read_ranges(&r, {handle = f.handle, ranges = req[:], results = results[:], rt = tls_runtime, slot = tls_task}) or_return
			if n != len(req) { return .Invalid }
			for res, i in results {
				if res.err != .None || res.n != len(req[i].buffer) { return .IO }
			}
			copy(src[2:5], src[20:23])
			copy(src[4:6], src[30:32])
			for b, i in dst { if b != src[i] { return .Invalid } }
			return .None
		})
	})
	testing.expect_value(t, err, Error.None)
}
