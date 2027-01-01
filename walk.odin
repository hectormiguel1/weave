package weave

import "base:runtime"
import "core:log"
import "core:strings"

Walk_Options :: struct { recursive: bool, deadline_ns: i64, max_depth: int }
Walk_Entry :: struct { path: string, using entry: Dir_Entry }
@(private) Walk_Level :: struct { path: string, entries: []Dir_Entry, index: int }
Walker :: struct {
	using methods: ^Walk_Methods,
	fs:            FS,
	options:       Walk_Options,
	levels:        [dynamic]Walk_Level,
	path:          string,
	descend:       bool,
	err:           Error,
}
@(private) Walk_Methods :: struct {
	next:  proc(_: ^Walker, _: ^Walk_Entry) -> bool,
	close: proc(_: ^Walker),
}
@(private) walk_methods := Walk_Methods{walk_next, walk_close}

// Caller owns the iterator. Entry strings are borrowed until next/close.
walk :: proc(path: string, options: Walk_Options = {}, fs: FS = {}) -> ^Walker {
	context.allocator = runtime.heap_allocator()
	it, e := new(Walker)
	if e != nil {
		log.errorf("weave/walk: failed to allocate Walker for %q: %v", path, e)
		return nil
	}
	it.methods, it.fs, it.options = &walk_methods, fs, options
	if options.max_depth < 0 {
		log.debugf("weave/walk: invalid max_depth=%d for %q", options.max_depth, path)
		it.err = .Invalid
		return it
	}
	if options.max_depth == 0 {it.options.max_depth = 128}
	it.path, e = strings.clone(path)
	if e != nil {
		log.errorf("weave/walk: failed to clone root path %q: %v", path, e)
		it.err = .Out_Of_Memory
	}
	it.descend = true
	return it
}

@(private) walk_pop :: proc(it: ^Walker) {
	level := pop(&it.levels)
	free_listing(level.entries)
	delete(level.path, runtime.heap_allocator())
}

walk_close :: proc(it: ^Walker) {
	if it == nil {return}
	for len(it.levels) > 0 {walk_pop(it)}
	delete(it.levels)
	delete(it.path, runtime.heap_allocator())
	free(it, runtime.heap_allocator())
}

walk_next :: proc(it: ^Walker, out: ^Walk_Entry) -> bool {
	if it == nil || out == nil || it.err != .None {return false}
	context.allocator = runtime.heap_allocator()
	if it.descend {
		items, e := ls(it.path, it.fs, it.options.deadline_ns)
		if e != .None {
			log.debugf("weave/walk: ls %q failed (%v)", it.path, e)
			free_listing(items)
			it.err = e
			return false
		}
		if _, ae := append(&it.levels, Walk_Level{it.path, items, 0}); ae != nil {
			log.errorf("weave/walk: failed to push level %q: %v", it.path, ae)
			free_listing(items)
			it.err = .Out_Of_Memory
			return false
		}
		it.descend = false
	} else {delete(it.path)}
	it.path = ""
	for len(it.levels) > 0 {
		level := &it.levels[len(it.levels) - 1]
		if level.index == len(level.entries) {walk_pop(it);continue}
		item := level.entries[level.index]
		level.index += 1
		if item.name == "" ||
		   item.name == "." ||
		   item.name == ".." ||
		   strings.contains(item.name, "/") ||
		   (ODIN_OS == .Windows &&
				   strings.contains(item.name, "\\")) {
			log.debugf("weave/walk: invalid entry name %q under %q", item.name, level.path)
			it.err = .Invalid
			return false
		}
		prefix := level.path
		if prefix == "." {prefix = ""}
		sep := "" if prefix == "" || strings.has_suffix(prefix, "/") else "/"
		ae: runtime.Allocator_Error
		it.path, ae = strings.concatenate({prefix, sep, item.name})
		if ae != nil {
			log.errorf("weave/walk: failed to build path under %q: %v", level.path, ae)
			it.err = .Out_Of_Memory
			return false
		}
		it.descend =
			it.options.recursive &&
			item.kind == .Directory &&
			len(it.levels) < it.options.max_depth
		out^ = {it.path, item}
		return true
	}
	return false
}
