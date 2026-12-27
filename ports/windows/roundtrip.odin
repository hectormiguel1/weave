package windows

import win "core:sys/windows"
import "core:fmt"

// Run from the weave repository root. This verifies a real overlapped file read
// reaches an IOCP and that the buffer remains valid until completion dispatch.
main :: proc() {
	path := [?]u16{'p','o','r','t','s','/','w','i','n','d','o','w','s','/','r','o','u','n','d','t','r','i','p','/','p','a','y','l','o','a','d','.','b','i','n',0}
	file := win.CreateFileW(cast(win.LPCWSTR)&path[0], win.GENERIC_READ, win.FILE_SHARE_READ, nil, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL | win.FILE_FLAG_OVERLAPPED, nil)
	assert(file != win.INVALID_HANDLE_VALUE)
	defer win.CloseHandle(file)

	port, ok := iocp_create()
	assert(ok)
	defer iocp_close(&port)
	assert(iocp_associate(port, file))

	data: [64]byte
	op: IO_Completion
	assert(iocp_read_start(port, &op, file, data[:]))
	ops := [?]^IO_Completion{&op}
	completed, waited := iocp_wait(port, ops[:], 5000)
	assert(waited && completed == &op && op.completed && op.win_error == 0)
	assert(op.bytes == u32(len("weave-iocp-roundtrip\x00")))
	assert(string(data[:int(op.bytes)]) == "weave-iocp-roundtrip\x00")
	fmt.println("windows IOCP overlapped read roundtrip: ok")
}
