package weave

import "base:runtime"
import "core:log"
import "core:sync"

// Pluggable path operations.
//
// FS lets a caller supply the bytes of a path instead of the operating system. A zero FS (data, load, ops
// and read_at all nil) uses the native file APIs in files.odin. Any other FS is custom: each proc it
// leaves nil makes the matching call return .Unsupported. A custom FS never falls back to the host
// file system, so it cannot read a file it was not given.
//
// Callbacks run synchronously on a blocking-pool worker, never on a fiber, so they may block. A
// callback runs with the worker's default context. It must not use the calling task's context or
// call weave task APIs. The pool parks the caller until the callback returns, so the path and the
// destination buffer stay valid for the whole call.
//
// Deadlines follow the blocking pool. An expired call, or one whose deadline passes while queued,
// never invokes the callback. A callback that started runs to completion, and whatever it returned
// is kept together with .Deadline or .Cancelled.
FS :: struct {
	using methods: ^FS_Methods(FS),
	// data is passed to load and read_at as their first argument. It is borrowed, not owned.
	data:    rawptr,
	// load returns the whole file. Allocate the result with `allocator`, the heap, which is safe to use
	// on a worker. On error it may still return bytes; weave keeps them and frees nothing the caller will
	// see. The caller owns a non-nil result and frees it with delete(data).
	load:    proc(data: rawptr, path: string, allocator: runtime.Allocator) -> ([]byte, Error),
	// read_at fills dst from absolute offset, following the Transfer convention: n counts the bytes
	// written before err, and a short read reports err = .EOF. It must not retain dst after it returns.
	read_at: proc(data: rawptr, path: string, dst: []byte, offset: i64) -> Transfer,
	// Optional directory and mutation callbacks. This table is borrowed like data.
	ops: ^FS_Ops,
}

// Only test builds count unclaimed async reads released by frame cleanup.
@(private) fs_unclaimed_released: int
@(private) fs_unclaimed_count :: proc() -> int {
	return sync.atomic_load(&fs_unclaimed_released)
}

/*
Reads the whole file at `path` through `fs` (zero FS = native).

Ownership: the caller owns the returned slice and frees it with delete(data, context.allocator). The slice is
allocated with context.allocator at the call, in every case, including on error. A custom load writes into a
heap scratch buffer that weave frees before returning. On error the slice holds the bytes read before the
failure, and it is nil for a refused or missing file. A cancelled or expired call keeps its partial bytes.

Borrowed lifetime: `path` must stay valid until the call returns. It is not copied.
*/
read_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> ([]byte, Error) {
	return fs_read_file_with(path, fs, deadline_ns, context.allocator, runtime.heap_allocator())
}

/*
Reads into `dst` at absolute `offset` through `fs` (zero FS = native). Follows read_at: `n` counts the bytes
placed in dst before any error. Progress is kept under cancellation and deadline. The caller keeps ownership
of dst, and it is borrowed for the call only. A negative offset is .Invalid, and a custom FS without read_at
is .Unsupported.
*/
read_file_at :: proc(path: string, dst: []byte, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer {
	if offset < 0 {
		log.debugf("weave/fs: read_file_at negative offset=%d for %q", offset, path)
		return {err = .Invalid}
	}
	req := Read_Range{path, dst, offset}
	if fs_is_native(fs) {
		if whole_file_ring_enabled() { return read_path_ring(req, deadline_ns) }
	} else if fs.read_at == nil {
		log.debugf("weave/fs: custom FS lacks read_at for %q", path)
		return {err = .Unsupported}
	}
	job := Read_Path_Job{req, fs, tls_runtime, tls_task, deadline_ns}
	t, err, _ := blocking_until_outcome(read_path_job, job, deadline_ns)
	if t.err == .None { t.err = err }
	return t
}

@(private) read_path_ring :: proc(req: Read_Range, deadline: i64) -> Transfer {
	f, err := open_file_until(req.path, deadline)
	if err != .None { return {err = err} }
	t := read_at_until(&f, req.dst, req.offset, deadline)
	closed := close_file_cleanup(&f)
	if t.err == .None { t.err = closed }
	return t
}

/*
Starts a whole-file read on a child task and returns its Future. The result is allocated on the heap, not with
the launcher's allocator, because the child runs with the default context. Consume it with await (or try_await,
await_until) and free it with delete(data, runtime.heap_allocator()).

`path` is borrowed and must stay valid until the Future completes. It is copied into nothing. A result that
nobody awaits is freed when the scheduler releases the child (cancel_and_join, a task that ends without
awaiting, or scope reap), so an unclaimed Future does not leak its bytes.
*/
async_read_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future([]byte) {
	return direct_async([]byte, Path_Job{fs, path}, deadline_ns, direct_whole, read_whole_fallback,
		use_pool = !fs_is_native(fs) || !whole_file_ring_enabled())
}

@(private) read_whole_fallback :: proc(j: Path_Job, deadline: i64) -> ([]byte, Error) {
	heap := runtime.heap_allocator()
	return fs_read_file_with(j.path, j.fs, deadline, heap, heap)
}

@(private) direct_whole :: proc(j: Path_Job, rt: ^Runtime, slot: u32, deadline: i64) -> ([]byte, Error) {
	if fs_is_native(j.fs) {
		res := whole_heap_job({j.path, rt, slot, deadline})
		return res.value, res.err
	}
	if j.fs.load == nil { return nil, .Unsupported }
	heap := runtime.heap_allocator()
	b, err := j.fs.load(j.fs.data, j.path, heap)
	owned, ae := fs_adopt(b, heap, heap)
	return owned, err if err != .None else ae
}

// ---- Internal ------------------------------------------------------------------

@(private) fs_is_native :: proc(fs: FS) -> bool {
	return fs.data == nil && fs.load == nil && fs.read_at == nil && fs.ops == nil
}

// fs_read_file_with is read_file with an explicit destination and scratch allocator. `dst` owns the result.
// `scratch` is what the callback allocates from. Production passes the heap for both.
@(private)
fs_read_file_with :: proc(path: string, fs: FS, deadline_ns: i64, dst, scratch: runtime.Allocator) -> ([]byte, Error) {
	if fs_is_native(fs) {
		// The native path allocates from context.allocator, so point it at dst for this call.
		context.allocator = dst
		return read_entire_file_until(path, deadline_ns)
	}
	if fs.load == nil {
		log.debugf("weave/fs: custom FS lacks load for %q", path)
		return nil, .Unsupported
	}
	args := Fs_Load_Args{fs = fs, path = path, allocator = scratch}
	res, err, ran := blocking_until_outcome(fs_load_job, args, deadline_ns)
	if !ran { return nil, err }
	// Keep the bytes and the error from a callback that ran, even when the call was cancelled or expired.
	data, aerr := fs_adopt(res.data, scratch, dst)
	if res.err != .None { return data, res.err }
	if err != .None { return data, err }
	return data, aerr
}

// fs_adopt moves bytes that the callback allocated from scratch into dst. It frees scratch on every path.
// When dst is the scratch allocator it hands the bytes over without a copy.
@(private) fs_adopt :: proc(src: []byte, scratch, dst: runtime.Allocator) -> ([]byte, Error) {
	// A zero-length slice can still own an allocation, so test the data pointer, not the slice.
	if len(src) > 0 && dst == scratch { return src, .None }
	defer delete(src, scratch)
	if len(src) == 0 { return nil, .None }
	out, err := make([]byte, len(src), dst)
	if err != nil {
		log.errorf("weave/fs: failed to copy %d byte(s) into caller allocator: %v", len(src), err)
		return nil, .Out_Of_Memory
	}
	copy(out, src)
	return out, .None
}

@(private) Fs_Load_Args :: struct { fs: FS, path: string, allocator: runtime.Allocator }

@(private) Fs_Load_Result :: struct { data: []byte, err: Error }

@(private) fs_load_job :: proc(a: Fs_Load_Args) -> Fs_Load_Result {
	data, err := a.fs.load(a.fs.data, a.path, a.allocator)
	return {data = data, err = err}
}

@(private) Read_Path_Job :: struct { req: Read_Range, fs: FS, rt: ^Runtime, slot: u32, deadline: i64 }

@(private) read_path_job :: proc(a: Read_Path_Job) -> Transfer {
	if a.req.offset < 0 { return {err = .Invalid} }
	if fs_is_native(a.fs) {
		job := Batch_Read_Job{rt = a.rt, slot = a.slot, deadline_ns = a.deadline}
		if stop := io_worker_stop(job.rt, job.slot, job.deadline_ns); stop != .None { return {err = stop} }
		return batch_read_native(job, a.req)
	}
	if a.fs.read_at == nil { return {err = .Unsupported} }
	return a.fs.read_at(a.fs.data, a.req.path, a.req.dst, a.req.offset)
}

@(private) release_unclaimed_bytes :: proc(data: []byte) {
	if raw_data(data) == nil { return }
	when ODIN_TEST { sync.atomic_add(&fs_unclaimed_released, 1) }
	delete(data, runtime.heap_allocator())
}
