#+build windows

package weave

import "core:log"
import "core:os"
import win32 "core:sys/windows"

// Windows file transfers. Sequential calls use core:os read and write, which already report end of
// file as io.EOF. Positional calls are issued here, one overlapped ReadFile or WriteFile per chunk,
// on the blocking pool. They do not use core:os read_at or write_at: those loop while a transfer
// reports zero bytes with no error, which a synchronous handle can do at end of file, so a read past
// the end could spin forever.
//
// An overlapped call on a synchronous handle moves the file pointer. The cursor is therefore saved
// before the transfer and restored after it, so positional calls leave the stream cursor alone. The
// one-operation gate in files.odin keeps other operations off the handle meanwhile.

// Windows has no native ring here. enable_uring is accepted and ignored, and every positional call
// uses the blocking pool. See POOL_NATIVE_RING_SUPPORTED in pools.odin.

// Upper bound for one overlapped transfer, matching core:os. Larger requests are split into chunks.
WIN_MAX_RW :: 1 << 30

// Win32 error codes that core:sys/windows does not name.
@(private) WIN_ERROR_TOO_MANY_OPEN_FILES :: win32.DWORD(4)
@(private) WIN_ERROR_SEEK :: win32.DWORD(25)
@(private) WIN_ERROR_BUSY :: win32.DWORD(170)
@(private) WIN_ERROR_DISK_FULL :: win32.DWORD(112)
@(private) WIN_ERROR_HANDLE_DISK_FULL :: win32.DWORD(39)
@(private) WIN_ERROR_SEM_TIMEOUT :: win32.DWORD(121)

@(private) transfer_os :: proc(a: Transfer_Args) -> (n: int, err: Error) {
	if a.positional { return win_positional(a.handle, a.p, a.offset, a.write) }
	os_err: os.Error
	if a.write {
		n, os_err = os.write(a.handle, a.p)
	} else {
		n, os_err = os.read(a.handle, a.p)
	}
	return n, map_os_error(os_err)
}

// sync_os commits the file through core:os, which flushes the handle. See file_sync in files.odin.
@(private) sync_os :: proc(h: ^os.File) -> Error { return map_os_error(os.sync(h)) }

// win_positional transfers p at absolute offset using overlapped I/O, and restores the file pointer.
// It returns the bytes transferred before any error. Zero bytes from a read means end of file.
// Zero bytes from a write is no progress, reported as .IO.
@(private) win_positional :: proc(f: ^os.File, p: []byte, offset: i64, write: bool) -> (n: int, err: Error) {
	h := win32.HANDLE(rawptr(os.fd(f)))

	cursor: win32.LARGE_INTEGER
	if !win32.SetFilePointerEx(h, 0, &cursor, win32.FILE_CURRENT) {
		// Pipes and character devices have no file pointer. Report them as unsupported, as the Linux
		// path does for ESPIPE, so positional calls on them never block.
		code := win32.GetLastError()
		if code == win32.ERROR_INVALID_FUNCTION { return 0, .Unsupported }
		log.debugf("weave/files: SetFilePointerEx failed (win32=%d)", code)
		return 0, map_win32_code(code)
	}
	defer {
		_ = win32.SetFilePointerEx(h, cursor, nil, win32.FILE_BEGIN)
	}

	for n < len(p) {
		chunk := p[n:]
		if len(chunk) > WIN_MAX_RW { chunk = chunk[:WIN_MAX_RW] }

		ov := win32.OVERLAPPED{OffsetFull = u64(offset) + u64(n)}
		done: win32.DWORD
		ok: win32.BOOL
		if write {
			ok = win32.WriteFile(h, raw_data(chunk), win32.DWORD(len(chunk)), &done, &ov)
		} else {
			ok = win32.ReadFile(h, raw_data(chunk), win32.DWORD(len(chunk)), &done, &ov)
		}
		if !ok {
			code := win32.GetLastError()
			if !write && code == win32.ERROR_HANDLE_EOF { return n, .EOF }
			mapped := map_win32_code(code)
			log.debugf("weave/files: overlapped %s failed (offset=%d win32=%d err=%v)",
				write ? "write" : "read", offset+i64(n), code, mapped)
			return n, mapped
		}
		if done == 0 {
			if write { return n, .IO }
			return n, .EOF
		}
		n += int(done)
	}
	return n, .None
}

@(private) map_platform_error :: proc(e: os.Platform_Error) -> Error { return map_win32_code(win32.DWORD(e)) }

// map_win32_code maps a Win32 error code onto weave's Error. Codes with no close equivalent fall back to .IO.
@(private) map_win32_code :: proc(code: win32.DWORD) -> Error {
	switch code {
	case win32.ERROR_HANDLE_EOF: return .EOF
	case win32.ERROR_INVALID_HANDLE: return .Closed
	case win32.ERROR_NOT_ENOUGH_MEMORY, win32.ERROR_OUTOFMEMORY: return .Out_Of_Memory
	case WIN_ERROR_TOO_MANY_OPEN_FILES, WIN_ERROR_DISK_FULL, WIN_ERROR_HANDLE_DISK_FULL: return .Capacity
	case WIN_ERROR_BUSY, win32.ERROR_SHARING_VIOLATION, win32.ERROR_LOCK_VIOLATION: return .Busy
	case win32.ERROR_INVALID_PARAMETER, win32.ERROR_INVALID_NAME, win32.ERROR_NEGATIVE_SEEK, WIN_ERROR_SEEK:
		return .Invalid
	case win32.ERROR_INVALID_FUNCTION, win32.ERROR_NOT_SUPPORTED: return .Unsupported
	case win32.ERROR_OPERATION_ABORTED: return .Cancelled
	case win32.ERROR_TIMEOUT, WIN_ERROR_SEM_TIMEOUT: return .Deadline
	}
	return .IO
}
