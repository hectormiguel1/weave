#+test
#+build linux

package weave

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"

// count_fds_under reports how many open descriptors of this process name a file inside `dir`.
// Other tests run on other threads and open descriptors of their own, so a global count would
// race. A descriptor that names a file in this test's private directory can only be the test's own.
@(private)
count_fds_under :: proc(dir: string) -> (count: int, ok: bool) {
	entries, err := os.read_directory_by_path("/proc/self/fd", 0, context.temp_allocator)
	if err != nil {
		return 0, false
	}
	prefix := fmt.tprintf("%s/", dir)
	for info in entries {
		link := fmt.tprintf("/proc/self/fd/%s", info.name)
		target, lerr := os.read_link(link, context.temp_allocator)
		if lerr == nil && strings.has_prefix(target, prefix) {
			count += 1
		}
	}
	return count, true
}

// make_fifo creates a named pipe at path. files_posix_test.odin uses it for the cancel-during-open test.
@(private)
make_fifo :: proc(path: cstring) -> bool {
	fifo_mode := transmute(linux.Mode)u32(0o010600)
	return linux.mknodat(linux.AT_FDCWD, path, fifo_mode, 0) == .NONE
}

// Linux errno values map onto weave's Error. Codes with no close equivalent fall back to .IO.
@(test)
test_map_linux_errno :: proc(t: ^testing.T) {
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.ENOENT)), Error.IO)
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.EBADF)), Error.Closed)
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.EMFILE)), Error.Capacity)
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.EINVAL)), Error.Invalid)
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.ESPIPE)), Error.Unsupported)
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.ETIMEDOUT)), Error.Deadline)
	testing.expect_value(t, map_os_error(os.Platform_Error(linux.Errno.ECANCELED)), Error.Cancelled)
}
