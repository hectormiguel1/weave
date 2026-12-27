#+private
#+build linux

package weave

import "core:os"
import "core:sys/linux"

// Linux file helpers. The behaviour here is unchanged from before the Windows port. The transfers are in
// files_posix.odin, shared with Darwin. Positional calls use the blocking pool, or the io_uring ring when
// it is enabled.

is_regular_file :: proc(h: ^os.File) -> bool {
	st: linux.Stat
	if linux.fstat(linux.Fd(os.fd(h)), &st) != nil { return false }
	return linux.S_ISREG(st.mode)
}

// sync_os commits the file to stable storage with fsync. See file_sync in files.odin.
sync_os :: proc(h: ^os.File) -> Error { return map_os_error(os.sync(h)) }
