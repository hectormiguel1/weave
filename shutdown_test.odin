package weave

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Shutdown_State :: struct {
	lock:                                    sync.Mutex,
	runtime_id:                              u64,
	done, child_started, job_started, release: int,
	result:                                  Error,
	app:                                     proc(^Shutdown_State) -> Error,
	opts:                                    Options,
}

@(private = "file")
shutdown_start :: proc(s: ^Shutdown_State) -> ^thread.Thread {
	th := thread.create(proc(th: ^thread.Thread) {
		s := (^Shutdown_State)(th.data)
		res := run_with_data(s.app, s, s.opts)
		sync.lock(&s.lock)
		s.result = res
		sync.unlock(&s.lock)
		sync.atomic_store(&s.done, 1)
	})
	if th != nil { th.data = s; thread.start(th) }
	return th
}

@(private = "file")
shutdown_wait_id :: proc(s: ^Shutdown_State, wait_job := false) -> u64 {
	for _ in 0..<5000 {
		sync.lock(&s.lock)
		id := s.runtime_id
		sync.unlock(&s.lock)
		if id != 0 && (!wait_job || sync.atomic_load(&s.job_started) != 0) { return id }
		time.sleep(time.Millisecond)
	}
	return 0
}

@(private = "file")
shutdown_sleep_app :: proc(s: ^Shutdown_State) -> Error {
	sync.lock(&s.lock)
	s.runtime_id = runtime_current_id()
	sync.unlock(&s.lock)
	return sleep(20 * time.Second)
}

@(private = "file")
shutdown_block_child :: proc(s: ^Shutdown_State) -> (int, Error) {
	sync.atomic_store(&s.child_started, 1)
	if err := sleep(20 * time.Second); err != .None { return 0, err }
	return 1, .None
}

@(private = "file")
shutdown_job :: proc(s: ^Shutdown_State) -> int {
	sync.atomic_store(&s.job_started, 1)
	for sync.atomic_load(&s.release) == 0 { sync.cpu_relax() }
	return 29
}

@(test)
shutdown_request_timeout_worker_refusal_and_isolation :: proc(t: ^testing.T) {
	// Wakes root and retires runtime id.
	bs := Shutdown_State{
		opts = {workers = 1, max_tasks = 8},
		app  = proc(s: ^Shutdown_State) -> Error {
			child := async(shutdown_block_child, s)
			for sync.atomic_load(&s.child_started) == 0 { yield() }
			sync.lock(&s.lock)
			s.runtime_id = runtime_current_id()
			sync.unlock(&s.lock)
			_, err := await(child)
			return err
		},
	}
	th := shutdown_start(&bs)
	if !testing.expect(t, th != nil) { return }
	id := shutdown_wait_id(&bs)
	if !testing.expect(t, id != 0) { thread.join(th); thread.destroy(th); return }
	testing.expect(t, request_shutdown(id) == .None &&
		wait_shutdown_until(id, deadline_after(2 * time.Second)) == .None)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, sync.atomic_load(&bs.done) == 1 && bs.result == .Cancelled &&
		request_shutdown(id) == .Invalid_Future &&
		wait_shutdown_until(id, deadline_after(time.Second)) == .None)

	// Timeout keeps noninterruptible job live.
	ps := Shutdown_State{
		opts = {workers = 1, max_tasks = 8, blocking_workers = 1, cpu_workers = 1, pool_capacity = 4},
		app  = proc(s: ^Shutdown_State) -> Error {
			sync.lock(&s.lock)
			s.runtime_id = runtime_current_id()
			sync.unlock(&s.lock)
			val, err := blocking(shutdown_job, s)
			return err if val == 29 else .Invalid
		},
	}
	pth := shutdown_start(&ps)
	if !testing.expect(t, pth != nil) { return }
	pid := shutdown_wait_id(&ps, true)
	if !testing.expect(t, pid != 0) {
		sync.atomic_store(&ps.release, 1)
		thread.join(pth)
		thread.destroy(pth)
		return
	}
	testing.expect_value(t, request_shutdown(pid), Error.None)
	for _ in 0..<7 { testing.expect_value(t, request_shutdown(pid), Error.None) }
	testing.expect_value(t, wait_shutdown_until(pid, deadline_after(5 * time.Millisecond)), Error.Deadline)
	buf: [8]Task_Info
	info, serr := runtime_snapshot(pid, buf[:])
	testing.expect(t, serr == .None && info.live > 0)
	sync.atomic_store(&ps.release, 1)
	testing.expect_value(t, wait_shutdown_until(pid, deadline_after(2 * time.Second)), Error.None)
	thread.join(pth)
	thread.destroy(pth)
	testing.expect_value(t, ps.result, Error.Cancelled)

	// Worker thread cannot wait on its own shutdown.
	testing.expect_value(t, run(proc() -> Error {
		return check(wait_shutdown_until(runtime_current_id(), deadline_after(time.Second)) == .Invalid)
	}, Options{workers = 1}), Error.None)

	// Parallel runtime ids are isolated.
	a := Shutdown_State{opts = {workers = 1, max_tasks = 8}, app = shutdown_sleep_app}
	b := Shutdown_State{opts = {workers = 1, max_tasks = 8}, app = shutdown_sleep_app}
	ta, tb := shutdown_start(&a), shutdown_start(&b)
	if !testing.expect(t, ta != nil && tb != nil) {
		if ta != nil { thread.join(ta); thread.destroy(ta) }
		if tb != nil { thread.join(tb); thread.destroy(tb) }
		return
	}
	aid, bid := shutdown_wait_id(&a), shutdown_wait_id(&b)
	if !testing.expect(t, aid != 0 && bid != 0 && aid != bid) {
		if aid != 0 { _ = request_shutdown(aid) }
		if bid != 0 { _ = request_shutdown(bid) }
		thread.join(ta); thread.join(tb)
		thread.destroy(ta); thread.destroy(tb)
		return
	}
	testing.expect(t, request_shutdown(aid) == .None &&
		wait_shutdown_until(aid, deadline_after(2 * time.Second)) == .None)
	binfo, berr := runtime_snapshot(bid, buf[:])
	testing.expect(t, berr == .None && binfo.live > 0 &&
		request_shutdown(bid) == .None &&
		wait_shutdown_until(bid, deadline_after(2 * time.Second)) == .None)
	thread.join(ta); thread.join(tb)
	thread.destroy(ta); thread.destroy(tb)
	testing.expect(t, a.result == .Cancelled && b.result == .Cancelled)
}
