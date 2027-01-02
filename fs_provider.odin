package weave

import "base:intrinsics"
@(require)
import "base:runtime"

// Embed with "using callbacks: w.Provider_Ops(^MyFS)" or supply a
// subset of these fields on the provider directly. Callbacks are optional.
Provider_Ops :: struct($T: typeid) {
	borrow: proc(this: T, path: string) -> (Byte_Lease, Error),
	open: proc(this: T, path: string, mode: Open_Mode) -> (Open_File, Error),
	read_file: proc(this: T, path: string, allocator: runtime.Allocator) -> ([]byte, Error),
	read_file_at: proc(this: T, path: string, dst: []byte, offset: i64) -> Transfer,
	stat_path: proc(this: T, path: string) -> (FS_Info, Error),
	ls: proc(this: T, path: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error),
	mkdir: proc(this: T, path: string) -> Error,
	mkdir_all: proc(this: T, path: string) -> Error,
	create_file: proc(this: T, path: string) -> Error,
	write_file: proc(this: T, path: string, src: []byte) -> Transfer,
	write_file_at: proc(this: T, path: string, src: []byte, offset: i64) -> Transfer,
	append_file: proc(this: T, path: string, src: []byte) -> Transfer,
	truncate_file: proc(this: T, path: string, size: i64) -> Error,
	rename_path: proc(this: T, path, destination: string) -> Error,
	remove_path: proc(this: T, path: string) -> Error,
}

// A provider can declare any subset of the typed procedure fields above,
// directly or via a using table. The receiver and table are borrowed through
// completion. These callbacks run on pool workers and must not call task APIs.
provider_fs :: proc(provider: ^$T) -> FS {
	@(static) ops := FS_Ops{
		borrow = proc(data: rawptr, path: string) -> (Byte_Lease, Error) {
			when intrinsics.type_has_field(T, "borrow") {
				this := (^T)(data)
				if this != nil && this.borrow != nil { return this->borrow(path) }
			}
			return {}, .Unsupported
		},
		open = proc(data: rawptr, path: string, mode: Open_Mode) -> (Open_File, Error) {
			when intrinsics.type_has_field(T, "open") {
				this := (^T)(data)
				if this != nil && this.open != nil { return this->open(path, mode) }
			}
			return {}, .Unsupported
		},
		stat = proc(data: rawptr, path: string) -> (FS_Info, Error) {
			when intrinsics.type_has_field(T, "stat_path") {
				this := (^T)(data)
				if this != nil && this.stat_path != nil { return this->stat_path(path) }
			}
			return {}, .Unsupported
		},
		list = proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error) {
			when intrinsics.type_has_field(T, "ls") {
				this := (^T)(data)
				if this != nil && this.ls != nil { return this->ls(path, allocator) }
			}
			return nil, .Unsupported
		},
		change = proc(data: rawptr, q: FS_Change) -> Transfer {
			this := (^T)(data)
			if this == nil { return {err = .Invalid} }
			switch q.op {
			case .Mkdir:
				when intrinsics.type_has_field(T, "mkdir") {
					if this.mkdir != nil { return {err = this->mkdir(q.path)} }
				}
			case .Mkdir_All:
				when intrinsics.type_has_field(T, "mkdir_all") {
					if this.mkdir_all != nil { return {err = this->mkdir_all(q.path)} }
				}
			case .Create:
				when intrinsics.type_has_field(T, "create_file") {
					if this.create_file != nil { return {err = this->create_file(q.path)} }
				}
			case .Write:
				when intrinsics.type_has_field(T, "write_file") {
					if this.write_file != nil { return this->write_file(q.path, q.bytes) }
				}
			case .Write_At:
				when intrinsics.type_has_field(T, "write_file_at") {
					if this.write_file_at != nil { return this->write_file_at(q.path, q.bytes, q.offset) }
				}
			case .Append:
				when intrinsics.type_has_field(T, "append_file") {
					if this.append_file != nil { return this->append_file(q.path, q.bytes) }
				}
			case .Truncate:
				when intrinsics.type_has_field(T, "truncate_file") {
					if this.truncate_file != nil { return {err = this->truncate_file(q.path, q.offset)} }
				}
			case .Rename:
				when intrinsics.type_has_field(T, "rename_path") {
					if this.rename_path != nil { return {err = this->rename_path(q.path, q.destination)} }
				}
			case .Remove:
				when intrinsics.type_has_field(T, "remove_path") {
					if this.remove_path != nil { return {err = this->remove_path(q.path)} }
				}
			}
			return {err = .Unsupported}
		},
	}
	fs := FS{data = provider, ops = &ops}
	when intrinsics.type_has_field(T, "read_file") {
		fs.load = proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error) {
			this := (^T)(data)
			if this == nil || this.read_file == nil { return nil, .Unsupported }
			return this->read_file(path, allocator)
		}
		if provider == nil || provider.read_file == nil { fs.load = nil }
	}
	when intrinsics.type_has_field(T, "read_file_at") {
		fs.read_at = proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer {
			this := (^T)(data)
			if this == nil || this.read_file_at == nil { return {err = .Unsupported} }
			return this->read_file_at(path, dst, offset)
		}
		if provider == nil || provider.read_file_at == nil { fs.read_at = nil }
	}
	return bind_fs(fs)
}
