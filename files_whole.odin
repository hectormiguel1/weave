#+private

package weave

import "core:log"
import "core:os"
import "base:runtime"

// Acquiring the ring itself still requires a pool reference during the transfer.
whole_file_ring_enabled :: proc() -> bool { return tls_runtime != nil && tls_runtime.use_uring }

Whole_Heap_Args :: struct { path: string, rt: ^Runtime, slot: u32, deadline: i64 }
Whole_Open_Args :: struct { path: string, deadline: i64 }
Whole_Open_Result :: struct { handle: ^os.File, size: i64, err: Error }

whole_open_job :: proc(a: Whole_Open_Args) -> Whole_Open_Result {
	h, err := os.open(a.path, {.Read}, os.Permissions_Default_File)
	if err != nil {
		mapped := map_os_error(err)
		log.debugf("weave/files: whole_open %q failed: %v (err=%v)", a.path, err, mapped)
		return {err = mapped}
	}
	if deadline_expired(a.deadline) {
		log.debugf("weave/files: whole_open %q expired after open; closing", a.path)
		_ = close_job(h)
		return {err = .Deadline}
	}
	// Some devices have no size hint. The read still reports the actual error.
	size := os.file_size(h) or_else 0
	return {h, size, .None}
}

// Reserve a spare byte for EOF. A size hint is never a hard limit.
whole_window :: proc(data: ^[dynamic]byte, size: i64) -> (window: []byte, err: Error) {
	if len(data) == cap(data) {
		if size >= i64(max(int)) || cap(data) > max(int)/2 {
			log.debugf("weave/files: whole_window capacity exceeded (size=%d cap=%d)", size, cap(data))
			return nil, .Capacity
		}
		target := 2*cap(data)
		if target == 0 { target = size > 0 ? int(size)+1 : 512 }
		if non_zero_reserve(data, target) != nil {
			log.errorf("weave/files: whole_window failed to reserve %d byte(s)", target)
			return nil, .Out_Of_Memory
		}
	}
	return ([^]byte)(raw_data(data^))[len(data):cap(data)], .None
}

// Heap reads run entirely on one worker. The staged variant runs in a task
// and sends each positional read through the regular file API (including io_uring).
whole_read :: proc(source: $S, size, deadline: i64, job: Whole_Heap_Args = {}) -> (bytes: []byte, err: Error) {
	data: [dynamic]byte
	for {
		when S == ^os.File { io_worker_stop(job.rt, job.slot, deadline) or_return }
		window := whole_window(&data, size) or_return
		t: Transfer
		when S == ^os.File {
			chunk := window[:min(len(window), 4 << 20)]
			t = transfer_job({handle = source, p = chunk, offset = i64(len(data)), positional = true})
		} else {
			t = read_at_until(source, window, i64(len(data)), deadline)
		}
		// Keep progress even on cancellation. The write already initialized these bytes.
		_ = non_zero_resize(&data, len(data)+t.n)
		bytes = data[:]
		if t.err == .EOF { return }
		if t.err != .None || t.n == 0 { return data[:], t.err }
	}
}

whole_heap_job :: proc(job: Whole_Heap_Args) -> (result: Value_Result([]byte)) {
	context.allocator = runtime.heap_allocator()
	if stop := io_worker_stop(job.rt, job.slot, job.deadline); stop != .None { return {err = stop} }
	opened := whole_open_job({job.path, job.deadline})
	if opened.err != .None { return {err = opened.err} }
	result.value, result.err = whole_read(opened.handle, opened.size, job.deadline, job)
	close_err := close_job(opened.handle)
	if result.err == .None { result.err = close_err }
	return
}

read_entire_file_staged :: proc(path: string, deadline: i64) -> (bytes: []byte, err: Error) {
	f := open_file_until(path, deadline) or_return
	info: File_Info
	info, err = file_stat_until(&f, deadline)
	if err == .None { bytes, err = whole_read(&f, info.size, deadline) }
	close_err := close_file_cleanup(&f)
	if err == .None { err = close_err }
	return
}
