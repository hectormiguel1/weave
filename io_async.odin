package weave

import "base:intrinsics"
import "base:runtime"
import "core:net"
import "core:os"

// Launch forms of the cooperative I/O operations. Every argument is borrowed
// through child completion, including any nested slices, paths and FS state.
// A timeout on await_until alone does not end the borrow. Join before cleanup.

// The caller owns the opened handle even if it later discards the future.
// Use a zero File and check for a live handle after joining.
async_open_file_into :: proc(
	f: ^File, path: string, flags: os.File_Flags = {.Read},
	perm: os.Permissions = os.Permissions_Default_File, deadline_ns: i64 = 0,
) -> Future(Unit) {
	return async(proc(a: struct {
		f: ^File, path: string, flags: os.File_Flags, perm: os.Permissions, deadline: i64,
	}) -> (Unit, Error) {
		if a.f == nil { return {}, .Invalid }
		if _, ok := intrinsics.atomic_compare_exchange_strong(&a.f.busy, 0, 1); !ok { return {}, .Busy }
		defer file_end_op(a.f)
		if a.f.handle != nil { return {}, .Busy }
		file, err := open_file_until(a.path, a.deadline, a.flags, a.perm)
		if err == .None { a.f.handle, a.f.ring_eligible = file.handle, file.ring_eligible }
		return {}, err
	}, {f, path, flags, perm, deadline_ns})
}

async_close_file :: proc(f: ^File) -> Future(Unit) {
	return async(proc(file: ^File) -> (Unit, Error) { return {}, close_file(file) }, f)
}

async_file_stat :: proc(f: ^File, deadline_ns: i64 = 0) -> Future(File_Info) {
	return async(proc(a: struct{f: ^File, deadline: i64}) -> (File_Info, Error) {
		return file_stat_until(a.f, a.deadline)
	}, {f, deadline_ns})
}

async_file_sync :: proc(f: ^File, deadline_ns: i64 = 0) -> Future(Unit) {
	return async(proc(a: struct{f: ^File, deadline: i64}) -> (Unit, Error) {
		return {}, file_sync_until(a.f, a.deadline)
	}, {f, deadline_ns})
}

@(private)
async_positional :: proc(
	$fn: proc(^File, []byte, i64, i64) -> Transfer, f: ^File, buf: []byte, off, d: i64,
) -> Future(int) {
	return async(proc(a: struct { f: ^File, buf: []byte, off, d: i64 }) -> (int, Error) {
		t := fn(a.f, a.buf, a.off, a.d)
		return t.n, t.err
	}, {f, buf, off, d})
}

async_read_at :: proc(f: ^File, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int) {
	return async_positional(read_at_until, f, dst, offset, deadline_ns)
}

async_read_full_at :: proc(f: ^File, dst: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int) {
	return async_positional(read_full_at_until, f, dst, offset, deadline_ns)
}

async_write_at :: proc(f: ^File, src: []byte, offset: i64, deadline_ns: i64 = 0) -> Future(int) {
	return async_positional(write_at_until, f, src, offset, deadline_ns)
}

async_read_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> Future(int) {
	return async(proc(a: struct{f: ^File, ranges: []File_Range, results: []Transfer, deadline: i64}) -> (int, Error) {
		return read_ranges_at(a.f, a.ranges, a.results, a.deadline)
	}, {f, ranges, results, deadline_ns})
}

async_write_ranges_at :: proc(
	f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0,
) -> Future(int) {
	return async(proc(a: struct{f: ^File, ranges: []File_Range, results: []Transfer, deadline: i64}) -> (int, Error) {
		return write_ranges_at(a.f, a.ranges, a.results, a.deadline)
	}, {f, ranges, results, deadline_ns})
}

@(private) read_path_fallback :: proc(a: Read_Path_Job, deadline: i64) -> (int,Error) {
	t := read_file_at(a.req.path,a.req.dst,a.req.offset,a.fs,deadline)
	return t.n,t.err
}

async_read_file_at :: proc(path: string, dst: []byte, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Future(int) {
	job := Read_Path_Job{req = {path, dst, offset}, fs = fs}
	return direct_async(int, job, deadline_ns, proc(a: Read_Path_Job, rt: ^Runtime, slot: u32, d: i64) -> (int, Error) {
		t := read_path_job({a.req, a.fs, rt, slot, d})
		return t.n, t.err
	}, read_path_fallback, use_pool = !fs_is_native(fs) || !whole_file_ring_enabled())
}

@(private) batch_fallback :: proc(a: Batch_Read_Job, deadline: i64) -> (int, Error) {
	return read_files_at(a.requests,a.results,a.fs,deadline)
}

async_read_files_at :: proc(
	requests: []Read_Range, results: []Transfer, fs: FS = {}, deadline_ns: i64 = 0,
) -> Future(int) {
	j := Batch_Read_Job{requests=requests,results=results,fs=fs,deadline_ns=deadline_ns}
	return direct_async(int, j, deadline_ns,
	proc(a: Batch_Read_Job, rt: ^Runtime, slot: u32, d: i64)->(int,Error) {
		if len(a.results)<len(a.requests) {return 0,.Invalid}
		if !fs_is_native(a.fs) && a.fs.read_at==nil {return 0,.Unsupported}
		job := a
		job.rt, job.slot, job.deadline_ns = rt,slot,d
		r := batch_read(job, false)
		return r.completed,r.err
	}, batch_fallback, use_pool = !fs_is_native(fs) || !whole_file_ring_enabled())
}

async_resolve :: proc(name: string, deadline_ns: i64 = 0) -> Future(Resolved_Addresses) {
	return async(proc(a: struct{name: string, deadline: i64}) -> (Resolved_Addresses, Error) {
		return resolve_until(a.name, a.deadline)
	}, {name, deadline_ns})
}

// owned_async owns a connected TCP_Socket until consumption, closing an
// unclaimed socket in frame cleanup so discarded accepts/dials never leak.
async_dial_tcp :: proc(endpoint: net.Endpoint, deadline_ns: i64 = 0) -> Future(TCP_Socket) {
	return owned_async(TCP_Socket, endpoint, deadline_ns, dial_tcp)
}

async_accept :: proc(listener: TCP_Socket, peer: ^net.Endpoint = nil, deadline_ns: i64 = 0) -> Future(TCP_Socket) {
	Args :: struct { listener: TCP_Socket, peer: ^net.Endpoint }
	run_accept :: proc(a: Args, d: i64) -> (TCP_Socket, Error) {
		sock, ep, err := accept(a.listener, d)
		if err == .None && a.peer != nil { a.peer^ = ep }
		return sock, err
	}
	return owned_async(TCP_Socket, Args{listener, peer}, deadline_ns, run_accept)
}

@(private)
async_buffer :: proc($fn: proc($S, []byte, i64) -> (int, Error), source: S, buf: []byte, deadline: i64) -> Future(int) {
	return async(proc(a: struct { source: S, buf: []byte, deadline: i64 }) -> (int, Error) {
		return fn(a.source, a.buf, a.deadline)
	}, {source, buf, deadline})
}

async_send :: proc(sock: TCP_Socket, buf: []byte, deadline_ns: i64 = 0) -> Future(int) {
	return async_buffer(send, sock, buf, deadline_ns)
}

async_send_to :: proc(sock: UDP_Socket, buf: []byte, endpoint: net.Endpoint, deadline_ns: i64 = 0) -> Future(int) {
	return async(proc(a: struct{sock: UDP_Socket, buf: []byte, endpoint: net.Endpoint, deadline: i64}) -> (int, Error) {
		return send_to(a.sock, a.buf, a.endpoint, a.deadline)
	}, {sock, buf, endpoint, deadline_ns})
}

async_recv_from :: proc(sock: UDP_Socket, buf: []byte, peer: ^net.Endpoint = nil, deadline_ns: i64 = 0) -> Future(int) {
	return async(proc(a: struct{sock: UDP_Socket, buf: []byte, peer: ^net.Endpoint, deadline: i64}) -> (int, Error) {
		n, ep, err := recv_from(a.sock, a.buf, a.deadline)
		if err == .None && a.peer != nil { a.peer^ = ep }
		return n, err
	}, {sock, buf, peer, deadline_ns})
}

async_recv :: proc(sock: TCP_Socket, buf: []byte, deadline_ns: i64 = 0) -> Future(int) {
	return async_buffer(recv, sock, buf, deadline_ns)
}

async_send_all :: proc(sock: TCP_Socket, buf: []byte, deadline_ns: i64 = 0) -> Future(int) {
	return async_buffer(send_all, sock, buf, deadline_ns)
}

async_pipe_read :: proc(r: ^Pipe_Reader, dst: []byte, deadline_ns: i64 = 0) -> Future(int) {
	return async_buffer(pipe_read, r, dst, deadline_ns)
}

async_pipe_write :: proc(w: ^Pipe_Writer, src: []byte, deadline_ns: i64 = 0) -> Future(int) {
	return async_buffer(pipe_write, w, src, deadline_ns)
}

// Supply an exclusive, empty output. Delete both dynamic arrays after joining.
async_process_into :: proc(
	out: ^Process_Result, argv: []string, deadline_ns: i64 = 0, output_limit: int = 8*1024*1024,
) -> Future(Unit) {
	return async(proc(a: struct{out: ^Process_Result, argv: []string, deadline: i64, limit: int}) -> (Unit, Error) {
		if a.out == nil || cap(a.out.stdout) != 0 || cap(a.out.stderr) != 0 { return {}, .Invalid }
		result, err := process_run(a.argv, a.deadline, a.limit, runtime.heap_allocator())
		a.out^ = result
		return {}, err
	}, {out, argv, deadline_ns, output_limit})
}
