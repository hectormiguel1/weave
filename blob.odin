package weave

import "base:runtime"
import "core:sync"

// The provider transfers one immutable lease. Release must be thread safe,
// nonblocking and callable outside a Weave task.
Byte_Lease :: struct {
	bytes:   []byte,
	user:    rawptr,
	release: proc(_: rawptr, _: []byte),
}

@(private) Blob_State :: struct { refs: int, lease: Byte_Lease, pool: ^Buffer_Pool, next: ^Blob_State }

// Copies alias the same lease. Use retain or slice for a new lifetime.
Blob :: struct { using methods: ^Blob_Methods, bytes: []byte, state: ^Blob_State }

@(private) Blob_Methods :: struct {
	retain:  proc(_: Blob) -> Blob,
	slice:   proc(_: Blob, _: int, _: int) -> (Blob, Error),
	release: proc(_: Blob),
}
@(private) blob_ops := Blob_Methods{blob_retain, blob_slice, blob_release}

blob_adopt :: proc(lease: Byte_Lease) -> (Blob, Error) {
	state, err := new(Blob_State, runtime.heap_allocator())
	if err != nil {
		if lease.release != nil {lease.release(lease.user, lease.bytes)}
		return {}, .Out_Of_Memory
	}
	state.refs, state.lease = 1, lease
	return {&blob_ops, lease.bytes, state}, .None
}

blob_retain :: proc(b: Blob) -> Blob {
	if b.state != nil {sync.atomic_add(&b.state.refs, 1)}
	return b
}

// Half-open [start, end) with an independent reference.
blob_slice :: proc(b: Blob, start, end: int) -> (Blob, Error) {
	if b.state == nil || start < 0 || end < start || end > len(b.bytes) {return {}, .Invalid}
	out := blob_retain(b)
	out.bytes = b.bytes[start:end]
	return out, .None
}

blob_release :: proc(b: Blob) {
	if b.state == nil || sync.atomic_sub(&b.state.refs, 1) != 1 {return}
	if b.state.pool != nil {buffer_return(b.state);return}
	lease := b.state.lease
	if lease.release != nil {lease.release(lease.user, lease.bytes)}
	free(b.state, runtime.heap_allocator())
}

@(private) heap_blob :: proc(bytes: []byte, err: Error) -> (Blob, Error) {
	if err != .None {delete(bytes, runtime.heap_allocator());return {}, err}
	return blob_adopt({
		bytes = bytes,
		release = proc(_: rawptr, b: []byte) {delete(b, runtime.heap_allocator())},
	})
}

@(private) blob_job :: proc(j: Path_Job) -> Value_Result(Blob) {
	lease, err := j.fs.ops.borrow(j.fs.data, j.path)
	if err != .None {return {err = err}}
	b, ae := blob_adopt(lease)
	return {b, ae}
}

load_blob :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> (Blob, Error) {
	if fs.ops != nil && fs.ops.borrow != nil {
		res, e, _ := blocking_until_outcome(blob_job, Path_Job{fs, path}, deadline_ns)
		if e != .None {blob_release(res.value);return {}, e}
		if res.err != .Unsupported {return res.value, res.err}
	}
	heap := runtime.heap_allocator()
	b, e := fs_read_file_with(path, fs, deadline_ns, heap, heap)
	return heap_blob(b, e)
}

@(private) blob_direct :: proc(j: Path_Job, rt: ^Runtime, slot: u32, deadline: i64) -> (Blob, Error) {
	if j.fs.ops != nil && j.fs.ops.borrow != nil {
		r := blob_job(j)
		if r.err != .Unsupported { return r.value, r.err }
	}
	bytes, err := direct_whole(j, rt, slot, deadline)
	return heap_blob(bytes, err)
}

async_load :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future(Blob) {
	return direct_async(Blob, Path_Job{fs, path}, deadline_ns, blob_direct,
		proc(j: Path_Job, d: i64) -> (Blob, Error) { return load_blob(j.path, j.fs, d) },
		use_pool = !fs_is_native(fs) || !whole_file_ring_enabled())
}
