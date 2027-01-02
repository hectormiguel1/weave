package containerfs

import "base:runtime"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:sync"

import w ".."

// Entry names one byte range of a backing. Paths match byte for byte. Offset and size are in bytes:
// from the start of the backing file for mount, and from the start of the parent entry for mount_child.
Entry :: struct { path: string, offset: i64, size: i64 }

// Record is one owned index row. The index is a slice sorted by path, so lookup is a binary search.
// A slice allocates with make, which reports failure; a map would panic instead.
@(private) Record :: struct {
	path:   string, // owned copy, freed with the container's allocator
	offset, size: i64,
	slot:   ^Decode_Slot, // nil for stored bytes
}

@(private) State :: enum u8 {
	Fresh,   // never mounted; mount may succeed
	Mounted, // serving reads
	Retired, // unmounted; never mounted again
}

/*
Container provides a writable session over one memory-mapped backing file, or over a byte range of a parent
container's entry.

The caller owns the Container and must keep it at a stable address from mount until every scheduled
call through its FS has drained. Mount copies the entry names into an owned index. The backing must not
change while the container is mounted. The mapping is read-only and the adapter never writes through it.
A Container is one-shot: after unmount it stays retired and cannot be mounted again.

A child container borrows mapped or decoded bytes of its parent's entry. It owns no mapping, so unmount
never unmaps its backing. While it is mounted it holds a pin on its parent, so the parent cannot unmount.
*/
Container :: struct {
	using methods: ^w.FS_Methods(^Container),
	mu:        sync.Mutex,
	state:     State,
	refs:      int, // 0 closed, 1 published, +1 per in-flight read, view or child
	cache:     Decode_Cache,
	paths:     Path_Mode,
	tree: Tree,
	parent_blob: ^Edit_Blob,
	parent_slot: ^Decode_Slot, // child lease on decoded parent bytes
	allocator: runtime.Allocator,
	backing:   []byte,     // root: owned mapping; child: pinned mapped or decoded member
	records:   []Record,   // sorted by path
	parent:    ^Container, // set only for a child; guarded by mu
}

// View_Proc receives a borrowed, read-only view of an entry. The slice is valid only during the call.
View_Proc :: proc(user: rawptr, view: []byte)

/*
mount maps `path` read-only and indexes `entries`. It runs outside the runtime and may block.

The entries must lie inside the backing file, may not repeat a path, and may be empty. Zero-size entries
are valid. An empty backing file is accepted when every entry is zero-size. The file size used for range
checks is the length of the mapping itself. If the file changes size between the stat and the mapping,
mount fails with .IO.

Errors: .Invalid for bad entries or a duplicate path, .IO when the file cannot be opened or mapped,
.Out_Of_Memory when the index cannot be allocated, .Capacity for a size that does not fit in int. A failed
mount releases everything it took and leaves c mountable again. Mounting a mounted container returns .Busy.
Mounting after unmount returns .Closed.
*/
mount :: proc(c: ^Container, path: string, entries: []Entry, options: Mount_Options = {}) -> w.Error {
	return mount_over(c, nil, path, entries, options)
}

/*
mount_child mounts `c` over the bytes of `parent`'s entry named `path`. Child entry offsets and sizes are
relative to the start of that parent entry, so an entry may not run past the end of the parent entry.

The child borrows mapped bytes or a decoded cache entry. It keeps a pin on the
parent until its own unmount. Parent unmount returns .Busy while a child is mounted.

Lock order: the parent is pinned before the child's lock is taken, and the child's unmount releases its
lock before it unpins the parent. Neither path holds both locks at once.

Errors: .Invalid for a nil container, `c == parent`, a missing parent path, bad ranges, or a
duplicate path. .Closed when the parent is not mounted. .Busy when c is already mounted. .Out_Of_Memory
when the index cannot be allocated. Every failure releases its index and its parent pin, and c stays
mountable.
*/
mount_child :: proc(
	c: ^Container, parent: ^Container, path: string, entries: []Entry,
	options: Mount_Options = {},
) -> w.Error {
	if parent == nil { return .Invalid }
	return mount_over(c, parent, path, entries, options)
}

// mount_over is the shared body of mount (nil parent, maps `path`) and mount_child (borrows the parent entry).
@(private) mount_over :: proc(
	c, parent: ^Container, path: string, entries: []Entry, options: Mount_Options,
) -> (err: w.Error) {
	if c == nil || c == parent {
		log.debugf("containerfs: mount_over rejected (has_container=%v self_parent=%v)", c != nil, c == parent)
		return .Invalid
	}
	lease: View
	if parent != nil { lease = borrow({parent, path, 0, -1}, true) or_return }
	defer if err != .None { release_view(&lease) }

	backing := lease.bytes
	size_changed, map_bad := false, false
	defer {
		if size_changed {
			log.warnf("containerfs: backing %q changed size while mapping", path)
		} else if map_bad {
			log.warnf("containerfs: mmap failed or returned empty view for %q", path)
		} else if err != .None {
			log.debugf("containerfs: mount %q failed (is_child=%v entries=%d err=%v)",
				path, parent != nil, len(entries), err)
		} else {
			log.debugf("containerfs: mounted %q (is_child=%v entries=%d bytes=%d)",
				path, parent != nil, len(entries), len(backing))
		}
	}
	sync.guard(&c.mu)
	check_fresh(c) or_return

	opts := options
	if parent == nil {
		backing, size_changed, map_bad, err = map_backing(path)
		if err != .None { return err }
	} else if opts.budget == nil && parent.cache.budget != &parent.cache.local {
		opts.budget = parent.cache.budget
	}
	defer if err != .None && parent == nil { unmap(backing) }
	c.records = build_index(entries, i64(len(backing)), context.allocator, &c.cache, opts) or_return
	c.backing, c.parent, c.parent_slot, c.parent_blob = backing, parent, lease.slot, lease.blob
	publish_mount(c, context.allocator, options.paths)
	return .None
}

// publish_mount makes a filled container visible to readers. The caller holds c.mu.
@(private) publish_mount :: proc(c: ^Container, allocator: runtime.Allocator, paths: Path_Mode) {
	c.allocator, c.paths = allocator, paths
	c.methods = w.fs_methods(^Container, filesystem)
	c.state = .Mounted
	sync.atomic_store(&c.refs, 1)
}

/*
unmount releases the index and, for a root, the mapping. For a child it releases the parent pin after the
child's lock is released. It returns .Busy while any read, view or child mount is in flight, and then
changes nothing, so the caller can retry. It returns .Invalid for a container never mounted, and .Closed
for one already unmounted.
*/
unmount :: proc(c: ^Container) -> w.Error {
	if c == nil { return .Invalid }
	parent, err := unmount_locked(c)
	if parent != nil { unpin(parent) } // after the child lock is released
	if err != .None {
		log.debugf("containerfs: unmount rejected (%v)", err)
	} else {
		log.debugf("containerfs: unmounted (is_child=%v)", parent != nil)
	}
	return err
}

@(private) unmount_locked :: proc(c: ^Container) -> (parent: ^Container, err: w.Error) {
	sync.guard(&c.mu)

	switch c.state {
	case .Fresh: return nil, .Invalid
	case .Retired: return nil, .Closed
	case .Mounted:
	}
	if _, idle := sync.atomic_compare_exchange_strong(&c.refs, 1, 0); !idle { return nil, .Busy }

	parent = c.parent
	release_bytes(c.parent_slot)
	c.parent_slot = nil
	drop_blob(c.parent_blob)
	c.parent_blob = nil
	tree_destroy(&c.tree)
	cache_destroy(&c.cache, c.allocator)
	release_index(c.records, c.allocator)
	if parent == nil {
		unmap(c.backing) // a child's backing is borrowed from its parent
	}
	c.records = nil
	c.backing = nil
	c.parent = nil
	c.state = .Retired
	return parent, .None
}

/*
filesystem returns the FS record for c. The record holds c's address, so keep c alive and in place while
the record is in use. After unmount every call on the record returns .Closed.
*/
filesystem :: proc(c: ^Container) -> w.FS {
	return w.bind_fs({data = rawptr(c), load = load, read_at = read_at, ops = &tree_ops})
}

/*
read_at copies bytes of entry `path` into dst, starting at `offset` within the entry.

It is synchronous and meant for a blocking worker. An unknown path, or a negative offset, returns .Invalid.
An offset past the end returns .EOF with n = 0. A read that reaches the end copies what remains, returns
n < len(dst), and reports .EOF. A read that fits completes with .None. The offset is absolute within the
entry, so calls share no cursor.
*/
read_at :: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> w.Transfer {
	return read_member(View_Request{(^Container)(data), path, 0, -1}, dst, offset)
}

@(private) read_member :: proc(req: $Q, dst: []byte, offset: i64) -> w.Transfer {
	if offset < 0 { return {err = .Invalid} }
	v, err := lookup_view(req, true)
	if err != .None { return {err = err} }
	defer release_view(&v)
	return read_view_at(v, dst, offset)
}

@(private) read_view_at :: proc(v: View, dst: []byte, offset: i64) -> w.Transfer {
	bytes := v.bytes
	if offset > i64(len(bytes)) { return {err = .EOF} }
	n := copy(dst, bytes[offset:])
	return {n, .EOF if n < len(dst) else .None}
}

/*
load returns a fresh copy of entry `path`, allocated with `allocator`. The result is non-nil and the caller
frees it with delete. Unknown paths return .Invalid. Allocation failure returns .Out_Of_Memory.

A compressed entry that is not in the cache is decoded straight into the caller's memory, and the cache stays
as it is. Use view for bytes that several readers share.
*/
load :: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, w.Error) {
	return load_member(View_Request{(^Container)(data), path, 0, -1}, allocator)
}

@(private) load_member :: proc(req: $Q, allocator: runtime.Allocator) -> (data: []byte, err: w.Error) {
	c, r, blob := select_entry(req, true) or_return
	if blob == nil && r.slot != nil && sync.atomic_load(&r.slot.refs) <= 0 {
		defer unpin(c)
		out := decode(r.slot, c.backing[r.offset:r.offset+r.size], allocator) or_return
		return out[:], .None
	}
	v := borrow_selected({c, req.path, 0, -1}, r, blob, true) or_return
	defer release_view(&v)
	bytes := v.bytes
	buf, alloc_err := make([]byte, max(1, len(bytes)), allocator)
	if alloc_err != nil { return nil, .Out_Of_Memory }
	copy(buf, bytes)
	buf = buf[:len(bytes)]
	return buf, .None
}

/*
with_view calls fn with a zero-copy, read-only view of entry `path`. The view is valid only inside fn, and
fn must not keep it. The container stays pinned for the whole call, so unmount returns .Busy from inside fn.
An empty entry gives an empty view. Unknown paths return .Invalid.
*/
with_view :: proc(c: ^Container, path: string, user: rawptr, fn: View_Proc) -> w.Error {
	if c == nil || fn == nil { return .Invalid }
	v := borrow({c, path, 0, -1}, true) or_return
	defer release_view(&v)
	fn(user, v.bytes)
	return .None
}

// check_fresh is the state gate for mount and mount_child. The caller holds c.mu.
@(private) check_fresh :: proc(c: ^Container) -> w.Error {
	switch c.state {
	case .Fresh: return .None
	case .Mounted: return .Busy
	case .Retired: return .Closed
	}
	return .Invalid
}

// pin takes a read reference. It fails with .Closed unless the container is mounted.
@(private) pin :: proc(c: ^Container) -> w.Error {
	// Publication and retirement share this counter. A reader cannot
	// resurrect a retired container, even if it raced the final unmount.
	for {
		n := sync.atomic_load(&c.refs)
		if n == 0 { return .Closed }
		if _, ok := sync.atomic_compare_exchange_strong(&c.refs, n, n+1); ok { return .None }
	}
}

@(private) unpin :: proc(c: ^Container) {
	sync.atomic_sub(&c.refs, 1)
}

// build_index validates entries against a byte range of `size`, copies their names, and returns the index
// sorted by path. Both mount and mount_child use it. On failure it frees everything it allocated.
@(private)
build_index :: proc(
	entries: []Entry, size: i64, allocator: runtime.Allocator,
	cache: ^Decode_Cache, options: Mount_Options,
) -> (index: []Record, err: w.Error) {
	records, alloc_err := make([]Record, len(entries), allocator)
	if alloc_err != nil { return nil, .Out_Of_Memory }
	// make zeroes the untouched records, so partial and complete indexes
	// have the same destructor even when a name allocation fails.
	defer if err != .None { release_index(records, allocator) }
	for e, i in entries {
		if e.offset < 0 || e.size < 0 || e.offset > size - e.size { return nil, .Invalid }
		if e.size != i64(int(e.size)) { return nil, .Capacity }
		key, clone_err := clone_key(e.path, options.paths, allocator)
		if clone_err != nil { return nil, .Out_Of_Memory }
		records[i] = Record{path = key, offset = e.offset, size = e.size}
	}
	slice.sort_by(records, record_less)
	for i in 1 ..< len(records) {
		if records[i-1].path == records[i].path { return nil, .Invalid }
	}
	cache_init(cache, records, options, allocator) or_return
	return records, .None
}

@(private) record_less :: proc(a, b: Record) -> bool { return a.path < b.path }

// find binary-searches the sorted index for an exact byte match of path.
@(private) find :: proc(records: []Record, path: string, paths: Path_Mode = .Exact) -> (^Record, bool) {
	i, ok := search_path(records, path, paths)
	if !ok { return nil, false }
	return &records[i], true
}

// map_backing maps the file read-only and returns the mapping. An empty file has nothing to
// map, because mmap rejects size 0, so it returns a nil slice and size 0.
//
// The mapping's own length is the authoritative size. The file is stat'ed again after mapping, and a size
// change in between fails with .IO, so ranges are never checked against a stale size.
@(private) map_backing :: proc(path: string) -> (data: []byte, size_changed, map_bad: bool, err: w.Error) {
	f, open_err := os.open(path, {.Read})
	if open_err != nil { return nil, false, false, .IO }
	defer os.close(f)

	size_now, size_err := os.file_size(f)
	if size_err != nil || size_now < 0 { return nil, false, false, .IO }
	if size_now == 0 { return nil, false, false, .None }

	// The mapping outlives the file handle on every platform, so closing f on return is safe.
	mapped, map_err := virtual.map_file_from_file(f, {.Read})
	if map_err != .None { return nil, false, true, .IO }
	// The Windows _map_file path returns a non-nil length with a nil pointer when MapViewOfFile fails, and
	// it reports no error. Treat that as a failed mapping and do not unmap it.
	if raw_data(mapped) == nil || len(mapped) == 0 { return nil, false, true, .IO }

	size_after, after_err := os.file_size(f)
	if after_err != nil || size_after != i64(len(mapped)) {
		unmap(mapped)
		return nil, true, false, .IO
	}
	return mapped, false, false, .None
}

@(private) unmap :: proc(data: []byte) {
	if raw_data(data) != nil {
		virtual.unmap_file(data)
	}
}

@(private) release_index :: proc(records: []Record, allocator: runtime.Allocator) {
	for r in records { delete(r.path, allocator) }
	delete(records, allocator)
}

// Start an empty writable tree without an OS file. The same unmount and
// lease rules apply to this container and any children mounted inside it.
mount_empty :: proc(c: ^Container, paths: Path_Mode = .Exact) -> (err: w.Error) {
	if c == nil { return .Invalid }
	defer {
		if err != .None {
			log.debugf("containerfs: mount_empty rejected (%v)", err)
		} else {
			log.debugf("containerfs: mounted empty container (paths=%v)", paths)
		}
	}
	sync.guard(&c.mu)
	check_fresh(c) or_return
	c.cache.budget = &c.cache.local
	publish_mount(c, runtime.heap_allocator(), paths)
	return .None
}
