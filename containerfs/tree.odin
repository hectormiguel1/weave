#+private

package containerfs

import "base:runtime"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"
import w ".."

// The immutable record index remains the fast path until the first edit.
// The directory index borrows original paths and records. Only new names
// and changed file contents are owned by the tree.
Tree :: struct {
	// Writers keep their place while dropping mu for payload preparation.
	// Readers never acquire writer. Lock order is writer, then mu.
	writer, mu: sync.Mutex,
	partial, initialized, edited: bool,
	nodes: [dynamic]Node,
}

Node :: struct {
	path: string,
	owned: bool,
	hidden: bool,       // exact flat key only
	also_dir: bool,     // file whose path is also an inferred directory
	record: ^Record,
	blob: ^Edit_Blob,
}

Edit_Blob :: struct { refs: int, bytes: [dynamic]byte }

drop_blob :: proc(b: ^Edit_Blob) {
	if b != nil && sync.atomic_sub(&b.refs, 1) == 1 {
		delete(b.bytes)
		free(b, runtime.heap_allocator())
	}
}

drop_node :: proc(n: Node) {
	if n.owned { delete(n.path, runtime.heap_allocator()) }
	drop_blob(n.blob)
}

tree_destroy :: proc(t: ^Tree) {
	for n in t.nodes { drop_node(n) }
	delete(t.nodes)
	t.nodes = nil
}

node_info :: proc(n: Node) -> w.FS_Info {
	if n.blob != nil { return {kind = .File, size = i64(len(n.blob.bytes))} }
	if n.record == nil { return {kind = .Directory} }
	if n.record.slot != nil { return {kind = .File, size = i64(n.record.slot.size)} }
	return {kind = .File, size = n.record.size}
}

node_less :: proc(a,b: Node) -> bool { return a.path < b.path }

parent_path :: proc(path: string) -> string { return path[:max(0, strings.last_index_byte(path, '/'))] }

below :: proc(path, dir: string) -> bool {
	return len(path) > len(dir) && path[len(dir)] == '/' && strings.has_prefix(path, dir)
}

valid_key :: proc(key: string) -> bool {
	start := 0
	for i in 0..=len(key) {
		if i < len(key) && key[i] == 0 { return false }
		if i == len(key) || key[i] == '/' {
			part := key[start:i]
			if part == "" || part == "." || part == ".." { return false }
			start = i+1
		}
	}
	return true
}

// A flat archive may not be a writable tree. Preserve all exact reads and
// metadata, and expose the representable portion for directory enumeration.
tree_init :: proc(c: ^Container) -> (err: w.Error) {
	t := &c.tree
	if t.initialized { return .None }
	context.allocator = runtime.heap_allocator()
	defer if err != .None { tree_destroy(t) }
	prev := ""
	for &r in c.records {
		if !valid_key(r.path) {
			t.partial = true
			if _, e := append(&t.nodes, Node{path = r.path, record = &r, hidden = true}); e != nil { return .Out_Of_Memory }
			continue
		}
		if _, e := append(&t.nodes, Node{path = r.path, record = &r}); e != nil { return .Out_Of_Memory }
		for i in 0..<len(r.path) {
			if r.path[i] != '/' || strings.has_prefix(prev, r.path[:i+1]) { continue }
			if _, e := append(&t.nodes, Node{path = r.path[:i]}); e != nil { return .Out_Of_Memory }
		}
		prev = r.path
	}
	slice.sort_by(t.nodes[:], node_less)
	// Files win exact lookup. The same name can still be passed to ls to
	// enumerate its descendants, as it can across distinct catalog sources.
	count := 0
	for n in t.nodes {
		if count > 0 && t.nodes[count-1].path == n.path {
			t.partial = true
			if n.record != nil { t.nodes[count-1] = n }
			t.nodes[count-1].also_dir = true
			continue
		}
		t.nodes[count] = n
		count += 1
	}
	resize(&t.nodes, count)
	t.initialized = true
	return .None
}

lookup :: proc(t: ^Tree, path: string, mode: Path_Mode = .Exact) -> (int, bool) {
	return search_path(t.nodes[:], path, mode)
}

// Called with a mount pin. Return either an immutable original record or
// a retained version of an edited member. A try_view never waits on a writer.
member :: proc(c: ^Container, path: string, wait: bool) -> (^Record, ^Edit_Blob, w.Error) {
	t := &c.tree
	if !sync.atomic_load(&t.edited) {
		r, ok := find(c.records, path, c.paths)
		if !ok { return nil, nil, .Invalid }
		return r, nil, .None
	}
	if wait { sync.mutex_lock(&t.mu) } else if !sync.mutex_try_lock(&t.mu) { return nil, nil, .Busy }
	defer sync.mutex_unlock(&t.mu)
	i, ok := lookup(t, path, c.paths)
	if !ok { return nil, nil, .Invalid }
	n := t.nodes[i]
	if n.blob != nil { sync.atomic_add(&n.blob.refs, 1) } else if n.record == nil { return nil, nil, .Invalid }
	return n.record, n.blob, .None
}

tree_ops := w.FS_Ops{open = tree_open, borrow = tree_lease, stat = tree_stat, list = tree_list, change = tree_change}

open_tree :: proc(p: rawptr, writing := false) -> (container: ^Container, err: w.Error) {
	c := (^Container)(p)
	if c == nil { return nil, .Invalid }
	pin(c) or_return
	if writing { sync.mutex_lock(&c.tree.writer) }
	sync.mutex_lock(&c.tree.mu)
	was_init := c.tree.initialized
	if err := tree_init(c); err != .None {
		close_tree(c, writing)
		log.debugf("containerfs: tree_init failed (%v)", err)
		return nil, err
	}
	if !was_init && c.tree.partial {
		node_count := len(c.tree.nodes)
		sync.mutex_unlock(&c.tree.mu)
		if writing { sync.mutex_unlock(&c.tree.writer) }
		log.debugf("containerfs: tree marked partial (nodes=%d)", node_count)
		if writing { sync.mutex_lock(&c.tree.writer) }
		sync.mutex_lock(&c.tree.mu)
	}
	return c, .None
}

close_tree :: proc(c: ^Container, writing := false) {
	sync.mutex_unlock(&c.tree.mu)
	if writing { sync.mutex_unlock(&c.tree.writer) }
	unpin(c)
}

tree_stat :: proc(p: rawptr, path: string) -> (info: w.FS_Info, err: w.Error) {
	c := open_tree(p) or_return
	defer close_tree(c)
	if path == "." || path == "/" || path == "" { return {kind = .Directory}, .None }
	i, ok := lookup(&c.tree, path, c.paths)
	if !ok { return {}, .Invalid }
	return node_info(c.tree.nodes[i]), .None
}

tree_list :: proc(p: rawptr, path: string, allocator: runtime.Allocator) -> (entries: []w.Dir_Entry, err: w.Error) {
	c := open_tree(p) or_return
	defer close_tree(c)
	dir := ""
	if path != "." && path != "/" && path != "" {
		i, ok := lookup(&c.tree, path, c.paths)
		if !ok || (!c.tree.nodes[i].also_dir && node_info(c.tree.nodes[i]).kind != .Directory) { return nil, .Invalid }
		dir = c.tree.nodes[i].path
	}
	count := 0
	for n in c.tree.nodes { if !n.hidden && parent_path(n.path) == dir { count += 1 } }
	out, ae := make([]w.Dir_Entry, count, allocator)
	if ae != nil { return nil, .Out_Of_Memory }
	j := 0
	for n in c.tree.nodes {
		if n.hidden || parent_path(n.path) != dir { continue }
		name, e := strings.clone(n.path[strings.last_index_byte(n.path, '/')+1:], allocator)
		if e != nil { return out, .Out_Of_Memory }
		out[j] = {name, node_info(n)}
		j += 1
	}
	return out, .None
}
