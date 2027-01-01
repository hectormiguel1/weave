package weave

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:time"

// Transfer reports one read or write. `n` counts bytes completed before `err`
// was observed, so a failure still reports progress. Use `n` even when `err != .None`.
Transfer :: struct { n: int, err: Error }

// Value_Result carries the value of a blocking job together with that job's error.
Value_Result :: struct($T: typeid) { value: T, err: Error }

// File is an owned handle to an operating-system file. The zero value is a closed file.
//
// Each operation parks the calling task while a worker thread or enabled Linux io_uring performs
// the system call. One operation may be in flight per File. A second operation started while one
// runs returns .Busy. Do not copy a File while an operation may be in flight.
File :: struct {
	handle: ^os.File, // nil once closed
	ring_eligible: bool, // classified on the open worker, never on the scheduler
	busy:   u32,      // 1 while an operation is in flight (accessed atomically)
}

// File_Info is the subset of file metadata that weave reports.
File_Info :: struct {
	size:              i64,
	mode:              os.Permissions,
	type:              os.File_Type,
	modification_time: time.Time,
}

/*
Opens the file at `path`. The default flags open the file for reading.
Pass `{.Create, .Trunc, .Write}` and similar flags to write.

Ownership: the returned File owns the descriptor. Release it with `close_file` or
`close_file_cleanup` from a cleanup path.
On error the File is closed and the result is the zero File. A cancellation that arrives
while the open runs also yields .Cancelled and the zero File: the descriptor is released
before returning, so nothing leaks.
*/
open_file :: proc(
	path: string, flags: os.File_Flags = {.Read}, perm: os.Permissions = os.Permissions_Default_File,
) -> (File, Error) {
	return open_file_until(path, 0, flags, perm)
}

/*
Like open_file, with an absolute deadline (deadline_now_ns clock, 0 = none). An expired call is refused
before the open runs. A deadline that passes while the open is queued skips it. An open that ran
always completes: when it succeeds after the deadline, the descriptor is closed and the result is
.Deadline with the zero File.
*/
open_file_until :: proc(
	path: string, deadline_ns: i64,
	flags: os.File_Flags = {.Read}, perm: os.Permissions = os.Permissions_Default_File,
) -> (File, Error) {
	when ODIN_OS == .Windows {
		// win_positional borrows a stack OVERLAPPED on synchronous handles.
		if .Non_Blocking in flags { return {}, .Unsupported }
	}
	args := Open_Handle_Args{Open_Args{path = path, flags = flags, perm = perm}, whole_file_ring_enabled()}
	res, ran, berr := pool_run(.Blocking, open_handle_job, args, true, deadline_ns, true)
	if !ran { return {}, berr }
	if res.value != nil && (res.err != .None || berr != .None) {
		// A descriptor exists but no File will own it. Release it even though the caller was cancelled.
		log.debugf("weave/files: closing opened file %q after late error (res=%v wait=%v)", path, res.err, berr)
		_, _, _ = pool_run_cleanup(.Blocking, close_job, res.value)
	}
	if res.err != .None { return {}, res.err }
	if berr != .None { return {}, berr }
	return File{handle = res.value, ring_eligible = res.regular}, .None
}

/*
Closes the file. The descriptor is released even when the OS reports an error.
Closing an already closed file returns .Closed. If the operation is rejected before it
reaches the OS (for example .Busy or a cancelled caller), the file stays open. Call
close_file again, or release it on a cleanup path that must not be refused.

Cancellation that arrives while the close runs does not stop it. The handle is cleared,
and the result is .Cancelled unless the close itself failed.
*/
close_file :: proc(f: ^File) -> Error { return file_close_op(f, false) }

// close_file_cleanup releases an owned descriptor even when the current task is
// cancelled. It waits for pool capacity and reports cancellation only after the
// close has completed. It returns .Busy if another file operation is in flight.
close_file_cleanup :: proc(f: ^File) -> Error { return file_close_op(f, true) }

/*
Reads up to len(p) bytes starting at absolute `offset`. The file cursor is not used or changed.
Follows the io.ReaderAt convention. When fewer than len(p) bytes were available, `n` is the count
read and `err = .EOF`. At or past end of file the result is `n = 0, err = .EOF`. A read that
fills `p` returns `err = .None`. Use `read_full_at` to require a full buffer.
*/
read_at :: proc(f: ^File, p: []byte, offset: i64) -> Transfer {
	return file_transfer(f, p, offset, true, false, 0)
}

/*
Like read_at, with an absolute deadline (deadline_now_ns clock, 0 = none). Progress is kept: `n` counts
the bytes read before the deadline, and a transfer that ran completes with its count and .Deadline
when the deadline passed during it. An expired call transfers nothing.
*/
read_at_until :: proc(f: ^File, p: []byte, offset: i64, deadline_ns: i64) -> Transfer {
	return file_transfer(f, p, offset, true, false, deadline_ns)
}

/*
Writes all of `p` starting at absolute `offset`, unless an error interrupts the write. The file
cursor is not used or changed. `n` reports the bytes written before any error.
*/
write_at :: proc(f: ^File, p: []byte, offset: i64) -> Transfer {
	return file_transfer(f, p, offset, true, true, 0)
}

// write_at_until is write_at with an absolute deadline. Progress and .Deadline behave as in read_at_until.
write_at_until :: proc(f: ^File, p: []byte, offset: i64, deadline_ns: i64) -> Transfer {
	return file_transfer(f, p, offset, true, true, deadline_ns)
}

/*
Reads until `p` is full or the file ends. If the file ends first the result is `err = .EOF`
with the number of bytes read. Errors keep the progress made before them.
*/
read_full_at :: proc(f: ^File, p: []byte, offset: i64) -> Transfer {
	return read_full_at_until(f, p, offset, 0)
}

// read_full_at_until is read_full_at with one absolute deadline for the whole read. The deadline is
// checked before each chunk, so a read stops with the bytes it has and .Deadline.
read_full_at_until :: proc(f: ^File, p: []byte, offset: i64, deadline_ns: i64) -> Transfer {
	deadline := call_deadline(deadline_ns)
	total := 0
	for total < len(p) {
		t := read_at_until(f, p[total:], offset + i64(total), deadline)
		total += t.n
		if t.err != .None { return {n = total, err = t.err} }
		if t.n == 0 { return {n = total, err = .EOF} }
	}
	return {n = total}
}

/*
Returns the size and metadata of the open file.
*/
file_stat :: proc(f: ^File) -> (File_Info, Error) { return file_stat_until(f, 0) }

// file_stat_until is file_stat with an absolute deadline. A stat that ran after the deadline returns its
// info with .Deadline.
file_stat_until :: proc(f: ^File, deadline_ns: i64) -> (info: File_Info, err: Error) {
	file_begin_op(f) or_return
	defer file_end_op(f)

	res, ran, berr := pool_run(.Blocking, stat_job, f.handle, true, deadline_ns, true)
	if !ran { return {}, berr }
	if res.err != .None { return {}, res.err }
	return res.value, berr
}

/*
Commits the file's data and metadata to stable storage. Linux uses fsync. Darwin uses F_FULLFSYNC, which also
flushes the drive's cache, and falls back to fsync where the file system refuses it. When a cancellation arrives
during the sync, the sync still completes and the result is .Cancelled unless the sync itself failed.
*/
file_sync :: proc(f: ^File) -> Error { return file_sync_until(f, 0) }

// file_sync_until is file_sync with an absolute deadline. A sync that is skipped because the deadline
// passed first leaves the data unsynced; one that completed after the deadline reports .Deadline.
file_sync_until :: proc(f: ^File, deadline_ns: i64) -> Error {
	file_begin_op(f) or_return
	defer file_end_op(f)

	res, ran, berr := pool_run(.Blocking, sync_os, f.handle, true, deadline_ns, true)
	if !ran { return berr }
	if res != .None { return res }
	return berr
}

/*
Reads the whole file at `path` into memory.

Ownership: the slice is allocated with `context.allocator` at the call. The caller owns it in
every case and must free it with `delete(data)`, even when `err != .None`. `delete` on nil is safe.
On error the slice holds whatever was read before the failure, including after a cancellation.
Open and stat errors return nil. The descriptor is released on every path, cancelled or not.
*/
read_entire_file :: proc(path: string) -> ([]byte, Error) { return read_entire_file_until(path, 0) }

/*
Like read_entire_file, with one absolute deadline (deadline_now_ns clock, 0 = none) for the open, the
stat and every read. Use this form where the function cannot be passed as a value with extra arguments
(for example to async). A deadline that passes mid-read keeps the bytes read so far and reports
.Deadline. The descriptor is still released on every path, including a deadline that passes
before the open runs.
*/
read_entire_file_until :: proc(path: string, deadline_ns: i64) -> ([]byte, Error) {
	deadline := call_deadline(deadline_ns)
	if whole_file_ring_enabled() {
		// io_uring is enabled explicitly: keep the staged shape so positional reads still use the ring.
		return read_entire_file_staged(path, deadline)
	}
	job := Whole_Heap_Args{path, tls_runtime, tls_task, deadline}
	result, ran, err := pool_run(.Blocking, whole_heap_job, job, true, deadline)
	if !ran { return nil, err }
	data, adopt_err := fs_adopt(result.value, runtime.heap_allocator(), context.allocator)
	if result.err != .None { return data, result.err }
	if err != .None { return data, err }
	return data, adopt_err
}

// Claims the file for one operation. Pair every successful call with file_end_op.
@(private) file_begin_op :: proc(f: ^File) -> Error {
	if f == nil { return .Invalid }
	if _, ok := intrinsics.atomic_compare_exchange_strong(&f.busy, 0, 1); !ok { return .Busy }
	if f.handle == nil {
		intrinsics.atomic_store(&f.busy, 0)
		return .Closed
	}
	return .None
}

@(private) file_end_op :: proc(f: ^File) {
	intrinsics.atomic_store(&f.busy, 0)
}

// file_close_op submits the close and clears the handle once the close job has run, even when the
// wait reports an error. A gated close is refused before the job starts if the caller is cancelled.
@(private) file_close_op :: proc(f: ^File, cleanup: bool) -> Error {
	file_begin_op(f) or_return
	defer file_end_op(f)
	closed, berr: Error
	ran: bool
	if cleanup {
		closed, ran, berr = pool_run_cleanup(.Blocking, close_job, f.handle)
	} else {
		closed, ran, berr = pool_run(.Blocking, close_job, f.handle, true)
	}
	if !ran { return berr }
	f.handle = nil
	if closed != .None { return closed }
	return berr
}

// Shared body of read_at, write_at, and the cursor-based stream operations.
@(private)
file_transfer :: proc(
	f: ^File, p: []byte, offset: i64, positional, write: bool, explicit_deadline_ns: i64,
) -> Transfer {
	deadline_ns := explicit_deadline_ns
	if positional && offset < 0 { return {err = .Invalid} }
	if err := file_begin_op(f); err != .None { return {err = err} }
	defer file_end_op(f)

	if len(p) == 0 { return {} }
	args := Transfer_Args{f.handle, p, offset, positional, write}
	if positional && f.ring_eligible {
		// Only regular files take the ring. A pipe, FIFO, socket or device can block for a long time, and
		// an accepted request would hold the ring until it returned. Other files use the pool, where
		// pread on a pipe fails at once with ESPIPE. Windows has no ring, so it always uses the pool.
		when POOL_NATIVE_RING_SUPPORTED {
			if rt := pools_acquire(runtime_id()); rt != nil {
				defer pools_release(rt)
				if rt.uring_enabled {
					return file_transfer_ring(&rt.uring, args, call_deadline(deadline_ns))
				}
			}
		}
	}
	res, ran, berr := pool_run(.Blocking, transfer_job, args, true, deadline_ns, true)
	if !ran { return {err = berr} }
	// Keep the progress the worker reported. A cancellation that arrived during the transfer is
	// reported only when the transfer itself succeeded.
	if res.err == .None {
		res.err = berr
	}
	if res.err != .None && res.err != .EOF {
		log.debugf("weave/files: transfer failed (write=%v offset=%d len=%d n=%d err=%v)",
			write, offset, len(p), res.n, res.err)
	}
	return res
}

// Each job runs on a worker thread. It receives and returns plain values and never
// touches a task's context allocator or temporary storage.

@(private) Open_Args :: struct { path: string, flags: os.File_Flags, perm: os.Permissions }

@(private) Open_Handle_Args :: struct { args: Open_Args, classify: bool }

@(private) Open_Handle_Result :: struct { value: ^os.File, err: Error, regular: bool }

@(private) open_handle_job :: proc(a: Open_Handle_Args) -> Open_Handle_Result {
	r := open_job(a.args)
	regular := false
	when POOL_NATIVE_RING_SUPPORTED {
		if a.classify && r.err == .None && r.value != nil { regular = is_regular_file(r.value) }
	}
	return {r.value, r.err, regular}
}

@(private) open_job :: proc(a: Open_Args) -> Value_Result(^os.File) {
	h, err := os.open(a.path, a.flags, a.perm)
	mapped := map_os_error(err)
	if mapped != .None {
		log.debugf("weave/files: open %q failed: %v (err=%v)", a.path, err, mapped)
	}
	return {value = h, err = mapped}
}

@(private) close_job :: proc(h: ^os.File) -> Error {
	err := os.close(h)
	mapped := map_os_error(err)
	if mapped != .None {
		log.debugf("weave/files: close failed: %v (err=%v)", err, mapped)
	}
	return mapped
}

@(private) Transfer_Args :: struct {
	handle:     ^os.File,
	p:          []byte,
	offset:     i64,
	positional, write: bool,
}

@(private) transfer_job :: proc(a: Transfer_Args) -> Transfer {
	// transfer_os is per platform: see files_posix.odin (Linux and Darwin) and files_windows.odin.
	n, err := transfer_os(a)
	return {n = n, err = err}
}

@(private) stat_job :: proc(h: ^os.File) -> Value_Result(File_Info) {
	// os.fstat allocates the full path. Use a job-local arena so nothing leaks into shared memory.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != .None { return {err = .Out_Of_Memory} }
	defer virtual.arena_destroy(&arena)

	fi, err := os.fstat(h, virtual.arena_allocator(&arena))
	mapped := map_os_error(err)
	if mapped != .None {
		log.debugf("weave/files: fstat failed: %v (err=%v)", err, mapped)
	}
	return {
		value = File_Info{size = fi.size, mode = fi.mode, type = fi.type, modification_time = fi.modification_time},
		err   = mapped,
	}
}

// Maps an os error onto weave's Error. Names with no direct equivalent fall back to .IO.
@(private) map_os_error :: proc(err: os.Error) -> Error {
	if err == nil { return .None }
	switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Timeout: return .Deadline
		case .Invalid_File, .Invalid_Dir, .Invalid_Path, .Is_Dir: return .Invalid
		}
		return .IO
	case io.Error:
		#partial switch e {
		case .None: return .None
		case .EOF, .Unexpected_EOF: return .EOF
		case .Closed: return .Closed
		case .Unsupported: return .Unsupported
		case .Invalid_Whence, .Invalid_Offset: return .Invalid
		}
		return .IO
	case runtime.Allocator_Error:
		#partial switch e {
		case .Out_Of_Memory: return .Out_Of_Memory
		case .Mode_Not_Implemented: return .Unsupported
		case .Invalid_Pointer, .Invalid_Argument: return .Invalid
		}
		return .IO
	case os.Platform_Error: return map_platform_error(e)
	}
	return .IO
}

// map_platform_error is per platform: see files_posix.odin (Linux and Darwin) and files_windows.odin.
