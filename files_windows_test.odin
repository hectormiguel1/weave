#+test
#+build windows

package weave

import "core:os"
import "core:fmt"
import win32 "core:sys/windows"
import "core:testing"

// Windows has no /proc/self/fd to list descriptors by path, so descriptor leak checks are skipped here.
// Those checks still run on Linux, and the close paths they cover are the same code on both platforms.
@(private)
count_fds_under :: proc(dir: string) -> (count: int, ok: bool) {
	return 0, false
}

// Win32 codes map onto weave's Error. Codes with no close equivalent fall back to .IO.
@(test)
test_map_win32_codes :: proc(t: ^testing.T) {
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_FILE_NOT_FOUND)), Error.IO)
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_INVALID_HANDLE)), Error.Closed)
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_HANDLE_EOF)), Error.EOF)
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_INVALID_PARAMETER)), Error.Invalid)
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_INVALID_FUNCTION)), Error.Unsupported)
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_OPERATION_ABORTED)), Error.Cancelled)
	testing.expect_value(t, map_os_error(os.Platform_Error(win32.ERROR_TIMEOUT)), Error.Deadline)
	testing.expect_value(t, map_os_error(os.Platform_Error(WIN_ERROR_TOO_MANY_OPEN_FILES)), Error.Capacity)
}

@(test)
windows_port_parallel_reads :: proc(t: ^testing.T) {
	testing.expect_value(t,run(proc()->Error{
		return in_temp_dir(proc(dir:string)->Error{
			path:=fmt.tprintf("%s/overlapped.dat",dir)
			if _,e:=open_file(path,{.Read,.Non_Blocking}); e!=.Unsupported {return .Invalid}
			fs:=native_fs()
			h,e:=fs->open(path,.Create)
			if e!=.None {return e}
			defer h->close()
			if h.port_runtime==0 {return .Invalid}
			src:=[4]byte{7,9,4,2}
			if n,w:=h->async_write_at(src[:],0)->await(); n!=4 || w!=.None {return .IO}
			dst:[4]byte
			a,b:=h->async_read_at(dst[:2],0), h->async_read_at(dst[2:],2)
			if n,r:=a->await();n!=2 || r!=.None {return .IO}
			if n,r:=b->await();n!=2 || r!=.None || dst!=src {return .IO}
			if h->read_at(dst[:],10).err!=.EOF {return .Invalid}
			return .None
		})
	},Options{workers=2,enable_iocp=true}),Error.None)
}
