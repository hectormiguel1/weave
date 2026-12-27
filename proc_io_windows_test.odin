#+build windows

package weave

// Windows counterparts of proc_io_test.odin. Children are cmd.exe and ping.exe,
// which every Windows install provides. Child arguments avoid embedded quotes,
// because cmd.exe does not read MSVCRT escapes.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import win "core:sys/windows"

PAYLOAD_BYTES :: 300000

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

pipe_writer_job :: proc(w: ^Pipe_Writer) -> (int, Error) {
	payload := make([]u8, 1024*1024); defer delete(payload)
	return pipe_write(w, payload)
}

process_sleep_job :: proc() -> (Process_Result, Error) {
	return process_run([]string{"ping.exe", "-n", "20", "127.0.0.1"})
}

// create_payload makes a new file of PAYLOAD_BYTES 'a' bytes in the working
// directory and returns its base name. The name is generated, contains no spaces,
// and is created exclusively, so no existing file is ever overwritten. The byte
// avoids 0x1A, which `type` treats as end of file. The caller removes the file.
create_payload :: proc() -> (name: string, ok: bool) {
	f, err := os.create_temp_file(".", "weave-proc-io-*.payload")
	if err != nil { return "", false }
	data := make([]u8, PAYLOAD_BYTES); defer delete(data)
	for i in 0..<len(data) { data[i] = 'a' }
	n, werr := os.write(f, data)
	base := strings.clone(filepath.base(os.name(f)))
	_ = os.close(f)
	if werr != nil || n != len(data) {
		_ = os.remove(base)
		delete(base)
		return "", false
	}
	return base, true
}

// unused_file_name returns a generated base name for a file that does not exist
// in the working directory. The name is reserved by creating it, then removed.
unused_file_name :: proc() -> (name: string, ok: bool) {
	f, err := os.create_temp_file(".", "weave-proc-io-*.marker")
	if err != nil { return "", false }
	base := strings.clone(filepath.base(os.name(f)))
	_ = os.close(f)
	if os.remove(base) != nil {
		delete(base)
		return "", false
	}
	return base, true
}

// Payload_Args carries the command and the results out of a run_with_data app.
Payload_Args :: struct {
	command: string,
	limit:   int,
	out_len: int,
	err_len: int,
	result:  Error,
}

payload_process_app :: proc(a: ^Payload_Args) -> Error {
	result, e := process_run([]string{"cmd.exe", "/d", "/s", "/c", a.command}, deadline_after(5*time.Second), a.limit)
	a.result = e
	if e != .None { return .None }
	defer delete(result.stdout); defer delete(result.stderr)
	a.out_len = len(result.stdout)
	a.err_len = len(result.stderr)
	return .None
}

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

// A write after the reader closed must return .Closed with no bytes accepted.
@(test)
proc_io_pipe_write_after_reader_close_is_closed :: proc(t: ^testing.T) {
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

// Disconnecting must reach the pipe even while a duplicate handle exists.
@(test)
proc_io_pipe_reader_close_reaches_duplicate :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		r, w, e := pipe_make(); if e != .None { return e }
		defer pipe_writer_close(&w)
		self := win.GetCurrentProcess()
		duplicate: win.HANDLE
		if !win.DuplicateHandle(self, r.handle, self, &duplicate, 0, false, win.DUPLICATE_SAME_ACCESS) {
			pipe_reader_close(&r)
			return .IO
		}
		defer _ = win.CloseHandle(duplicate)
		pipe_reader_close(&r)
		n, write_err := pipe_write(&w, []u8{1, 2, 3}, deadline_after(time.Second))
		if write_err != .Closed || n != 0 { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Cancelling a write blocked on a full pipe (no reader) must return .Cancelled
// promptly, with the pending overlapped write released before the buffer goes away.
@(test)
proc_io_pipe_write_cancel_against_full_pipe_returns_promptly :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		r, w, e := pipe_make(); if e != .None { return e }
		defer pipe_reader_close(&r); defer pipe_writer_close(&w)
		future := async(pipe_writer_job, &w)
		// Long enough for the 1 MiB write to fill the pipe and block on it.
		if s := sleep(100*time.Millisecond); s != .None { _ = cancel_and_join(future); return s }
		start := time.tick_now()
		if c := cancel_and_join(future); c != .Cancelled { return .Invalid }
		if time.tick_since(start) > 2*time.Second { return .Deadline }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Arguments must round-trip through the MSVCRT rules: spaces, embedded quotes,
// backslashes before quotes or at the end, and empty arguments.
@(test)
proc_io_command_line_quotes_arguments :: proc(t: ^testing.T) {
	cmd, err := windows_command_line([]string{"a b", `c"d`, `e\`, "", `f\ g\`})
	defer delete(cmd)
	testing.expect_value(t, err, .None)
	if err != .None { return }
	text, text_err := win.utf16_to_utf8(cmd[:len(cmd)-1], context.allocator)
	defer delete(text)
	testing.expect(t, text_err == nil, "UTF-16 conversion failed")
	testing.expect_value(t, text, `"a b" "c\"d" e\ "" "f\ g\\"`)
}

@(test)
proc_io_process_echo_and_separate_stderr :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		result, e := process_run([]string{"cmd.exe", "/d", "/s", "/c", "echo out& echo err>&2"})
		if e != .None { return e }
		defer delete(result.stdout); defer delete(result.stderr)
		if strings.trim_space(string(result.stdout[:])) != "out" || strings.trim_space(string(result.stderr[:])) != "err" || !result.state.success { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// A non-zero exit status is reported exactly: success is false and no error is raised.
@(test)
proc_io_process_exit_code_is_reported :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		result, e := process_run([]string{"cmd.exe", "/d", "/s", "/c", "exit /b 7"})
		if e != .None { return e }
		defer delete(result.stdout); defer delete(result.stderr)
		if !result.state.exited || result.state.exit_code != 7 || result.state.success { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// A program that cannot be started returns .IO, and an empty argv returns .Invalid.
// Both paths must release the pipe and NUL handles they opened.
@(test)
proc_io_process_spawn_failures_return_errors :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		if _, e := process_run([]string{"weave-no-such-program-proc-io.exe"}); e != .IO { return .Invalid }
		if _, e := process_run([]string{}); e != .Invalid { return .Invalid }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Output several times the pipe capacity must be drained while the child runs.
@(test)
proc_io_process_output_larger_than_pipe :: proc(t: ^testing.T) {
	name, ok := create_payload()
	testing.expect(t, ok, "payload file could not be created")
	if !ok { return }
	defer { _ = os.remove(name); delete(name) }
	args := Payload_Args{command = fmt.tprintf("type %s", name), limit = 8*1024*1024}
	err := run_with_data(payload_process_app, &args, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
	testing.expect_value(t, args.result, Error.None)
	testing.expect_value(t, args.out_len, PAYLOAD_BYTES)
	testing.expect_value(t, args.err_len, 0)
}

// Memory is bounded by output_limit; exceeding it returns .Capacity.
@(test)
proc_io_process_output_limit_is_enforced :: proc(t: ^testing.T) {
	name, ok := create_payload()
	testing.expect(t, ok, "payload file could not be created")
	if !ok { return }
	defer { _ = os.remove(name); delete(name) }
	args := Payload_Args{command = fmt.tprintf("type %s", name), limit = 1024}
	err := run_with_data(payload_process_app, &args, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
	testing.expect_value(t, args.result, Error.Capacity)
}

@(test)
proc_io_process_deadline_kills_and_reaps :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		_, e := process_run([]string{"ping.exe", "-n", "20", "127.0.0.1"}, deadline_after(20*time.Millisecond))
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

// Cancellation must stop the child's script, not only stop waiting for it. The
// script writes its marker one second in, so the marker must not appear after a
// cancel. A control run without cancellation shows the marker does appear when
// the script runs, so the absence is meaningful.
Script_Args :: struct {
	script:    string,
	cancelled: Error,
	control:   Error,
}

script_process_job :: proc(script: string) -> (Process_Result, Error) {
	return process_run([]string{"cmd.exe", "/d", "/s", "/c", script})
}

script_app :: proc(a: ^Script_Args) -> Error {
	future := async(script_process_job, a.script)
	if e := sleep(20*time.Millisecond); e != .None { _ = cancel_and_join(future); return e }
	a.cancelled = cancel_and_join(future)
	// Longer than the script's pause, so a child that survived would have written by now.
	if s := sleep(2*time.Second); s != .None { return s }
	return .None
}

script_control_app :: proc(a: ^Script_Args) -> Error {
	result, e := process_run([]string{"cmd.exe", "/d", "/s", "/c", a.script}, deadline_after(10*time.Second))
	a.control = e
	if e != .None { return .None }
	defer delete(result.stdout); defer delete(result.stderr)
	return .None
}

@(test)
proc_io_process_cancel_stops_child_script :: proc(t: ^testing.T) {
	marker, ok := unused_file_name()
	testing.expect(t, ok, "marker name could not be reserved")
	if !ok { return }
	defer { _ = os.remove(marker); delete(marker) }
	script := fmt.tprintf("ping -n 2 127.0.0.1 >nul & echo x > %s", marker)

	cancel_args := Script_Args{script = script}
	err := run_with_data(script_app, &cancel_args, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, cancel_args.cancelled, Error.Cancelled)
	testing.expect(t, !os.exists(marker), "cancelled child kept running its script")

	control_args := Script_Args{script = script}
	err = run_with_data(script_control_app, &control_args, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, control_args.control, Error.None)
	testing.expect(t, os.exists(marker), "control run did not write its marker")
}

// A grandchild that inherited stderr must not delay return once the child exits.
// The grandchild's stdout goes to NUL, so only the stderr pipe is held open.
@(test)
proc_io_process_inherited_handle_does_not_hang_exit :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		start := time.tick_now()
		result, e := process_run([]string{"cmd.exe", "/d", "/s", "/c", "start /b ping -n 10 127.0.0.1 >nul & echo done"}, deadline_after(10*time.Second))
		if e != .None { return e }
		defer delete(result.stdout); defer delete(result.stderr)
		if strings.trim_space(string(result.stdout[:])) != "done" { return .Invalid }
		if time.tick_since(start) > 5*time.Second { return .Deadline }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}

// Cancellation kills and reaps the child without waiting for a grandchild that
// still holds the stderr handle.
@(test)
proc_io_process_cancel_with_inherited_handle_returns_promptly :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		future := async(proc() -> (Process_Result, Error) {
			return process_run([]string{"cmd.exe", "/d", "/s", "/c", "start /b ping -n 20 127.0.0.1 >nul & ping -n 20 127.0.0.1 >nul"})
		})
		if e := sleep(20*time.Millisecond); e != .None { _ = cancel_and_join(future); return e }
		start := time.tick_now()
		if e := cancel_and_join(future); e != .Cancelled { return .Invalid }
		if time.tick_since(start) > 2*time.Second { return .Deadline }
		return .None
	}, Options{workers=1, max_tasks=8})
	testing.expect_value(t, err, .None)
}
