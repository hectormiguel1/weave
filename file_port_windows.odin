#+private

package weave

import "base:runtime"
import "core:log"
import "core:os"
import win "core:sys/windows"
import "core:thread"

// Exactly one completion pump for every runtime that opts in. Only native
// handles opened by file_port_open can submit packets on this port.
File_Port :: struct { port: win.HANDLE, worker: ^thread.Thread }

File_Packet :: struct {
	over: win.OVERLAPPED, // first field for constant-time completion lookup
	rt:   ^Runtime,
	wait: Wait_Token,
	n:    int,
	err:  Error,
}

file_port_main :: proc(handle: win.HANDLE, logger: runtime.Logger) {
	context.logger = logger
	log.debug("weave/iocp: worker started")
	defer log.debug("weave/iocp: worker stopped")
	for {
		key: win.ULONG_PTR
		over: ^win.OVERLAPPED
		n: win.DWORD
		ok := win.GetQueuedCompletionStatus(handle, &n, &key, &over, win.INFINITE)
		if over == nil {return}
		op := (^File_Packet)(over)
		op.n = int(n)
		if !ok {
			code := win.GetLastError()
			op.err = map_win32_code(code)
			log.debugf("weave/iocp: completion failed (win32=%d err=%v)", code, op.err)
		}
		// The task owns the packet. It can disappear immediately on wake.
		wait_wake_pinned(op.rt, op.wait, .None)
	}
}

file_port_init :: proc(p: ^File_Port) -> bool {
	p.port = win.CreateIoCompletionPort(win.INVALID_HANDLE_VALUE, nil, 0, 1)
	if p.port == nil {
		log.errorf("weave/iocp: CreateIoCompletionPort failed (win32=%d)", win.GetLastError())
		return false
	}
	p.worker = thread.create_and_start_with_poly_data2(p.port, context.logger, file_port_main, name = "weave-iocp")
	if p.worker == nil {
		log.error("weave/iocp: failed to create worker thread")
		win.CloseHandle(p.port)
		p.port = nil
		return false
	}
	log.debug("weave/iocp: initialized")
	return true
}

file_port_destroy :: proc(p: ^File_Port) {
	if p.port == nil {return}
	// Shutdown runs after the last in-flight transfer releases its pool ref.
	posted := win.PostQueuedCompletionStatus(p.port, 0, 0, nil)
	if !posted {
		log.warnf("weave/iocp: PostQueuedCompletionStatus failed during destroy (win32=%d)", win.GetLastError())
		win.CloseHandle(p.port)
	}
	thread.join(p.worker)
	thread.destroy(p.worker)
	if posted {win.CloseHandle(p.port)}
	p^ = {}
	log.debug("weave/iocp: destroyed")
}

file_port_open :: proc(j: Handle_Open_Job) -> Error {
	p := pools_acquire(j.h.port_runtime)
	if p == nil {return .Closed}
	defer pools_release(p)
	flags: os.File_Flags = {.Read, .Non_Blocking}
	if j.mode != .Read {flags += {.Write}}
	if j.mode == .Create {flags += {.Create, .Trunc}}
	f := open_job({j.path, flags, os.Permissions_Default_File})
	if f.err != .None {return f.err}
	h := win.HANDLE(rawptr(os.fd(f.value)))
	if win.GetFileType(h) != win.FILE_TYPE_DISK ||
	   win.CreateIoCompletionPort(h, p.file_port.port, 0, 0) != p.file_port.port {
		log.debugf("weave/iocp: file unsupported for IOCP (%q)", j.path)
		_ = close_job(f.value)
		return .Unsupported
	}
	j.h.backend = {
		data = f.value,
		close = proc(p: rawptr) -> Error {return close_job((^os.File)(p))},
	}
	return .None
}

file_port_transfer :: proc(a: Handle_Request, explicit: i64) -> (n: int, err: Error) {
	if runtime_id() != a.h.port_runtime {return 0, .Invalid}
	p := pools_acquire(a.h.port_runtime)
	if p == nil {return 0, .Closed}
	defer pools_release(p)
	h := win.HANDLE(rawptr(os.fd((^os.File)(a.h.backend.data))))
	d := call_deadline(explicit)
	for {
		if stop := check_cancel(); stop != .None {return n, stop}
		if deadline_expired(d) {return n, .Deadline}
		if n == len(a.bytes) {return n, .None}
		w, e := wait_begin(current_task(), false, .File_IO)
		if e != .None {return n, e}
		op := File_Packet {
			wait = w,
			rt   = tls_runtime,
		}
		op.over.OffsetFull = u64(a.offset) + u64(n)
		b := a.bytes[n:n + min(WIN_MAX_RW, len(a.bytes) - n)]
		ok: win.BOOL
		if a.write {
			ok = win.WriteFile(h, raw_data(b), win.DWORD(len(b)), nil, &op.over)
		} else {
			ok = win.ReadFile(h, raw_data(b), win.DWORD(len(b)), nil, &op.over)
		}
		if !ok {
			code := win.GetLastError()
			if code != win.ERROR_IO_PENDING {
				wait_abort(w)
				err = map_win32_code(code)
				log.debugf("weave/iocp: transfer failed (write=%v offset=%d win32=%d err=%v)",
					a.write, a.offset+i64(n), code, err)
				return n, err
			}
		}
		// Synchronous success also posts. Always drain before returning the
		// stack packet and borrowed buffer, even after cancellation.
		e = wait_park(w, interruptible = false)
		n += op.n
		if op.err != .None {return n, op.err}
		if e != .None {return n, e}
		if op.n == 0 {return n, .IO if a.write else .EOF}
	}
}
