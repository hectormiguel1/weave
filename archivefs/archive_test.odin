#+test
package archivefs

import "base:runtime"
import "core:os"
import "core:testing"
import cf "../containerfs"
import w ".."

@(private)
roundtrip :: proc(path: string) -> w.Error {
	outer, inner, reopened, child: cf.Container
	cf.mount_empty(&outer) or_return
	defer cf.unmount(&outer)
	cf.mount_empty(&inner) or_return
	defer cf.unmount(&inner)
	c := &inner
	c->mkdir_all("d/empty") or_return
	c->create_file("d/zero") or_return
	msg := transmute([]byte)string("one two three one two three one two three")
	n, e := c->async_write_file("d/file", msg)->await()
	if e != .None || n != len(msg) { return .Invalid }
	outer_fs := cf.filesystem(&outer)
	_, z := async_save(c, "inner.zip", .Zip, outer_fs)->await()
	if z != .None { return z }
	save(&outer, path, .Tar, w.native_fs()) or_return
	_, te := async_mount(&reopened, path, .Tar)->await()
	if te != .None { return te }
	defer cf.unmount(&reopened)
	reopened_fs := cf.filesystem(&reopened)
	mount(&child, "inner.zip", .Zip, reopened_fs) or_return
	defer cf.unmount(&child)
	fs := cf.filesystem(&child)
	items, le := fs->async_ls("d")->await()
	defer w.free_listing(items)
	if le != .None || len(items) != 3 || items[0].name != "empty" || items[0].kind != .Directory || items[2].size != 0 { return .Invalid }
	patch := transmute([]byte)string("ONE")
	if fs->write_file_at("d/file",patch,0).err != .None { return .Invalid }
	save(&child, "inner.zip", .Zip, reopened_fs) or_return
	save(&reopened, path, .Tar) or_return
	final_outer, final_inner: cf.Container
	mount(&final_outer,path,.Tar) or_return
	defer cf.unmount(&final_outer)
	mount(&final_inner,"inner.zip",.Zip,cf.filesystem(&final_outer)) or_return
	defer cf.unmount(&final_inner)
	data, err := cf.filesystem(&final_inner)->async_read_file("d/file")->await()
	defer delete(data, runtime.heap_allocator())
	if err != .None || string(data) != "ONE two three one two three one two three" { return .Invalid }
	rejected: cf.Container
	if mount(&rejected,"inner.zip",.Zip,outer_fs,{max_bytes = 8}) != .Capacity { return .Invalid }
	if mount(&rejected,"inner.zip",.Tar,outer_fs) != .Invalid { return .Invalid }
	mount(&rejected,"inner.zip",.Zip,outer_fs) or_return
	return cf.unmount(&rejected)
}

@(test)
zip_in_tar_edit_save_reopen :: proc(t: ^testing.T) {
	dir, e := os.make_directory_temp(".", "weave-archive-*",context.allocator)
	if !testing.expect(t,e == nil) { return }
	defer delete(dir)
	defer os.remove_all(dir)
	path, pe := os.join_path({dir,"outer.tar"},context.allocator)
	if !testing.expect(t,pe == nil) { return }
	defer delete(path)
	testing.expect_value(t,w.run_with_data(roundtrip,path,w.Options{workers=1,blocking_workers=1}),w.Error.None)
}

@(test)
archive_names_and_limits :: proc(t: ^testing.T) {
	for bad in ([]string{"", "/absolute", "../escape", "x/../y", "x//y", "x/.", "c:/file", "x\\y", "x\x00y"}) {
		testing.expect(t, !safe_path(bad))
	}
	testing.expect(t, safe_path("nested/file"))
	testing.expect_value(t, w.run(proc() -> w.Error {
		source, destination: cf.Container
		cf.mount_empty(&source) or_return
		defer cf.unmount(&source)
		cf.mount_empty(&destination) or_return
		defer cf.unmount(&destination)
		disk := cf.filesystem(&destination)
		for format in Format {
			save(&source, "empty", format, disk) or_return
			opened: cf.Container
			mount(&opened, "empty", format, disk) or_return
			defer cf.unmount(&opened)
			items, err := cf.filesystem(&opened)->ls(".")
			defer w.free_listing(items)
			if err != .None || len(items) != 0 { return .Invalid }
		}
		fs := cf.filesystem(&source)
		fs->mkdir("dir") or_return
		src: [4096]byte
		if fs->write_file("dir/zeros", src[:]).err != .None { return .IO }
		save(&source,"data",.Zip,disk) or_return
		c: cf.Container
		if mount(&c,"data",.Zip,disk,{max_entries = 1}) != .Capacity { return .Invalid }
		if mount(&c,"data",.Zip,disk,{max_ratio = 1}) != .Capacity { return .Invalid }
		if mount(&c,"data",.Zip,disk,deadline_ns = 1) != .Deadline { return .Invalid }
		mount(&c,"data",.Zip,disk) or_return
		return cf.unmount(&c)
	}),w.Error.None)
}
