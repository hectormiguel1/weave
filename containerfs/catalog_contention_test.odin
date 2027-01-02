#+test
package containerfs

import "base:runtime"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import w ".."

@(private)
Read_Gate :: struct {
	runtime_id: u64,
	table: ^Catalog,
	err: w.Error,
	done: bool,
}

@(private)
read_contended :: proc(g: ^Read_Gate) -> w.Error {
	t := g.table
	sync.atomic_store(&g.runtime_id, w.runtime_current_id())
	if v, e := catalog_try_view(t, "file"); e != .Busy {
		tmp := v
		release_view(&tmp)
		return .Invalid
	}
	fs := catalog_filesystem(t)
	buf: [4]byte
	a := w.async_read_file("file", fs)
	defer w.cancel_and_join(a)
	b := w.async_read_file_at("file", buf[:], 0, fs)
	defer w.cancel_and_join(b)
	// On a single scheduler worker this task must park for its lookup,
	// leaving the worker available to start both child reads.
	v, err := catalog_view(t, "file")
	defer release_view(&v)
	if err != .None { return err }
	bytes, load_err := a->await()
	defer delete(bytes, runtime.heap_allocator())
	n, read_err := b->await()
	if load_err != .None { return load_err }
	if read_err != .None { return read_err }
	if string(v.bytes) != "test" || string(bytes) != "test" || n != 4 || string(buf[:]) != "test" { return .Invalid }
	return .None
}

@(private)
read_gate_runner :: proc(p: rawptr) {
	g := (^Read_Gate)(p)
	g.err = w.run_with_data(read_contended, g, w.Options{workers = 1, blocking_workers = 3})
	sync.atomic_store(&g.done, true)
}

@(test)
catalog_waits_for_unrelated_mount_writer :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 4)
	if !ok { return }
	defer fixture_remove(f)
	table: Catalog
	defer testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	low, le := catalog_mount(&table, .Archive, f.path, {{"file", 0, 4}})
	high, he := catalog_mount(&table, .Overlay, f.path, {{"other", 0, 4}})
	if !testing.expect(t, le == .None && he == .None) { return }
	for c, i in ([2]^Container{low, high}) {
		name := "other" if i == 1 else "file"
		r := filesystem(c).ops.change(c, {op = .Write, path = name, bytes = transmute([]byte)string("test")})
		testing.expect_value(t, r.err, w.Error.None)
	}
	g := Read_Gate{table = &table}
	sync.mutex_lock(&high.tree.mu)
	th := thread.create_and_start_with_data(&g, read_gate_runner)
	start := time.tick_now()
	// catalog_view tries the lookup inline before falling back to the
	// blocking pool. Its transient access pin is not a blocked reader.
	waiters := 0
	for !sync.atomic_load(&g.done) && time.tick_since(start) < 5*time.Second {
		if sync.atomic_load(&table.access) == 3 {
			snapshot: [3]w.Task_Info
			info, err := w.runtime_snapshot(sync.atomic_load(&g.runtime_id), snapshot[:])
			if err == .None && info.parked == 3 && info.written == 3 {
				waiters = sync.atomic_load(&table.access)
				if waiters == 3 { break }
			}
		}
		thread.yield()
	}
	sync.mutex_unlock(&high.tree.mu)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, waiters, 3)
	testing.expect_value(t, g.err, w.Error.None)
	// A failed try lookup and every successful lookup drop the losing or
	// retained version reference, even when the failure is a range error.
	_, e := catalog_try_view(&table, "file", 5)
	testing.expect_value(t, e, w.Error.Invalid)
	testing.expect_value(t, sync.atomic_load(&low.tree.nodes[0].blob.refs), 1)
}

@(private)
Patch_Gate :: struct { c: ^Container, result: w.Transfer }

@(private)
patch_runner :: proc(p: rawptr) {
	g := (^Patch_Gate)(p)
	g.result = filesystem(g.c).ops.change(g.c, {
		op = .Write_At, path = "cold", offset = 1, bytes = transmute([]byte)string("A"),
	})
}

@(test)
cold_patch_keeps_unrelated_views_available :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 0)
	if !ok { return }
	defer fixture_remove(f)
	z := encode_fixture(.Zlib, transmute([]byte)string("test"))
	defer delete(z)
	testing.expect(t, os.write_entire_file(f.path,z[:]) == nil)
	c: Container
	err := mount(&c, f.path, {{"cold", 0, i64(len(z))}}, {compression = {{"cold", .Zlib, 4}}})
	if !testing.expect_value(t, err, w.Error.None) { return }
	defer testing.expect_value(t, unmount(&c), w.Error.None)
	r := filesystem(&c).ops.change(&c, {op = .Write, path = "other", bytes = transmute([]byte)string("warm")})
	testing.expect_value(t, r.err, w.Error.None)
	// The decode cannot reserve space while we hold the cache budget.
	// A writer preparing a new version must still admit unrelated views.
	sync.lock(&c.cache.budget.mu)
	g := Patch_Gate{c = &c}
	th := thread.create_and_start_with_data(&g, patch_runner)
	start := time.tick_now()
	available := false
	for time.tick_since(start) < 5*time.Second {
		if sync.mutex_try_lock(&c.tree.writer) {
			sync.mutex_unlock(&c.tree.writer)
		} else {
			v, e := try_view(&c, "other")
			available = e == .None && string(v.bytes) == "warm"
			release_view(&v)
			if available { break }
		}
		thread.yield()
	}
	sync.unlock(&c.cache.budget.mu)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, available)
	testing.expect_value(t, g.result.err, w.Error.None)
	v, e := try_view(&c, "cold")
	defer release_view(&v)
	testing.expect(t, e == .None && string(v.bytes) == "tAst")
}

@(test)
catalog_keeps_valid_members_of_ambiguous_archive :: proc(t: ^testing.T) {
	f, ok := fixture_make(t, 8)
	if !ok { return }
	defer fixture_remove(f)
	table: Catalog
	defer testing.expect_value(t, catalog_destroy(&table), w.Error.None)
	_, err := catalog_mount(&table, .Archive, f.path, {
		{"../bad",0,1}, {"a/./bad",0,1}, {"a",0,2}, {"a/b",0,3}, {"good",0,4},
	})
	if !testing.expect_value(t, err, w.Error.None) { return }
	fs := catalog_filesystem(&table)
	root, re := fs.ops.list(&table, ".", runtime.heap_allocator())
	defer w.free_listing(root)
	testing.expect(t, re == .None && len(root) == 2 && root[0].name == "a" && root[0].size == 2 && root[1].name == "good")
	children, ce := fs.ops.list(&table, "a", runtime.heap_allocator())
	defer w.free_listing(children)
	testing.expect(t, ce == .None && len(children) == 1 && children[0].name == "b")
	for path, i in ([4]string{"../bad","a","a/b","good"}) {
		info, se := fs.ops.stat(&table, path)
		testing.expect(t, se == .None && info.kind == .File && info.size == i64(i+1))
	}
}
