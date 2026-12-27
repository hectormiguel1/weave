package windows

import win "core:sys/windows"

IOCP :: struct { handle: win.HANDLE }

IO_Completion :: struct {
	overlapped: win.OVERLAPPED,
	file: win.HANDLE,
	buffer: []byte,
	completed: bool,
	bytes: u32,
	win_error: win.DWORD,
}

// iocp_create makes an unassociated completion port. Associate each overlapped
// handle once with iocp_associate before issuing operations.
iocp_create :: proc(concurrency: u32 = 0) -> (IOCP, bool) {
	h := win.CreateIoCompletionPort(win.INVALID_HANDLE_VALUE, nil, 0, concurrency)
	return {h}, h != nil
}

iocp_associate :: proc(port: IOCP, file: win.HANDLE, key: uintptr = 0) -> bool {
	return port.handle != nil && win.CreateIoCompletionPort(file, port.handle, win.ULONG_PTR(key), 0) == port.handle
}

// read_start starts an overlapped ReadFile. op and op.buffer must stay alive
// until iocp_wait returns this operation, including after cancellation. A TRUE
// return from ReadFile is still completed through the port when the handle uses
// the default completion notification mode; ERROR_IO_PENDING is also accepted.
// Do not enable FILE_SKIP_COMPLETION_PORT_ON_SUCCESS for handles used here.
iocp_read_start :: proc(port: IOCP, op: ^IO_Completion, file: win.HANDLE, buffer: []byte, offset: u64 = 0) -> bool {
	if port.handle == nil || op == nil || len(buffer) == 0 || u64(len(buffer)) > 0xffff_ffff { return false }
	op^ = {}
	op.file = file
	op.buffer = buffer
	op.overlapped.OffsetFull = offset
	ok := win.ReadFile(file, raw_data(buffer), win.DWORD(len(buffer)), nil, &op.overlapped)
	if ok { return true }
	err := win.GetLastError()
	return err == win.ERROR_IO_PENDING
}

// iocp_cancel requests cancellation, then the caller must continue draining the
// port. ERROR_NOT_FOUND means the operation already completed or is completing.
iocp_cancel :: proc(op: ^IO_Completion) -> bool {
	if op == nil || op.completed || op.file == nil { return false }
	if win.CancelIoEx(op.file, &op.overlapped) { return true }
	return win.GetLastError() == win.ERROR_NOT_FOUND
}

// iocp_wait blocks for one completion and records the result in the matching
// operation. A failed completion is still returned as a completion; its error
// and byte count are stored on op. Returns false only for port-level failure or
// timeout. Keep all operations alive until this function matches them.
iocp_wait :: proc(port: IOCP, operations: []^IO_Completion, timeout_ms: u32 = win.INFINITE) -> (^IO_Completion, bool) {
	if port.handle == nil { return nil, false }
	bytes: win.DWORD
	key: win.ULONG_PTR
	over: ^win.OVERLAPPED
	ok := win.GetQueuedCompletionStatus(port.handle, &bytes, &key, &over, timeout_ms)
	if over == nil { return nil, false }
	for op in operations {
		if op != nil && &op.overlapped == over {
			op.bytes = u32(bytes)
			op.win_error = 0
			if !ok { op.win_error = win.GetLastError() }
			op.completed = true
			return op, true
		}
	}
	// An unknown OVERLAPPED means the adapter violated its ownership contract.
	return nil, false
}

iocp_close :: proc(port: ^IOCP) -> bool {
	if port == nil || port.handle == nil { return false }
	ok := win.CloseHandle(port.handle)
	if ok { port^ = {} }
	return bool(ok)
}
