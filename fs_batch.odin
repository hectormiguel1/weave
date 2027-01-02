package weave

import "core:log"
import "core:os"

// Read_Range is one request in a batch: read up to len(dst) bytes of `path` starting at absolute `offset`.
// The strings and slices are borrowed. They must stay valid until read_files_at returns.
Read_Range :: struct { path: string, dst: []byte, offset: i64 }

// Batch_Read_Job is the argument of one pool trip. Every field is read-only on the worker except the
// results slice, which the worker writes through the caller's borrowed storage. The caller stays parked
// until the worker finishes, so the job and the slices it points at remain valid for the whole trip.
@(private) Batch_Read_Job :: struct {
	requests:    []Read_Range,
	results:     []Transfer,
	fs:          FS,
	deadline_ns: i64,      // the caller's explicit deadline (0 = none); the worker also re-reads the task's
	rt:          ^Runtime, // caller's runtime, so the worker can read its live cancel flag and deadline
	slot:        u32,      // caller's task slot in rt
}

@(private) Batch_Read_Outcome :: struct { completed: int, err: Error }

// read_files_at runs a batch of positional reads in request order, storing request i's result in
// results[i], and returns the processed count with an aggregate error.
//
// completed is the processed-prefix length: only results[:completed] is written, each invoked or
// refused as invalid. An errored request still counts; its error and progress sit in results[i],
// never in the aggregate err. The aggregate covers only dispatch and timing: .Invalid, .Unsupported,
// .No_Scope (outside a task with work to do), .Cancelled, .Deadline, or a pool error; .None means all
// ran. A negative offset yields .Invalid without dispatch; every other request, empty path included,
// runs in order under backend-owned errors. An empty batch returns (0, .None) with no pool trip.
//
// One pool trip serves the batch. Custom callbacks run in order on one blocking worker, which checks
// the caller's cancel flag and effective deadline (own or inherited) between callbacks only: a started
// callback runs to completion, and an already-expired queued batch skips whole with completed 0.
// Native reads open and close per path (ring-staged when io_uring is on), keeping progress and
// stopping the batch on interruption. Fields set with read_at nil is .Unsupported; never host fallback.
//
// A callback runs on a blocking worker with no task context: no weave blocking/file/pool calls and no
// waiting on tasks, or it can deadlock. deadline_ns is absolute on deadline_now_ns; 0 is none.
read_files_at :: proc(
	requests: []Read_Range, results: []Transfer, fs: FS = {}, deadline_ns: i64 = 0,
) -> (completed: int, err: Error) {
	if len(results) < len(requests) {
		log.debugf("weave/fs: read_files_at results too small (%d < %d)", len(results), len(requests))
		return 0, .Invalid
	}
	native := fs_is_native(fs)
	if !native && fs.read_at == nil {
		log.debug("weave/fs: read_files_at custom FS lacks read_at")
		return 0, .Unsupported
	}
	if len(requests) == 0 { return 0, .None }
	if tls_runtime == nil || tls_task == 0 {
		log.debug("weave/fs: read_files_at called outside task")
		return 0, .No_Scope
	}
	job := Batch_Read_Job{requests, results, fs, deadline_ns, tls_runtime, tls_task}
	if native && whole_file_ring_enabled() {
		out := batch_read(job, true)
		return out.completed, out.err
	}
	pool_job :: proc(j: Batch_Read_Job) -> Batch_Read_Outcome { return batch_read(j, false) }
	out, _, gate := pool_run(.Blocking, pool_job, job, true, deadline_ns, true)
	return out.completed, out.err != .None ? out.err : gate
}

// Only native interruptions stop a batch. A provider owns its per-request
// errors, including a Deadline or Cancelled returned by the callback itself.
@(private) batch_read :: proc(job: Batch_Read_Job, $ring: bool) -> Batch_Read_Outcome {
	native := fs_is_native(job.fs)
	for req, i in job.requests {
		if stop := io_worker_stop(job.rt, job.slot, job.deadline_ns); stop != .None { return {i, stop} }
		t: Transfer
		if req.offset < 0 {
			t.err = .Invalid
		} else if ring {
			t = read_path_ring(req, job.deadline_ns)
		} else if native {
			t = batch_read_native(job, req)
		} else {
			t = job.fs.read_at(job.fs.data, req.path, req.dst, req.offset)
		}
		job.results[i] = t
		if native && (t.err == .Cancelled || t.err == .Deadline) { return {i+1, t.err} }
	}
	return {len(job.requests), .None}
}

// Resolve each path independently so a change of file between reads remains
// visible. Keep the handle on this worker, including on EOF and cancellation.
@(private) batch_read_native :: proc(job: Batch_Read_Job, req: Read_Range) -> (t: Transfer) {
	opened := open_job({path = req.path, flags = {.Read}, perm = os.Permissions_Default_File})
	if opened.value == nil { return {err = opened.err} }
	t.err = opened.err
	if t.err == .None { t.err = io_worker_stop(job.rt, job.slot, job.deadline_ns) }
	if t.err == .None && len(req.dst) > 0 {
		t = transfer_job({handle = opened.value, p = req.dst, offset = req.offset, positional = true})
		if t.err == .None { t.err = io_worker_stop(job.rt, job.slot, job.deadline_ns) }
	}
	cerr := close_job(opened.value)
	if t.err == .None { t.err = cerr }
	return t
}
