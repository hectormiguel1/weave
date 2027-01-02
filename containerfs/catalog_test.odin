#+test
package containerfs

import "base:runtime"
import "core:os"
import "core:testing"
import w ".."

@(private)
expect_catalog :: proc(t: ^testing.T, table: ^Catalog, expected: string) {
	v, err := catalog_try_view(table, "//FOLDER\\name")
	testing.expect_value(t, err, w.Error.None)
	defer release_view(&v)
	testing.expect_value(t, string(v.bytes), expected)
}

@(test)
catalog_layers_and_edits :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(f)
	testing.expect(t, os.write_entire_file(f.path, transmute([]byte)string("01234567")) == nil)
	table: Catalog
	add := proc(t: ^testing.T, table: ^Catalog, path: string, layer: Layer, offset: int, priority: int = 0) {
		_, e := catalog_mount(table, layer, path, {{"Folder/Name", i64(offset),1}}, priority = priority)
		testing.expect_value(t, e, w.Error.None)
	}
	add(t, &table, f.path, .Zone, 0)
	add(t, &table, f.path, .Zone, 1)
	expect_catalog(t, &table, "0")
	add(t, &table, f.path, .Archive, 2, 3)
	add(t, &table, f.path, .Archive, 3, 3)
	expect_catalog(t, &table, "2")
	add(t, &table, f.path, .Archive, 4, 1)
	expect_catalog(t, &table, "4")
	add(t, &table, f.path, .Loose, 5)
	testing.expect_value(t, catalog_loose(&table, "/folder/name", f.path), w.Error.None)
	expect_catalog(t, &table, "01234567")
	add(t, &table, f.path, .Overlay, 6)
	add(t, &table, f.path, .Overlay, 7)
	expect_catalog(t, &table, "7")
	key := "folder/name"
	buf := [3]byte{'n','e','w'}
	testing.expect_value(t, catalog_put(&table,key,buf[:]), w.Error.None)
	buf[0] = 'X'
	expect_catalog(t, &table, "new")
	v, e := catalog_try_view(&table,key)
	testing.expect(t, v.owner != nil && v.owner.methods != nil)
	testing.expect_value(t,e,w.Error.None)
	testing.expect_value(t, catalog_put(&table,key,transmute([]byte)string("newer")), w.Error.None)
	expect_catalog(t, &table, "newer")
	testing.expect_value(t, catalog_revert(&table,key), w.Error.Busy)
	testing.expect_value(t, catalog_destroy(&table), w.Error.Busy)
	testing.expect_value(t, string(v.bytes), "new")
	release_view(&v)
	testing.expect_value(t, catalog_put(&table,key,nil), w.Error.None)
	expect_catalog(t, &table, "")
	testing.expect_value(t, catalog_revert(&table,"FOLDER\\NAME"), w.Error.None)
	expect_catalog(t, &table, "7")
	fs := catalog_filesystem(&table)
	testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	testing.expect_value(t, fs.read_at(fs.data,key,buf[:],0).err, w.Error.Closed)
}

@(test)
catalog_loose_rejects_dead_catalog_before_disk :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(f)
	missing, _ := os.join_path({f.dir, "missing.bin"}, context.allocator)
	defer delete(missing)
	testing.expect_value(t, catalog_loose(nil, "name", missing), w.Error.Invalid)
	table: Catalog
	testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	testing.expect_value(t, catalog_loose(&table, "name", missing), w.Error.Closed)
}

@(private)
catalog_read_app :: proc(table: ^Catalog) -> w.Error {
	fs := catalog_filesystem(table)
	bytes, e := w.async_read_file("A\\B",fs)->await()
	defer delete(bytes,runtime.heap_allocator())
	if e != .None || string(bytes) != "content" { return .IO }
	buf: [3]byte
	tr := w.read_file_at("/a/b",buf[:],1,fs)
	if tr.err != .None || string(buf[:]) != "ont" { return .Invalid }
	v, ve := catalog_view(table, "a/b")
	defer release_view(&v)
	if ve != .None || string(v.bytes) != "content" { return .Invalid }
	return .None
}

@(test)
catalog_nested_compressed_and_auto_unmount :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(f)
	leaf := encode_fixture(.Gzip,transmute([]byte)string("content"))
	defer delete(leaf)
	pack := encode_fixture(.Zlib, leaf[:])
	defer delete(pack)
	testing.expect(t, os.write_entire_file(f.path, pack[:]) == nil)
	n := i64(len(leaf))
	table: Catalog
	table.budget.limit = len(leaf)+7
	parent, err := catalog_mount(&table,.Archive,f.path,{{"pack",0,i64(len(pack))}}, {compression = {{"PACK",.Zlib,n}}})
	testing.expect_value(t, err, w.Error.None)
	_, ce := catalog_mount(&table,.Zone,"Pack",{{"a/b",0,n}}, {compression = {{"A/B",.Gzip,7}}},parent = parent)
	testing.expect_value(t, ce, w.Error.None)
	testing.expect_value(t, w.run_with_data(catalog_read_app,&table), w.Error.None)
	testing.expect_value(t, cache_usage(&table.budget), table.budget.limit)
	v, e := catalog_try_view(&table,"A/B")
	testing.expect_value(t,e,w.Error.None)
	testing.expect_value(t, catalog_destroy(&table), w.Error.Busy)
	release_view(&v)
	testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	testing.expect_value(t, cache_usage(&table.budget), 0)
}
