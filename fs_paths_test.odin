#+test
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
	err := run_serialised(async_ls_late_stop_app)
	testing.expect_value(t, err, Error.None)
}

@(private)
borrowed_listing_check :: proc(got: []Dir_Entry, want_ptr: rawptr, want_err, got_err: Error) -> bool {
	if got_err != want_err { return false }
	if got == nil || len(got) != 1 { return false }
	if raw_data(got) != (^Dir_Entry)(want_ptr) { return false }
	return got[0].name == "borrowed"
}

@(private)
borrowed_listing_app :: proc() -> Error {
	heap := runtime.heap_allocator()
	entries, merr := make([]Dir_Entry, 1, heap)
	if merr != nil { return .Out_Of_Memory }
	entries[0].name, merr = strings.clone("borrowed", heap)
	if merr != nil { delete(entries, heap); return .Out_Of_Memory }
	orig := rawptr(raw_data(entries))
	f := async(proc(e: []Dir_Entry) -> ([]Dir_Entry, Error) { return e, .Invalid }, entries)
	got, gerr := await_timeout(f, 5 * time.Second)
	if !borrowed_listing_check(got, orig, .Invalid, gerr) {
		if got != nil { free_listing(got) }
		return .Invalid
	}
	free_listing(got)
	entries2, merr2 := make([]Dir_Entry, 1, heap)
	if merr2 != nil { return .Out_Of_Memory }
	entries2[0].name, merr2 = strings.clone("borrowed", heap)
	if merr2 != nil { delete(entries2, heap); return .Out_Of_Memory }
	orig2 := rawptr(raw_data(entries2))
	rf := ready_future(entries2, .IO)
	got2, gerr2 := await_timeout(rf, 5 * time.Second)
	if !borrowed_listing_check(got2, orig2, .IO, gerr2) {
		if got2 != nil { free_listing(got2) }
		return .Invalid
	}
	free_listing(got2)
	return .None
}

@(test)
generic_borrowed_listing_survives_error :: proc(t: ^testing.T) {
	err := run_serialised(borrowed_listing_app)
	testing.expect_value(t, err, Error.None)
}

@(private)
shared_async_ls_late_stop_case :: proc(deadline: bool) -> Error {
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
	s := shared(f)
	if s.err != .None {
		sync.atomic_store(&test.release, 1)
		_ = cancel_and_join(f)
		return .Invalid
	}
	s2 := s->retain()
	defer s->release()
	defer s2->release()
	if deadline {
		sync.lock(&tls_runtime.mutex)
		tls_runtime.tasks[f.token.slot].task_deadline_ns = 1
		sync.unlock(&tls_runtime.mutex)
	} else {
		_ = task_cancel(f.token)
	}
	sync.atomic_store(&test.release, 1)
	wait := deadline_after(5 * time.Second)
	want: Error = .Deadline if deadline else .Cancelled
	entries, err := shared_await(s, wait)
	if entries != nil || err != want { return .Invalid }
	entries2, err2 := shared_await(s2, wait)
	if entries2 != nil || err2 != want { return .Invalid }
	return .None
}

@(private)
shared_async_ls_late_stop_app :: proc() -> Error {
	cancel_err := shared_async_ls_late_stop_case(false)
	deadline_err := shared_async_ls_late_stop_case(true)
	if cancel_err != .None || deadline_err != .None { return .Invalid }
	return .None
}

@(test)
shared_async_ls_discards_listing_after_late_stop :: proc(t: ^testing.T) {
	err := run_serialised(shared_async_ls_late_stop_app)
	testing.expect_value(t, err, Error.None)
}

@(private)
shared_borrowed_listing_app :: proc() -> Error {
	heap := runtime.heap_allocator()
	entries, merr := make([]Dir_Entry, 1, heap)
	if merr != nil { return .Out_Of_Memory }
	entries[0].name, merr = strings.clone("borrowed", heap)
	if merr != nil { delete(entries, heap); return .Out_Of_Memory }
	orig := rawptr(raw_data(entries))
	f := async(proc(e: []Dir_Entry) -> ([]Dir_Entry, Error) { return e, .Invalid }, entries)
	s := shared(f)
	if s.err != .None {
		_ = cancel_and_join(f)
		free_listing(entries)
		return .Invalid
	}
	defer s->release()
	got, gerr := shared_await(s, deadline_after(5 * time.Second))
	if !borrowed_listing_check(got, orig, .Invalid, gerr) {
		if got != nil { free_listing(got) } else { free_listing(entries) }
		return .Invalid
	}
	free_listing(got)
	return .None
}

@(test)
shared_generic_borrowed_listing_survives_error :: proc(t: ^testing.T) {
	err := run_serialised(shared_borrowed_listing_app)
	testing.expect_value(t, err, Error.None)
}
