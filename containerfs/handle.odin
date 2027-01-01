#+private

package containerfs

import w ".."
import "base:runtime"
import "core:log"
import "core:strings"

view_drop :: proc(p: rawptr, _: []byte) {
	release_view((^View)(p))
	free(p, runtime.heap_allocator())
}

view_lease :: proc(v: View) -> (w.Byte_Lease, w.Error) {
	p, e := new(View, runtime.heap_allocator())
	if e != nil {
		log.errorf("containerfs: failed to allocate View lease: %v", e)
		tmp := v
		release_view(&tmp)
		return {}, .Out_Of_Memory
	}
	p^ = v
	return {v.bytes, p, view_drop}, .None
}

tree_lease :: proc(p: rawptr, path: string) -> (lease: w.Byte_Lease, err: w.Error) {
	v := borrow({(^Container)(p), path, 0, -1}, true) or_return
	return view_lease(v)
}

catalog_lease :: proc(p: rawptr, path: string) -> (lease: w.Byte_Lease, err: w.Error) {
	v := catalog_borrow({(^Catalog)(p), path, 0, -1}, true) or_return
	return view_lease(v)
}

open_lease :: proc(lease: w.Byte_Lease) -> w.Open_File {
	return {data = lease.user, read = proc(p: rawptr, buf: []byte, offset: i64) -> w.Transfer {
			if len(buf) == 0 { return {} }
			return read_view_at((^View)(p)^, buf, offset)
		},
		close = proc(p: rawptr) -> w.Error {
			view_drop(p, nil)
			return .None
		},
	}
}

catalog_open :: proc(p: rawptr, path: string, mode: w.Open_Mode) -> (file: w.Open_File, err: w.Error) {
	if mode != .Read {return {}, .Unsupported}
	lease := catalog_lease(p, path) or_return
	return open_lease(lease), .None
}

Edit_Handle :: struct { c: ^Container, path: string }

tree_open :: proc(p: rawptr, path: string, mode: w.Open_Mode) -> (file: w.Open_File, err: w.Error) {
	if mode == .Read {
		lease := tree_lease(p, path) or_return
		return open_lease(lease), .None
	}
	context.allocator = runtime.heap_allocator()
	c := (^Container)(p)
	pin(c) or_return
	succeeded := false
	defer if !succeeded {unpin(c)}
	h, ae := new(Edit_Handle)
	if ae != nil {
		log.errorf("containerfs: failed to allocate Edit_Handle for %q: %v", path, ae)
		return {}, .Out_Of_Memory
	}
	defer if !succeeded {
		delete(h.path)
		free(h)
	}
	h.c = c
	h.path, ae = strings.clone(path)
	if ae != nil {
		log.errorf("containerfs: failed to clone Edit_Handle path %q: %v", path, ae)
		return {}, .Out_Of_Memory
	}
	if mode == .Create {
		if e := tree_change(p, {op = .Write, path = path}).err; e != .None {return {}, e}
	} else {
		info := tree_stat(p, path) or_return
		if info.kind != .File {return {}, .Invalid}
	}
	succeeded = true
	return {data = h, read = proc(data: rawptr, b: []byte, off: i64) -> w.Transfer {
				handle := (^Edit_Handle)(data)
				return read_at(handle.c, handle.path, b, off)
			}, write = proc(data: rawptr, b: []byte, off: i64) -> w.Transfer {
				handle := (^Edit_Handle)(data)
				return tree_change(
					handle.c,
					{op = .Write_At, path = handle.path, bytes = b, offset = off},
				)
			}, close = proc(data: rawptr) -> w.Error {
				handle := (^Edit_Handle)(data)
				unpin(handle.c)
				delete(handle.path, runtime.heap_allocator())
				free(handle, runtime.heap_allocator())
				return .None
			}}, .None
}
