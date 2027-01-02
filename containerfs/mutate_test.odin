#+test
package containerfs

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import w ".."

@(private)
Path_Case :: struct { fs: w.FS, prefix: string }

@(private)
portable_ops :: proc(a: Path_Case) -> w.Error {
	fs := a.fs
	dir := strings.concatenate({a.prefix, "d"})
	defer delete(dir)
	sub := strings.concatenate({dir, "/sub"})
	defer delete(sub)
	file := strings.concatenate({sub, "/data"})
	defer delete(file)
	moved := strings.concatenate({dir, "/new"})
	defer delete(moved)
	target := strings.concatenate({moved, "/data"})
	defer delete(target)
	temp := strings.concatenate({sub, "/a"})
	defer delete(temp)

	_, e := w.async_mkdir_all(sub, fs)->await()
	if e != .None { return e }
	w.mkdir_all(sub, fs) or_return
	if w.mkdir(dir, fs) == .None { return .Invalid }
	_, ce := w.async_create_file(file, fs)->await()
	if ce != .None { return ce }
	src := transmute([]byte)string("abc")
	n, we := w.async_write_file_at(file, src, 2, fs)->await()
	if we != .None || n != 3 { return .Invalid }
	if w.create_file(file, fs) == .None { return .Invalid }
	m, ae := w.async_append_file(file, src, fs)->await()
	if ae != .None || m != 3 { return .Invalid }
	bytes, re := w.read_file(file, fs)
	defer delete(bytes)
	if re != .None || string(bytes) != "\x00\x00abcabc" { return .Invalid }
	_, te := w.async_truncate_file(file, 4, fs)->await()
	if te != .None { return te }
	info, se := w.async_stat_path(file, fs)->await()
	if se != .None || info.kind != .File || info.size != 4 { return .Invalid }
	if w.write_file(temp, src, fs).err != .None { return .Invalid }
	items, le := w.async_ls(sub, fs)->await()
	defer w.free_listing(items)
	if le != .None || len(items) != 2 || items[0].name != "a" || items[1].name != "data" || items[1].size != 4 { return .Invalid }
	if w.remove_path(sub, fs) == .None { return .Invalid }
	w.remove_path(temp, fs) or_return
	_, me := w.async_rename_path(sub, moved, fs)->await()
	if me != .None { return me }
	buf: [4]byte
	read := w.read_file_at(target, buf[:], 0, fs)
	if read.err != .None || string(buf[:]) != "\x00\x00ab" { return .Invalid }
	_, de := w.async_remove_path(target, fs)->await()
	if de != .None { return de }
	w.remove_path(moved, fs) or_return
	w.remove_path(dir, fs) or_return
	if items[1].name != "data" { return .Invalid }
	return .None
}

@(test)
disk_outer_and_child_share_operations :: proc(t: ^testing.T) {
	// Keep the path relative. QEMU -L redirects root-relative openat walks
	// into its sysroot while individual absolute mkdir calls can hit the host.
	fx, ok := fixture_make(t, 16, ".")
	if !ok { return }
	defer fixture_remove(fx)
	prefix := strings.concatenate({fx.dir, "/"})
	defer delete(prefix)
	outer, inner: Container
	testing.expect_value(t, mount(&outer, fx.path, {{"pack", 0, 16}}), w.Error.None)
	defer testing.expect_value(t, unmount(&outer), w.Error.None)
	testing.expect_value(t, mount_child(&inner, &outer, "pack", {{"foo/bar", 0, 8}}), w.Error.None)
	defer testing.expect_value(t, unmount(&inner), w.Error.None)
	cases := []Path_Case{{{},prefix}, {filesystem(&outer),""}, {filesystem(&inner),""}}
	for a in cases {
		testing.expect_value(t, w.run_with_data(portable_ops, a, real_api_options()), w.Error.None)
	}
}

@(private)
edit_nested :: proc(c: ^Container) -> w.Error {
	fs := filesystem(c)
	root, e := w.ls(".", fs)
	defer w.free_listing(root)
	if e != .None || len(root) != 1 || root[0].name != "sub" || root[0].kind != .Directory { return .Invalid }
	src := transmute([]byte)string("NEW")
	if w.write_file_at("sub/leaf", src, 1, fs).err != .None { return .Invalid }
	old, oe := try_view(c, "sub/leaf")
	if oe != .None { return oe }
	defer release_view(&old)
	if string(old.bytes) != "oNEWpack" { return .Invalid }
	hold, he := subview(&old, 1, 3)
	if he != .None { return he }
	defer release_view(&hold)
	release_view(&old)
	n, err := w.async_write_file("sub/leaf", transmute([]byte)string("sameSIZE"), fs)->await()
	if err != .None || n != 8 { return .Invalid }
	w.rename_path("sub", "other", fs) or_return
	if w.rename_path("other", "other/bad", fs) == .None { return .Invalid }
	if w.mkdir_all("../escape", fs) == .None { return .Invalid }
	if w.mkdir_all("other/leaf/bad", fs) == .None { return .Invalid }
	fresh, fe := w.async_read_file("other/leaf", fs)->await()
	defer delete(fresh, runtime.heap_allocator())
	if fe != .None || string(fresh) != "sameSIZE" { return .Invalid }
	w.remove_path("other/leaf", fs) or_return
	if string(hold.bytes) != "NEW" { return .Invalid }
	if _, missing := w.stat_path("sub/leaf", fs); missing == .None { return .Invalid }
	return .None
}

@(test)
compressed_nested_changes_preserve_backing :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	leaf := encode_fixture(.Gzip, transmute([]byte)string("one pack"))
	defer delete(leaf)
	pack := encode_fixture(.Zlib, leaf[:])
	defer delete(pack)
	testing.expect(t, os.write_entire_file(fx.path, pack[:]) == nil)
	outer, inner: Container
	testing.expect_value(t, mount(&outer, fx.path, {{"pack",0,i64(len(pack))}}, {compression = {{"pack",.Zlib,i64(len(leaf))}}}), w.Error.None)
	testing.expect_value(t, mount_child(&inner,&outer,"pack",{{"sub/leaf",0,i64(len(leaf))}}, {compression = {{"sub/leaf",.Gzip,8}}}), w.Error.None)
	testing.expect_value(t, w.run_with_data(edit_nested, &inner, real_api_options()), w.Error.None)
	testing.expect_value(t, unmount(&inner), w.Error.None)
	testing.expect_value(t, unmount(&outer), w.Error.None)
	disk, err := os.read_entire_file(fx.path, context.allocator)
	defer delete(disk)
	testing.expect(t, err == nil && string(disk) == string(pack[:]))
}

@(private)
edit_parent :: proc(c: ^Container) -> w.Error {
	fs := filesystem(c)
	if w.write_file("New\\Pack", transmute([]byte)string("first"), fs).err != .None { return .Invalid }
	child: Container
	_, err := async_mount_child(&child, c, "new/pack", {{"file",0,5}})->await()
	if err != .None { return err }
	defer unmount(&child)
	if w.write_file("NEW/pack", transmute([]byte)string("later"), fs).err != .None { return .Invalid }
	w.remove_path("new/pack", fs) or_return
	v, e := try_view(&child, "file")
	if e != .None { return e }
	defer release_view(&v)
	if string(v.bytes) != "first" { return .Invalid }
	return .None
}

@(test)
child_pins_edited_parent_version :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount(&c, fx.path, {{"New/x",0,1}}, {paths = .Archive}), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	testing.expect_value(t, w.run_with_data(edit_parent, &c, real_api_options()), w.Error.None)
}

@(private)
concurrent_writes :: proc(a: Path_Case) -> w.Error {
	fs := a.fs
	w.create_file("f", fs) or_return
	futures: [32]w.Future(int)
	payloads: [32][4]byte
	for &f, i in futures {
		for &b in payloads[i] { b = byte(i+1) }
		f = w.async_write_file_at("f", payloads[i][:], i64(4*i), fs)
	}
	ok := true
	for f in futures {
		n, err := f->await()
		if n != 4 || err != .None { ok = false }
	}
	if !ok { return .Invalid }
	n, err := w.async_copy_file("f", a.prefix, fs, {})->await()
	if n != size_of(payloads) || err != .None { return .Invalid }
	w.truncate_file("f", 2, fs) or_return
	w.truncate_file("f", 10, fs) or_return
	if w.append_file("f", payloads[1][:], fs).err != .None { return .Invalid }
	data, e := w.read_file("f", fs)
	defer delete(data)
	if e != .None || len(data) != 14 { return .Invalid }
	for b, i in data {
		want := 1 if i < 2 else 2 if i >= 10 else 0
		if int(b) != want { return .Invalid }
	}
	return .None
}

@(test)
memory_mount_concurrent_ranges_and_persistent_export :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount_empty(&c), w.Error.None)
	fs := filesystem(&c)
	testing.expect_value(t, w.run_with_data(concurrent_writes, Path_Case{fs, fx.path}, w.Options{workers = 4, blocking_workers = 4, pool_capacity = 64}), w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
	data, err := os.read_entire_file(fx.path, context.allocator)
	defer delete(data)
	testing.expect(t, err == nil && len(data) == 128)
	for b, i in data { testing.expect_value(t, b, byte(i/4+1)) }
}

@(test)
flat_names_keep_their_original_reads :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 8)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount(&c,fx.path,{{"dir",0,4},{"dir/f",4,4}}), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	fs := filesystem(&c)
	testing.expect_value(t, fs.ops.change(fs.data,{op = .Remove,path = "dir"}).err, w.Error.Invalid)
	v, err := try_view(&c,"dir/f")
	defer release_view(&v)
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, len(v.bytes), 4)
}

@(test)
catalog_sees_mount_edits :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t,8)
	if !ok { return }
	defer fixture_remove(fx)
	table: Catalog
	c, err := catalog_mount(&table, .Archive, fx.path, {{"d/old",0,2},{"d/other",0,3}})
	testing.expect_value(t, err, w.Error.None)
	defer testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	testing.expect_value(t, catalog_put(&table,"d/other",transmute([]byte)string("override")), w.Error.None)
	fs := filesystem(c)
	testing.expect_value(t, fs.ops.change(c,{op = .Rename,path = "d/old",destination = "d/new"}).err, w.Error.None)
	v, e := catalog_try_view(&table,"D/New")
	testing.expect_value(t, e, w.Error.None)
	defer release_view(&v)
	merged := catalog_filesystem(&table)
	items, le := merged.ops.list(&table, "D", runtime.heap_allocator())
	defer w.free_listing(items)
	testing.expect_value(t, le, w.Error.None)
	testing.expect(t, len(items) == 2 && items[0].name == "new" && items[1].size == 8)
	info, se := merged.ops.stat(&table,"D/Other")
	testing.expect_value(t, se, w.Error.None)
	testing.expect_value(t, info.size, i64(8))
}
