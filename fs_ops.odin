package weave

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"

FS_Kind :: enum { File, Directory, Symlink, Other }
FS_Info :: struct { kind: FS_Kind, size: i64 }
Dir_Entry :: struct { name: string, using info: FS_Info }

FS_Op :: enum { Mkdir, Mkdir_All, Create, Write, Write_At, Append, Truncate, Rename, Remove }
FS_Change :: struct {
	op: FS_Op,
	path, destination: string,
	bytes: []byte, // read-only, borrowed through completion
	offset: i64,   // length for Truncate
}

// The callbacks run on a blocking worker. Return independent allocations for
// the list and each name using the supplied allocator. No callback may retain
// a borrowed path or buffer. Missing callbacks yield Unsupported.
FS_Ops :: struct {
	borrow: proc(data: rawptr, path: string) -> (Byte_Lease, Error),
	open: proc(data: rawptr, path: string, mode: Open_Mode) -> (Open_File, Error),
	stat: proc(data: rawptr, path: string) -> (FS_Info, Error),
	list: proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error),
	change: proc(data: rawptr, request: FS_Change) -> Transfer,
}

@(private) native_ops := FS_Ops{open = native_open, stat = native_stat, list = native_list, change = native_change}

@(private) path_ops :: proc(fs: FS) -> ^FS_Ops {
	if fs_is_native(fs) { return &native_ops }
	return fs.ops
}

@(private) Path_Job :: struct { fs: FS, path: string }

@(private) stat_job_path :: proc(a: Path_Job) -> Value_Result(FS_Info) {
	info, err := path_ops(a.fs).stat(a.fs.data, a.path)
	return {value = info, err = err}
}

stat_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> (FS_Info, Error) {
	ops := path_ops(fs)
	if ops == nil || ops.stat == nil { return {}, .Unsupported }
	r, err, _ := blocking_until_outcome(stat_job_path, Path_Job{fs, path}, deadline_ns)
	if r.err != .None { return r.value, r.err }
	return r.value, err
}

@(private) list_job :: proc(a: Path_Job) -> Value_Result([]Dir_Entry) {
	entries, err := path_ops(a.fs).list(a.fs.data, a.path, runtime.heap_allocator())
	if err != .None {
		free_listing(entries)
		return {err = err}
	}
	slice.sort_by(entries, proc(a,b: Dir_Entry) -> bool { return a.name < b.name })
	return {value = entries}
}

// Immediate children, sorted by name. Release the snapshot with free_listing.
ls :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> ([]Dir_Entry, Error) {
	ops := path_ops(fs)
	if ops == nil || ops.list == nil { return nil, .Unsupported }
	r, err, _ := blocking_until_outcome(list_job, Path_Job{fs, path}, deadline_ns)
	if r.err != .None { return nil, r.err }
	if err != .None { free_listing(r.value); return nil, err }
	return r.value, .None
}

free_listing :: proc(entries: []Dir_Entry) {
	heap := runtime.heap_allocator()
	for e in entries { delete(e.name, heap) }
	delete(entries, heap)
}

@(private) Change_Job :: struct { fs: FS, req: FS_Change }

@(private) change_job :: proc(a: Change_Job) -> Transfer { return path_ops(a.fs).change(a.fs.data, a.req) }

@(private) validate_change :: proc(request: FS_Change, fs: FS) -> Error {
	ops := path_ops(fs)
	if ops == nil || ops.change == nil { return .Unsupported }
	if request.offset < 0 || request.offset > max(i64)-i64(len(request.bytes)) { return .Invalid }
	return .None
}

// A started change can take effect even when its wait returns Cancelled or Deadline.
fs_change :: proc(request: FS_Change, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer {
	if e := validate_change(request,fs); e!=.None {return {err=e}}
	t, err, _ := blocking_until_outcome(change_job, Change_Job{fs, request}, deadline_ns)
	if t.err == .None { t.err = err }
	return t
}

@(private) native_info :: proc(fi: os.File_Info) -> FS_Info {
	#partial switch fi.type {
	case .Directory: return {kind = .Directory}
	case .Regular: return {kind = .File, size = fi.size}
	case .Symlink: return {kind = .Symlink}
	}
	return {kind = .Other}
}

@(private) native_stat :: proc(_: rawptr, path: string) -> (FS_Info, Error) {
	heap := runtime.heap_allocator()
	if strings.index_byte(path, 0) >= 0 { return {}, .Invalid }
	fi, err := os.stat_do_not_follow_links(path, heap)
	if err != nil { return {}, map_os_error(err) }
	defer os.file_info_delete(fi, heap)
	return native_info(fi), .None
}

@(private) native_list :: proc(_: rawptr, path: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error) {
	if strings.index_byte(path, 0) >= 0 { return nil, .Invalid }
	items, err := os.read_all_directory_by_path(path, allocator)
	defer os.file_info_slice_delete(items, allocator)
	if err != nil { return nil, map_os_error(err) }
	out, ae := make([]Dir_Entry, len(items), allocator)
	if ae != nil { return nil, .Out_Of_Memory }
	for item, i in items {
		name, e := strings.clone(item.name, allocator)
		if e != nil { return out, .Out_Of_Memory }
		out[i] = {name, native_info(item)}
	}
	return out, .None
}

@(private) native_change :: proc(_: rawptr, q: FS_Change) -> (t: Transfer) {
	if strings.index_byte(q.path, 0) >= 0 || (q.op == .Rename && strings.index_byte(q.destination, 0) >= 0) {
		return {err = .Invalid}
	}
	flags := os.File_Flags{.Write}
	switch q.op {
	case .Mkdir: return {err = map_os_error(os.make_directory(q.path))}
	case .Mkdir_All:
		mkdir_err := os.make_directory_all(q.path)
		if mkdir_err != nil {
			if info, e := native_stat(nil, q.path); e == .None && info.kind == .Directory { return {} }
		}
		return {err = map_os_error(mkdir_err)}
	case .Rename: return {err = map_os_error(os.rename(q.path, q.destination))}
	case .Remove: return {err = map_os_error(os.remove(q.path))}
	case .Create: flags += {.Create, .Excl}
	case .Write: flags += {.Create, .Trunc}
	case .Append: flags += {.Create, .Append}
	case .Write_At, .Truncate:
	}
	f, err := os.open(q.path, flags, os.Permissions_Default_File)
	if err != nil { return {err = map_os_error(err)} }
	defer {
		close_err := map_os_error(os.close(f))
		if t.err == .None { t.err = close_err }
	}
	if q.op == .Truncate { return {err = map_os_error(os.truncate(f, q.offset))} }
	if q.op == .Create { return {} }
	for t.n < len(q.bytes) {
		part := transfer_job({handle = f, write = true, p = q.bytes[t.n:], offset = q.offset+i64(t.n), positional = q.op == .Write_At})
		t.n += part.n
		if part.err != .None { t.err = part.err; break }
		if part.n == 0 { t.err = .IO; break }
	}
	return
}
