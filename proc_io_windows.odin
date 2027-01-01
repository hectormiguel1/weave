#+build windows

package weave

// Anonymous byte streams and subprocess capture for Windows amd64. Nothing here
// blocks the scheduler: a read asks PeekNamedPipe first and calls ReadFile only
// when the bytes are already buffered; writes use overlapped I/O polled through
// the scheduler, and a deadline or cancellation cancels the pending operation.
// A child receives only the handles named in its handle list, never every
// inheritable handle of the parent. Nothing here installs or alters process
// signal handlers, and no shell is involved.

import "base:intrinsics"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:time"
import win "core:sys/windows"

// Win32 codes that core:sys/windows does not bind.
@(private="file") ERR_IO_INCOMPLETE       :: win.DWORD(996)
@(private="file") ERR_PIPE_NOT_CONNECTED  :: win.DWORD(233)
@(private="file") PROC_THREAD_ATTRIBUTE_HANDLE_LIST :: win.DWORD_PTR(0x00020002)
@(private="file") PIPE_BUFFER_BYTES :: 64*1024
@(private="file") ATTR_LIST_BYTES   :: 256

// Pipe_Reader owns the read end. A named-pipe reader is disconnected on close,
// so the writer gets .Closed even while a duplicate of the handle still exists.
Pipe_Reader :: struct { handle: win.HANDLE, open: bool, named: bool }
// Pipe_Writer owns the write end of a named pipe, opened for overlapped I/O.
Pipe_Writer :: struct { handle: win.HANDLE, open: bool }

@(private="file") pipe_name_seq: i64

// named_pipe_pair returns a synchronous server (read) end and an overlapped client
// (write) end. The server is created first with FILE_FLAG_FIRST_PIPE_INSTANCE so a
// name collision fails instead of attaching to someone else's pipe.
@(private="file") named_pipe_pair :: proc() -> (server, client: win.HANDLE, err: Error) {
	seq := intrinsics.atomic_add(&pipe_name_seq, 1)
	name := fmt.tprintf(`\\.\pipe\weave-%d-%d-%d`, win.GetCurrentProcessId(), seq, time.tick_now()._nsec)
	wname := win.utf8_to_wstring(name)
	server = win.CreateNamedPipeW(wname,
		win.PIPE_ACCESS_INBOUND | win.FILE_FLAG_FIRST_PIPE_INSTANCE,
		win.PIPE_TYPE_BYTE | win.PIPE_READMODE_BYTE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS,
		1, PIPE_BUFFER_BYTES, PIPE_BUFFER_BYTES, 0, nil)
	if server == win.INVALID_HANDLE_VALUE {
		log.debugf("weave/pipe: CreateNamedPipeW failed (win32=%d)", win.GetLastError())
		return nil, nil, .IO
	}
	client = win.CreateFileW(wname, win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING,
		win.FILE_ATTRIBUTE_NORMAL | win.FILE_FLAG_OVERLAPPED, nil)
	if client == win.INVALID_HANDLE_VALUE {
		log.debugf("weave/pipe: CreateFileW client pipe failed (win32=%d)", win.GetLastError())
		_ = win.CloseHandle(server)
		return nil, nil, .IO
	}
	// The client already connected, so this returns at once with ERROR_PIPE_CONNECTED.
	if !win.ConnectNamedPipe(server, nil) && win.GetLastError() != win.ERROR_PIPE_CONNECTED {
		log.debugf("weave/pipe: ConnectNamedPipe failed (win32=%d)", win.GetLastError())
		_ = win.CloseHandle(client)
		_ = win.CloseHandle(server)
		return nil, nil, .IO
	}
	return server, client, .None
}

// pipe_make returns a connected pair of endpoints. Reads never block; writes are
// polled, so a full pipe yields to the scheduler instead of parking the worker.
pipe_make :: proc() -> (reader: Pipe_Reader, writer: Pipe_Writer, err: Error) {
	server, client := named_pipe_pair() or_return
	return Pipe_Reader{handle=server, open=true, named=true}, Pipe_Writer{handle=client, open=true}, .None
}

pipe_reader_close :: proc(r: ^Pipe_Reader) {
	if r != nil && r.open {
		// Disconnect breaks the connection for every handle copy, like shutdown on
		// a socket, so the writer sees .Closed even before the copies are gone.
		if r.named { _ = win.DisconnectNamedPipe(r.handle) }
		_ = win.CloseHandle(r.handle)
		r.open = false
	}
}
pipe_writer_close :: proc(w: ^Pipe_Writer) {
	if w != nil && w.open { _ = win.CloseHandle(w.handle); w.open = false }
}

@(private) Pipe_Step :: enum { Data, Empty, Eof, Failed }

// pipe_try_read copies only bytes that are already buffered, so ReadFile cannot block.
@(private) pipe_try_read :: proc(h: win.HANDLE, dst: []u8) -> (int, Pipe_Step) {
	avail: u32
	if !win.PeekNamedPipe(h, nil, 0, nil, &avail, nil) {
		if win.GetLastError() == win.ERROR_BROKEN_PIPE { return 0, .Eof }
		return 0, .Failed
	}
	if avail == 0 { return 0, .Empty }
	want := min(int(avail), len(dst))
	got: u32
	if !win.ReadFile(h, raw_data(dst), u32(want), &got, nil) {
		if win.GetLastError() == win.ERROR_BROKEN_PIPE { return 0, .Eof }
		return 0, .Failed
	}
	if got == 0 { return 0, .Empty }
	return int(got), .Data
}

// pipe_read returns .EOF once every writer has closed and the buffered bytes are drained.
pipe_read :: proc(r: ^Pipe_Reader, dst: []u8, deadline_ns: i64 = 0) -> (count: int, err: Error) {
	if r == nil || !r.open { return 0, .Closed }
	if len(dst) == 0 { return 0, .None }
	for {
		check_cancel() or_return
		n, step := pipe_try_read(r.handle, dst)
		switch step {
		case .Data:   return n, .None
		case .Eof:    return 0, .EOF
		case .Failed: return 0, .IO
		case .Empty:
		}
		if deadline_expired(deadline_ns) { return 0, .Deadline }
		sleep(time.Millisecond) or_return
	}
}

// overlapped_write moves at most one chunk. The returned count is exact even when
// the operation is cancelled or times out part way, because the pending write is
// cancelled and waited for before the buffer goes out of scope.
@(private="file") overlapped_write :: proc(h: win.HANDLE, src: []u8, deadline_ns: i64) -> (int, Error) {
	chunk := min(len(src), PIPE_BUFFER_BYTES)
	ov: win.OVERLAPPED
	n: u32
	if win.WriteFile(h, raw_data(src), u32(chunk), &n, &ov) { return int(n), .None }
	code := win.GetLastError()
	if code != win.ERROR_IO_PENDING { return 0, write_error(code) }
	for {
		if win.GetOverlappedResult(h, &ov, &n, false) { return int(n), .None }
		code = win.GetLastError()
		if code != ERR_IO_INCOMPLETE { return int(n), write_error(code) }
		if err := check_cancel(); err != .None { return cancel_overlapped(h, &ov, err) }
		if deadline_expired(deadline_ns) { return cancel_overlapped(h, &ov, .Deadline) }
		if err := sleep(time.Millisecond); err != .None { return cancel_overlapped(h, &ov, err) }
	}
}

@(private="file") write_error :: proc(code: win.DWORD) -> Error {
	switch code {
	case win.ERROR_NO_DATA, win.ERROR_BROKEN_PIPE, ERR_PIPE_NOT_CONNECTED: return .Closed
	}
	return .IO
}

@(private="file") Overlapped_Wait :: struct { h: win.HANDLE, ov: ^win.OVERLAPPED }
@(private="file") Overlapped_Waited :: struct { n: u32 }

// overlapped_wait_job blocks until the cancelled operation has released its
// buffer. It runs on a blocking worker, so the scheduler never waits on the kernel.
@(private="file") overlapped_wait_job :: proc(a: Overlapped_Wait) -> Overlapped_Waited {
	res: Overlapped_Waited
	_ = win.GetOverlappedResult(a.h, a.ov, &res.n, true)
	return res
}

// cancel_overlapped cancels a pending write and waits until the kernel has let go
// of the buffer, on a pool worker. Bytes that reached the pipe before the cancel
// are still counted. The wait runs through pool_run_cleanup, which ignores
// cancellation, so the buffer is never released while the kernel holds it.
@(private="file") cancel_overlapped :: proc(h: win.HANDLE, ov: ^win.OVERLAPPED, err: Error) -> (int, Error) {
	_ = win.CancelIoEx(h, ov)
	res, ran, _ := pool_run_cleanup(.Blocking, overlapped_wait_job, Overlapped_Wait{h=h, ov=ov})
	if ran { return int(res.n), err }
	// The pool is closed, so no worker can run the wait. Returning now would leave
	// the kernel writing into this frame, so wait here; this only happens at shutdown.
	log.warn("weave/pipe: pool closed during overlapped cancel; waiting synchronously on caller thread")
	n: u32
	_ = win.GetOverlappedResult(h, ov, &n, true)
	return int(n), err
}

// pipe_write returns the bytes accepted before an error. .Closed means the reader
// has gone; no signal is raised for it.
pipe_write :: proc(w: ^Pipe_Writer, src: []u8, deadline_ns: i64 = 0) -> (int, Error) {
	if w == nil || !w.open { return 0, .Closed }
	if len(src) == 0 { return 0, .None }
	done := 0
	for done < len(src) {
		if err := check_cancel(); err != .None { return done, err }
		n, err := overlapped_write(w.handle, src[done:], deadline_ns)
		done += n
		if err != .None { return done, err }
		// A successful write must make progress; refuse to spin on a zero count.
		if n == 0 { return done, .IO }
	}
	return done, .None
}

// capture_pipe_make returns a synchronous anonymous pipe. Only the write end is
// inheritable, so the child receives it and the parent keeps the read end private.
@(private) capture_pipe_make :: proc() -> (Pipe_Reader, Pipe_Writer, Error) {
	sa := win.SECURITY_ATTRIBUTES{nLength=size_of(win.SECURITY_ATTRIBUTES), bInheritHandle=true}
	read, write: win.HANDLE
	if !win.CreatePipe(&read, &write, &sa, PIPE_BUFFER_BYTES) {
		log.debugf("weave/pipe: CreatePipe failed (win32=%d)", win.GetLastError())
		return {}, {}, .IO
	}
	if !win.SetHandleInformation(read, win.HANDLE_FLAG_INHERIT, 0) {
		log.debugf("weave/pipe: SetHandleInformation failed (win32=%d)", win.GetLastError())
		_ = win.CloseHandle(read)
		_ = win.CloseHandle(write)
		return {}, {}, .IO
	}
	return Pipe_Reader{handle=read, open=true}, Pipe_Writer{write, true}, .None
}

// windows_command_line joins argv using the MSVCRT/CommandLineToArgvW rules, so a
// child parses exactly the arguments given. The result is NUL-terminated.
windows_command_line :: proc(argv: []string, allocator := context.allocator) -> ([]u16, Error) {
	b := make([dynamic]u8, context.temp_allocator)
	for arg, i in argv {
		if strings.index_byte(arg, 0) >= 0 { return nil, .Invalid }
		if i > 0 { append(&b, ' ') }
		append_windows_arg(&b, arg)
	}
	wide := win.utf8_to_utf16(string(b[:]), context.temp_allocator)
	out, ae := make([]u16, len(wide)+1, allocator)
	if ae != nil { return nil, .Out_Of_Memory }
	copy(out, wide)
	out[len(wide)] = 0
	return out, .None
}

@(private="file") append_windows_arg :: proc(b: ^[dynamic]u8, arg: string) {
	quote := len(arg) == 0
	for i in 0..<len(arg) {
		if arg[i] == ' ' || arg[i] == '\t' || arg[i] == '"' { quote = true }
	}
	if !quote {
		append(b, ..transmute([]u8)arg)
		return
	}
	append(b, '"')
	backslashes := 0
	for i in 0..<len(arg) {
		c := arg[i]
		switch c {
		case '\\':
			backslashes += 1
		case '"':
			// Backslashes before a quote are doubled, and the quote itself is escaped.
			for _ in 0..<backslashes*2+1 { append(b, '\\') }
			append(b, '"')
			backslashes = 0
		case:
			for _ in 0..<backslashes { append(b, '\\') }
			backslashes = 0
			append(b, c)
		}
	}
	// Backslashes before the closing quote must be doubled as well.
	for _ in 0..<backslashes*2 { append(b, '\\') }
	append(b, '"')
}

@(private="file") Win_Child :: struct { process: win.HANDLE, pid: u32 }

@(private="file") Spawn_Args :: struct { cmdline: []u16, handles: [3]win.HANDLE }
@(private="file") Spawn_Result :: struct { child: Win_Child, err: Error }

// spawn_job runs CreateProcessW on a blocking worker: process creation can wait
// on the loader, so it must not run on the scheduler.
@(private="file") spawn_job :: proc(a: Spawn_Args) -> Spawn_Result {
	handles := a.handles
	attr_bytes: win.SIZE_T
	_ = win.InitializeProcThreadAttributeList(nil, 1, 0, &attr_bytes)
	if attr_bytes == 0 || attr_bytes > ATTR_LIST_BYTES { return {err=.IO} }
	attr_store: [ATTR_LIST_BYTES/size_of(uintptr)]uintptr
	attr := rawptr(&attr_store[0])
	if !win.InitializeProcThreadAttributeList(attr, 1, 0, &attr_bytes) { return {err=.IO} }
	defer win.DeleteProcThreadAttributeList(attr)
	if !win.UpdateProcThreadAttribute(attr, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &handles[0],
	   size_of(handles), nil, nil) {
		return {err=.IO}
	}
	si: win.STARTUPINFOEXW
	si.StartupInfo.cb = size_of(win.STARTUPINFOEXW)
	si.StartupInfo.dwFlags = win.STARTF_USESTDHANDLES
	si.StartupInfo.hStdInput = handles[0]
	si.StartupInfo.hStdOutput = handles[1]
	si.StartupInfo.hStdError = handles[2]
	si.lpAttributeList = attr
	pi: win.PROCESS_INFORMATION
	flags: win.DWORD = win.EXTENDED_STARTUPINFO_PRESENT | win.CREATE_NO_WINDOW
	if !win.CreateProcessW(nil, cast(win.LPCWSTR)raw_data(a.cmdline), nil, nil, true, flags, nil, nil,
	   &si.StartupInfo, &pi) {
		log.debugf("weave/pipe: CreateProcessW failed (win32=%d)", win.GetLastError())
		return {err=.IO}
	}
	_ = win.CloseHandle(pi.hThread)
	return {child=Win_Child{process=pi.hProcess, pid=pi.dwProcessId}}
}

@(private="file") reap_job :: proc(child: Win_Child) -> Unit {
	_ = win.TerminateProcess(child.process, 1)
	_ = win.WaitForSingleObject(child.process, win.INFINITE)
	_ = win.CloseHandle(child.process)
	return {}
}

// process_cleanup kills a live child, waits for it, and closes its handle. It runs
// on a blocking worker; with the pool closed it kills now and closes the handle.
@(private) process_cleanup :: proc(child: Win_Child) {
	_, ran, _ := pool_run_cleanup(.Blocking, reap_job, child)
	if !ran {
		log.warnf("weave/pipe: pool closed during process cleanup for pid=%d; terminating without wait", child.pid)
		_ = win.TerminateProcess(child.process, 1)
		_ = win.CloseHandle(child.process)
	}
}

@(private) capture_poll :: proc(child: Win_Child) -> (os.Process_State, bool, Error) {
	switch win.WaitForSingleObject(child.process, 0) {
	case win.WAIT_OBJECT_0:
		code: u32
		if !win.GetExitCodeProcess(child.process, &code) { return {}, false, .IO }
		_ = win.CloseHandle(child.process)
		return {pid = int(child.pid), exited = true, exit_code = int(code), success = code == 0}, true, .None
	case win.WAIT_TIMEOUT: return {}, false, .None
	}
	return {}, false, .IO
}

@(private)
capture_start :: proc(argv: []string, out_w, err_w: ^Pipe_Writer, deadline: i64) -> (child: Win_Child, err: Error) {
	cmdline := windows_command_line(argv, context.allocator) or_return
	defer delete(cmdline)
	sa := win.SECURITY_ATTRIBUTES{nLength=size_of(win.SECURITY_ATTRIBUTES), bInheritHandle=true}
	nul := win.CreateFileW(win.utf8_to_wstring("NUL"), win.GENERIC_READ,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, &sa, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil)
	if nul == win.INVALID_HANDLE_VALUE { return {}, .IO }
	defer win.CloseHandle(nul)
	args := Spawn_Args{cmdline, {nul, out_w.handle, err_w.handle}}
	start, ran, gate := pool_run(.Blocking, spawn_job, args, true, deadline, true)
	if !ran { return {}, gate }
	start.err or_return
	if gate != .None { process_cleanup(start.child); return {}, gate }
	return start.child, .None
}
