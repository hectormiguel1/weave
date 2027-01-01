#+private

package containerfs

import "base:runtime"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"
import w ".."

// Synchronously executed on the calling FS worker. A mount has one writer
// at a time. No mount lock is held by callers while they use a View.
tree_change :: proc(p: rawptr, q: w.FS_Change) -> w.Transfer {
	t := tree_change_inner(p, q)
	if t.err != .None {
		log.debugf("containerfs: tree_change %v on %q failed (%v)", q.op, q.path, t.err)
	}
	return t
}

tree_change_inner :: proc(p: rawptr, q: w.FS_Change) -> w.Transfer {
	context.allocator = runtime.heap_allocator()
	c, err := open_tree(p, true)
	if err != .None { return {err = err} }
	defer close_tree(c, true)
	if c.tree.partial { return {err = .Invalid} }
	if q.offset < 0 || q.offset > max(i64)-i64(len(q.bytes)) { return {err = .Invalid} }
	key, ae := clone_key(q.path, c.paths, context.allocator)
	if ae != nil { return {err = .Out_Of_Memory} }
	defer delete(key)
	if q.op == .Mkdir_All && (q.path == "/" || key == ".") { return {} }
	if !valid_key(key) { return {err = .Invalid} }
	t := &c.tree
	i, found := lookup(t, key)
	if q.op == .Mkdir_All { return {err = make_parents(t, key)} }
	if !is_dir(t, parent_path(key)) { return {err = .Invalid} }
	switch q.op {
	case .Mkdir:
		if found { return {err = .Invalid} }
		return {err = insert_node(t, key, i, nil)}
	case .Remove:
		if !found { return {err = .Invalid} }
		if node_info(t.nodes[i]).kind == .Directory {
			for n in t.nodes[i+1:] { if below(n.path, key) { return {err = .Busy} } }
		}
		drop_node(t.nodes[i])
		ordered_remove(&t.nodes, i)
		sync.atomic_store(&t.edited, true)
		return {}
	case .Rename:
		if !found { return {err = .Invalid} }
		dest, e := clone_key(q.destination, c.paths, context.allocator)
		if e != nil { return {err = .Out_Of_Memory} }
		defer delete(dest)
		return {err = move_node(t, key, dest, i)}
	case .Create, .Write, .Write_At, .Append, .Truncate: return edit_file(c, key, q, i, found)
	case .Mkdir_All: unreachable()
	}
	return {err = .Invalid}
}

is_dir :: proc(t: ^Tree, path: string) -> bool {
	if path == "" { return true }
	i, ok := lookup(t, path)
	return ok && node_info(t.nodes[i]).kind == .Directory
}

insert_node :: proc(t: ^Tree, key: string, i: int, b: ^Edit_Blob) -> w.Error {
	name, ae := strings.clone(key)
	if ae != nil { return .Out_Of_Memory }
	if _, e := append(&t.nodes, Node{}); e != nil { delete(name); return .Out_Of_Memory }
	copy(t.nodes[i+1:], t.nodes[i:len(t.nodes)-1])
	t.nodes[i] = {path = name, owned = true, blob = b}
	sync.atomic_store(&t.edited, true)
	return .None
}

make_parents :: proc(t: ^Tree, key: string) -> w.Error {
	for j in 0..=len(key) {
		if j < len(key) && key[j] != '/' { continue }
		name := key[:j]
		i, ok := lookup(t, name)
		if ok {
			if node_info(t.nodes[i]).kind != .Directory { return .Invalid }
		} else {
			insert_node(t, name, i, nil) or_return
		}
	}
	return .None
}

// Prepare every destination name before publishing any part of the move.
move_node :: proc(t: ^Tree, key, dest: string, i: int) -> w.Error {
	if !valid_key(dest) || below(dest, key) || !is_dir(t, parent_path(dest)) { return .Invalid }
	if dest == key { return .None }
	j, replace := lookup(t, dest)
	if replace && (node_info(t.nodes[i]).kind == .Directory || node_info(t.nodes[j]).kind == .Directory) {
		return .Invalid
	}
	moves: [dynamic]struct { index: int, name: string }
	defer {
		for m in moves { delete(m.name) }
		delete(moves)
	}
	for k in i..<len(t.nodes) {
		path := t.nodes[k].path
		if k != i && !below(path, key) { continue }
		name, ae := strings.concatenate({dest, path[len(key):]})
		if ae != nil { return .Out_Of_Memory }
		if _, e := append(&moves, {k, name}); e != nil { delete(name); return .Out_Of_Memory }
	}
	for &m in moves {
		n := &t.nodes[m.index]
		if n.owned { delete(n.path) }
		n.path, n.owned = m.name, true
		m.name = ""
	}
	if replace { drop_node(t.nodes[j]); ordered_remove(&t.nodes, j) }
	slice.sort_by(t.nodes[:], node_less)
	sync.atomic_store(&t.edited, true)
	return .None
}

edit_file :: proc(c: ^Container, key: string, q: w.FS_Change, i: int, found: bool) -> w.Transfer {
	t := &c.tree
	n: Node
	old_size: i64
	if found {
		n = t.nodes[i]
		info := node_info(n)
		if info.kind != .File || q.op == .Create { return {err = .Invalid} }
		old_size = info.size
	} else if q.op == .Truncate || q.op == .Write_At { return {err = .Invalid} }

	src := q.bytes
	offset := i64(0)
	size := i64(len(src))
	keep := false
	#partial switch q.op {
	case .Create: src, size = nil, 0
	case .Append, .Write_At:
		if found && len(src) == 0 { return {} }
		offset = old_size if q.op == .Append else q.offset
		if offset > max(i64)-size { return {err = .Capacity} }
		size = max(old_size, offset+size)
		keep = found && (offset != 0 || size > i64(len(src)))
	case .Truncate:
		size, src, keep = q.offset, nil, q.offset != 0
		if size == old_size { return {} }
	}
	if size > i64(max(int)) { return {err = .Capacity} }

	// A version with no outstanding views can be updated in place. A view,
	// subview or child mount always forces a separate version.
	if n.blob != nil && sync.atomic_load(&n.blob.refs) == 1 {
		// Leave room for repeated small appends without copying every prefix.
		capacity := cap(n.blob.bytes)
		if size > i64(capacity) && capacity < max(int)/2 {
			needed := max(int(size), capacity + capacity/2)
			if reserve(&n.blob.bytes, needed) != nil { return {err = .Out_Of_Memory} }
		}
		if resize(&n.blob.bytes, int(size)) != nil { return {err = .Out_Of_Memory} }
		copy(n.blob.bytes[offset:], src)
		return {n = len(src)}
	}
	// The mount pin keeps records alive. The writer lock keeps the node
	// index and old version stable, even if a decode blocks on another job.
	sync.mutex_unlock(&t.mu)
	b, err := prepare_blob(c, n, int(size), offset, src, keep)
	sync.mutex_lock(&t.mu)
	if err != .None { return {err = err} }
	if found {
		t.nodes[i].record, t.nodes[i].blob = nil, b
		drop_blob(n.blob)
		sync.atomic_store(&t.edited, true)
	} else if e := insert_node(t, key, i, b); e != .None { drop_blob(b); return {err = e} }
	return {n = len(src)}
}

prepare_blob :: proc(
	c: ^Container, n: Node, size: int, offset: i64, src: []byte, keep: bool,
) -> (blob: ^Edit_Blob, err: w.Error) {
	b, ae := new(Edit_Blob)
	if ae != nil { return nil, .Out_Of_Memory }
	b.refs = 1
	ready := false
	defer if !ready { drop_blob(b) }
	b.bytes, ae = make([dynamic]byte, size)
	if ae != nil { return nil, .Out_Of_Memory }
	if keep {
		if n.blob != nil {
			copy(b.bytes[:], n.blob.bytes[:])
		} else {
			prev := entry_bytes(c, n.record) or_return
			copy(b.bytes[:], prev)
			release_bytes(n.record.slot)
		}
	}
	copy(b.bytes[offset:], src)
	ready = true
	return b, .None
}
