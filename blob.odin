package weave

import "base:runtime"
import "memory"

// Blob and lease mechanisms live in memory/. This file keeps the high-level loaders.
Byte_Lease :: memory.Byte_Lease
Blob :: memory.Blob
blob_adopt :: memory.blob_adopt
blob_retain :: memory.blob_retain
blob_slice :: memory.blob_slice
blob_release :: memory.blob_release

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
