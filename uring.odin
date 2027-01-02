#+build linux

package weave

// Linux io_uring ring. This file is compiled only for Linux by its file name. Windows has no ring:
// enable_uring is ignored there and positional I/O uses the blocking pool.

import "base:runtime"
import "core:log"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import "core:sys/linux"
import "core:sys/linux/uring"

URING_MAX_OUTSTANDING :: 32

// URING_ENTER_RETRY_LIMIT bounds the consecutive enter calls that make no progress. EINTR retries at
// once. EAGAIN, EBUSY and zero progress wait URING_ENTER_RETRY_DELAY between attempts. Past the limit,
// the entries the kernel has not accepted fail.
URING_ENTER_RETRY_LIMIT :: 64
URING_ENTER_RETRY_DELAY :: 1 * time.Millisecond

Uring_Kind :: enum { Read, Write }
Uring_Request :: struct {
	batch_leader, batch_left: int, // one-based slot, remaining requests on that slot
	used, queued, submitted: bool,
	kind: Uring_Kind,
	fd: linux.Fd,
	buffer: []u8,
	offset: i64,
	count: int,
	error: Error,
	wait: Wait_Token,
	deadline_ns: i64, // absolute, deadline_now_ns clock; 0 = none
	done: bool,
}

// Ring owns its kernel ring and dispatcher thread. Buffers remain borrowed until
// read/write returns. A request is either accepted by the kernel, in which case its completion is
// drained before the caller regains the buffer, or refused, in which case it fails and the kernel
// never sees it.
Ring :: struct {
	lock: sync.Mutex,
	notify: linux.Fd,
	kernel: uring.Ring,
	worker: ^thread.Thread,
	requests: [URING_MAX_OUTSTANDING]Uring_Request,
	active: int,
	available, closing, closed: bool,
	logger: runtime.Logger,
}

uring_result :: struct { count: int, error: Error }

// Uring_Enter_Proc asks the kernel to consume up to to_submit prepared entries. It returns how many
// entries the kernel accepted. On error the kernel accepted none of them. Tests replace the seam
// `uring_enter` to inject failures.
Uring_Enter_Proc :: proc(fd: linux.Fd, to_submit: u32) -> (accepted: u32, err: linux.Errno)

uring_enter_kernel :: proc(fd: linux.Fd, to_submit: u32) -> (accepted: u32, err: linux.Errno) {
	n, errno := linux.io_uring_enter(fd, to_submit, 0, {}, nil)
	if errno != nil { return 0, errno }
	return u32(n), nil
}

@(private) uring_enter: Uring_Enter_Proc = uring_enter_kernel

uring_errno :: proc(err: linux.Errno) -> Error {
	if err == nil { return .None }
	return .IO
}

uring_read_blocking :: proc(arg: struct { fd: linux.Fd, buffer: []u8, offset: i64 }) -> uring_result {
	n, err := linux.pread(arg.fd, arg.buffer, arg.offset)
	return uring_result{n, uring_errno(err)}
}
uring_write_blocking :: proc(arg: struct { fd: linux.Fd, buffer: []u8, offset: i64 }) -> uring_result {
	n, err := linux.pwrite(arg.fd, arg.buffer, arg.offset)
	return uring_result{n, uring_errno(err)}
}

// A zero Ring is a usable blocking-pool backend. If setup returns .Unsupported,
// ring_read and ring_write continue to work through blocking. Close prevents later calls.
ring_init :: proc(r: ^Ring, entries: u32 = URING_MAX_OUTSTANDING) -> Error {
	if entries == 0 || entries > URING_MAX_OUTSTANDING || (entries & (entries-1)) != 0 {
		log.debugf("weave/uring: invalid entries=%d", entries)
		return .Invalid
	}
	if r.worker != nil && !r.closed {
		log.debug("weave/uring: ring_init called on active ring")
		return .Busy
	}
	r^ = Ring{notify = -1, logger = context.logger}
	params := uring.DEFAULT_PARAMS
	if err := uring.init(&r.kernel, &params, entries); err != nil {
		log.debugf("weave/uring: uring.init failed (entries=%d): %v", entries, err)
		return .Unsupported
	}
	notify, notify_err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if notify_err != nil {
		log.debugf("weave/uring: eventfd failed: %v", notify_err)
		uring.destroy(&r.kernel)
		return .Unsupported
	}
	r.notify = notify
	r.available = true
	r.worker = thread.create_and_start_with_poly_data(r, ring_worker, name = "weave-uring")
	if r.worker == nil {
		log.error("weave/uring: failed to create worker thread")
		linux.close(r.notify)
		r.notify = -1
		uring.destroy(&r.kernel)
		r.available = false
		return .Out_Of_Memory
	}
	log.debugf("weave/uring: initialized (entries=%d)", entries)
	return .None
}

ring_wake_fd :: proc(fd: linux.Fd) {
	value: u64 = 1
	buf := (cast([^]u8)&value)[:size_of(value)]
	_, _ = linux.write(fd, buf)
}

@(private) ring_complete_locked :: proc(r: ^Ring, q: ^Uring_Request, count: int, err: Error) -> Wait_Token {
	q.count, q.error, q.queued, q.submitted, q.done = count, err, false, false, true
	return ring_finish_locked(r, q)
}

@(private) ring_wake_waits :: proc(waits: []Wait_Token) {
	for w in waits {
		if w.task.slot != 0 { _ = wait_wake(w, .None) }
	}
}

// ring_expire_locked fails every queued request whose deadline has passed. It runs before any entry
// is prepared, so an expired request never reaches the kernel. Its waiter is collected here and woken
// by the caller after r.lock is released. Accepted requests are not touched: they always drain.
ring_expire_locked :: proc(r: ^Ring, waits: ^[URING_MAX_OUTSTANDING]Wait_Token) -> int {
	now := deadline_now_ns()
	n := 0
	for &q in r.requests {
		if !q.used || !q.queued || q.deadline_ns == 0 || q.deadline_ns > now { continue }
		waits[n] = ring_complete_locked(r, &q, -1, .Deadline)
		n += 1
	}
	return n
}

// ring_next_deadline_locked returns the earliest deadline among queued requests, or 0 when none has one.
ring_next_deadline_locked :: proc(r: ^Ring) -> i64 {
	next: i64
	for i in 0..<len(r.requests) {
		q := &r.requests[i]
		if q.used && q.queued && q.deadline_ns != 0 && (next == 0 || q.deadline_ns < next) { next = q.deadline_ns }
	}
	return next
}

// ring_poll_timeout converts the earliest queued deadline into a poll timeout in milliseconds, rounded
// up so the sweep runs no earlier than the deadline. Zero means no queued request has a deadline.
ring_poll_timeout :: proc(next_ns: i64) -> i32 {
	if next_ns == 0 { return -1 }
	remain := next_ns - deadline_now_ns()
	if remain <= 0 { return 0 }
	ms := (remain + 999_999) / 1_000_000
	if ms > i64(max(i32)) { return max(i32) }
	return i32(ms)
}

// ring_worker is the only thread that touches the kernel ring. Each pass fails any expired queued
// request, prepares the rest, hands them to the kernel, and then waits for completions or the next
// queued deadline. Nothing is marked submitted until the kernel has accepted it.
ring_worker :: proc(r: ^Ring) {
	context.logger = r.logger
	log.debug("weave/uring: worker started")
	defer log.debug("weave/uring: worker stopped")
	for {
		batch: [URING_MAX_OUTSTANDING]int
		batch_n := 0
		queued := false
		wakes: [URING_MAX_OUTSTANDING]Wait_Token
		sync.lock(&r.lock)
		wake_count := ring_expire_locked(r, &wakes)
		for i in 0..<len(r.requests) {
			q := &r.requests[i]
			if !q.used || !q.queued { continue }
			// Reserve a completion slot per in-flight operation. A small ring
			// may fill its CQ before the entire caller wave has been submitted.
			if r.active + batch_n >= len(r.kernel.cq.cqes) {
				queued = true
				break
			}
			ok: bool
			if q.kind == .Read { _, ok = uring.read(&r.kernel, u64(i+1), q.fd, q.buffer, u64(q.offset)) }
			else { _, ok = uring.write(&r.kernel, u64(i+1), q.fd, q.buffer, u64(q.offset)) }
			if !ok {
				// Retry once the prepared batch is submitted or a completion frees space.
				if r.active > 0 || batch_n > 0 { queued = true; break }
				wakes[wake_count] = ring_complete_locked(r, q, -1, .Capacity)
				wake_count += 1
				continue
			}
			q.queued = false
			batch[batch_n] = i
			batch_n += 1
		}
		stopping := r.closing && r.active == 0 && !queued && batch_n == 0
		sync.unlock(&r.lock)
		ring_wake_waits(wakes[:wake_count])
		if stopping { break }

		if batch_n > 0 {
			ring_submit_batch(r, batch[:batch_n])
			// The kernel took the entries it accepted, so the ring has room for the rest.
			if queued { continue }
		}

		sync.lock(&r.lock)
		next := ring_next_deadline_locked(r)
		sync.unlock(&r.lock)
		fds := [2]linux.Poll_Fd{{fd = r.kernel.fd, events = {.IN}}, {fd = r.notify, events = {.IN}}}
		_, poll_err := linux.poll(fds[:], ring_poll_timeout(next))
		if poll_err != nil {
			// EINTR is the normal case. Any other error must not spin, so back off.
			if poll_err != .EINTR {
				log.warnf("weave/uring: poll failed: %v; backing off", poll_err)
				time.sleep(URING_ENTER_RETRY_DELAY)
			}
			continue
		}
		if fds[1].revents != {} {
			value: u64
			buf := (cast([^]u8)&value)[:size_of(value)]
			_, _ = linux.read(r.notify, buf)
		}
		if fds[0].revents != {} { ring_reap(r) }
	}
	uring.destroy(&r.kernel)
	sync.lock(&r.lock)
	notify := r.notify
	r.notify = -1
	r.available = false
	sync.unlock(&r.lock)
	linux.close(notify)
}

// ring_submit_batch hands the prepared entries to the kernel until each one is accepted or the
// kernel refuses the rest. An accepted entry becomes active. Its completion is drained by ring_reap
// before the caller regains its buffer. A refused entry is withdrawn from the submission queue, so the
// kernel can never run it later, and it fails. Only the caller that queued it sees that failure.
ring_submit_batch :: proc(r: ^Ring, batch: []int) {
	accepted := 0
	stalls := 0
	failure := Error.None
	for accepted < len(batch) {
		// flush_sq publishes every prepared entry. Entries from a partial accept stay in the ring
		// and are counted again here, so the resubmission covers exactly the unaccepted ones.
		pending := int(uring.flush_sq(&r.kernel))
		if pending == 0 { break }
		n, err := uring_enter(r.kernel.fd, u32(pending))
		if err == nil && n > 0 {
			// The kernel never accepts more than it was asked for. Clamp anyway, so a bad count cannot index past the batch.
			take := min(int(n), len(batch) - accepted)
			ring_mark_accepted(r, batch[accepted:accepted+take])
			accepted += take
			stalls = 0
			continue
		}
		stalls += 1
		retryable := err == nil || err == .EINTR || err == .EAGAIN || err == .EBUSY
		if !retryable || stalls > URING_ENTER_RETRY_LIMIT {
			failure = enter_error(err)
			log.warnf("weave/uring: submit aborted (accepted=%d/%d stalls=%d errno=%v err=%v)",
				accepted, len(batch), stalls, err, failure)
			break
		}
		// EAGAIN and EBUSY mean the kernel is out of completion space. Reap what is ready first.
		if err == .EAGAIN || err == .EBUSY { ring_reap(r) }
		if err != .EINTR { time.sleep(URING_ENTER_RETRY_DELAY) }
	}
	if accepted < len(batch) {
		ring_withdraw(r)
		if failure == .None { failure = .IO }
		ring_fail_refused(r, batch[accepted:], failure)
	}
}

enter_error :: proc(err: linux.Errno) -> Error {
	#partial switch err {
	case .EAGAIN, .EBUSY: return .Busy
	case .ENOMEM:         return .Out_Of_Memory
	}
	return .IO
}

ring_mark_accepted :: proc(r: ^Ring, idxs: []int) {
	sync.lock(&r.lock)
	for idx in idxs {
		r.requests[idx].submitted = true
		r.active += 1
	}
	sync.unlock(&r.lock)
}

// ring_withdraw removes every unconsumed submission entry. The kernel consumes entries in order, so the
// shared head marks the first entry it did not accept. Resetting the tail to it leaves nothing for the kernel to run.
ring_withdraw :: proc(r: ^Ring) {
	sq := &r.kernel.sq
	head := sync.atomic_load_explicit(sq.head, .Acquire)
	sq.sqe_head = head
	sq.sqe_tail = head
	sync.atomic_store_explicit(sq.tail, head, .Release)
}

ring_fail_refused :: proc(r: ^Ring, idxs: []int, err: Error) {
	waits: [URING_MAX_OUTSTANDING]Wait_Token
	n := 0
	sync.lock(&r.lock)
	for idx in idxs {
		waits[n] = ring_complete_locked(r, &r.requests[idx], -1, err)
		n += 1
	}
	sync.unlock(&r.lock)
	ring_wake_waits(waits[:n])
}

// ring_reap copies the ready completions and delivers each accepted request's result.
ring_reap :: proc(r: ^Ring) {
	cqes: [URING_MAX_OUTSTANDING]linux.IO_Uring_CQE
	waits: [URING_MAX_OUTSTANDING]Wait_Token
	n := uring.copy_cqes_ready(&r.kernel, cqes[:])
	if n == 0 { return }
	w_n := 0
	sync.lock(&r.lock)
	for cqe in cqes[:n] {
		idx := int(cqe.user_data)-1
		if idx < 0 || idx >= len(r.requests) { continue }
		q := &r.requests[idx]
		if !q.used || !q.submitted { continue }
		r.active -= 1
		count, err := int(cqe.res), Error.None
		if cqe.res < 0 { count, err = -1, .IO }
		waits[w_n] = ring_complete_locked(r, q, count, err)
		w_n += 1
	}
	sync.unlock(&r.lock)
	if w_n > 0 {
		for cqe in cqes[:n] {
			if cqe.res < 0 {
				log.debugf("weave/uring: cqe error user_data=%d errno=%v", cqe.user_data, linux.Errno(-cqe.res))
			}
		}
	}
	ring_wake_waits(waits[:w_n])
}

ring_close :: proc(r: ^Ring) {
	if r == nil { return }
	sync.lock(&r.lock)
	if r.closed || r.closing { sync.unlock(&r.lock); return }
	r.closing = true
	available, worker, notify := r.available, r.worker, r.notify
	if available { ring_wake_fd(notify) }
	sync.unlock(&r.lock)
	if worker != nil { thread.join(worker); thread.destroy(worker) }
	sync.lock(&r.lock)
	r.worker = nil
	r.closed = true
	sync.unlock(&r.lock)
	if available || worker != nil { log.debug("weave/uring: closed") }
}

// Cancellation semantics. A request is either refused before it is queued (a cancelled caller gets .Cancelled and
// no I/O), or accepted and then run to completion. A cancellation that arrives while an accepted request runs
// is reported only after its completion, and the transferred count stands. ring_close drains queued and accepted
// requests and then returns. Refused requests fail with the reason.
ring_io :: proc(
	r: ^Ring, kind: Uring_Kind, fd: linux.Fd, buffer: []u8, offset: i64, explicit_deadline_ns: i64,
) -> (int, Error) {
	deadline_ns := call_deadline(explicit_deadline_ns)
	if offset < 0 || len(buffer) > int(u32(0xFFFF_FFFF)) { return -1, .Invalid }
	if err := check_cancel(); err != .None { return -1, err }
	if deadline_expired(deadline_ns) { return -1, .Deadline }
	sync.lock(&r.lock)
	closed, available := r.closed || r.closing, r.available
	sync.unlock(&r.lock)
	if closed { return -1, .Closed }
	if !available {
		log.debugf("weave/uring: unavailable, falling back to blocking pool (kind=%v offset=%d len=%d)",
			kind, offset, len(buffer))
		arg := struct { fd: linux.Fd, buffer: []u8, offset: i64 }{fd, buffer, offset}
		result: uring_result
		err: Error
		ran: bool
		if kind == .Read { result, err, ran = blocking_until_outcome(uring_read_blocking, arg, deadline_ns) }
		else { result, err, ran = blocking_until_outcome(uring_write_blocking, arg, deadline_ns) }
		if !ran { return -1, err }
		if result.error != .None { return result.count, result.error }
		if err != .None { return result.count, err }
		return result.count, .None
	}
	// A single operation uses the same completion ownership as a wave.
	req := [1]File_Range{{buffer, offset}}
	out := [1]Transfer{{n = -1}}
	_, stop := ring_wave(r, fd, kind, req[:], out[:], deadline_ns)
	t := out[0]
	if t.err != .None { return t.n, t.err }
	if stop != .None { return t.n, stop }
	return t.n, io_worker_stop(tls_runtime, tls_task, deadline_ns)
}

ring_read :: proc(r: ^Ring, fd: linux.Fd, buffer: []u8, offset: i64) -> (int, Error) {
	return ring_io(r, .Read, fd, buffer, offset, 0)
}
ring_write :: proc(r: ^Ring, fd: linux.Fd, buffer: []u8, offset: i64) -> (int, Error) {
	return ring_io(r, .Write, fd, buffer, offset, 0)
}

// ring_read_until and ring_write_until take an absolute deadline (deadline_now_ns clock, 0 = none).
// A request whose deadline passes before the kernel accepts it fails with .Deadline and never reaches
// the kernel. An accepted request drains, and its count stands alongside .Deadline if the deadline
// passed while it ran.
ring_read_until :: proc(r: ^Ring, fd: linux.Fd, buffer: []u8, offset: i64, deadline_ns: i64) -> (int, Error) {
	return ring_io(r, .Read, fd, buffer, offset, deadline_ns)
}
ring_write_until :: proc(r: ^Ring, fd: linux.Fd, buffer: []u8, offset: i64, deadline_ns: i64) -> (int, Error) {
	return ring_io(r, .Write, fd, buffer, offset, deadline_ns)
}

// file_transfer_ring moves a regular file's positional transfer through the ring, one request per
// chunk until the whole buffer is done. Only regular files reach it; see file_transfer.
@(private) file_transfer_ring :: proc(r: ^Ring, a: Transfer_Args, deadline_ns: i64) -> Transfer {
	fd := linux.Fd(os.fd(a.handle))
	kind := Uring_Kind.Write if a.write else Uring_Kind.Read
	total := 0
	for total < len(a.p) {
		n, err := ring_io(r, kind, fd, a.p[total:], a.offset+i64(total), deadline_ns)
		total += max(n, 0)
		if err != .None { return {total, err} }
		if n == 0 { return {total, .IO if a.write else .EOF} }
	}
	return {n = total, err = check_cancel()}
}

// All terminal paths, including expiry and refused submissions, arrive
// here under the ring lock. Only the last one returns a wake token.
@(private) ring_finish_locked :: proc(r: ^Ring,q: ^Uring_Request) -> Wait_Token {
	if q.batch_leader == 0 { return q.wait }
	leader := &r.requests[q.batch_leader-1]
	leader.batch_left -= 1
	if leader.batch_left != 0 {return {}}
	return leader.wait
}

@(private) RING_WAVE_SIZE :: 16

// Reserve a prefix in one transaction. All members share a waiter and only
// the last completion may return the caller's borrowed buffers.
@(private)
ring_wave :: proc(
	r: ^Ring, fd: linux.Fd, kind: Uring_Kind, requests: []File_Range, out: []Transfer, deadline: i64,
) -> (n: int, err: Error) {
	wait := wait_begin(current_task(), false, .File_IO) or_return
	defer if n == 0 { wait_abort(wait) }
	slots: [RING_WAVE_SIZE]int
	{
		defer if err == .Capacity {
			log.debugf("weave/uring: request ring full (kind=%v len=%d)", kind, len(requests))
		}
		sync.guard(&r.lock)
		if r.closed || r.closing { return 0, .Closed }
		for &q, i in r.requests {
			if q.used { continue }
			slots[n] = i
			req := requests[n]
			q = {
				used = true, queued = true, kind = kind, fd = fd, wait = wait,
				buffer = req.buffer, offset = req.offset, deadline_ns = deadline, batch_leader = slots[0]+1,
			}
			n += 1
			if n == len(requests) || n == len(slots) { break }
		}
		if n == 0 { return 0, .Capacity }
		r.requests[slots[0]].batch_left = n
		ring_wake_fd(r.notify)
	}
	err = wait_park(wait, interruptible = false)
	// Even an unexpected park error must drain accepted operations.
	sync.guard(&r.lock)
	for r.requests[slots[0]].batch_left != 0 {
		sync.unlock(&r.lock)
		sync.cpu_relax()
		sync.lock(&r.lock)
	}
	for slot, i in slots[:n] {
		q := &r.requests[slot]
		out[i] = {q.count, q.error}
		q^ = {}
	}
	return
}

@(private) valid_ring_range :: proc(req: File_Range) -> bool {
	return len(req.buffer) <= int(max(i32)) && req.offset >= 0 && req.offset <= max(i64)-i64(len(req.buffer))
}

// Overlapping destinations must remain in input order. End this wave at
// the first alias, leaving that request for the next wave.
@(private) independent_prefix :: proc(ranges: []File_Range) -> int {
	for req, i in ranges {
		if i == RING_WAVE_SIZE || len(req.buffer) == 0 || !valid_ring_range(req) { return i }
		a := uintptr(raw_data(req.buffer))
		for prior in ranges[:i] {
			b := uintptr(raw_data(prior.buffer))
			if a < b+uintptr(len(prior.buffer)) && b < a+uintptr(len(req.buffer)) { return i }
		}
	}
	return len(ranges)
}

@(private) ring_read_ranges :: proc(r: ^Ring, j: File_Ranges_Job) -> (completed: int, err: Error) {
	fd := linux.Fd(os.fd(j.handle))
	for completed < len(j.ranges) {
		io_worker_stop(j.rt, j.slot, j.deadline) or_return
		reqs, out := j.ranges[completed:], j.results[completed:]
		n := independent_prefix(reqs)
		if n == 0 {
			out[0] = {err = .None if valid_ring_range(reqs[0]) else .Invalid}
			completed += 1
			continue
		}
		count, stop := ring_wave(r, fd, .Read, reqs[:n], out, j.deadline)
		for &t, i in out[:count] {
			t.n = max(0, t.n)
			if t.err == .None && t.n < len(reqs[i].buffer) { t.err = .EOF }
			if t.err == .Deadline { stop = .Deadline }
		}
		completed += count
		if stop != .None { return completed, stop }
	}
	return completed, io_worker_stop(j.rt, j.slot, j.deadline)
}
