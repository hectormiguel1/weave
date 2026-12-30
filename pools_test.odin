package weave

import "base:runtime"
import "core:log"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

Pool_Test_Gate :: struct { started: int, release: int }

@(private = "file")
pools_test_add :: proc(x: int) -> int { return x + 7 }
@(private = "file")
pools_test_count_job :: proc(c: ^int) -> int { sync.atomic_add(c, 1); return 9 }
@(private = "file")
pools_test_gate_job :: proc(gate: ^Pool_Test_Gate) -> int {
	sync.atomic_store(&gate.started, 1)
	for sync.atomic_load(&gate.release) == 0 { sync.cpu_relax() }
	return 73
}
// Shared with uring_test.odin.
pools_test_cancel_child :: proc(gate: ^Pool_Test_Gate) -> (int, Error) {
	return blocking(pools_test_gate_job, gate)
}

// Shared with uring_test.odin.
pools_test_wait_queued :: proc(bp: ^Pool) -> (deadline: i64, ok: bool) {
	for _ in 0..<30_000 {
		sync.mutex_lock(&bp.lock)
		if bp.count == 1 {
			deadline = bp.jobs[bp.head].deadline_ns
			sync.mutex_unlock(&bp.lock)
			return deadline, true
		}
		sync.mutex_unlock(&bp.lock)
		if err := sleep(time.Millisecond); err != .None { return 0, false }
	}
	return 0, false
}

@(private = "file")
Pool_Test_Hold :: struct {
	gate_a, gate_b: Pool_Test_Gate,
	fa, fb:         Future(int),
	joined:         bool,
}

@(private = "file")
Pool_Test_Outcome :: struct { value: int, ran: bool }

@(private = "file")
pools_test_hold_workers :: proc(h: ^Pool_Test_Hold) {
	h.fa = async(pools_test_cancel_child, &h.gate_a)
	h.fb = async(pools_test_cancel_child, &h.gate_b)
	for sync.atomic_load(&h.gate_a.started) == 0 || sync.atomic_load(&h.gate_b.started) == 0 { yield() }
}

@(private = "file")
pools_test_join_workers :: proc(h: ^Pool_Test_Hold) {
	if h.joined { return }
	h.joined = true
	sync.atomic_store(&h.gate_a.release, 1)
	sync.atomic_store(&h.gate_b.release, 1)
	_, _ = await(h.fa)
	_, _ = await(h.fb)
}

@(private = "file")
pools_test_rewrite_deadline :: proc(expected, rewritten: i64) -> bool {
	pool := pools_find(runtime_id())
	if pool == nil { return false }
	qd, ok := pools_test_wait_queued(&pool.blocking)
	if !ok || qd != expected { return false }
	sync.mutex_lock(&pool.blocking.lock)
	defer sync.mutex_unlock(&pool.blocking.lock)
	if pool.blocking.count != 1 { return false }
	pool.blocking.jobs[pool.blocking.head].deadline_ns = rewritten
	return true
}

@(private = "file")
pools_test_runtime_quiet :: proc() -> bool {
	rt := tls_runtime
	if sync.atomic_load(&rt.pools_users) != 0 { return false }
	pool := pools_find(rt.id)
	if pool == nil || rawptr(pool) != sync.atomic_load(&rt.pools) { return false }
	sync.mutex_lock(&pools_lock)
	refs := pool.refs
	sync.mutex_unlock(&pools_lock)
	if refs != 0 { return false }
	sync.lock(&rt.mutex)
	defer sync.unlock(&rt.mutex)
	for worker in rt.workers {
		if worker.short_waits != 0 { return false }
	}
	return true
}

@(private = "file")
pools_test_ring_available :: proc(rt: ^Pools_Runtime) -> bool {
	when POOL_NATIVE_RING_SUPPORTED { return rt.uring.available }
	return false
}

@(private = "file")
pools_test_queued_case :: proc(inherited_s, explicit_s: i64, rewrite_to: i64, want_ran: bool, want_val: int) -> Error {
	h: Pool_Test_Hold
	pools_test_hold_workers(&h)
	defer pools_test_join_workers(&h)

	count: int
	job_gate: Pool_Test_Gate
	inherited := deadline_after(time.Duration(inherited_s) * time.Second) if inherited_s > 0 else 0
	explicit := deadline_after(time.Duration(explicit_s) * time.Second)
	expect_dl := inherited if inherited > 0 && inherited < explicit else explicit

	Arg :: struct { count: ^int, gate: ^Pool_Test_Gate, inherited, explicit: i64 }
	child := async(proc(a: Arg) -> (out: Pool_Test_Outcome, err: Error) {
		if a.inherited > 0 { set_deadline_ns(a.inherited) or_return }
		v: int
		ran: bool
		if a.gate != nil {
			v, err, ran = blocking_until_outcome(pools_test_gate_job, a.gate, a.explicit)
		} else {
			v, err, ran = blocking_until_outcome(pools_test_count_job, a.count, a.explicit)
		}
		return {v, ran}, err
	}, Arg{count = &count, gate = &job_gate if want_ran else nil, inherited = inherited, explicit = explicit})
	child_joined := false
	defer {
		sync.atomic_store(&job_gate.release, 1)
		pools_test_join_workers(&h)
		if !child_joined { _, _ = await(child) }
	}

	check(pools_test_rewrite_deadline(expect_dl, rewrite_to)) or_return
	if want_ran {
		if d := explicit - deadline_now_ns(); d > 0 {
			sleep(time.Duration(d) + 5 * time.Millisecond) or_return
		}
		sync.atomic_store(&job_gate.release, 1)
	}
	pools_test_join_workers(&h)
	out, err := await(child)
	child_joined = true
	check(err == .Deadline && out.ran == want_ran && out.value == want_val) or_return
	return check(want_ran || sync.atomic_load(&count) == 0)
}

@(test)
pools_test_core_and_deadlines :: proc(t: ^testing.T) {
	Case :: struct { app: proc() -> Error, options: Options }
	cases := []Case{
		{app = proc() -> Error {
			v, e := blocking(pools_test_add, 35)
			check(e == .None && v == 42) or_return
			v, e = cpu(pools_test_add, 35)
			check(e == .None && v == 42) or_return
			full := Pool{jobs = make([]Pool_Job, 1), count = 1}
			defer delete(full.jobs)
			check(pool_submit_wait(&full, nil, nil, nil) == .Capacity) or_return
			gate: Pool_Test_Gate
			f := async(pools_test_cancel_child, &gate)
			for sync.atomic_load(&gate.started) == 0 { yield() }
			if cancel(f) != .None {
				sync.atomic_store(&gate.release, 1)
				cancel_and_join(f)
				return .Invalid
			}
			sync.atomic_store(&gate.release, 1)
			v, e = await(f)
			return check(v == 73 && e == .Cancelled)
		}},
		{app = proc() -> Error {
			task_cancel(current_task()) or_return
			v, e := blocking(pools_test_add, 35)
			check(e == .Cancelled && v == 0) or_return
			cleaned, ran, cerr := pool_run(.Blocking, pools_test_add, 35, false)
			return check(ran && cleaned == 42 && cerr == .Cancelled)
		}},
		{app = proc() -> Error {
			count: int
			v, err, ran := blocking_until_outcome(pools_test_count_job, &count, deadline_now_ns() - 1)
			check(!ran && v == 0 && err == .Deadline && sync.atomic_load(&count) == 0) or_return
			v, err, ran = cpu_until_outcome(pools_test_add, 35, deadline_after(10 * time.Second))
			return check(ran && v == 42 && err == .None)
		}},
		{app = proc() -> Error { return pools_test_queued_case(0, 60, 1, false, 0) }},
		{app = proc() -> Error { return pools_test_queued_case(30, 60, 1, false, 0) }},
		{app = proc() -> Error { return pools_test_queued_case(0, 2, 0, true, 73) }},
		{app = proc() -> Error {
			nilfn: proc(int) -> int
			v, e := blocking(nilfn, 1)
			check(e == .Invalid && v == 0) or_return
			v, e = cpu(nilfn, 1)
			check(e == .Invalid && v == 0) or_return
			v, e = cpu_until(nilfn, 1, deadline_after(time.Second))
			check(e == .Invalid && v == 0) or_return
			v, e = blocking(pools_test_add, 35)
			return check(e == .None && v == 42)
		}},
		{app = proc() -> Error {
			TASKS :: 24
			PER :: 200
			Arg :: struct { n, seed: int }
			futs: [TASKS]Future(int)
			for i in 0..<TASKS {
				futs[i] = async(proc(a: Arg) -> (int, Error) {
					sum := 0
					for j in 0..<a.n {
						v: int
						e: Error
						if j % 2 == 0 {
							v, e = blocking(pools_test_add, a.seed + j)
						} else {
							v, e = cpu(pools_test_add, a.seed + j)
						}
						if e != .None { return 0, e }
						sum += v
					}
					return sum, .None
				}, Arg{n = PER, seed = i * 1000})
			}
			bad := false
			for i in 0..<TASKS {
				sum, err := await(futs[i])
				want := 0
				for j in 0..<PER { want += i*1000 + j + 7 }
				if err != .None || sum != want { bad = true }
			}
			return check(!bad && pools_test_runtime_quiet())
		}, options = {workers = 4, blocking_workers = 2, cpu_workers = 2, pool_capacity = 64}},
		{app = proc() -> Error {
			for i in 0..<25 {
				sleep(2 * time.Millisecond) or_return
				v, err := blocking(pools_test_add, i)
				check(err == .None && v == i + 7) or_return
			}
			return check(pools_test_runtime_quiet())
		}, options = {workers = 2, blocking_workers = 1, cpu_workers = 1}},
		{app = proc() -> Error {
			count: int
			step, _ := await(async(proc(c: ^int) -> (code: int, err: Error) {
				set_deadline_ns(deadline_now_ns() - 1) or_return
				if v, e := blocking(pools_test_count_job, c); e != .Deadline || v != 0 { return 1, .None }
				if v, e, r := cpu_until_outcome(pools_test_count_job, c, deadline_after(time.Minute)); e != .Deadline || r || v != 0 {
					return 2, .None
				}
				if sync.atomic_load(c) != 0 { return 3, .None }
				if v, r, e := pool_run_cleanup(.Blocking, pools_test_count_job, c); !r || v != 9 || e != .Deadline {
					return 4, .None
				}
				if sync.atomic_load(c) != 1 { return 5, .None }
				set_deadline_ns(0) or_return
				if v, e := blocking(pools_test_count_job, c); e != .None || v != 9 { return 6, .None }
				set_deadline_ns(deadline_now_ns() - 1) or_return
				task_cancel(current_task()) or_return
				if v, e := blocking(pools_test_count_job, c); e != .Cancelled || v != 0 { return 7, .None }
				if v, r, e := pool_run_cleanup(.CPU, pools_test_count_job, c); !r || v != 9 || e != .Cancelled {
					return 8, .None
				}
				if sync.atomic_load(c) != 3 { return 9, .None }
				return 0, .None
			}, &count))
			check(step == 0) or_return
			return check(pools_test_runtime_quiet())
		}},
		{app = proc() -> Error {
			buf: [1024]byte
			buf[0], buf[1023] = 42, 71
			res, e := blocking(proc(arg: [1024]byte) -> [1024]byte { return arg }, buf)
			if e != .None { return e }
			return check(res == buf)
		}, options = {workers = 1, stack_size = 64 * 1024}},
	}
	for c in cases {
		testing.expect_value(t, run_serialised(c.app, c.options), Error.None)
	}
}

@(test)
pools_test_configured_sizes_and_defaults :: proc(t: ^testing.T) {
	id: u64 = 0x7765617665
	testing.expect_value(t, pools_init(id, -1, 0, 0, false), Error.Invalid)
	testing.expect_value(t, pools_init(id, 1, 3, 7, true), Error.None)
	rt := pools_find(id)
	valid := rt != nil && len(rt.blocking.threads) == 1 && len(rt.cpu.threads) == 3 &&
		len(rt.blocking.jobs) == 7 && rt.uring_enabled == POOL_NATIVE_RING_SUPPORTED
	pools_shutdown(id)
	testing.expect(t, valid)
	testing.expect_value(t, pools_init(id), Error.None)
	rt = pools_find(id)
	valid = rt != nil && len(rt.blocking.threads) == POOL_WORKERS_DEFAULT &&
		len(rt.cpu.threads) == POOL_WORKERS_DEFAULT && len(rt.blocking.jobs) == POOL_QUEUE_CAPACITY_DEFAULT &&
		!rt.uring_enabled && !pools_test_ring_available(rt)
	pools_shutdown(id)
	testing.expect(t, valid)
}

@(private = "file")
pools_test_detach_ctx: runtime.Context

@(test)
pools_test_external_shutdown_waits_for_direct_callers :: proc(t: ^testing.T) {
	sync.guard(&run_lock)
	pools_test_detach_ctx = context
	err := run(proc() -> Error {
		gate: Pool_Test_Gate
		f := async(pools_test_cancel_child, &gate)
		for sync.atomic_load(&gate.started) == 0 { yield() }
		Detach :: struct { id: u64, entered, done: int }
		d := Detach{id = runtime_id()}
		th := thread.create_and_start_with_poly_data(&d, proc(d: ^Detach) {
			context = pools_test_detach_ctx
			sync.atomic_store(&d.entered, 1)
			pools_shutdown(d.id)
			sync.atomic_store(&d.done, 1)
		})
		if th == nil {
			sync.atomic_store(&gate.release, 1)
			_, _ = await(f)
			return .Invalid
		}
		defer { thread.join(th); thread.destroy(th) }
		for sync.atomic_load(&d.entered) == 0 { yield() }
		dl := deadline_now_ns() + i64(2 * time.Second)
		detached := false
		for !detached && deadline_now_ns() < dl {
			if sync.atomic_load(&tls_runtime.pools) == nil && sync.mutex_try_lock(&scheduler_registry_mutex) {
				sync.mutex_unlock(&scheduler_registry_mutex)
				detached = true
			} else {
				yield()
			}
		}
		held := detached && sync.atomic_load(&d.done) == 0
		sync.atomic_store(&gate.release, 1)
		val, err := await(f)
		for sync.atomic_load(&d.done) == 0 { _ = sleep(time.Millisecond) }
		check(held && val == 73 && err == .None) or_return
		check(sync.atomic_load(&tls_runtime.pools) == nil && sync.atomic_load(&tls_runtime.pools_users) == 0) or_return
		v, ce := blocking(pools_test_add, 1)
		check(ce == .Closed && v == 0) or_return
		cv, ran, rce := pool_run_cleanup(.Blocking, pools_test_add, 1)
		return check(rce == .Closed && !ran && cv == 0)
	}, Options{workers = 2})
	testing.expect_value(t, err, Error.None)
}

@(test)
pools_test_parallel_runtimes_stay_separate :: proc(t: ^testing.T) {
	sync.guard(&run_lock)
	Multi :: struct { result: Error, logged_thread: int }
	runs: [4]Multi
	threads: [4]^thread.Thread
	for i in 0..<len(runs) {
		runs[i].result = .Invalid
		threads[i] = thread.create_and_start_with_poly_data(&runs[i], proc(m: ^Multi) {
			context.logger = {
				procedure = proc(data: rawptr, _: log.Level, _: string, opts: log.Options, _ := #caller_location) {
					if .Thread_Id in opts { sync.atomic_store(&(^Multi)(data).logged_thread, sync.current_thread_id()) }
				},
				data = m, options = {.Thread_Id},
			}
			m.result = run_with_data(proc(m: ^Multi) -> Error {
				sum := 0
				for i in 0..<400 {
					v, err := blocking(pools_test_add, i)
					if err != .None { return err }
					sum += v
				}
				check(sum == 400*399/2 + 400*7 && pools_test_runtime_quiet()) or_return
				log.info("task")
				check(sync.atomic_load(&m.logged_thread) == sync.current_thread_id()) or_return
				w, err := blocking(proc(_: int) -> int { log.info("pool"); return sync.current_thread_id() }, 0)
				return check(err == .None && w != sync.current_thread_id() && sync.atomic_load(&m.logged_thread) == w)
			}, m, Options{workers = 2, blocking_workers = 1, cpu_workers = 1})
		})
	}
	for th, i in threads {
		if th == nil { testing.expect(t, false); continue }
		thread.join(th)
		thread.destroy(th)
		testing.expect_value(t, runs[i].result, Error.None)
	}
}

@(test)
pools_burst_wakes_second_worker :: proc(t: ^testing.T) {
	err := run(proc() -> Error {
		child :: proc(entered: ^int) -> (bool, Error) {
			return blocking(proc(n: ^int) -> bool {
				sync.atomic_add(n, 1)
				start := time.tick_now()
				for sync.atomic_load(n) < 2 {
					if time.tick_since(start) > 3 * time.Second { return false }
					time.sleep(100 * time.Microsecond)
				}
				return true
			}, entered)
		}
		for _ in 0..<16 {
			_, warm := blocking(pools_test_add, 1)
			if warm != .None { return warm }
			entered: int
			a := async(child, &entered)
			b := async(child, &entered)
			first, e1 := await(a)
			second, e2 := await(b)
			check(first && second && e1 == .None && e2 == .None) or_return
		}
		return .None
	}, {workers = 1, blocking_workers = 2})
	testing.expect_value(t, err, Error.None)
}
