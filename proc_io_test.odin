#+build linux, darwin

package weave

import "core:testing"
import "core:time"

pipe_reader_job :: proc(r: ^Pipe_Reader) -> (int, Error) {
	buf: [128*1024]u8
	total := 0
	for {
		n, err := pipe_read(r, buf[total:])
		if err == .EOF { return total, .None }
		if err != .None { return total, err }
		total += n
		if total == len(buf) { return total, .None }
	}
}

process_sleep_job :: proc() -> (Process_Result, Error) { return process_run([]string{"/bin/sleep", "10"}) }

@(test)
proc_io_pipe_moves_more_than_kernel_capacity :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		r, w, e := pipe_make(); if e != .None { return e }
		defer pipe_reader_close(&r); defer pipe_writer_close(&w)
		reader := async(pipe_reader_job, &r)
		payload := make([]u8, 128*1024); defer delete(payload)
		for i in 0..<len(payload) { payload[i] = u8(i) }
		n, write_err := pipe_write(&w, payload, deadline_after(2*time.Second))
		if write_err != .None { _, _ = await(reader); return write_err }
		pipe_writer_close(&w)
		got, read_err := await(reader)
		if read_err != .None || got != n || got != len(payload) { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// A write after the reader closed must return .Closed. With SIGPIPE raised
// instead, the test process would die before reaching the expectation.
@(test)
proc_io_pipe_write_after_reader_close_is_not_sigpipe :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		r, w, e := pipe_make(); if e != .None { return e }
		defer pipe_writer_close(&w)
		pipe_reader_close(&r)
		n, write_err := pipe_write(&w, []u8{1, 2, 3}, deadline_after(time.Second))
		if write_err != .Closed || n != 0 { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Shutdown must reach the socket endpoint even if a descriptor copy exists.
// This is the same condition created transiently when a concurrent process
// start forks before its CLOEXEC descriptors have been closed by exec.
@(test)
proc_io_pipe_reader_shutdown_reaches_duplicate :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		r, w, e := pipe_make(); if e != .None { return e }
		defer pipe_writer_close(&w)
		duplicate, dup_ok := pio_dup(r.fd)
		if !dup_ok { pipe_reader_close(&r); return .IO }
		defer pio_close(duplicate)
		pipe_reader_close(&r)
		n, write_err := pipe_write(&w, []u8{1, 2, 3}, deadline_after(time.Second))
		if write_err != .Closed || n != 0 { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

@(test)
proc_io_process_echo_and_separate_stderr :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		result, e := process_run([]string{"/bin/sh", "-c", "printf out; printf err 1>&2"})
		if e != .None { return e }
		defer delete(result.stdout); defer delete(result.stderr)
		if string(result.stdout[:]) != "out" || string(result.stderr[:]) != "err" || !result.state.success { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Output several times the pipe capacity must be drained while the child runs.
@(test)
proc_io_process_output_larger_than_pipe :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		result, e := process_run([]string{"/bin/sh", "-c", "head -c 300000 /dev/zero"}, deadline_after(5*time.Second))
		if e != .None { return e }
		defer delete(result.stdout); defer delete(result.stderr)
		if len(result.stdout) != 300000 || len(result.stderr) != 0 { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Memory is bounded by output_limit; exceeding it returns .Capacity.
@(test)
proc_io_process_output_limit_is_enforced :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		_, e := process_run([]string{"/bin/sh", "-c", "head -c 4096 /dev/zero"}, deadline_after(5*time.Second), 1024)
		if e != .Capacity { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

@(test)
proc_io_process_deadline_kills_and_reaps :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		_, e := process_run([]string{"/bin/sleep", "10"}, deadline_after(20*time.Millisecond))
		if e != .Deadline { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

@(test)
proc_io_process_cancellation_kills_and_reaps :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		future := async(process_sleep_job)
		if e := sleep(20*time.Millisecond); e != .None { _ = cancel_and_join(future); return e }
		e := cancel_and_join(future)
		if e != .Cancelled { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// A grandchild holding stdout open must not delay return once the child is reaped.
@(test)
proc_io_process_inherited_descriptor_does_not_hang_exit :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		start := time.tick_now()
		result, e := process_run([]string{"/bin/sh", "-c", "sleep 3 & printf done"}, deadline_after(10*time.Second))
		if e != .None { return e }
		defer delete(result.stdout); defer delete(result.stderr)
		if string(result.stdout[:]) != "done" { return .Invalid }
		if time.tick_since(start) > 2*time.Second { return .Deadline }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Cancellation kills and reaps the child without waiting for a grandchild that
// still holds the output descriptors.
@(test)
proc_io_process_cancel_with_inherited_descriptor_returns_promptly :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		future := async(proc() -> (Process_Result, Error) {
			return process_run([]string{"/bin/sh", "-c", "sleep 3 & sleep 3"})
		})
		if e := sleep(20*time.Millisecond); e != .None { _ = cancel_and_join(future); return e }
		start := time.tick_now()
		if e := cancel_and_join(future); e != .Cancelled { return .Invalid }
		if time.tick_since(start) > time.Second { return .Deadline }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

@(test)
pipe_reactor_cancel_retry_close_and_reuse :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		for _ in 0..<16 {
			r, w, e := pipe_make()
			if e != .None { return e }
			defer pipe_reader_close(&r)
			defer pipe_writer_close(&w)
			buf: [1]byte
			for round in 0..<2 {
				until := deadline_after(5*time.Second)
				read := async_pipe_read(&r, buf[:], until)
				defer cancel_and_join(read)
				// Wait past the first cooperative retry for actual reactor registration.
				for r.state.generation == 0 {
					if deadline_expired(until) || is_ready(read) { return .Invalid }
					yield()
				}
				if _, err := pipe_read(&r, buf[:], until); err != .Busy { return .Invalid }
				if round == 0 {
					if cancel_and_join(read) != .Cancelled { return .Invalid }
				} else {
					pipe_reader_close(&r)
					if _, read_err := await(read); read_err != .Closed { return .Invalid }
				}
				if r.state.generation != 0 { return .Invalid }
			}
		}
		return .None
	}, {workers = 1, max_sockets = 1})
	testing.expect_value(t, err, Error.None)
}

@(test)
pipe_local_retry_data_cancel_and_close :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		for mode in 0..<3 {
			r, w, e := pipe_make()
			if e != .None { return e }
			defer pipe_reader_close(&r)
			defer pipe_writer_close(&w)
			buf: [1]byte
			until := deadline_after(5*time.Second)
			read := async_pipe_read(&r, buf[:], until)
			defer cancel_and_join(read)
			// On one worker, the reader yields to us with its busy bit set
			// and no reactor registration. Its endpoint lock must be free.
			for !r.state.busy {
				if deadline_expired(until) || is_ready(read) { return .Invalid }
				yield()
			}
			if r.state.generation != 0 { return .Invalid }
			if _, busy := pipe_read(&r, buf[:], until); busy != .Busy { return .Invalid }
			if mode == 0 {
				if n, we := pipe_write(&w, []byte{42}, until); n != 1 || we != .None { return .Invalid }
				if n, re := await(read); n != 1 || re != .None || buf[0] != 42 { return .Invalid }
			} else if mode == 1 {
				if cancel_and_join(read) != .Cancelled { return .Invalid }
			} else {
				pipe_reader_close(&r)
				if _, re := await(read); re != .Closed { return .Invalid }
			}
			if r.state.busy || r.state.generation != 0 { return .Invalid }
		}
		return .None
	}, {workers = 1, max_sockets = 1})
	testing.expect_value(t, err, Error.None)
}
