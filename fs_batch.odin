package weave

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

// read_files_at performs a batch of positional reads in request order and stores request i's result in
// results[i]. It returns how many requests were processed, and an aggregate error for the batch.
//
// Result semantics:
//   - completed is the length of the processed prefix. Those requests were each invoked, or refused as
//     invalid, and their results are written. Requests at index >= completed are not touched. The results
//     slice is written only in that prefix.
//   - An errored request still counts toward completed. Its error is in results[i].err, and its progress
//     is in results[i].n. The aggregate err never reports a per-request failure.
//   - The aggregate err describes only dispatch and timing: .Invalid (bad arguments), .Unsupported (partial FS),
//     .No_Scope (called outside a task, with work to do), .Cancelled, .Deadline, or a pool error such as
//     .Closed or .Capacity. It is .None when every request was processed.
//   - A request whose offset is negative gets .Invalid in its result, and it is never dispatched. Every other
//     request, including one with an empty path, goes to the backend in order, which owns its own errors.
//
// Dispatch and cancellation:
//   - A zero-length request list does nothing and returns (0, .None). It takes no pool trip.
//   - Custom callbacks (fs.read_at != nil): the whole batch runs in one pool trip on a blocking worker.
//     Requests run in order on that worker. Before each request the worker checks the caller's current
//     cancel flag, the caller's current effective deadline (its own or the one it inherited), and the explicit
//     deadline_ns. A cancel or deadline is seen only between callbacks. A callback that has started is
//     never interrupted, so a cancel or deadline that arrives during a call takes effect after that call
//     returns. A batch that is still queued when its deadline passes is skipped as a whole, and completed is 0.
//   - Native reads use one pool trip for the batch, with an independent open and close per path.
//     With io_uring enabled, retain the staged path to submit eligible reads to the ring.
//     Interruptions during a native request keep its progress and stop the batch.
//   - A FS with any field set but read_at nil is rejected with .Unsupported before anything runs. A missing
//     read_at never falls back to the host.
//
// Rules for custom callbacks: a callback runs on a blocking pool worker with no task context. It must not
// call any weave blocking, file, or pool operation, because that would nest a pool trip inside the worker
// and can deadlock. It must not wait on another task. It is a plain synchronous function.
//
// deadline_ns is an absolute deadline on the deadline_now_ns clock. 0 means none.
read_files_at :: proc(requests: []Read_Range, results: []Transfer, fs: FS = {}, deadline_ns: i64 = 0) -> (completed: int, err: Error) {
	if len(results) < len(requests) { return 0, .Invalid }
	native := fs_is_native(fs)
	if !native && fs.read_at == nil { return 0, .Unsupported }
	if len(requests) == 0 { return 0, .None }
	if tls_runtime == nil || tls_task == 0 { return 0, .No_Scope }
	job := Batch_Read_Job{requests, results, fs, deadline_ns, tls_runtime, tls_task}
	if native && whole_file_ring_enabled() {
		out := batch_read(job, true)
		return out.completed, out.err
	}
	out, _, gate := pool_run(.Blocking, batch_read_pool_job, job, true, deadline_ns, true)
	return out.completed, out.err != .None ? out.err : gate
}

@(private) batch_read_pool_job :: proc(job: Batch_Read_Job) -> Batch_Read_Outcome {
	return batch_read(job, false)
}

// Only native interruptions stop a batch. A provider owns its per-request
// errors, including a Deadline or Cancelled returned by the callback itself.
@(private) batch_read :: proc(job: Batch_Read_Job, $ring: bool) -> Batch_Read_Outcome {
	native := fs_is_native(job.fs)
	for req, i in job.requests {
		if stop := batch_read_worker_stop(job); stop != .None { return {i, stop} }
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

@(private) batch_read_worker_stop :: proc(job: Batch_Read_Job) -> Error {
	return io_worker_stop(job.rt, job.slot, job.deadline_ns)
}

// Resolve each path independently so a change of file between reads remains
// visible. Keep the handle on this worker, including on EOF and cancellation.
@(private) batch_read_native :: proc(job: Batch_Read_Job, req: Read_Range) -> (t: Transfer) {
	opened := open_job({path = req.path, flags = {.Read}, perm = os.Permissions_Default_File})
	if opened.value == nil { return {err = opened.err} }
	t.err = opened.err
	if t.err == .None { t.err = batch_read_worker_stop(job) }
	if t.err == .None && len(req.dst) > 0 {
		t = transfer_job({handle = opened.value, p = req.dst, offset = req.offset, positional = true})
		if t.err == .None { t.err = batch_read_worker_stop(job) }
	}
	cerr := close_job(opened.value)
	if t.err == .None { t.err = cerr }
	return t
}
