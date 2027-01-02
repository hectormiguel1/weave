#+test
package containerfs

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "core:os"
import "core:testing"
import "core:thread"
import w ".."

@(private)
encode_fixture :: proc(codec: Codec, src: []byte) -> [dynamic]byte {
	buf: [dynamic]byte
	e: compress.Error
	switch codec {
	case .Zlib: e = deflate.compress_zlib(&buf, src)
	case .Deflate: e = deflate.compress_raw(&buf, src)
	case .Gzip: e = deflate.compress_gzip(&buf, src)
	case .LZ4_Block: e = lz4.compress_block(&buf, src)
	case .LZ4_Frame: e = lz4.compress_frame(&buf, src)
	}
	assert(e == nil)
	return buf
}

@(test)
compressed_members_and_independent_subviews :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	plain := transmute([]byte)string("0123456789012345678901234567890123456789")
	for codec in Codec {
		encoded := encode_fixture(codec, plain)
		defer delete(encoded)
		testing.expect(t, os.write_entire_file(fx.path, encoded[:]) == nil)
		c: Container
		entries := []Entry{{"asset", 0, i64(len(encoded))}}
		opts := Mount_Options{compression = []Compression{{"asset", codec, i64(len(plain))}}}
		testing.expect_value(t, mount(&c, fx.path, entries, opts), w.Error.None)
		_, cold := try_view(&c, "asset")
		testing.expect_value(t, cold, w.Error.Busy)
		fs := filesystem(&c)
		out, e := fs.load(fs.data, "asset", context.allocator)
		defer delete(out)
		testing.expect_value(t, e, w.Error.None)
		testing.expect_value(t, string(out), string(plain))
		testing.expect_value(t, cache_usage(&c.cache.local), 0) // load leaves the cache alone
		_, cold = try_view(&c, "asset")
		testing.expect_value(t, cold, w.Error.Busy)
		first: [1]byte
		testing.expect_value(t, fs.read_at(fs.data, "asset", first[:], 0).err, w.Error.None)
		warm, we := fs.load(fs.data, "asset", context.allocator)
		defer delete(warm)
		testing.expect_value(t, we, w.Error.None)
		testing.expect_value(t, string(warm), string(plain))
		v, err := try_view(&c, "asset", 1, 12)
		testing.expect_value(t, err, w.Error.None)
		testing.expect_value(t, string(v.bytes), string(plain[1:13]))
		child, se := subview(&v, 2, 4)
		testing.expect_value(t, se, w.Error.None)
		testing.expect(t, raw_data(child.bytes) == raw_data(v.bytes[2:]))
		release_view(&v)
		testing.expect_value(t, unmount(&c), w.Error.Busy)
		testing.expect_value(t, string(child.bytes), "3456")
		release_view(&child)
		buf: [5]byte
		tr := fs.read_at(fs.data, "asset", buf[:], i64(len(plain)-2))
		testing.expect_value(t, tr.n, 2)
		testing.expect_value(t, tr.err, w.Error.EOF)
		testing.expect_value(t, string(buf[:2]), "89")
		testing.expect_value(t, unmount(&c), w.Error.None)
	}
}

@(private)
Nested_Test :: struct { path: string, outer_size, inner_size, plain_size: i64 }

@(private)
nested_app :: proc(args: Nested_Test) -> w.Error {
	root, inner: Container
	parent_entries := []Entry{{"pack", 0, args.outer_size}}
	child_entries := []Entry{{"payload", 3, args.inner_size-3}, {"header", 0, 3}}
	parent_opts := Mount_Options{compression = []Compression{{"pack", .Zlib, args.inner_size}}}
	child_opts := Mount_Options{compression = []Compression{{"payload", .Gzip, args.plain_size}}}
	if _, e := async_mount(&root, args.path, parent_entries, options = parent_opts)->await(); e != .None { return e }
	defer unmount(&root)
	if _, e := async_mount_child(&inner, &root, "pack", child_entries, options = child_opts)->await(); e != .None { return e }
	defer unmount(&inner)
	if unmount(&root) != .Busy { return .Invalid }
	h, he := try_view(&inner, "header")
	if he != .None { return he }
	defer release_view(&h)
	if string(h.bytes) != "hdr" || raw_data(h.bytes) != raw_data(root.cache.slots[0].data) { return .Invalid }
	fs := filesystem(&inner)
	f := w.async_read_file("payload", fs)
	defer w.cancel_and_join(f)
	v, e := view(&inner, "payload", 4, 4)
	if e != .None { return e }
	defer release_view(&v)
	if string(v.bytes) != "pack" { return .Invalid }
	data, err := f->await()
	defer delete(data, runtime.heap_allocator())
	if err != .None || string(data) != "one pack inside another" { return .Invalid }
	a, b: [3]byte
	reqs := []w.Read_Range{{"payload", a[:], 0}, {"payload", b[:], 9}}
	results: [2]w.Transfer
	n, batch_err := w.read_files_at(reqs, results[:], fs)
	if batch_err != .None || n != 2 || string(a[:]) != "one" || string(b[:]) != "ins" { return .Invalid }
	return .None
}

@(test)
nested_async_compression :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	plain := transmute([]byte)string("one pack inside another")
	leaf := encode_fixture(.Gzip, plain)
	defer delete(leaf)
	pack := make([]byte, 3 + len(leaf))
	defer delete(pack)
	copy(pack, transmute([]byte)string("hdr"))
	copy(pack[3:], leaf[:])
	outer := encode_fixture(.Zlib, pack)
	defer delete(outer)
	testing.expect(t, os.write_entire_file(fx.path, outer[:]) == nil)
	args := Nested_Test{fx.path, i64(len(outer)), i64(len(pack)), i64(len(plain))}
	testing.expect_value(t, w.run_with_data(nested_app, args, w.Options{workers = 1, blocking_workers = 1}), w.Error.None)
}

@(test)
compressed_validation_and_cache_pressure :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	src := transmute([]byte)string("eight888")
	encoded := encode_fixture(.Zlib, src)
	defer delete(encoded)
	size := i64(len(encoded))
	append(&encoded, 99)
	testing.expect(t, os.write_entire_file(fx.path, encoded[:]) == nil)
	entries := []Entry{{"a",0,size}, {"b",0,size}, {"bad",0,size+1}, {"wrong",0,size}}
	c: Container
	test := proc(c: ^Container, path: string, entries: []Entry, spec: []Compression) -> w.Error {
		return mount(c, path, entries, Mount_Options{cache_bytes = 8, compression = spec})
	}
	testing.expect_value(t, test(&c, fx.path, entries, {{"a",.Zlib,9}}), w.Error.Capacity)
	testing.expect_value(t, test(&c, fx.path, entries, {{"a",.Zlib,-1}}), w.Error.Invalid)
	testing.expect_value(t, test(&c, fx.path, entries, {{"a",.Zlib,8},{"a",.Zlib,8}}), w.Error.Invalid)
	testing.expect_value(t, test(&c, fx.path, entries, {{"missing",.Zlib,8}}), w.Error.Invalid)
	spec := []Compression{{"a",.Zlib,8},{"b",.Zlib,8},{"bad",.Zlib,8},{"wrong",.Zlib,7}}
	testing.expect_value(t, test(&c, fx.path, entries, spec), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	buf: [8]byte
	child: Container
	testing.expect_value(t, mount_child(&child,&c,"bad",nil), w.Error.IO)
	testing.expect_value(t, read_at(&c,"wrong",buf[:],0).err, w.Error.IO)
	testing.expect_value(t, c.cache.used, 0)
	testing.expect_value(t, mount_child(&child,&c,"a",{{"leaf",0,8}}), w.Error.None)
	testing.expect_value(t, read_at(&c,"b",buf[:],0).err, w.Error.Capacity)
	testing.expect_value(t, read_at(&child,"leaf",buf[:],0).err, w.Error.None)
	testing.expect_value(t, string(buf[:]), string(src))
	testing.expect_value(t, unmount(&child), w.Error.None)
	testing.expect_value(t, read_at(&c,"b",buf[:],0).err, w.Error.None)
	_, miss := try_view(&c, "a")
	testing.expect_value(t, miss, w.Error.Busy)
	testing.expect_value(t, c.cache.used, 8)
}

@(private)
Reader :: struct { c: ^Container, data: [^]byte, err: w.Error }

@(private)
race_decode :: proc(data: rawptr) {
	r := (^Reader)(data)
	r.err = with_view(r.c, "payload", r, proc(user: rawptr, bytes: []byte) {
		state := (^Reader)(user)
		state.data = raw_data(bytes)
	})
}

@(test)
compressed_concurrent_first_read :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	src := make([]byte, 1024*1024)
	defer delete(src)
	compressed := encode_fixture(.Zlib, src)
	defer delete(compressed)
	testing.expect(t, os.write_entire_file(fx.path, compressed[:]) == nil)
	c: Container
	opts := Mount_Options{compression = {{"payload", .Zlib, i64(len(src))}}, cache_bytes = len(src)}
	testing.expect_value(t, mount(&c, fx.path, {{"payload", 0, i64(len(compressed))}}, opts), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	readers: [8]Reader
	threads: [8]^thread.Thread
	for &r,i in readers {
		r.c = &c
		threads[i] = thread.create_and_start_with_data(&r, race_decode)
	}
	for th in threads { thread.join(th); thread.destroy(th) }
	for r in readers {
		testing.expect_value(t, r.err, w.Error.None)
		testing.expect(t, r.data != nil && r.data == readers[0].data)
	}
	testing.expect_value(t, c.cache.used, len(src))
}

@(test)
compressed_empty_and_corruption :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	z := encode_fixture(.Zlib, nil)
	defer delete(z)
	n := len(z)
	reserve(&z, 2*n); append(&z, ..z[:n])
	z[len(z)-1] ~= 1
	testing.expect(t, os.write_entire_file(fx.path, z[:]) == nil)
	c: Container
	opts := Mount_Options{compression = {{"empty",.Zlib,0},{"corrupt",.Zlib,0}}}
	testing.expect_value(t, mount(&c, fx.path, {{"empty",0,i64(n)},{"corrupt",i64(n),i64(n)}}, opts), w.Error.None)
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	data, err := load(&c, "empty", context.allocator)
	defer delete(data)
	testing.expect_value(t, err, w.Error.None)
	testing.expect_value(t, len(data), 0)
	_, broken := load(&c, "corrupt", context.allocator)
	testing.expect_value(t, broken, w.Error.IO)
}

// Race cache replacement against independent leases. The one-entry budget
// allows a competing cold read to fail with Capacity while a lease is live.
@(private)
Cache_Racer :: struct { c: ^Container, phase: int, err: w.Error }

@(private)
race_cache_replacement :: proc(data: rawptr) {
	r := (^Cache_Racer)(data)
	context.allocator = runtime.panic_allocator()
	for i in 0..<256 {
		name := "a" if (i+r.phase)%2 == 0 else "b"
		buf: [1]byte
		tr := read_at(r.c, name, buf[:], 0)
		if tr.err == .Capacity { continue }
		if tr.err != .None || tr.n != 1 || buf[0] != name[0] { r.err = .IO; return }
		v, e := try_view(r.c, name)
		if e == .Busy { continue } // evicted after the copy
		if e != .None { r.err = e; return }
		defer release_view(&v)
		child, se := subview(&v, 1, 3)
		if se != .None { r.err = se; return }
		defer release_view(&child)
		thread.yield()
		if child.bytes[2] != name[0] || v.bytes[0] != name[0] { r.err = .Invalid; return }
	}
}

@(test)
compressed_eviction_with_concurrent_views :: proc(t: ^testing.T) {
	fx, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(fx)
	a := encode_fixture(.Zlib, transmute([]byte)string("aaaa"))
	b := encode_fixture(.Zlib, transmute([]byte)string("bbbb"))
	defer delete(a)
	defer delete(b)
	n := i64(len(a))
	append(&a, ..b[:])
	testing.expect(t, os.write_entire_file(fx.path, a[:]) == nil)
	c: Container
	opts := Mount_Options{compression = {{"a", .Zlib, 4}, {"b", .Zlib, 4}}, cache_bytes = 4}
	testing.expect_value(t, mount(&c, fx.path, {{"a", 0, n}, {"b", n, i64(len(b))}}, opts), w.Error.None)
	racers: [4]Cache_Racer
	threads: [4]^thread.Thread
	for &r, i in racers {
		r.c, r.phase = &c, i
		threads[i] = thread.create_and_start_with_data(&r, race_cache_replacement)
	}
	for th in threads { thread.join(th); thread.destroy(th) }
	for r in racers { testing.expect_value(t, r.err, w.Error.None) }
	testing.expect_value(t, c.cache.used, 4)
	testing.expect_value(t, unmount(&c), w.Error.None)
}
