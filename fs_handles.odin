package weave

import "base:runtime"
import "core:log"
import "core:os"
import "core:sync"

// A successful provider open transfers this descriptor to Weave. Callbacks
// run on blocking workers. Set serial for a provider with a mutable cursor.
Open_Mode :: enum { Read, Read_Write, Create }
Open_File :: struct {
	data:   rawptr,
	read:   proc(_: rawptr, _: []byte, _: i64) -> Transfer,
	write:  proc(_: rawptr, _: []byte, _: i64) -> Transfer,
	close:  proc(_: rawptr) -> Error,
	serial: bool,
}

FS_Handle :: struct {
	using methods: ^Handle_Methods,
	backend:       Open_File,
	users:         int,
	port_runtime:  u64,
	lock:          sync.Mutex,
}

@(private) Handle_Methods :: struct {
	read_at:        proc(this: ^FS_Handle, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Transfer,
	write_at:       proc(this: ^FS_Handle, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Transfer,
	async_read_at:  proc(this: ^FS_Handle, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int),
	async_write_at: proc(this: ^FS_Handle, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int),
	close:          proc(_: ^FS_Handle) -> Error,
}

@(private) handle_methods := Handle_Methods {
	read_at        = handle_read,
	write_at       = handle_write,
	async_read_at  = handle_async_read,
	async_write_at = handle_async_write,
	close          = handle_close,
}

@(private) native_open :: proc(data: rawptr, path: string, mode: Open_Mode) -> (Open_File, Error) {
	flags: os.File_Flags = {.Read}
	switch mode {
	case .Read:
	case .Read_Write:
		flags += {.Write}
	case .Create:
		flags += {.Write, .Create, .Trunc}
	}
	r := open_job({path, flags, os.Permissions_Default_File})
	if r.err != .None {return {}, r.err}
	b := Open_File {
		data = r.value,
		serial = ODIN_OS == .Windows,
		read = proc(p: rawptr, buf: []byte, off: i64) -> Transfer {
			return transfer_job({(^os.File)(p), buf, off, true, false})
		},
		close = proc(p: rawptr) -> Error {return close_job((^os.File)(p))},
	}
	if mode != .Read {
		b.write = proc(p: rawptr, buf: []byte, off: i64) -> Transfer {
			return transfer_job({(^os.File)(p), buf, off, true, true})
		}
	}
	return b, .None
}

@(private) Handle_Open_Job :: struct { h: ^FS_Handle, path: string, mode: Open_Mode, fs: FS }

@(private) handle_open_job :: proc(j: Handle_Open_Job) -> Error {
	when ODIN_OS == .Windows {
		if j.h.port_runtime != 0 {return file_port_open(j)}
	}
	b, e := path_ops(j.fs).open(j.fs.data, j.path, j.mode)
	if e == .None {j.h.backend = b}
	return e
}

open_path :: proc(path: string, mode: Open_Mode = .Read, fs: FS = {}, deadline_ns: i64 = 0) -> (^FS_Handle, Error) {
	ops := path_ops(fs)
	if ops == nil || ops.open == nil {
		log.debugf("weave/fs: open_path unsupported for %q", path)
		return nil, .Unsupported
	}
	h, e := new(FS_Handle, runtime.heap_allocator())
	if e != nil {
		log.errorf("weave/fs: failed to allocate FS_Handle for %q: %v", path, e)
		return nil, .Out_Of_Memory
	}
	h.methods = &handle_methods
	when ODIN_OS == .Windows {
		if fs_is_native(fs) {
			if p := pools_acquire(runtime_id()); p != nil {
				if p.file_port.port != nil {h.port_runtime = p.id}
				pools_release(p)
			}
		}
	}
	err, wait, ran := blocking_until_outcome(handle_open_job, Handle_Open_Job{h, path, mode, fs}, deadline_ns)
	if !ran || err != .None {
		free(h, runtime.heap_allocator())
		if !ran {
			log.debugf("weave/fs: open_path %q skipped (%v)", path, wait)
			return nil, wait
		}
		log.debugf("weave/fs: open_path %q failed (%v)", path, err)
		return nil, err
	}
	if wait != .None {
		log.debugf("weave/fs: closing handle for %q after late error (%v)", path, wait)
		_ = handle_close(h)
		return nil, wait
	}
	return h, .None
}

// Join all users before closing. A successful close consumes the pointer.
// Outstanding async operations retain the handle through consumption.
handle_close :: proc(h: ^FS_Handle) -> Error {
	if h == nil {return .Invalid}
	if n, ok := sync.atomic_compare_exchange_strong(&h.users, 0, -1); !ok {
		log.debugf("weave/fs: handle_close busy (users=%d)", n)
		return .Busy
	}
	e: Error
	if h.backend.close != nil {
		err, ran, wait := pool_run_cleanup(.Blocking, h.backend.close, h.backend.data)
		if !ran {
			sync.atomic_store(&h.users, 0)
			log.debugf("weave/fs: handle_close cleanup skipped (%v)", wait)
			return wait
		}
		if err != .None { log.debugf("weave/fs: handle_close backend error (%v)", err) }
		e = err
	}
	free(h, runtime.heap_allocator())
	return e
}

@(private) Handle_Request :: struct { h: ^FS_Handle, bytes: []byte, offset: i64, write: bool }

@(private) handle_acquire :: proc(a: Handle_Request) -> Error {
	if a.h == nil || a.offset < 0 || a.offset > max(i64) - i64(len(a.bytes)) {return .Invalid}
	for {
		n := sync.atomic_load(&a.h.users)
		if n < 0 {return .Closed}
		if _, ok := sync.atomic_compare_exchange_strong(&a.h.users, n, n + 1); ok {return .None}
	}
}

@(private) handle_release :: proc(a: Handle_Request) {sync.atomic_sub(&a.h.users, 1)}

@(private) handle_job :: proc(a: Handle_Request) -> Transfer {
	b := &a.h.backend
	fn := b.write if a.write else b.read
	if fn == nil {return {err = .Unsupported}}
	if b.serial {sync.lock(&a.h.lock)}
	defer if b.serial {sync.unlock(&a.h.lock)}
	return fn(b.data, a.bytes, a.offset)
}

@(private) handle_pool :: proc(a: Handle_Request, deadline: i64) -> (int, Error) {
	when ODIN_OS == .Windows {
		if a.h.port_runtime != 0 {return file_port_transfer(a, deadline)}
	}
	t, e, _ := blocking_until_outcome(handle_job, a, deadline)
	if t.err != .None {return t.n, t.err}
	return t.n, e
}

@(private) handle_transfer :: proc(a: Handle_Request, deadline: i64) -> (r: Transfer) {
	r.err = handle_acquire(a)
	if r.err != .None {return}
	defer handle_release(a)
	r.n, r.err = handle_pool(a, deadline)
	return
}

@(private) handle_async :: proc(a: Handle_Request, deadline: i64) -> Future(int) {
	if e := handle_acquire(a); e != .None {return future_launch_failed(int, e)}
	return direct_async(int, a, deadline, proc(j: Handle_Request, _: ^Runtime, _: u32, _: i64) -> (int, Error) {
		t := handle_job(j)
		return t.n, t.err
	}, handle_pool, handle_release, use_pool = a.h.port_runtime == 0)
}

handle_read :: proc(h: ^FS_Handle, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Transfer {
	return handle_transfer({h, dst, offset, false}, deadline_ns)
}
handle_write :: proc(h: ^FS_Handle, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Transfer {
	return handle_transfer({h, src, offset, true}, deadline_ns)
}
handle_async_read :: proc(h: ^FS_Handle, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int) {
	return handle_async({h, dst, offset, false}, deadline_ns)
}
handle_async_write :: proc(h: ^FS_Handle, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int) {
	return handle_async({h, src, offset, true}, deadline_ns)
}
