package containerfs

import "core:sync"
import w ".."

// Build a private in-memory tree, then publish it as one mount. The callback
// runs synchronously and may only use the supplied worker callbacks. It must
// finish all edits and retain no references to staging storage.
mount_populated :: proc(c: ^Container, user: rawptr, populate: proc(rawptr, w.FS) -> w.Error) -> w.Error {
	if c == nil || populate == nil { return .Invalid }
	// Skip staging and populate when already mounted or retired; re-check below on publish.
	sync.mutex_lock(&c.mu)
	err := check_fresh(c)
	sync.mutex_unlock(&c.mu)
	if err != .None { return err }

	stage: Container
	mount_empty(&stage) or_return
	defer unmount(&stage)
	populate(user, filesystem(&stage)) or_return

	sync.guard(&c.mu)
	check_fresh(c) or_return
	c.cache.budget = &c.cache.local
	c.tree.nodes, stage.tree.nodes = stage.tree.nodes, nil
	c.tree.initialized = true
	sync.atomic_store(&c.tree.edited, true)
	publish_mount(c, stage.allocator, .Exact)
	return .None
}

// Synchronous serialization on a worker. The visitor receives a stable
// snapshot in path order, with at most one cache lease at a time. Borrowed
// names and data expire on return. The visitor must not mutate this mount.
visit_tree :: proc(c: ^Container, user: rawptr, visit: proc(rawptr, string, w.FS_Info, []byte) -> w.Error) -> w.Error {
	if c == nil || visit == nil { return .Invalid }
	open_tree(c, true) or_return
	err: w.Error
	sync.mutex_unlock(&c.tree.mu)
	defer {
		sync.mutex_unlock(&c.tree.writer)
		unpin(c)
	}
	if c.tree.partial { return .Invalid }
	for n in c.tree.nodes {
		data: []byte
		if n.blob != nil {
			data = n.blob.bytes[:]
		} else if n.record != nil {
			data = entry_bytes(c, n.record) or_return
		}
		err = visit(user, n.path, node_info(n), data)
		if n.record != nil { release_bytes(n.record.slot) }
		if err != .None { return err }
	}
	return .None
}
