#+private
#+build darwin

package weave

import "core:log"
import "core:os"
import "core:sys/posix"

// Darwin file helpers. Transfers are shared with Linux in files_posix.odin. Darwin has no io_uring ring,
// so POOL_NATIVE_RING_SUPPORTED is false here and every positional call uses the blocking pool. Darwin
// arm64 and amd64 use the same code.

// F_FULLFSYNC from <sys/fcntl.h>. It asks the drive to flush its volatile cache to the media. fsync alone
// does not do that on macOS. core:sys/posix does not name it.
DARWIN_F_FULLFSYNC :: 51

// sync_os asks for a full flush first. Some file systems refuse F_FULLFSYNC, and then fsync is the
// strongest commit left, so it runs and its error is reported as usual. See file_sync in files.odin.
sync_os :: proc(h: ^os.File) -> Error {
	if posix.fcntl(posix.FD(os.fd(h)), posix.FCNTL_Cmd(DARWIN_F_FULLFSYNC)) != -1 { return .None }
	log.debugf("weave/files: F_FULLFSYNC refused (%v); falling back to fsync", posix.errno())
	return map_os_error(os.sync(h))
}
