#+test
package weave

import "core:testing"

@(private)
Test_Drive :: struct {
	bytes: [8]byte,
	write_file: proc(this: ^Test_Drive, path: string, src: []byte) -> Transfer,
	read_file_at: proc(this: ^Test_Drive, path: string, dst: []byte, offset: i64) -> Transfer,
}

@(private)
test_typed_drive :: proc() -> Error {
	drive := Test_Drive{
		write_file = proc(this: ^Test_Drive, path: string, src: []byte) -> Transfer {
			if current_task().slot != 0 || path != "item" { return {err = .Invalid} }
			return {n = copy(this.bytes[:], src)}
		},
		read_file_at = proc(this: ^Test_Drive, path: string, dst: []byte, offset: i64) -> Transfer {
			if current_task().slot != 0 || path != "item" || offset < 0 || offset >= len(this.bytes) { return {err = .Invalid} }
			return {n = copy(dst, this.bytes[offset:])}
		},
	}
	fs := provider_fs(&drive)
	n, e := fs->async_write_file("item", transmute([]byte)string("hello"))->await()
	if n != 5 || e != .None { return .Invalid }
	buf: [3]byte
	if fs->read_file_at("item", buf[:], 2).n != 3 || string(buf[:]) != "llo" { return .Invalid }
	if fs->remove_path("item") != .Unsupported { return .Invalid }
	if _, err := fs->read_file("README.md"); err != .Unsupported { return .Invalid }
	return .None
}

@(test)
typed_provider_and_arrow_calls :: proc(t: ^testing.T) {
	testing.expect_value(t,run(test_typed_drive),Error.None)
}

@(private)
Test_Count :: struct {
	using callbacks: Provider_Ops(^Test_Count),
	count: int,
}

@(test)
embedded_provider_table :: proc(t: ^testing.T) {
	testing.expect_value(t, run(proc() -> Error {
		drive: Test_Count
		drive.mkdir = proc(this: ^Test_Count, path: string) -> Error {
			if path != "dir" || current_task().slot != 0 { return .Invalid }
			this.count += 1
			return .None
		}
		fs := provider_fs(&drive)
		fs->mkdir("dir") or_return
		if drive.count != 1 || fs->create_file("missing") != .Unsupported { return .Invalid }
		return .None
	}), Error.None)
}
