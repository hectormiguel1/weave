#+build linux
package weave

// Linux kernel calls behind proc_io.odin. Descriptors are made nonblocking and
// close-on-exec atomically at creation, and sends pass MSG_NOSIGNAL.

import "core:log"
import "core:sys/linux"

Native_Fd :: linux.Fd

// pio_stream_pair returns two connected Unix stream sockets, both nonblocking and
// close-on-exec, set atomically at creation.
pio_stream_pair :: proc() -> (a, b: Native_Fd, ok: bool) {
	fds: [2]linux.Fd
	// SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC.
	if errno := linux.socketpair(.UNIX, linux.Socket_Type(1 | 0x800 | 0x80000), .UNSPECIFIED, &fds); errno != .NONE {
		log.debugf("weave/pipe: socketpair failed: %v", errno)
		return 0, 0, false
	}
	return fds[0], fds[1], true
}

// pio_capture_pair is pipe2 with only the read end nonblocking. Both ends are close-on-exec.
pio_capture_pair :: proc() -> (r, w: Native_Fd, ok: bool) {
	fds: [2]linux.Fd
	if errno := linux.pipe2(&fds, {.CLOEXEC}); errno != .NONE {
		log.debugf("weave/pipe: pipe2 failed: %v", errno)
		return 0, 0, false
	}
	flags, errno := linux.fcntl_getfl(fds[0], .GETFL)
	if errno == .NONE { errno = linux.fcntl_setfl(fds[0], .SETFL, flags + {.NONBLOCK}) }
	if errno != .NONE {
		log.debugf("weave/pipe: fcntl NONBLOCK failed on pipe read end: %v", errno)
		_ = linux.close(fds[0])
		_ = linux.close(fds[1])
		return 0, 0, false
	}
	return fds[0], fds[1], true
}

pio_read :: proc(fd: Native_Fd, dst: []u8) -> (int, Pio_Status) {
	n, errno := linux.read(fd, dst)
	if errno == .NONE { return n, .None }
	return 0, pio_errno_status(errno)
}

// pio_send never raises SIGPIPE: a peer that has gone yields .Closed.
pio_send :: proc(fd: Native_Fd, src: []u8) -> (int, Pio_Status) {
	n, errno := linux.send(fd, src, {.NOSIGNAL})
	if errno == .NONE { return n, .None }
	if errno == .EPIPE || errno == .ECONNRESET { return 0, .Closed }
	return 0, pio_errno_status(errno)
}

pio_shutdown_read :: proc(fd: Native_Fd) { _ = linux.shutdown(fd, .RD) }
pio_close :: proc(fd: Native_Fd) { _ = linux.close(fd) }

pio_dup :: proc(fd: Native_Fd) -> (Native_Fd, bool) {
	d, errno := linux.dup(fd)
	return d, errno == .NONE
}

@(private="file") pio_errno_status :: proc(errno: linux.Errno) -> Pio_Status {
	if errno == .EAGAIN || errno == .EWOULDBLOCK { return .Would_Block }
	if errno == .EINTR { return .Interrupted }
	return .Failed
}

@(private) pio_wait :: proc(r: ^Net_Runtime, fd: Native_Fd, gen: u64, read: bool, deadline: i64) -> Error {
	// Each transient registration starts with sequence zero. ADD reports
	// readiness that arrived after the failed syscall but before registration.
	_, err := _net_wait(r, fd, gen, read, 0, deadline)
	return err
}
