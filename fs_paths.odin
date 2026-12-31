package weave

// As with async_read_file, all inputs are borrowed until the child completes.
async_stat_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(FS_Info) {
	return direct_async(FS_Info, Path_Job{fs, path}, deadline_ns,
		proc(a: Path_Job, _: ^Runtime, _: u32, _: i64) -> (FS_Info, Error) {
			ops := path_ops(a.fs)
			if ops == nil || ops.stat == nil { return {}, .Unsupported }
			return ops.stat(a.fs.data, a.path)
		}, proc(a: Path_Job, d: i64) -> (FS_Info, Error) {
			return stat_path(a.path, a.fs, d)
		})
}

@(private) Async_LS_Frame :: struct { result: Result([]Dir_Entry), arg: Path_Job, deadline: i64 }

@(private) async_ls_cleanup :: proc(data: rawptr) {
	f := (^Async_LS_Frame)(data)
	release_result(f.result.value)
	frame_free(data)
}

async_ls :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future([]Dir_Entry) {
	frame, ok := alloc_frame(Async_LS_Frame)
	if !ok { return future_launch_failed([]Dir_Entry, .Out_Of_Memory) }
	frame.arg, frame.deadline = Path_Job{fs, path}, deadline_ns
	entry := proc(data: rawptr) -> Error {
		f := (^Async_LS_Frame)(data)
		f.result.value, f.result.err = ls(f.arg.path, f.arg.fs, f.deadline)
		return f.result.err
	}
	direct := proc(data: rawptr, _: ^Runtime, _: u32, _: i64) -> Error {
		f := (^Async_LS_Frame)(data)
		ops := path_ops(f.arg.fs)
		if ops == nil || ops.list == nil {
			f.result.value, f.result.err = nil, .Unsupported
			return .Unsupported
		}
		r := list_job(f.arg)
		f.result.value, f.result.err = r.value, r.err
		return f.result.err
	}
	token, err := task_submit(entry, frame, async_ls_cleanup, direct = direct, direct_deadline = deadline_ns)
	if err != .None { async_ls_cleanup(frame); return future_launch_failed([]Dir_Entry, err) }
	return Future([]Dir_Entry){ops = future_ops([]Dir_Entry), token = token}
}

@(private) change_direct :: proc(a: Change_Job) -> Transfer {
	if err := validate_change(a.req, a.fs); err != .None { return {err = err} }
	return change_job(a)
}

@(private) change_result :: proc($T: typeid, t: Transfer) -> (T, Error) {
	when T == int { return t.n, t.err } else { return {}, t.err }
}

// T is Unit for status-only changes and int for byte counts.
@(private) async_change :: proc($T: typeid, q: FS_Change, fs: FS, deadline: i64) -> Future(T) {
	return direct_async(T, Change_Job{fs, q}, deadline,
		proc(a: Change_Job, _: ^Runtime, _: u32, _: i64) -> (T, Error) { return change_result(T, change_direct(a)) },
		proc(a: Change_Job, d: i64) -> (T, Error) { return change_result(T, fs_change(a.req, a.fs, d)) })
}

mkdir :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error {
	return fs_change({op = .Mkdir, path = path}, fs, deadline_ns).err
}

async_mkdir :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Unit) {
	return async_change(Unit, {op = .Mkdir, path = path}, fs, deadline_ns)
}

mkdir_all :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error {
	return fs_change({op = .Mkdir_All, path = path}, fs, deadline_ns).err
}

async_mkdir_all :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Unit) {
	return async_change(Unit, {op = .Mkdir_All, path = path}, fs, deadline_ns)
}

create_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error {
	return fs_change({op = .Create, path = path}, fs, deadline_ns).err
}

async_create_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Unit) {
	return async_change(Unit, {op = .Create, path = path}, fs, deadline_ns)
}

write_file :: proc(path: string, src: []byte, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer {
	return fs_change({op = .Write, path = path, bytes = src}, fs, deadline_ns)
}

async_write_file :: proc(path: string, src: []byte, fs: FS = {}, deadline_ns: i64 = 0) -> Future(int) {
	return async_change(int, {op = .Write, path = path, bytes = src}, fs, deadline_ns)
}

write_file_at :: proc(path: string, src: []byte, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer {
	return fs_change({op = .Write_At, path = path, bytes = src, offset = offset}, fs, deadline_ns)
}

async_write_file_at :: proc(path: string, src: []byte, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Future(int) {
	return async_change(int, {op = .Write_At, path = path, bytes = src, offset = offset}, fs, deadline_ns)
}

append_file :: proc(path: string, src: []byte, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer {
	return fs_change({op = .Append, path = path, bytes = src}, fs, deadline_ns)
}

async_append_file :: proc(path: string, src: []byte, fs: FS = {}, deadline_ns: i64 = 0) -> Future(int) {
	return async_change(int, {op = .Append, path = path, bytes = src}, fs, deadline_ns)
}

truncate_file :: proc(path: string, size: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Error {
	return fs_change({op = .Truncate, path = path, offset = size}, fs, deadline_ns).err
}

async_truncate_file :: proc(path: string, size: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Unit) {
	return async_change(Unit, {op = .Truncate, path = path, offset = size}, fs, deadline_ns)
}

rename_path :: proc(path: string, destination: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error {
	return fs_change({op = .Rename, path = path, destination = destination}, fs, deadline_ns).err
}

async_rename_path :: proc(path: string, destination: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Unit) {
	return async_change(Unit, {op = .Rename, path = path, destination = destination}, fs, deadline_ns)
}

remove_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error {
	return fs_change({op = .Remove, path = path}, fs, deadline_ns).err
}

async_remove_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Unit) {
	return async_change(Unit, {op = .Remove, path = path}, fs, deadline_ns)
}

// Copy one complete logical file across providers. Both endpoints are explicit
// so choosing the native destination is deliberate. The write replaces dst and
// may report partial progress. Use a distinct path from any live mapping.
copy_file :: proc(src, dst: string, from, to: FS, deadline_ns: i64 = 0) -> Transfer {
	data, err := read_file(src, from, deadline_ns)
	defer delete(data)
	if err != .None { return {err = err} }
	return write_file(dst, data, to, deadline_ns)
}

async_copy_file :: proc(src, dst: string, from, to: FS, deadline_ns: i64 = 0) -> Future(int) {
	return async(proc(a: struct{src, dst: string, from, to: FS, deadline: i64}) -> (int, Error) {
		t := copy_file(a.src, a.dst, a.from, a.to, a.deadline)
		return t.n, t.err
	}, {src, dst, from, to, deadline_ns})
}
