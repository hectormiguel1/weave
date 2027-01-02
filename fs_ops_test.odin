#+test
package weave

import "base:runtime"
import "core:strings"
import "core:testing"
import "core:time"

@(private)
provider_app :: proc() -> Error {
	calls := 0
	ops := FS_Ops{
		change = proc(p: rawptr, q: FS_Change) -> Transfer {
			if current_task().slot != 0 { return {err = .Invalid} }
			(^int)(p)^ += 1
			if q.op != .Write_At || q.offset != 5 || q.path != "file" || string(q.bytes) != "hello" {
				return {err = .Invalid}
			}
			return {n = 2, err = .IO}
		},
		list = proc(_: rawptr, path: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error) {
			out := make([]Dir_Entry, 2, allocator)
			out[0].name = strings.clone("z", allocator)
			out[1].name = strings.clone("a", allocator)
			return out, .None
		},
	}
	fs := FS{ops = &ops}
	bytes, err := read_file("README.md", fs)
	defer delete(bytes)
	if err != .Unsupported { return .Invalid }
	if _, e := stat_path(".", fs); e != .Unsupported { return .Invalid }
	if mkdir("dir", FS{ops = &FS_Ops{}}) != .Unsupported { return .Invalid }
	fs.data = &calls
	if create_file("file", fs, 1) != .Deadline || calls != 0 { return .Invalid }
	src := transmute([]byte)string("hello")
	if write_file_at("file", src, max(i64), fs).err != .Invalid || calls != 0 { return .Invalid }
	n, e := async_write_file_at("file", src, 5, fs)->await()
	if n != 2 || e != .IO || calls != 1 { return .Invalid }
	entries, le := async_ls(".", fs)->await()
	defer free_listing(entries)
	if le != .None || len(entries) != 2 || entries[0].name != "a" { return .Invalid }
	return .None
}

@(test)
custom_fs_callbacks_are_isolated :: proc(t: ^testing.T) {
	testing.expect_value(t, run(provider_app), Error.None)
}

@(test)
async_blob_releases_only_unclaimed_leases :: proc(t: ^testing.T) {
	app := proc() -> Error {
		releases := 0
		ops := FS_Ops{
			borrow = proc(p: rawptr, _: string) -> (Byte_Lease, Error) {
				return {
					user = p,
					release = proc(p: rawptr, _: []byte) { (^int)(p)^ += 1 },
				}, .None
			},
		}
		fs := FS{ops = &ops, data = &releases}
		for i in 0..<8 {
			b, err := async_load("claimed", fs)->await()
			if err != .None { return err }
			if releases != i*2 { return .Invalid }
			blob_release(b)
			if releases != i*2+1 { return .Invalid }

			// Wait for completion so cancellation cannot skip the provider.
			f := async_load("discarded", fs)
			limit := deadline_after(5 * time.Second)
			for !is_ready(f) {
				if deadline_expired(limit) {
					_ = cancel_and_join(f)
					return .Deadline
				}
				yield()
			}
			if cancel_and_join(f) != .None || releases != i*2+2 { return .Invalid }
		}
		return .None
	}
	testing.expect_value(t, run(app), Error.None)
}
