package weave

import "core:log"
import "core:os"

// A single absolute read or write on one open file. The caller owns the buffer.
File_Range :: struct { buffer: []byte, offset: i64 }

// One file operation gate covers the entire, ordered batch. Each result in the
// completed prefix reports its own progress, including invalid offsets and EOF.
// Dispatch failure or cancellation stops the batch and leaves the suffix alone.
read_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> (int, Error) {
	return file_ranges(f, ranges, results, deadline_ns, false)
}

// Independent positional reads. Each wave drains before cancellation is
// reported. Results retain input order. A short read is reported as EOF.
// Falls back to a single pool job when native batching is unavailable.
read_ranges_concurrent_at :: proc(
	f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0,
) -> (int,Error) {
	return file_ranges(f,ranges,results,deadline_ns,false,true)
}

// Writes follow input order, including overlapping ranges. No rollback on error.
write_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> (int, Error) {
	return file_ranges(f, ranges, results, deadline_ns, true)
}

@(private) File_Ranges_Job :: struct {
	handle: ^os.File,
	ranges: []File_Range,
	results: []Transfer,
	deadline: i64,
	write: bool,
	rt: ^Runtime,
	slot: u32,
}

@(private)
file_ranges :: proc(
	f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64,
	write: bool, concurrent := false,
) -> (done: int, err: Error) {
	if len(results) < len(ranges) {
		log.debugf("weave/files: file_ranges results too small (%d < %d)", len(results), len(ranges))
		return 0, .Invalid
	}
	if len(ranges) == 0 { return 0, .None }
	file_begin_op(f) or_return
	defer file_end_op(f)
	deadline := call_deadline(deadline_ns)
	job := File_Ranges_Job{f.handle, ranges, results, deadline, write, tls_runtime, tls_task}
	when POOL_NATIVE_RING_SUPPORTED {
		if f.ring_eligible {
			if rt := pools_acquire(runtime_id()); rt != nil {
				defer pools_release(rt)
				if rt.uring_enabled && rt.uring.available {
					if concurrent { return ring_read_ranges(&rt.uring,job) }
					res := file_ranges_loop(job, &rt.uring)
					if res.err != .None {
						log.debugf("weave/files: ring range batch stopped (%d/%d err=%v)",
							res.completed, len(ranges), res.err)
					}
					return res.completed, res.err
				}
			}
		}
	}
	pool_job :: proc(j: File_Ranges_Job) -> Batch_Read_Outcome { return file_ranges_loop(j, nil) }
	res, ran, pool_err := pool_run(.Blocking, pool_job, job, true, deadline)
	if !ran { return 0, pool_err }
	agg := file_ranges_pool_error(res.err, pool_err)
	if agg != .None {
		log.debugf("weave/files: range batch stopped (%d/%d err=%v)", res.completed, len(ranges), agg)
	}
	return res.completed, agg
}

@(private) file_ranges_pool_error :: proc(worker_err, pool_err: Error) -> Error {
	if worker_err != .None { return worker_err }
	return pool_err
}

@(private) file_ranges_loop :: proc(job: File_Ranges_Job, ring: ^Pools_Ring_State) -> Batch_Read_Outcome {
	for req, i in job.ranges {
		if stop := io_worker_stop(job.rt, job.slot, job.deadline); stop != .None { return {i, stop} }
		if req.offset < 0 {
			job.results[i] = {err = .Invalid}
			continue
		}
		if len(req.buffer) == 0 {
			job.results[i] = {}
			continue
		}
		args := Transfer_Args{job.handle, req.buffer, req.offset, true, job.write}
		when POOL_NATIVE_RING_SUPPORTED {
			if ring != nil {
				t := file_transfer_ring(ring, args, job.deadline)
				job.results[i] = t
				if t.err == .Cancelled || t.err == .Deadline { return {i+1, t.err} }
				continue
			}
		}
		job.results[i] = transfer_job(args)
	}
	return {len(job.ranges), .None}
}
