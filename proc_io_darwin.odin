#+build darwin
package weave

// Darwin kernel calls behind proc_io.odin, for arm64 and amd64. Darwin has no
// SOCK_NONBLOCK, SOCK_CLOEXEC, pipe2 or MSG_NOSIGNAL. Descriptors are made
// nonblocking and close-on-exec with fcntl, and a socket refuses SIGPIPE through
// SO_NOSIGPIPE (reusing _net_prepare_socket).
//
// Unlike pipe2, the fcntl steps are not atomic with creation: a concurrent fork
// on another thread can inherit a descriptor for the instant before FD_CLOEXEC
// is set. process_run tolerates an inherited end because it never waits for EOF
// once the child is reaped, and a socket reader is shut down before it is closed.

import "core:c"
import "core:log"
import "core:sys/posix"

Native_Fd :: posix.FD

pio_stream_pair :: proc() -> (a, b: Native_Fd, ok: bool) {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &fds) != .OK {
		log.debugf("weave/pipe: socketpair failed: %v", posix.errno())
		return 0, 0, false
	}
	for fd in fds {
		if !_net_prepare_socket(fd) {
			log.debugf("weave/pipe: prepare socketpair fd=%d failed: %v", fd, posix.errno())
			_ = posix.close(fds[0])
			_ = posix.close(fds[1])
			return 0, 0, false
		}
	}
	return fds[0], fds[1], true
}

pio_capture_pair :: proc() -> (r, w: Native_Fd, ok: bool) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		log.debugf("weave/pipe: pipe failed: %v", posix.errno())
		return 0, 0, false
	}
	if !pio_set_cloexec(fds[0]) || !pio_set_cloexec(fds[1]) || !pio_set_nonblock(fds[0]) {
		log.debugf("weave/pipe: fcntl setup failed on pipe: %v", posix.errno())
		_ = posix.close(fds[0])
		_ = posix.close(fds[1])
		return 0, 0, false
	}
	return fds[0], fds[1], true
}

pio_read :: proc(fd: Native_Fd, dst: []u8) -> (int, Pio_Status) {
	n := posix.read(fd, raw_data(dst), c.size_t(len(dst)))
	if n >= 0 { return int(n), .None }
	return 0, pio_errno_status(posix.errno())
}

// pio_send never raises SIGPIPE: the socket was made with SO_NOSIGPIPE.
pio_send :: proc(fd: Native_Fd, src: []u8) -> (int, Pio_Status) {
	n := posix.send(fd, rawptr(raw_data(src)), c.size_t(len(src)), {})
	if n >= 0 { return int(n), .None }
	errno := posix.errno()
	if errno == .EPIPE || errno == .ECONNRESET { return 0, .Closed }
	return 0, pio_errno_status(errno)
}

pio_shutdown_read :: proc(fd: Native_Fd) { _ = posix.shutdown(fd, .RD) }
pio_close :: proc(fd: Native_Fd) { _ = posix.close(fd) }

pio_dup :: proc(fd: Native_Fd) -> (Native_Fd, bool) {
	d := posix.dup(fd)
	return d, d != -1
}

@(private="file") pio_set_cloexec :: proc(fd: Native_Fd) -> bool {
	return posix.fcntl(fd, .SETFD, i32(posix.FD_CLOEXEC)) != -1
}

@(private="file") pio_set_nonblock :: proc(fd: Native_Fd) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	if flags == -1 { return false }
	return posix.fcntl(fd, .SETFL, i32(flags) | i32(posix.O_NONBLOCK)) != -1
}

@(private="file") pio_errno_status :: proc(errno: posix.Errno) -> Pio_Status {
	if errno == .EAGAIN || errno == .EWOULDBLOCK { return .Would_Block }
	if errno == .EINTR { return .Interrupted }
	return .Failed
}

@(private) pio_wait :: proc(r: ^Net_Runtime, fd: Native_Fd, gen: u64, read: bool, deadline: i64) -> Error {
	return _net_wait(r, fd, gen, read, deadline)
}
