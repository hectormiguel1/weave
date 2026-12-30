package weave

import "base:runtime"
import "core:sync"
import "core:strings"
import "core:testing"
import "core:time"

@(private)
Async_LS_Late_Stop :: struct {
	started: int,
	release: int,
}

@(private)
async_ls_late_stop_list :: proc(data: rawptr, _: string, allocator: runtime.Allocator) -> ([]Dir_Entry, Error) {
	test := (^Async_LS_Late_Stop)(data)
	sync.atomic_store(&test.started, 1)
	for sync.atomic_load(&test.release) == 0 { }
	entries, err := make([]Dir_Entry, 1, allocator)
	if err != nil { return nil, .Out_Of_Memory }
	entries[0].name, err = strings.clone("entry", allocator)
	if err != nil { delete(entries, allocator); return nil, .Out_Of_Memory }
	return entries, .None
}

@(private)
async_ls_late_stop_case :: proc(deadline: bool) -> Error {
	test: Async_LS_Late_Stop
	ops := FS_Ops{list = async_ls_late_stop_list}
	f := async_ls(".", FS{data = &test, ops = &ops})
	limit := deadline_after(5 * time.Second)
	for sync.atomic_load(&test.started) == 0 {
		if deadline_expired(limit) {
			sync.atomic_store(&test.release, 1)
			_ = cancel_and_join(f)
			return .Deadline
		}
		yield()
	}
	if deadline {
		sync.lock(&tls_runtime.mutex)
		tls_runtime.tasks[f.token.slot].task_deadline_ns = 1
		sync.unlock(&tls_runtime.mutex)
	} else {
		_ = task_cancel(f.token)
	}
	sync.atomic_store(&test.release, 1)
	entries, err := await(f)
	passed := entries == nil && err == (.Deadline if deadline else .Cancelled)
	if entries != nil { free_listing(entries) }
	return .None if passed else .Invalid
}

@(private)
async_ls_late_stop_app :: proc() -> Error {
	cancel_err := async_ls_late_stop_case(false)
	deadline_err := async_ls_late_stop_case(true)
	if cancel_err != .None || deadline_err != .None { return .Invalid }
	return .None
}

@(test)
async_ls_discards_listing_after_late_stop :: proc(t: ^testing.T) {
	err := batch_test_run(async_ls_late_stop_app)
	testing.expect_value(t, err, Error.None)
}
