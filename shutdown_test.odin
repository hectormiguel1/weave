#+test
package weave

import "core:sync"
import "core:thread"
import "core:testing"
import "core:time"

Shutdown_Test_State :: struct {
	lock: sync.Mutex,
	runtime_id: u64,
	done: int,
	result: Error,
	child_started: int,
	job_started: int,
	release_job: int,
}

@(private="file") shutdown_block_state: Shutdown_Test_State
@(private="file") shutdown_pool_state: Shutdown_Test_State
@(private="file") shutdown_parallel_a: Shutdown_Test_State
@(private="file") shutdown_parallel_b: Shutdown_Test_State

shutdown_parallel_a_root :: proc() -> Error {
	sync.lock(&shutdown_parallel_a.lock)
	shutdown_parallel_a.runtime_id = runtime_current_id()
	sync.unlock(&shutdown_parallel_a.lock)
	return sleep(20 * time.Second)
}

shutdown_parallel_b_root :: proc() -> Error {
	sync.lock(&shutdown_parallel_b.lock)
	shutdown_parallel_b.runtime_id = runtime_current_id()
	sync.unlock(&shutdown_parallel_b.lock)
	return sleep(20 * time.Second)
}

shutdown_parallel_a_thread :: proc(th: ^thread.Thread) {
	state := (^Shutdown_Test_State)(th.data)
	result := run(shutdown_parallel_a_root, Options{workers = 1, max_tasks = 8})
	sync.lock(&state.lock)
	state.result = result
	sync.unlock(&state.lock)
	sync.atomic_store(&state.done, 1)
}

shutdown_parallel_b_thread :: proc(th: ^thread.Thread) {
	state := (^Shutdown_Test_State)(th.data)
	result := run(shutdown_parallel_b_root, Options{workers = 1, max_tasks = 8})
	sync.lock(&state.lock)
	state.result = result
	sync.unlock(&state.lock)
	sync.atomic_store(&state.done, 1)
}

shutdown_test_blocking_root :: proc() -> Error {
	child := async(shutdown_test_blocking_child)
	for sync.atomic_load(&shutdown_block_state.child_started) == 0 { yield() }
	sync.lock(&shutdown_block_state.lock)
	shutdown_block_state.runtime_id = runtime_current_id()
	sync.unlock(&shutdown_block_state.lock)
	_, err := await(child)
	return err
}

shutdown_test_blocking_child :: proc() -> (int, Error) {
	sync.atomic_store(&shutdown_block_state.child_started, 1)
	if err := sleep(20 * time.Second); err != .None { return 0, err }
	return 1, .None
}

shutdown_test_run_thread :: proc(th: ^thread.Thread) {
	state := (^Shutdown_Test_State)(th.data)
	result := run(shutdown_test_blocking_root, Options{workers = 1, max_tasks = 8})
	sync.lock(&state.lock)
	state.result = result
	sync.unlock(&state.lock)
	sync.atomic_store(&state.done, 1)
}

shutdown_test_worker_wait_refused :: proc() -> Error {
	if wait_shutdown_until(runtime_current_id(), deadline_after(time.Second)) != .Invalid { return .Invalid }
	return .None
}

shutdown_test_noninterruptible_job :: proc(state: ^Shutdown_Test_State) -> int {
	sync.atomic_store(&state.job_started, 1)
	for sync.atomic_load(&state.release_job) == 0 { sync.cpu_relax() }
	return 29
}

shutdown_test_pool_root :: proc() -> Error {
	sync.lock(&shutdown_pool_state.lock)
	shutdown_pool_state.runtime_id = runtime_current_id()
	sync.unlock(&shutdown_pool_state.lock)
	value, err := blocking(shutdown_test_noninterruptible_job, &shutdown_pool_state)
	if value != 29 { return .Invalid }
	return err
}

@(test)
shutdown_request_wakes_root_and_waits_for_registry_retirement :: proc(t: ^testing.T) {
	sync.lock(&shutdown_block_state.lock)
	shutdown_block_state.runtime_id = 0
	shutdown_block_state.done = 0
	shutdown_block_state.result = .None
	sync.unlock(&shutdown_block_state.lock)
	sync.atomic_store(&shutdown_block_state.child_started, 0)
	th := thread.create(shutdown_test_run_thread)
	if th == nil { testing.expect_value(t, false, true); return }
	th.data = rawptr(&shutdown_block_state)
	thread.start(th)
	runtime_id: u64
	for _ in 0..<5000 {
		sync.lock(&shutdown_block_state.lock)
		runtime_id = shutdown_block_state.runtime_id
		sync.unlock(&shutdown_block_state.lock)
		if runtime_id != 0 { break }
		time.sleep(time.Millisecond)
	}
	if runtime_id == 0 {
		thread.join(th); thread.destroy(th)
		testing.expect_value(t, false, true)
		return
	}
	testing.expect_value(t, request_shutdown(runtime_id), Error.None)
	testing.expect_value(t, wait_shutdown_until(runtime_id, deadline_after(2*time.Second)), Error.None)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, sync.atomic_load(&shutdown_block_state.done), 1)
	testing.expect_value(t, shutdown_block_state.result, Error.Cancelled)
	// A retired id cannot affect a later runtime and has no live registry entry.
	testing.expect_value(t, request_shutdown(runtime_id), Error.Invalid_Future)
	testing.expect_value(t, wait_shutdown_until(runtime_id, deadline_after(time.Second)), Error.None)
}

@(test)
shutdown_timeout_keeps_noninterruptible_job_live :: proc(t: ^testing.T) {
	sync.lock(&shutdown_pool_state.lock)
	shutdown_pool_state.runtime_id = 0
	shutdown_pool_state.done = 0
	shutdown_pool_state.result = .None
	sync.unlock(&shutdown_pool_state.lock)
	sync.atomic_store(&shutdown_pool_state.job_started, 0)
	sync.atomic_store(&shutdown_pool_state.release_job, 0)
	th := thread.create(shutdown_test_run_pool_thread)
	if th == nil { testing.expect_value(t, false, true); return }
	th.data = rawptr(&shutdown_pool_state)
	thread.start(th)
	runtime_id: u64
	for _ in 0..<5000 {
		sync.lock(&shutdown_pool_state.lock)
		runtime_id = shutdown_pool_state.runtime_id
		sync.unlock(&shutdown_pool_state.lock)
		if sync.atomic_load(&shutdown_pool_state.job_started) != 0 { break }
		time.sleep(time.Millisecond)
	}
	if runtime_id == 0 || sync.atomic_load(&shutdown_pool_state.job_started) == 0 {
		sync.atomic_store(&shutdown_pool_state.release_job, 1)
		thread.join(th); thread.destroy(th)
		testing.expect_value(t, false, true)
		return
	}
	testing.expect_value(t, request_shutdown(runtime_id), Error.None)
	// The non-interruptible job keeps the runtime registered, so all requests
	// before releasing its gate deterministically target the same live runtime.
	for _ in 0..<7 { testing.expect_value(t, request_shutdown(runtime_id), Error.None) }
	testing.expect_value(t, wait_shutdown_until(runtime_id, deadline_after(5*time.Millisecond)), Error.Deadline)
	buf: [8]Task_Info
	info, snapshot_err := runtime_snapshot(runtime_id, buf[:])
	testing.expect_value(t, snapshot_err, Error.None)
	testing.expect(t, info.live > 0, "runtime remains live while non-interruptible job is running")
	sync.atomic_store(&shutdown_pool_state.release_job, 1)
	testing.expect_value(t, wait_shutdown_until(runtime_id, deadline_after(2*time.Second)), Error.None)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, shutdown_pool_state.result, Error.Cancelled)
}

shutdown_test_run_pool_thread :: proc(th: ^thread.Thread) {
	state := (^Shutdown_Test_State)(th.data)
	result := run(shutdown_test_pool_root, Options{workers = 1, max_tasks = 8, blocking_workers = 1, cpu_workers = 1, pool_capacity = 4})
	sync.lock(&state.lock)
	state.result = result
	sync.unlock(&state.lock)
	sync.atomic_store(&state.done, 1)
}

@(test)
shutdown_wait_refuses_weave_worker :: proc(t: ^testing.T) {
	testing.expect_value(t, run(shutdown_test_worker_wait_refused, Options{workers = 1}), Error.None)
}

@(test)
shutdown_parallel_runtime_ids_are_isolated :: proc(t: ^testing.T) {
	sync.lock(&shutdown_parallel_a.lock)
	shutdown_parallel_a.runtime_id = 0
	shutdown_parallel_a.done = 0
	shutdown_parallel_a.result = .None
	sync.unlock(&shutdown_parallel_a.lock)
	sync.lock(&shutdown_parallel_b.lock)
	shutdown_parallel_b.runtime_id = 0
	shutdown_parallel_b.done = 0
	shutdown_parallel_b.result = .None
	sync.unlock(&shutdown_parallel_b.lock)
	a := thread.create(shutdown_parallel_a_thread)
	b := thread.create(shutdown_parallel_b_thread)
	if a == nil || b == nil {
		if a != nil { thread.destroy(a) }
		if b != nil { thread.destroy(b) }
		testing.expect_value(t, false, true)
		return
	}
	a.data, b.data = rawptr(&shutdown_parallel_a), rawptr(&shutdown_parallel_b)
	thread.start(a)
	thread.start(b)
	a_id, b_id: u64
	for _ in 0..<5000 {
		sync.lock(&shutdown_parallel_a.lock)
		a_id = shutdown_parallel_a.runtime_id
		sync.unlock(&shutdown_parallel_a.lock)
		sync.lock(&shutdown_parallel_b.lock)
		b_id = shutdown_parallel_b.runtime_id
		sync.unlock(&shutdown_parallel_b.lock)
		if a_id != 0 && b_id != 0 { break }
		time.sleep(time.Millisecond)
	}
	if a_id == 0 || b_id == 0 {
		if a_id != 0 { _ = request_shutdown(a_id) }
		if b_id != 0 { _ = request_shutdown(b_id) }
		thread.join(a); thread.join(b)
		thread.destroy(a); thread.destroy(b)
		testing.expect_value(t, false, true)
		return
	}
	testing.expect(t, a_id != b_id, "parallel runs receive distinct runtime ids")
	testing.expect_value(t, request_shutdown(a_id), Error.None)
	testing.expect_value(t, wait_shutdown_until(a_id, deadline_after(2*time.Second)), Error.None)
	buf: [8]Task_Info
	info, err := runtime_snapshot(b_id, buf[:])
	testing.expect_value(t, err, Error.None)
	testing.expect(t, info.live > 0, "shutdown of one runtime leaves the other live")
	testing.expect_value(t, request_shutdown(b_id), Error.None)
	testing.expect_value(t, wait_shutdown_until(b_id, deadline_after(2*time.Second)), Error.None)
	thread.join(a); thread.join(b)
	thread.destroy(a); thread.destroy(b)
	testing.expect_value(t, shutdown_parallel_a.result, Error.Cancelled)
	testing.expect_value(t, shutdown_parallel_b.result, Error.Cancelled)
}
