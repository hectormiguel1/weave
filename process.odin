package weave

import "base:runtime"
import "core:log"
import "core:os"
import "core:time"

Process_Result :: struct { state: os.Process_State, stdout, stderr: [dynamic]u8 }

@(private) drain_pipe :: proc(r: ^Pipe_Reader, dst: ^[dynamic]u8, limit: int, buf: []u8) -> (bool, Error) {
	for {
		when ODIN_OS == .Windows {
			n, step := pipe_try_read(r.handle, buf)
			switch step {
			case .Empty: return false, .None
			case .Eof: return true, .None
			case .Failed: return false, .IO
			case .Data:
			}
		} else {
			n, step := pio_read(r.fd, buf)
			switch step {
			case .Would_Block: return false, .None
			case .Interrupted: continue
			case .Closed, .Failed: return false, .IO
			case .None: if n == 0 { return true, .None }
			}
		}
		if n > limit-len(dst) {
			log.debugf("weave/process: output limit exceeded (read=%d remaining=%d)", n, limit-len(dst))
			return false, .Capacity
		}
		if _, err := append(dst, ..buf[:n]); err != nil {
			log.errorf("weave/process: failed to buffer %d output byte(s): %v", n, err)
			return false, .Out_Of_Memory
		}
	}
}

// Run argv directly with null stdin. Drain both pipes once more after exit,
// without waiting for EOF from handles inherited by grandchildren.
process_run :: proc(
	argv: []string, deadline_ns: i64 = 0, output_limit: int = 8*1024*1024,
	allocator: runtime.Allocator = context.allocator,
) -> (result: Process_Result, err: Error) {
	if len(argv) == 0 || output_limit < 0 {
		log.debugf("weave/process: invalid process_run args (argc=%d output_limit=%d)", len(argv), output_limit)
		return {}, .Invalid
	}
	out_r, out_w := capture_pipe_make() or_return
	defer pipe_reader_close(&out_r)
	defer pipe_writer_close(&out_w)
	err_r, err_w := capture_pipe_make() or_return
	defer pipe_reader_close(&err_r)
	defer pipe_writer_close(&err_w)
	child := capture_start(argv, &out_w, &err_w, deadline_ns) or_return
	log.debugf("weave/process: started %q (argc=%d limit=%d)", argv[0], len(argv), output_limit)
	pipe_writer_close(&out_w)
	pipe_writer_close(&err_w)
	exited := false
	defer if !exited { process_cleanup(child) }

	// Keep partial output private until the entire operation succeeds.
	data: Process_Result
	data.stdout.allocator, data.stderr.allocator = allocator, allocator
	defer if err != .None {
		delete(data.stdout)
		delete(data.stderr)
	}
	buf: [8192]u8
	out_eof, err_eof := false, false
	for {
		check_cancel() or_return
		if deadline_expired(deadline_ns) {
			log.debugf("weave/process: %q timed out", argv[0])
			return {}, .Deadline
		}
		before := len(data.stdout) + len(data.stderr)
		if !out_eof { out_eof = drain_pipe(&out_r, &data.stdout, output_limit-len(data.stderr), buf[:]) or_return }
		if !err_eof { err_eof = drain_pipe(&err_r, &data.stderr, output_limit-len(data.stdout), buf[:]) or_return }
		if exited {
			log.debugf("weave/process: %q exited (code=%d stdout=%d stderr=%d)",
				argv[0], data.state.exit_code, len(data.stdout), len(data.stderr))
			return data, .None
		}
		data.state, exited = capture_poll(child) or_return
		if exited { continue }
		if len(data.stdout) + len(data.stderr) > before { yield(); continue }
		delay := time.Millisecond
		if deadline_ns != 0 { delay = min(delay, time.Duration(deadline_ns-deadline_now_ns())) }
		if delay <= 0 {
			log.debugf("weave/process: %q timed out", argv[0])
			return {}, .Deadline
		}
		sleep(delay) or_return
	}
}
