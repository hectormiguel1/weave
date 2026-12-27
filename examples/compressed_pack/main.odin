package main

import "base:runtime"
import "core:compress/deflate"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import cf "../../containerfs"
import w "../.."

// This synthetic archive supplies the index that a real format parser would read.
PAYLOAD :: "the file inside the compressed pack"
Index :: struct { path: string, stored, inner: i64 }

app :: proc(index: Index) -> w.Error {
	outer, child: cf.Container
	pack := []cf.Entry{{"inner.pack", 0, index.stored}}
	pack_opts := cf.Mount_Options{compression = {{"inner.pack", .Zlib, index.inner}}}
	if _, e := cf.async_mount(&outer, index.path, pack, options = pack_opts)->await(); e != .None { return e }
	defer cf.unmount(&outer)

	// The child's offsets refer to the inflated pack. Its first three bytes
	// are a plain header. The remaining bytes form one gzip member.
	files := []cf.Entry{{"header", 0, 3}, {"file", 3, index.inner-3}}
	file_opts := cf.Mount_Options{compression = {{"file", .Gzip, len(PAYLOAD)}}}
	if _, e := cf.async_mount_child(&child, &outer, "inner.pack", files, options = file_opts)->await(); e != .None { return e }
	defer cf.unmount(&child)

	// Optional FIFO for many asynchronous range requests. The first file
	// request populates the decoded cache. Close drains admitted tickets.
	q: cf.View_Ring
	if e := cf.view_ring_init(&q, &child, 4); e != .None { return e }
	defer cf.view_ring_destroy(&q)
	loop := w.async(cf.view_ring_run, &q)
	if loop.failed { return loop.ready_error }
	defer w.cancel_and_join(loop)
	if _, e := cf.view_ring_submit(&q, "file", 4, 4); e != .None { return e }
	if _, e := cf.view_ring_submit(&q, "header"); e != .None { return e }
	cf.view_ring_close(&q)
	for expected, i in ([2]string{"file", "HDR"}) {
		item, err := cf.view_ring_recv(&q, w.deadline_after(5*time.Second))
		if err != .None { return err }
		if item.err != .None { return item.err }
		defer cf.release_view(&item.view)
		if item.ticket != u64(i+1) || string(item.view.bytes) != expected { return .Invalid }
		fmt.println("range", item.ticket, string(item.view.bytes))
	}
	if _, e := loop->await(); e != .None { return e }

	// Borrow the cached member directly. No new request or payload copy.
	v, err := cf.try_view(&child, "file")
	if err != .None { return err }
	defer cf.release_view(&v)
	if string(v.bytes) != PAYLOAD { return .Invalid }

	// The ordinary FS API returns an independent, caller-owned copy.
	data, load_err := w.async_read_file("file", cf.filesystem(&child))->await()
	defer delete(data, runtime.heap_allocator())
	if load_err != .None { return load_err }
	if string(data) != PAYLOAD { return .Invalid }
	fmt.println(string(data))
	return .None
}

// The catalog owns every mount and serves a single logical namespace.
// Set it up before the runtime starts, since mounting can block.
catalog_demo :: proc(index: Index) -> w.Error {
	table: cf.Catalog
	table.budget.limit = 8 << 20
	defer cf.catalog_destroy(&table)
	parent, err := cf.catalog_mount(&table, .Archive, index.path,
		{{"Inner.pack", 0, index.stored}}, {compression = {{"inner.pack", .Zlib, index.inner}}})
	if err != .None { return err }
	_, child_err := cf.catalog_mount(&table, .Zone, "inner.pack",
		{{"Dir/File", 3, index.inner-3}}, {compression = {{"dir/file", .Gzip, len(PAYLOAD)}}}, parent = parent)
	if child_err != .None { return child_err }
	return w.run_with_data(proc(t: ^cf.Catalog) -> w.Error {
		fs := cf.catalog_filesystem(t)
		if e := cf.catalog_put(t, "dir/file", transmute([]byte)string("edit")); e != .None { return e }
		data, e := w.async_read_file("DIR\\FILE", fs)->await()
		defer delete(data, runtime.heap_allocator())
		if e != .None { return e }
		if string(data) != "edit" { return .Invalid }
		if revert_err := cf.catalog_revert(t, "dir/file"); revert_err != .None { return revert_err }
		original, ve := cf.catalog_view(t, "DIR/FILE")
		if ve != .None { return ve }
		defer cf.release_view(&original)
		if string(original.bytes) != PAYLOAD { return .Invalid }
		fmt.println("catalog", string(data), "->", string(original.bytes))
		return .None
	}, &table)
}

demo :: proc() -> w.Error {
	leaf, outer: [dynamic]byte
	defer delete(leaf)
	defer delete(outer)
	if deflate.compress_gzip(&leaf, transmute([]byte)string(PAYLOAD)) != nil { return .IO }
	inner := make([]byte, 3+len(leaf))
	defer delete(inner)
	copy(inner, transmute([]byte)string("HDR"))
	copy(inner[3:], leaf[:])
	if deflate.compress_zlib(&outer, inner) != nil { return .IO }
	f, err := os.create_temp_file("", "weave_compressed_*.bin")
	if err != nil { return .IO }
	path := strings.clone(os.name(f))
	defer delete(path)
	defer os.remove(path)
	n, write_err := os.write(f, outer[:])
	close_err := os.close(f)
	if write_err != nil || close_err != nil || n != len(outer) { return .IO }
	index := Index{path, i64(len(outer)), i64(len(inner))}
	if e := w.run_with_data(app, index, w.Options{workers = 1, blocking_workers = 1}); e != .None { return e }
	return catalog_demo(index)
}

main :: proc() {
	if err := demo(); err != .None {
		fmt.eprintln("compressed pack failed", err)
		os.exit(1)
	}
}
