package weave

import "base:runtime"
import "core:log"
import "core:slice"

// One lease per successful output, including duplicates. No cache survives
// the call. Unstarted items keep their Cancelled sentinel on interruption.
Load_Result :: struct { blob: Blob, err: Error }

@(private) Load_Item :: struct { path: string, result: ^Load_Result }
@(private) Load_Run :: struct { fs: FS, items: []Load_Item, deadline: i64 }

@(private) load_sort :: proc(items: []Load_Item) -> int {
	slice.sort_by(items, proc(a, b: Load_Item) -> bool {return a.path < b.path})
	return len(items)
}

@(private) load_run :: proc(job: Load_Run) -> Error {
	b, e := load_blob(job.items[0].path, job.fs, job.deadline)
	for item, i in job.items {
		item.result^ = {b if i == 0 else blob_retain(b), e}
	}
	return e
}

// Coalesce identical path bytes within one call. Provider-specific aliases
// remain distinct. Workers drain even when another path fails.
load_many :: proc(
	paths: []string, out: []Load_Result, fs: FS = {}, concurrency: int = 0, deadline_ns: i64 = 0,
) -> Error {
	if concurrency < 0 || len(out) < len(paths) {
		log.debugf("weave/load_many: invalid args (concurrency=%d paths=%d out=%d)", concurrency, len(paths), len(out))
		return .Invalid
	}
	if len(paths) == 0 {return .None}
	for &r in out[:len(paths)] { r = {err = .Cancelled} }
	if tls_runtime == nil || tls_task == 0 {
		log.debug("weave/load_many: called outside task")
		return .No_Scope
	}
	check_cancel() or_return
	if deadline_expired(deadline_ns) {return .Deadline}
	heap := runtime.heap_allocator()
	items, ae := make([]Load_Item, len(paths), heap)
	if ae != nil {
		log.errorf("weave/load_many: failed to allocate %d items: %v", len(paths), ae)
		return .Out_Of_Memory
	}
	defer delete(items, heap)
	for path, i in paths {items[i] = {path, &out[i]}}
	if len(items) >= 1024 {
		cpu_until(load_sort, items, deadline_ns) or_return
	} else {_ = load_sort(items)}
	jobs, je := make([]Load_Run, len(items), heap)
	if je != nil {
		log.errorf("weave/load_many: failed to allocate %d jobs: %v", len(items), je)
		return .Out_Of_Memory
	}
	defer delete(jobs, heap)
	n := 0
	for start := 0; start < len(items); {
		end := start + 1
		for end < len(items) && items[end].path == items[start].path {end += 1}
		jobs[n] = {fs, items[start:end], deadline_ns}
		n += 1
		start = end
	}
	if n == 1 {return load_run(jobs[0])}
	return parallel_for(jobs[:n], load_run, {concurrency = concurrency, policy = .Wait_All})
}
