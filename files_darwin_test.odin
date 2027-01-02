#+test
#+build darwin

package weave

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import "core:testing"

// F_GETPATH from <sys/fcntl.h>. It names the file a descriptor refers to. core:sys/posix does not name it.
@(private)
DARWIN_F_GETPATH :: 50

// count_fds_under reports how many open descriptors of this process name a file inside `dir`. Darwin has
// no /proc, so it lists /dev/fd and asks fcntl(F_GETPATH) for each descriptor's path. F_GETPATH returns the
// resolved path, so dir is resolved first. Otherwise a temp directory under a symlink such as /var would
// never match, and the leak check would pass without checking anything.
@(private)
count_fds_under :: proc(dir: string) -> (count: int, ok: bool) {
	abs_dir, aerr := os.get_absolute_path(dir, context.temp_allocator)
	if aerr != nil {
		return 0, false
	}
	entries, err := os.read_directory_by_path("/dev/fd", 0, context.temp_allocator)
	if err != nil {
		return 0, false
	}
	prefix := fmt.tprintf("%s/", abs_dir)
	buf: [posix.PATH_MAX]byte
	for info in entries {
		fd, parsed := strconv.parse_int(info.name)
		if !parsed {
			continue
		}
		if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(DARWIN_F_GETPATH), &buf) == -1 {
			continue
		}
		target := string(cstring(&buf[0]))
		if len(target) >= len(prefix) && target[:len(prefix)] == prefix {
			count += 1
		}
	}
	return count, true
}

// make_fifo creates a named pipe at path. files_posix_test.odin uses it for the cancel-during-open test.
@(private)
make_fifo :: proc(path: cstring) -> bool {
	return posix.mkfifo(path, {.IRUSR, .IWUSR}) == .OK
}

// Darwin errno values map onto weave's Error. Codes with no close equivalent fall back to .IO.
@(test)
test_map_darwin_errno :: proc(t: ^testing.T) {
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ENOENT)), Error.IO)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.EBADF)), Error.Closed)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.EMFILE)), Error.Capacity)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ENFILE)), Error.Capacity)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ENOSPC)), Error.Capacity)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.EAGAIN)), Error.Busy)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.EINVAL)), Error.Invalid)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.EISDIR)), Error.Invalid)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ESPIPE)), Error.Unsupported)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ENOSYS)), Error.Unsupported)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ETIMEDOUT)), Error.Deadline)
	testing.expect_value(t, map_os_error(os.Platform_Error(posix.Errno.ECANCELED)), Error.Cancelled)
}
