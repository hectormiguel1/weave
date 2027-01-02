package containerfs

import "core:log"
import "core:strings"
import "core:sync"
import w ".."

// Build a private in-memory tree, then publish it as one mount. The callback
// runs synchronously and may only use the supplied worker callbacks. It must
// finish all edits and retain no references to staging storage.
mount_populated :: proc(c: ^Container, user: rawptr, populate: proc(rawptr, w.FS) -> w.Error) -> (err: w.Error) {
	if c == nil || populate == nil { return .Invalid }
	// Skip staging and populate when already mounted or retired; re-check below on publish.
	sync.mutex_lock(&c.mu)
	err = check_fresh(c)
	sync.mutex_unlock(&c.mu)
	if err != .None { return err }

	stage: Container
	mount_empty(&stage) or_return
	defer unmount(&stage)
	node_count := 0
	populated := false
	defer {
		if !populated {
			log.debugf("containerfs: mount_populated populate failed (%v)", err)
		} else if err != .None {
			log.debugf("containerfs: mount_populated publish failed (%v)", err)
		} else {
			log.debugf("containerfs: mount_populated published (%d node(s))", node_count)
		}
	}
	populate(user, filesystem(&stage)) or_return
	populated = true
	node_count = len(stage.tree.nodes)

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
visit_tree :: proc(
	c: ^Container, user: rawptr, visit: proc(rawptr, string, w.FS_Info, []byte) -> w.Error,
) -> (err: w.Error) {
	if c == nil || visit == nil { return .Invalid }
	open_tree(c, true) or_return
	sync.mutex_unlock(&c.tree.mu)
	partial := c.tree.partial
	path: string
	reading := false
	defer {
		if partial {
			log.debug("containerfs: visit_tree rejected partial tree")
		} else if err != .None {
			if reading {
				log.debugf("containerfs: visit_tree read %q failed (%v)", path, err)
			} else {
				log.debugf("containerfs: visit_tree visitor failed at %q (%v)", path, err)
			}
			delete(path)
		}
	}
	defer unpin(c)
	defer sync.mutex_unlock(&c.tree.writer)
	if partial { return .Invalid }
	for n in c.tree.nodes {
		// The path can disappear as soon as the writer lock is released.
		defer if err != .None { path, _ = strings.clone(n.path) }
		data: []byte
		if n.blob != nil {
			data = n.blob.bytes[:]
		} else if n.record != nil {
			reading = true
			data = entry_bytes(c, n.record) or_return
			reading = false
		}
		err = visit(user, n.path, node_info(n), data)
		if n.record != nil { release_bytes(n.record.slot) }
		if err != .None { return err }
	}
	return .None
}
