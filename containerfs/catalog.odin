package containerfs

import "base:runtime"
import "core:log"
import "core:os"
import "core:sync"
import w ".."

Layer :: enum { Overlay, Loose, Archive, Zone }

// A zero Catalog is ready for use. Set budget.limit before adding mounts.
// The catalog owns stable heap addresses and tears mounts down in reverse
// order. Do not manually unmount or free the returned, borrowed containers.
Catalog :: struct {
	budget: Cache_Budget,
	sources: [dynamic]Source,
	access: int, // readers >= 0, exclusive mutation -1, retired -2
}

@(private) Source :: struct {
	c: ^Container,
	layer: Layer,
	priority, children: int,
	edit: bool,
}

@(private) catalog_write :: proc(t: ^Catalog) -> w.Error {
	if t == nil { return .Invalid }
	if state, ok := sync.atomic_compare_exchange_strong(&t.access, 0, -1); !ok {
		if state == -2 { return .Closed }
		return .Busy
	}
	return .None
}

// This synchronous operation can map files and decode the parent member.
// For children, path is the parent's logical member name.
catalog_mount :: proc(
	t: ^Catalog, layer: Layer, path: string, entries: []Entry,
	options: Mount_Options = {}, priority: int = 0, parent: ^Container = nil,
) -> (container: ^Container, err: w.Error) {
	catalog_write(t) or_return
	defer sync.atomic_store(&t.access, 0)
	context.allocator = runtime.heap_allocator()
	parent_index := -1
	if parent != nil {
		for src, i in t.sources {
			if src.c == parent && !src.edit { parent_index = i; break }
		}
		if parent_index < 0 { return nil, .Invalid }
	}
	opts := options
	opts.paths = .Archive
	if opts.budget != nil && opts.budget != &t.budget { return nil, .Invalid }
	opts.budget = &t.budget
	c, alloc_err := new(Container)
	if alloc_err != nil { return nil, .Out_Of_Memory }
	err = mount_over(c, parent, path, entries, opts)
	if err != .None { free(c); return nil, err }
	if _, e := append(&t.sources, Source{c = c, layer = layer, priority = priority}); e != nil {
		_ = unmount(c)
		free(c)
		return nil, .Out_Of_Memory
	}
	if parent_index >= 0 { t.sources[parent_index].children += 1 }
	log.debugf("containerfs: catalog mounted %q (layer=%v entries=%d priority=%d has_parent=%v)",
		path, layer, len(entries), priority, parent != nil)
	return c, .None
}

// Map a single physical file under an explicit logical name. Lookup never
// joins untrusted archive keys to a host directory or probes the host.
catalog_loose :: proc(t: ^Catalog, name, path: string, layer: Layer = .Loose) -> w.Error {
	if layer != .Loose && layer != .Overlay { return .Invalid }
	if t == nil { return .Invalid }
	// Skip the disk probe for a retired catalog. catalog_mount re-checks under catalog_write.
	if sync.atomic_load(&t.access) == -2 { return .Closed }
	f, err := os.open(path, {.Read})
	if err != nil {
		log.debugf("containerfs: catalog_loose open %q failed: %v", path, err)
		return .IO
	}
	defer os.close(f)
	size, se := os.file_size(f)
	if se != nil {
		log.debugf("containerfs: catalog_loose file_size %q failed: %v", path, se)
		return .IO
	}
	_, e := catalog_mount(t, layer, path, {{name, 0, size}})
	return e
}

@(private) edit_index :: proc(t: ^Catalog, path: string) -> int {
	for src, i in t.sources {
		if src.edit && compare_key(src.c.records[0].path, trim_prefix(path)) == 0 { return i }
	}
	return -1
}

// An edit shadows all file layers. Views keep their own version when the
// edit is replaced. Revert still requires the mount itself to be idle.
catalog_put :: proc(t: ^Catalog, path: string, bytes: []byte) -> w.Error {
	if t == nil { return .Invalid }
	context.allocator = runtime.heap_allocator()
	// Copy before taking the exclusive catalog reservation.
	b := prepare_blob(nil, {}, len(bytes), 0, bytes, false) or_return
	published := false
	defer if !published { drop_blob(b) }
	catalog_write(t) or_return
	defer sync.atomic_store(&t.access, 0)
	i := edit_index(t, path)
	c: ^Container
	if i >= 0 {
		c = t.sources[i].c
	} else {
		alloc_err: runtime.Allocator_Error
		c, alloc_err = new(Container)
		if alloc_err != nil { return .Out_Of_Memory }
		opts := Mount_Options{paths = .Archive, budget = &t.budget}
		// Only the canonical name is immutable. All payloads live in blobs.
		records, re := build_index({{path, 0, 0}}, 0, context.allocator, &c.cache, opts)
		if re != .None { free(c); return re }
		c.records = records
		publish_mount(c, context.allocator, .Archive)
	}
	defer if i < 0 && !published {
		_ = unmount(c)
		free(c)
	}
	defer if published {
		log.debugf("containerfs: catalog_put %q (%d bytes, replaced=%v)", path, len(bytes), i >= 0)
	}
	_ = open_tree(c, true) or_return
	defer close_tree(c, true)
	idx, ok := lookup(&c.tree, path, .Archive)
	if !ok { return .Invalid }
	if i < 0 {
		if _, ae := append(&t.sources, Source{c = c, layer = .Overlay, edit = true}); ae != nil {
			return .Out_Of_Memory
		}
	}
	n := &c.tree.nodes[idx]
	old := n.blob
	n.record, n.blob = nil, b
	sync.atomic_store(&c.tree.edited, true)
	published = true
	drop_blob(old)
	return .None
}

catalog_revert :: proc(t: ^Catalog, path: string) -> (err: w.Error) {
	catalog_write(t) or_return
	defer sync.atomic_store(&t.access, 0)
	i := edit_index(t, path)
	if i < 0 {
		log.debugf("containerfs: catalog_revert missing edit %q", path)
		return .Invalid
	}
	c := t.sources[i].c
	defer if err != .None { log.debugf("containerfs: catalog_revert unmount %q failed (%v)", path, err) }
	unmount(c) or_return
	free(c, runtime.heap_allocator())
	ordered_remove(&t.sources, i)
	log.debugf("containerfs: catalog_revert removed %q", path)
	return .None
}

@(private) wins :: proc(src, best: Source) -> bool {
	if best.c == nil || src.edit != best.edit { return best.c == nil || src.edit }
	if src.layer != best.layer { return src.layer < best.layer }
	switch src.layer {
	case .Overlay, .Loose: return true
	case .Archive: return src.priority < best.priority
	case .Zone: return false
	}
	return false
}

@(private) catalog_read :: proc(t: ^Catalog) -> w.Error {
	if t == nil { return .Invalid }
	for {
		n := sync.atomic_load(&t.access)
		if n == -2 { return .Closed }
		if n < 0 { return .Busy }
		if _, ok := sync.atomic_compare_exchange_strong(&t.access, n, n+1); ok { break }
	}
	return .None
}

// Retain the winning version while the catalog still owns every source.
// A losing candidate releases its blob immediately. Decode and payload
// copies run after releasing the catalog reservation.
@(private)
resolve_source :: proc(
	t: ^Catalog, path: string, wait: bool,
) -> (c: ^Container, r: ^Record, blob: ^Edit_Blob, err: w.Error) {
	catalog_read(t) or_return
	defer sync.atomic_sub(&t.access, 1)
	defer if err != .None {
		drop_blob(blob)
		blob = nil
	}
	best: Source
	for src in t.sources {
		if !wins(src, best) { continue }
		rec, version, e := member(src.c, path, wait)
		if e == .Invalid { continue }
		if e != .None { return nil, nil, blob, e }
		drop_blob(blob)
		best, r, blob = src, rec, version
	}
	if best.c == nil { return nil, nil, nil, .Invalid }
	pin(best.c) or_return
	return best.c, r, blob, .None
}

@(private) Catalog_Request :: struct { t: ^Catalog, path: string, offset, size: i64 }

@(private) catalog_borrow :: proc(q: Catalog_Request, wait: bool) -> (view: View, err: w.Error) {
	if q.offset < 0 || q.size < -1 { return {}, .Invalid }
	c, r, blob := select_entry(q, wait) or_return
	return borrow_selected({c, q.path, q.offset, q.size}, r, blob, wait)
}

@(private) select_in_catalog :: proc(q: Catalog_Request, wait: bool) -> (c: ^Container, r: ^Record, blob: ^Edit_Blob, err: w.Error) {
	return resolve_source(q.t, q.path, wait)
}

catalog_try_view :: proc(t: ^Catalog, path: string, offset: i64 = 0, size: i64 = -1) -> (View, w.Error) {
	return catalog_borrow({t, path, offset, size}, false)
}

catalog_view :: proc(t: ^Catalog, path: string, offset: i64 = 0, size: i64 = -1) -> (View, w.Error) {
	return request_view(Catalog_Request{t, path, offset, size})
}

catalog_filesystem :: proc(t: ^Catalog) -> w.FS {
	return w.bind_fs({
		data = t, ops = &catalog_ops,
		load = proc(p: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, w.Error) {
			return load_member(Catalog_Request{(^Catalog)(p), path, 0, -1}, allocator)
		},
		read_at = proc(p: rawptr, path: string, dst: []byte, offset: i64) -> w.Transfer {
			return read_member(Catalog_Request{(^Catalog)(p), path, 0, -1}, dst, offset)
		},
	})
}

// Quiesce direct users of borrowed container pointers before teardown.
// Outstanding leases and rings return Busy before any source is retired.
catalog_destroy :: proc(t: ^Catalog) -> w.Error {
	catalog_write(t) or_return
	total := len(t.sources)
	for src in t.sources {
		refs := sync.atomic_load(&src.c.refs)
		if refs != 1+src.children {
			sync.atomic_store(&t.access, 0)
			log.debugf("containerfs: catalog_destroy busy (sources=%d refs=%d children=%d)", total, refs, src.children)
			return .Busy
		}
	}
	for i := len(t.sources)-1; i >= 0; i -= 1 {
		c := t.sources[i].c
		parent := c.parent
		if e := unmount(c); e != .None {
			// A direct user of a borrowed pointer broke quiescence.
			// Keep the remaining mounts intact for a teardown retry.
			sync.atomic_store(&t.access, 0)
			log.warnf("containerfs: catalog_destroy unmount failed at source %d/%d (%v); remaining mounts intact",
				i, total, e)
			return e
		}
		if parent != nil {
			for &src in t.sources {
				if src.c == parent { src.children -= 1; break }
			}
		}
		_ = pop(&t.sources)
		free(c, runtime.heap_allocator())
	}
	delete(t.sources)
	t.sources = nil
	sync.atomic_store(&t.access, -2)
	log.debugf("containerfs: catalog destroyed (sources=%d)", total)
	return .None
}
