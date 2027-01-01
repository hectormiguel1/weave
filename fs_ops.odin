package weave

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "fsmodel"

FS_Kind :: fsmodel.FS_Kind
FS_Info :: fsmodel.FS_Info
Dir_Entry :: fsmodel.Dir_Entry
FS_Op :: fsmodel.FS_Op
FS_Change :: fsmodel.FS_Change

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
	if ops == nil || ops.change == nil {
		log.debugf("weave/fs: change %v unsupported on %q", request.op, request.path)
		return .Unsupported
	}
	if request.offset < 0 || request.offset > max(i64)-i64(len(request.bytes)) {
		log.debugf("weave/fs: change %v invalid offset=%d len=%d on %q",
			request.op, request.offset, len(request.bytes), request.path)
		return .Invalid
	}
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
	if strings.index_byte(path, 0) >= 0 {
		log.debugf("weave/fs: native_stat rejected NUL byte in path %q", path)
		return {}, .Invalid
	}
	fi, err := os.stat_do_not_follow_links(path, heap)
	if err != nil {
		mapped := map_os_error(err)
		log.debugf("weave/fs: native_stat %q failed: %v (err=%v)", path, err, mapped)
		return {}, mapped
	}
	defer os.file_info_delete(fi, heap)
	return native_info(fi), .None
}

@(private) native_list :: proc(_: rawptr, path: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error) {
	if strings.index_byte(path, 0) >= 0 {
		log.debugf("weave/fs: native_list rejected NUL byte in path %q", path)
		return nil, .Invalid
	}
	items, err := os.read_all_directory_by_path(path, allocator)
	defer os.file_info_slice_delete(items, allocator)
	if err != nil {
		mapped := map_os_error(err)
		log.debugf("weave/fs: native_list %q failed: %v (err=%v)", path, err, mapped)
		return nil, mapped
	}
	out, ae := make([]Dir_Entry, len(items), allocator)
	if ae != nil {
		log.errorf("weave/fs: native_list %q failed to allocate %d entries: %v", path, len(items), ae)
		return nil, .Out_Of_Memory
	}
	for item, i in items {
		name, e := strings.clone(item.name, allocator)
		if e != nil {
			log.errorf("weave/fs: native_list %q failed to clone entry name: %v", path, e)
			return out, .Out_Of_Memory
		}
		out[i] = {name, native_info(item)}
	}
	return out, .None
}

@(private) native_change :: proc(_: rawptr, q: FS_Change) -> (t: Transfer) {
	if strings.index_byte(q.path, 0) >= 0 || (q.op == .Rename && strings.index_byte(q.destination, 0) >= 0) {
		log.debugf("weave/fs: native_change %v rejected NUL byte in path", q.op)
		return {err = .Invalid}
	}
	flags := os.File_Flags{.Write}
	switch q.op {
	case .Mkdir:
		err := os.make_directory(q.path)
		mapped := map_os_error(err)
		if mapped != .None { log.debugf("weave/fs: mkdir %q failed: %v (err=%v)", q.path, err, mapped) }
		return {err = mapped}
	case .Mkdir_All:
		mkdir_err := os.make_directory_all(q.path)
		if mkdir_err != nil {
			if info, e := native_stat(nil, q.path); e == .None && info.kind == .Directory { return {} }
			mapped := map_os_error(mkdir_err)
			log.debugf("weave/fs: mkdir_all %q failed: %v (err=%v)", q.path, mkdir_err, mapped)
			return {err = mapped}
		}
		return {}
	case .Rename:
		err := os.rename(q.path, q.destination)
		mapped := map_os_error(err)
		if mapped != .None {
			log.debugf("weave/fs: rename %q -> %q failed: %v (err=%v)", q.path, q.destination, err, mapped)
		}
		return {err = mapped}
	case .Remove:
		err := os.remove(q.path)
		mapped := map_os_error(err)
		if mapped != .None { log.debugf("weave/fs: remove %q failed: %v (err=%v)", q.path, err, mapped) }
		return {err = mapped}
	case .Create: flags += {.Create, .Excl}
	case .Write: flags += {.Create, .Trunc}
	case .Append: flags += {.Create, .Append}
	case .Write_At, .Truncate:
	}
	f, err := os.open(q.path, flags, os.Permissions_Default_File)
	if err != nil {
		mapped := map_os_error(err)
		log.debugf("weave/fs: %v open %q failed: %v (err=%v)", q.op, q.path, err, mapped)
		return {err = mapped}
	}
	defer {
		close_err := map_os_error(os.close(f))
		if close_err != .None { log.debugf("weave/fs: %v close %q failed: %v", q.op, q.path, close_err) }
		if t.err == .None { t.err = close_err }
	}
	if q.op == .Truncate {
		terr := os.truncate(f, q.offset)
		mapped := map_os_error(terr)
		if mapped != .None {
			log.debugf("weave/fs: truncate %q to %d failed: %v (err=%v)", q.path, q.offset, terr, mapped)
		}
		return {err = mapped}
	}
	if q.op == .Create { return {} }
	for t.n < len(q.bytes) {
		part := transfer_job({
			handle = f, write = true, p = q.bytes[t.n:],
			offset = q.offset+i64(t.n), positional = q.op == .Write_At,
		})
		t.n += part.n
		if part.err != .None { t.err = part.err; break }
		if part.n == 0 { t.err = .IO; break }
	}
	if t.err != .None {
		log.debugf("weave/fs: %v write %q failed after %d byte(s): %v", q.op, q.path, t.n, t.err)
	}
	return
}
