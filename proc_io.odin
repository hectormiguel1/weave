#+build linux, darwin

package weave

// Anonymous byte streams and subprocess capture for POSIX (Linux and Darwin). Every
// endpoint is nonblocking at the kernel boundary and waits yield through Weave, so a
// full or empty stream cannot pin a worker. Nothing here installs or alters process
// signal handlers.
//
// The logic is shared. Each kernel call it needs (socket pair, capture pipe, read,
// send, close) lives in proc_io_linux.odin or proc_io_darwin.odin, which also declare
// Native_Fd and map errno values onto Pio_Status.

import "core:log"
import "core:os"
import "core:sync"
import "core:time"

// Pio_Status classifies one kernel read or send for the loops below.
Pio_Status :: enum { None, Would_Block, Interrupted, Closed, Failed }

// A successful endpoint owns one descriptor; do not copy it after use.
Pipe_Reader :: struct { fd: Native_Fd, open: bool, socket_pair: bool, state: Pipe_State }
Pipe_Writer :: struct { fd: Native_Fd, open: bool, state: Pipe_State }

@(private) Pipe_State :: struct { mu: sync.Mutex, busy: bool, reactor: ^Net_Runtime, generation: u64 }

// Borrow a reactor slot only while parked. Hold the endpoint lock across
// nonblocking syscalls and registration, never across a fiber suspension.
// Closing removes the interest and invalidates the generation before close.
@(private) pipe_untrack :: proc(s: ^Pipe_State, fd: Native_Fd) {
	r := s.reactor
	if r == nil { return }
	_net_retire(r, fd, s.generation, false)
	s.reactor, s.generation = nil, 0
}

// Give a runnable peer one turn before registering. A second miss goes
// through the reactor even if unrelated runnable tasks keep yielding.
// The busy bit stays set, but a concurrent close may retire the descriptor.
@(private) pipe_retry :: proc(s: ^Pipe_State, deadline: i64) -> bool {
	// With multiple workers the producer may already be running elsewhere.
	// Keep the immediate reactor path and avoid probing the scheduler queue.
	if tls_runtime == nil || len(tls_runtime.workers) != 1 || deadline_expired(deadline) { return false }
	sync.unlock(&s.mu)
	switched := scheduler_yield(true)
	sync.lock(&s.mu)
	return switched
}

// Called and returned with s.mu held. On a full socket table, retain the
// old bounded timer fallback so pipe progress never needs a spare slot.
@(private) pipe_wait :: proc(s: ^Pipe_State, fd: Native_Fd, read: bool, deadline: i64) -> Error {
	if deadline_expired(deadline) { return .Deadline }
	r := _net_scope(runtime_id()) or_return
	gen, tracked := _net_track(r, fd)
	if tracked == .Capacity {
		delay := time.Millisecond
		if deadline != 0 { delay = min(delay, time.Duration(deadline-deadline_now_ns())) }
		if delay <= 0 { return .Deadline }
		sync.unlock(&s.mu)
		log.warn("weave/pipe: socket table full; falling back to 1ms timer poll")
		e := sleep(delay)
		sync.lock(&s.mu)
		return e
	}
	if tracked != .None { return tracked }
	s.reactor, s.generation = r, gen
	sync.unlock(&s.mu)
	outcome := pio_wait(r, fd, gen, read, deadline)
	sync.lock(&s.mu)
	pipe_untrack(s, fd)
	return outcome
}

// pipe_make returns a connected pair of nonblocking endpoints. The stream is a
// Unix stream socket pair, not a pipe, because a socket can refuse SIGPIPE per
// descriptor: a write after the reader closed returns .Closed instead of raising
// SIGPIPE (MSG_NOSIGNAL on Linux, SO_NOSIGPIPE on Darwin).
pipe_make :: proc() -> (Pipe_Reader, Pipe_Writer, Error) {
	a, b, ok := pio_stream_pair()
	if !ok { return {}, {}, .IO }
	return Pipe_Reader{fd=a, open=true, socket_pair=true}, Pipe_Writer{fd=b, open=true}, .None
}

pipe_reader_close :: proc(r: ^Pipe_Reader) {
	if r == nil { return }
	sync.guard(&r.state.mu)
	if r.open {
		pipe_untrack(&r.state,r.fd)
		// shutdown applies to the socket endpoint itself, including descriptors
		// inherited by a concurrent fork before CLOEXEC takes effect. A close
		// alone can leave the peer writable until those duplicate descriptors exec.
		if r.socket_pair { pio_shutdown_read(r.fd) }
		pio_close(r.fd)
		r.open = false
	}
}
pipe_writer_close :: proc(w: ^Pipe_Writer) {
	if w == nil { return }
	sync.guard(&w.state.mu)
	if w.open {
		pipe_untrack(&w.state,w.fd)
		pio_close(w.fd)
		w.open = false
	}
}

// Reads finish after one successful syscall. Writes drain the buffer, keeping
// the number of bytes accepted if the peer closes or the wait is interrupted.
pipe_read :: proc(r: ^Pipe_Reader, dst: []u8, deadline_ns: i64 = 0) -> (int, Error) {
	return pipe_transfer(r, dst, deadline_ns)
}

pipe_write :: proc(w: ^Pipe_Writer, src: []u8, deadline_ns: i64 = 0) -> (int, Error) {
	return pipe_transfer(w, src, deadline_ns)
}

@(private) pipe_transfer :: proc(p: ^$P, buf: []byte, deadline: i64) -> (done: int, err: Error) {
	read :: P == Pipe_Reader
	if p == nil { return 0, .Closed }
	sync.guard(&p.state.mu)
	if !p.open { return 0, .Closed }
	if p.state.busy { return 0, .Busy }
	p.state.busy = true
	defer p.state.busy = false
	retried := false
	for done < len(buf) {
		check_cancel() or_return
		when read { n, st := pio_read(p.fd, buf) }
		else { n, st := pio_send(p.fd, buf[done:]) }
		switch st {
		case .None:
			when read { return n, n == 0 ? .EOF : .None }
			if n == 0 { return done, .IO }
			done += n
		case .Closed: return done, read ? .IO : .Closed
		case .Failed: return done, .IO
		case .Interrupted: continue
		case .Would_Block:
			if !retried && pipe_retry(&p.state, deadline) {
				if !p.open { return done, .Closed }
				if deadline_expired(deadline) { return done, .Deadline }
				retried = true
				continue
			}
			retried = false
			pipe_wait(&p.state, p.fd, read, deadline) or_return
			if !p.open { return done, .Closed }
		}
	}
	return
}

Process_Args :: struct { desc: os.Process_Desc }
process_start_blocking :: proc(a: Process_Args) -> struct { p: os.Process, e: os.Error } {
	p, e := os.process_start(a.desc)
	return {p, e}
}

// process_reap_cleanup kills a child that has not been reaped yet, then waits for it.
process_reap_cleanup :: proc(p: os.Process) -> Unit {
	_ = os.process_kill(p)
	_, _ = os.process_wait(p)
	return {}
}

// process_cleanup must only receive a child that has started and has not been
// reaped; a reaped pid may already belong to another process.
process_cleanup :: proc(p: os.Process) {
	_, ran, _ := pool_run_cleanup(.Blocking, process_reap_cleanup, p)
	if !ran {
		log.warnf("weave/pipe: pool closed during process cleanup for pid=%d; killing without wait", p.pid)
		_ = os.process_kill(p) // Pool closed: kill now; the zombie is left to the kernel.
	}
}

// capture_pipe_make is a pipe whose read end alone is nonblocking, so the child's
// write end stays blocking, as a child stdout must be. Both ends are close-on-exec.
capture_pipe_make :: proc() -> (Pipe_Reader, Pipe_Writer, Error) {
	r, w, ok := pio_capture_pair()
	if !ok { return {}, {}, .IO }
	return Pipe_Reader{fd=r, open=true}, Pipe_Writer{fd=w, open=true}, .None
}

@(private) capture_start :: proc(argv: []string, out_w, err_w: ^Pipe_Writer, deadline: i64) -> (os.Process, Error) {
	out := os.new_file(uintptr(out_w.fd), "weave stdout")
	if out == nil { return {}, .IO }
	out_w.open = false
	defer _ = os.close(out)
	err := os.new_file(uintptr(err_w.fd), "weave stderr")
	if err == nil { return {}, .IO }
	err_w.open = false
	defer _ = os.close(err)
	args := Process_Args{desc = {command = argv, stdout = out, stderr = err}}
	start, ran, gate := pool_run(.Blocking, process_start_blocking, args, true, deadline, true)
	if !ran { return {}, gate }
	if start.e != nil {
		log.debugf("weave/pipe: process_start failed for %q: %v", argv[0], start.e)
		return {}, .IO
	}
	if gate != .None {
		log.debugf("weave/pipe: process %q started after %v; cleaning up", argv[0], gate)
		process_cleanup(start.p)
		return {}, gate
	}
	return start.p, .None
}

@(private) capture_poll :: proc(child: os.Process) -> (os.Process_State, bool, Error) {
	state, err := os.process_wait(child, 0)
	if err == .Timeout { return {}, false, .None }
	if err != nil {
		log.debugf("weave/pipe: process_wait failed for pid=%d: %v", child.pid, err)
	}
	return state, err == nil, err == nil ? .None : .IO
}
