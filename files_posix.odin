#+private
#+build linux, darwin

package weave

import "core:os"

// POSIX file helpers shared by Linux and Darwin. Positional calls use core:os read_at and write_at. Those
// use pread and pwrite on both platforms, and they report end of file as io.EOF. Only the regular-file
// test, the sync and the io_uring ring are per platform: see files_linux.odin and files_darwin.odin.

// transfer_os performs one read or write on the calling worker thread. It never blocks the scheduler.
transfer_os :: proc(a: Transfer_Args) -> (n: int, err: Error) {
	os_err: os.Error
	switch {
	case a.positional && a.write:
		n, os_err = os.write_at(a.handle, a.p, a.offset)
	case a.positional:
		n, os_err = os.read_at(a.handle, a.p, a.offset)
	case a.write:
		n, os_err = os.write(a.handle, a.p)
	case:
		n, os_err = os.read(a.handle, a.p)
	}
	return n, map_os_error(os_err)
}

// map_platform_error maps a POSIX errno onto weave's Error. Linux and Darwin use the same names, so one
// switch serves both. Each case names the errno's meaning, not its number.
map_platform_error :: proc(e: os.Platform_Error) -> Error {
	#partial switch e {
	case .EAGAIN, .EBUSY: return .Busy
	case .EMFILE, .ENFILE, .ENOSPC: return .Capacity
	case .ENOMEM: return .Out_Of_Memory
	case .ETIMEDOUT: return .Deadline
	case .ECANCELED: return .Cancelled
	case .EBADF: return .Closed
	case .EINVAL, .EISDIR: return .Invalid
	case .ESPIPE, .ENOSYS, .EOPNOTSUPP: return .Unsupported
	}
	return .IO
}
