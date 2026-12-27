#+private

package containerfs

import "base:runtime"
import "core:slice"
import "core:sync"
import w ".."

// The merged namespace has no unique destination for writes. Choose the
// specific mount with filesystem(c) or add a reversible catalog_put edit.
catalog_ops := w.FS_Ops{open = catalog_open, borrow = catalog_lease, stat = catalog_stat, list = catalog_list}

catalog_stat :: proc(p: rawptr, path: string) -> (w.FS_Info, w.Error) {
	t := (^Catalog)(p)
	if e := catalog_read(t); e != .None { return {}, e }
	defer sync.atomic_sub(&t.access, 1)
	if path == "" || path == "." || path == "/" { return {kind = .Directory}, .None }
	best: Source
	result: w.FS_Info
	for src in t.sources {
		info, err := tree_stat(src.c, path)
		if err == .Invalid { continue }
		if err != .None { return {}, err }
		// Flat catalog lookup resolves files by their complete path. A
		// directory prefix in a different source cannot shadow that file.
		if best.c == nil || (info.kind == .File && result.kind != .File) || (info.kind == result.kind && wins(src, best)) {
			best, result = src, info
		}
	}
	if best.c == nil { return {}, .Invalid }
	return result, .None
}

Candidate :: struct { item: w.Dir_Entry, index: int }

catalog_list :: proc(p: rawptr, path: string, allocator: runtime.Allocator) -> ([]w.Dir_Entry, w.Error) {
	t := (^Catalog)(p)
	if e := catalog_read(t); e != .None { return nil, e }
	defer sync.atomic_sub(&t.access, 1)
	context.allocator = allocator
	found := path == "" || path == "." || path == "/"
	all: [dynamic]Candidate
	defer {
		for entry in all { delete(entry.item.name, allocator) }
		delete(all)
	}
	for src, i in t.sources {
		items, err := tree_list(src.c, path, allocator)
		defer {
			for item in items { delete(item.name, allocator) }
			delete(items, allocator)
		}
		if err == .Invalid { continue }
		if err != .None { return nil, err }
		found = true
		for &item in items {
			if _, ae := append(&all, Candidate{item, i}); ae != nil { return nil, .Out_Of_Memory }
			item.name = ""
		}
	}
	if !found { return nil, .Invalid }
	slice.sort_by(all[:], proc(a, b: Candidate) -> bool {
		if a.item.name == b.item.name { return a.index < b.index }
		return a.item.name < b.item.name
	})
	count := 0
	for entry, i in all {
		if i == 0 || all[i-1].item.name != entry.item.name { count += 1 }
	}
	out, ae := make([]w.Dir_Entry, count, allocator)
	if ae != nil { return nil, .Out_Of_Memory }
	pos := 0
	for i := 0; i < len(all); {
		j := i+1
		best := i
		for j < len(all) && all[j].item.name == all[i].item.name {
			a, b := all[j], all[best]
			if (a.item.kind == .File && b.item.kind != .File) || (a.item.kind == b.item.kind && wins(t.sources[a.index], t.sources[b.index])) {
				best = j
			}
			j += 1
		}
		out[pos] = all[best].item
		all[best].item.name = ""
		pos += 1
		i = j
	}
	return out, .None
}
