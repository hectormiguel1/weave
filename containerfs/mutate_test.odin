package containerfs

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import w ".."

@(private = "file")
Path_Case :: struct { fs: w.FS, prefix: string }

@(private = "file")
portable_ops :: proc(a: Path_Case) -> w.Error {
	fs := a.fs
	dir := strings.concatenate({a.prefix, "d"}); defer delete(dir)
	sub := strings.concatenate({dir, "/sub"}); defer delete(sub)
	file := strings.concatenate({sub, "/data"}); defer delete(file)
	moved := strings.concatenate({dir, "/new"}); defer delete(moved)
	target := strings.concatenate({moved, "/data"}); defer delete(target)
	temp := strings.concatenate({sub, "/a"}); defer delete(temp)

	_, e := w.async_mkdir_all(sub, fs)->await()
	if e != .None { return e }
	w.mkdir_all(sub, fs) or_return
	if w.mkdir(dir, fs) == .None { return .Invalid }
	if _, ce := w.async_create_file(file, fs)->await(); ce != .None { return ce }
	src := transmute([]byte)string("abc")
	if n, we := w.async_write_file_at(file, src, 2, fs)->await(); we != .None || n != 3 { return .Invalid }
	if w.create_file(file, fs) == .None { return .Invalid }
	if m, ae := w.async_append_file(file, src, fs)->await(); ae != .None || m != 3 { return .Invalid }
	bytes, re := w.read_file(file, fs)
	defer delete(bytes)
	if re != .None || string(bytes) != "\x00\x00abcabc" { return .Invalid }
	if _, te := w.async_truncate_file(file, 4, fs)->await(); te != .None { return te }
	if info, se := w.async_stat_path(file, fs)->await(); se != .None || info.kind != .File || info.size != 4 { return .Invalid }
	if w.write_file(temp, src, fs).err != .None { return .Invalid }
	items, le := w.async_ls(sub, fs)->await()
	defer w.free_listing(items)
	if le != .None || len(items) != 2 || items[0].name != "a" || items[1].name != "data" || items[1].size != 4 { return .Invalid }
	if w.remove_path(sub, fs) == .None { return .Invalid }
	w.remove_path(temp, fs) or_return
	if _, me := w.async_rename_path(sub, moved, fs)->await(); me != .None { return me }
	buf: [4]byte
	if r := w.read_file_at(target, buf[:], 0, fs); r.err != .None || string(buf[:]) != "\x00\x00ab" { return .Invalid }
	if _, de := w.async_remove_path(target, fs)->await(); de != .None { return de }
	w.remove_path(moved, fs) or_return
	w.remove_path(dir, fs) or_return
	return .None if items[1].name == "data" else .Invalid
}

@(test)
disk_outer_and_child_share_operations :: proc(t: ^testing.T) {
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
	for a in ([3]Path_Case{{{}, prefix}, {filesystem(&outer), ""}, {filesystem(&inner), ""}}) {
		testing.expect_value(t, w.run_with_data(portable_ops, a, real_api_options()), w.Error.None)
	}
}

@(test)
compressed_nested_changes_preserve_backing :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	leaf := encode_fixture(.Gzip, transmute([]byte)string("one pack")); defer delete(leaf)
	pack := encode_fixture(.Zlib, leaf[:]); defer delete(pack)
	testing.expect(t, os.write_entire_file(fx.path, pack[:]) == nil)
	outer, inner: Container
	testing.expect_value(t, mount(&outer, fx.path, {{"pack", 0, i64(len(pack))}}, {compression = {{"pack", .Zlib, i64(len(leaf))}}}), w.Error.None)
	testing.expect_value(t, mount_child(&inner, &outer, "pack", {{"sub/leaf", 0, i64(len(leaf))}}, {compression = {{"sub/leaf", .Gzip, 8}}}), w.Error.None)
	testing.expect_value(t, w.run_with_data(proc(c: ^Container) -> w.Error {
		fs := filesystem(c)
		root, e := w.ls(".", fs)
		defer w.free_listing(root)
		if e != .None || len(root) != 1 || root[0].name != "sub" || root[0].kind != .Directory { return .Invalid }
		if w.write_file_at("sub/leaf", transmute([]byte)string("NEW"), 1, fs).err != .None { return .Invalid }
		old := try_view(c, "sub/leaf") or_return
		defer release_view(&old)
		if string(old.bytes) != "oNEWpack" { return .Invalid }
		hold := subview(&old, 1, 3) or_return
		defer release_view(&hold)
		release_view(&old)
		if n, err := w.async_write_file("sub/leaf", transmute([]byte)string("sameSIZE"), fs)->await(); err != .None || n != 8 { return .Invalid }
		w.rename_path("sub", "other", fs) or_return
		if w.rename_path("other", "other/bad", fs) == .None || w.mkdir_all("../escape", fs) == .None ||
			w.mkdir_all("other/leaf/bad", fs) == .None { return .Invalid }
		fresh, fe := w.async_read_file("other/leaf", fs)->await()
		defer delete(fresh, runtime.heap_allocator())
		if fe != .None || string(fresh) != "sameSIZE" { return .Invalid }
		w.remove_path("other/leaf", fs) or_return
		_, missing := w.stat_path("sub/leaf", fs)
		return .None if string(hold.bytes) == "NEW" && missing != .None else .Invalid
	}, &inner, real_api_options()), w.Error.None)
	testing.expect_value(t, unmount(&inner), w.Error.None)
	testing.expect_value(t, unmount(&outer), w.Error.None)
	disk, err := os.read_entire_file(fx.path, context.allocator)
	defer delete(disk)
	testing.expect(t, err == nil && string(disk) == string(pack[:]))
}

@(test)
child_pins_edited_parent_version :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 1)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount(&c, fx.path, {{"New/x", 0, 1}}, {paths = .Archive}), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	testing.expect_value(t, w.run_with_data(proc(c: ^Container) -> w.Error {
		fs := filesystem(c)
		if w.write_file("New\\Pack", transmute([]byte)string("first"), fs).err != .None { return .Invalid }
		child: Container
		if _, err := async_mount_child(&child, c, "new/pack", {{"file", 0, 5}})->await(); err != .None { return err }
		defer unmount(&child)
		if w.write_file("NEW/pack", transmute([]byte)string("later"), fs).err != .None { return .Invalid }
		w.remove_path("new/pack", fs) or_return
		v := try_view(&child, "file") or_return
		defer release_view(&v)
		return .None if string(v.bytes) == "first" else .Invalid
	}, &c, real_api_options()), w.Error.None)
}

@(test)
memory_mount_concurrent_ranges_and_persistent_export :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount_empty(&c), w.Error.None)
	err := w.run_with_data(proc(a: Path_Case) -> w.Error {
		fs := a.fs
		w.create_file("f", fs) or_return
		futures: [32]w.Future(int)
		payloads: [32][4]byte
		for &f, i in futures {
			for &b in payloads[i] { b = byte(i + 1) }
			f = w.async_write_file_at("f", payloads[i][:], i64(4 * i), fs)
		}
		ok := true
		for f in futures {
			n, ferr := f->await()
			if n != 4 || ferr != .None { ok = false }
		}
		if !ok { return .Invalid }
		if n, ce := w.async_copy_file("f", a.prefix, fs, {})->await(); n != size_of(payloads) || ce != .None { return .Invalid }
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
	}, Path_Case{filesystem(&c), fx.path}, w.Options{workers = 4, blocking_workers = 4, pool_capacity = 64})
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, unmount(&c), w.Error.None)
	data, derr := os.read_entire_file(fx.path, context.allocator)
	defer delete(data)
	testing.expect(t, derr == nil && len(data) == 128)
	for b, i in data { testing.expect_value(t, b, byte(i / 4 + 1)) }
}

@(test)
flat_names_and_catalog_edits :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 8)
	if !ok { return }
	defer fixture_remove(fx)
	c: Container
	testing.expect_value(t, mount(&c, fx.path, {{"dir", 0, 4}, {"dir/f", 4, 4}}), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	fs := filesystem(&c)
	testing.expect_value(t, fs.ops.change(fs.data, {op = .Remove, path = "dir"}).err, w.Error.Invalid)
	v, err := try_view(&c, "dir/f")
	defer release_view(&v)
	testing.expect(t, err == .None && len(v.bytes) == 4)

	table: Catalog
	mc, merr := catalog_mount(&table, .Archive, fx.path, {{"d/old", 0, 2}, {"d/other", 0, 3}})
	testing.expect_value(t, merr, w.Error.None)
	defer testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	testing.expect_value(t, catalog_put(&table, "d/other", transmute([]byte)string("override")), w.Error.None)
	mfs := filesystem(mc)
	testing.expect_value(t, mfs.ops.change(mc, {op = .Rename, path = "d/old", destination = "d/new"}).err, w.Error.None)
	mv, me := catalog_try_view(&table, "D/New")
	testing.expect_value(t, me, w.Error.None)
	defer release_view(&mv)
	merged := catalog_filesystem(&table)
	items, le := merged.ops.list(&table, "D", runtime.heap_allocator())
	defer w.free_listing(items)
	info, se := merged.ops.stat(&table, "D/Other")
	testing.expect(t, le == .None && len(items) == 2 && items[0].name == "new" && items[1].size == 8 && se == .None && info.size == 8)
}
