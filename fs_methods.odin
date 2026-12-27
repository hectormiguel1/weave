package weave

// Shared task-side methods. T is a small handle or a pointer to a stable
// mount. The adapter only supplies the receiver. Scheduling, ownership and
// deadlines follow the corresponding free procedures.
FS_Methods :: struct($T: typeid) {
	walk: proc(this: T, path: string, options: Walk_Options = {}) -> ^Walker,
	load_many: proc(this: T, paths: []string, out: []Load_Result, concurrency: int = 0, deadline_ns: i64 = 0) -> Error,
	load_blob: proc(this: T, path: string, deadline_ns: i64 = 0) -> (Blob, Error),
	async_load: proc(this: T, path: string, deadline_ns: i64 = 0) -> Future(Blob),
	open: proc(this: T, path: string, mode: Open_Mode = .Read, deadline_ns: i64 = 0) -> (^FS_Handle, Error),
	read_file: proc(this: T, path: string, deadline_ns: i64 = 0) -> ([]byte, Error),
	read_file_at: proc(this: T, path: string, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Transfer,
	read_files_at: proc(this: T, requests: []Read_Range, results: []Transfer, deadline_ns: i64 = 0) -> (int, Error),
	ls: proc(this: T, path: string, deadline_ns: i64 = 0) -> ([]Dir_Entry, Error),
	stat_path: proc(this: T, path: string, deadline_ns: i64 = 0) -> (FS_Info, Error),
	mkdir, mkdir_all, create_file: proc(this: T, path: string, deadline_ns: i64 = 0) -> Error,
	write_file: proc(this: T, path: string, src: []byte, deadline_ns: i64 = 0) -> Transfer,
	write_file_at: proc(this: T, path: string, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Transfer,
	append_file: proc(this: T, path: string, src: []byte, deadline_ns: i64 = 0) -> Transfer,
	truncate_file: proc(this: T, path: string, size: i64, deadline_ns: i64 = 0) -> Error,
	rename_path: proc(this: T, path: string, destination: string, deadline_ns: i64 = 0) -> Error,
	remove_path: proc(this: T, path: string, deadline_ns: i64 = 0) -> Error,
	copy_file: proc(this: T, src: string, dst: string, to: FS, deadline_ns: i64 = 0) -> Transfer,
	async_read_file: proc(this: T, path: string, deadline_ns: i64 = 0) -> Future([]byte),
	async_read_file_at: proc(this: T, path: string, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int),
	async_read_files_at: proc(this: T, requests: []Read_Range, results: []Transfer, deadline_ns: i64 = 0) -> Future(int),
	async_ls: proc(this: T, path: string, deadline_ns: i64 = 0) -> Future([]Dir_Entry),
	async_stat_path: proc(this: T, path: string, deadline_ns: i64 = 0) -> Future(FS_Info),
	async_mkdir, async_mkdir_all, async_create_file: proc(this: T, path: string, deadline_ns: i64 = 0) -> Future(Unit),
	async_write_file: proc(this: T, path: string, src: []byte, deadline_ns: i64 = 0) -> Future(int),
	async_write_file_at: proc(this: T, path: string, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int),
	async_append_file: proc(this: T, path: string, src: []byte, deadline_ns: i64 = 0) -> Future(int),
	async_truncate_file: proc(this: T, path: string, size: i64, deadline_ns: i64 = 0) -> Future(Unit),
	async_rename_path: proc(this: T, path: string, destination: string, deadline_ns: i64 = 0) -> Future(Unit),
	async_remove_path: proc(this: T, path: string, deadline_ns: i64 = 0) -> Future(Unit),
	async_copy_file: proc(this: T, src: string, dst: string, to: FS, deadline_ns: i64 = 0) -> Future(int),
}

fs_methods :: proc($T: typeid, $as_fs: proc(T) -> FS) -> ^FS_Methods(T) {
	@(static) methods := FS_Methods(T){
		walk = proc(this: T, path: string, options: Walk_Options) -> ^Walker {
			return walk(path, options, as_fs(this))
		},
		load_many = proc(this: T, paths: []string, out: []Load_Result, concurrency: int, deadline: i64) -> Error {
			return load_many(paths, out, as_fs(this), concurrency, deadline)
		},
		load_blob = proc(this: T, path: string, d: i64) -> (Blob, Error) { return load_blob(path, as_fs(this), d) },
		async_load = proc(this: T, path: string, d: i64) -> Future(Blob) { return async_load(path, as_fs(this), d) },
		open = proc(this: T, path: string, mode: Open_Mode, deadline: i64) -> (^FS_Handle, Error) {
			return open_path(path, mode, as_fs(this), deadline)
		},
		read_file = proc(this: T, path: string, d: i64) -> ([]byte, Error) { return read_file(path, as_fs(this), d) },
		read_file_at = proc(this: T, path: string, dst: []byte, offset: i64, deadline: i64) -> Transfer {
			return read_file_at(path, dst, offset, as_fs(this), deadline)
		},
		read_files_at = proc(this: T, requests: []Read_Range, results: []Transfer, deadline: i64) -> (int, Error) {
			return read_files_at(requests, results, as_fs(this), deadline)
		},
		ls = proc(this: T, path: string, d: i64) -> ([]Dir_Entry, Error) { return ls(path, as_fs(this), d) },
		stat_path = proc(this: T, path: string, d: i64) -> (FS_Info, Error) { return stat_path(path, as_fs(this), d) },
		mkdir = proc(this: T, path: string, d: i64) -> Error { return mkdir(path, as_fs(this), d) },
		mkdir_all = proc(this: T, path: string, d: i64) -> Error { return mkdir_all(path, as_fs(this), d) },
		create_file = proc(this: T, path: string, d: i64) -> Error { return create_file(path, as_fs(this), d) },
		write_file = proc(this: T, path: string, src: []byte, deadline: i64) -> Transfer {
			return write_file(path, src, as_fs(this), deadline)
		},
		write_file_at = proc(this: T, path: string, src: []byte, offset: i64, deadline: i64) -> Transfer {
			return write_file_at(path, src, offset, as_fs(this), deadline)
		},
		append_file = proc(this: T, path: string, src: []byte, deadline: i64) -> Transfer {
			return append_file(path, src, as_fs(this), deadline)
		},
		truncate_file = proc(this: T, path: string, size: i64, deadline: i64) -> Error {
			return truncate_file(path, size, as_fs(this), deadline)
		},
		rename_path = proc(this: T, path: string, destination: string, deadline: i64) -> Error {
			return rename_path(path, destination, as_fs(this), deadline)
		},
		remove_path = proc(this: T, path: string, d: i64) -> Error { return remove_path(path, as_fs(this), d) },
		copy_file = proc(this: T, src: string, dst: string, to: FS, deadline: i64) -> Transfer {
			return copy_file(src, dst, as_fs(this), to, deadline)
		},
		async_read_file = proc(this: T, path: string, deadline: i64) -> Future([]byte) {
			return async_read_file(path, as_fs(this), deadline)
		},
		async_read_file_at = proc(this: T, path: string, dst: []byte, offset: i64, deadline: i64) -> Future(int) {
			return async_read_file_at(path, dst, offset, as_fs(this), deadline)
		},
		async_read_files_at = proc(this: T, requests: []Read_Range, results: []Transfer, deadline: i64) -> Future(int) {
			return async_read_files_at(requests, results, as_fs(this), deadline)
		},
		async_ls = proc(this: T, path: string, deadline: i64) -> Future([]Dir_Entry) {
			return async_ls(path, as_fs(this), deadline)
		},
		async_stat_path = proc(this: T, path: string, deadline: i64) -> Future(FS_Info) {
			return async_stat_path(path, as_fs(this), deadline)
		},
		async_mkdir = proc(this: T, path: string, d: i64) -> Future(Unit) { return async_mkdir(path, as_fs(this), d) },
		async_mkdir_all = proc(this: T, path: string, deadline: i64) -> Future(Unit) {
			return async_mkdir_all(path, as_fs(this), deadline)
		},
		async_create_file = proc(this: T, path: string, deadline: i64) -> Future(Unit) {
			return async_create_file(path, as_fs(this), deadline)
		},
		async_write_file = proc(this: T, path: string, src: []byte, deadline: i64) -> Future(int) {
			return async_write_file(path, src, as_fs(this), deadline)
		},
		async_write_file_at = proc(this: T, path: string, src: []byte, offset: i64, deadline: i64) -> Future(int) {
			return async_write_file_at(path, src, offset, as_fs(this), deadline)
		},
		async_append_file = proc(this: T, path: string, src: []byte, deadline: i64) -> Future(int) {
			return async_append_file(path, src, as_fs(this), deadline)
		},
		async_truncate_file = proc(this: T, path: string, size: i64, deadline: i64) -> Future(Unit) {
			return async_truncate_file(path, size, as_fs(this), deadline)
		},
		async_rename_path = proc(this: T, path: string, destination: string, deadline: i64) -> Future(Unit) {
			return async_rename_path(path, destination, as_fs(this), deadline)
		},
		async_remove_path = proc(this: T, path: string, deadline: i64) -> Future(Unit) {
			return async_remove_path(path, as_fs(this), deadline)
		},
		async_copy_file = proc(this: T, src: string, dst: string, to: FS, deadline: i64) -> Future(int) {
			return async_copy_file(src, dst, as_fs(this), to, deadline)
		},
	}
	return &methods
}

// Attach arrow syntax to an existing callback record. A raw FS{} continues
// to work with the free procedures. Use native_fs() for arrow calls.
bind_fs :: proc(fs: FS) -> FS {
	out := fs
	out.methods = fs_methods(FS, proc(this: FS) -> FS { return this })
	return out
}

native_fs :: proc() -> FS { return bind_fs({}) }
