#+test
#+build linux, darwin, windows

package weave

import "core:testing"
import "core:time"

PROC_IO_TEST_OPTIONS :: Options{workers = 1, max_tasks = 8}

proc_io_run :: proc(t: ^testing.T, app: proc() -> Error, loc := #caller_location) {
	err := run(app, PROC_IO_TEST_OPTIONS)
	testing.expect_value(t, err, Error.None, loc)
}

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

pipe_write_expects_closed :: proc(w: ^Pipe_Writer) -> Error {
	n, write_err := pipe_write(w, []u8{1, 2, 3}, deadline_after(time.Second))
	if write_err != .Closed || n != 0 { return .Invalid }
	return .None
}

pipe_write_after_reader_close_check :: proc() -> Error {
	r, w, e := pipe_make(); if e != .None { return e }
	defer pipe_writer_close(&w)
	pipe_reader_close(&r)
	return pipe_write_expects_closed(&w)
}

@(test)
proc_io_pipe_moves_more_than_kernel_capacity :: proc(t: ^testing.T) {
	proc_io_run(t, proc() -> Error {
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
	})
}
