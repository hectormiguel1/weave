#+test
package weave

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "base:runtime"

// Opt-in smoke benchmark for a real asset file. Set WEAVE_MIXED to a readable
// file path before odin test; a missing, empty, oversized, or unsupported
// source skips.
MIXED_JOBS :: 24
MIXED_READ_BYTES :: 4096
MIXED_PUMP_COUNT :: 8
MIXED_DISPATCH_CAPACITY :: 16
MIXED_MAX_ASSET_BYTES :: 16 << 20

Mixed_Probe :: struct {
	queue: ^Dispatcher,
	path: string,
	bytes: []byte,
	callback_items: [MIXED_JOBS]Mixed_Callback,
	completed, failed, callbacks, bytes_read, max_callback_delay_ns, live_bytes, peak_buffer_bytes: int,
	callback_delay_sum_ns: i64,
	cancel_drain_ns: i64,
}

Mixed_Callback :: struct { probe: ^Mixed_Probe, posted_ns, task_ns, delay_ns: i64, checksum: u64 }

mixed_callback :: proc(data: rawptr) {
	c := (^Mixed_Callback)(data)
	delay := int(deadline_now_ns() - c.posted_ns)
	c.delay_ns = i64(delay)
	sync.atomic_add(&c.probe.callbacks, 1)
	sync.atomic_add(&c.probe.callback_delay_sum_ns, i64(delay))
	for {
		old := sync.atomic_load(&c.probe.max_callback_delay_ns)
		if delay <= old { break }
		if _, ok := sync.atomic_compare_exchange_strong(&c.probe.max_callback_delay_ns, old, int(delay)); ok { break }
	}
}

mixed_decode :: proc(bytes: []byte, job: int) -> u64 {
	// Uneven but bounded work: 1..4 passes over at most one 4 KiB window.
	passes := 1 + job%4
	hash := u64(1469598103934665603)
	for _ in 0..<passes {
		for b in bytes {
			hash = (hash ~ u64(b)) * 1099511628211
		}
	}
	return hash
}

mixed_worker :: proc(a: struct { probe: ^Mixed_Probe, job: int }) -> Error {
	start := deadline_now_ns()
	buf := make([]byte, MIXED_READ_BYTES, runtime.heap_allocator())
	defer delete(buf, runtime.heap_allocator())
	old := sync.atomic_add(&a.probe.live_bytes, len(buf)) + len(buf)
	defer sync.atomic_sub(&a.probe.live_bytes, len(buf))
	for {
		peak := sync.atomic_load(&a.probe.peak_buffer_bytes)
		if old <= peak { break }
		if _, ok := sync.atomic_compare_exchange_strong(&a.probe.peak_buffer_bytes, peak, old); ok { break }
	}
	offset := i64((a.job * 997) % max(1, len(a.probe.bytes)))
	tr := read_file_at(a.probe.path, buf, offset)
	if tr.n <= 0 || (tr.err != .None && tr.err != .EOF) {
		sync.atomic_add(&a.probe.failed, 1)
		return tr.err if tr.err != .None else .IO
	}
	checksum := mixed_decode(buf[:tr.n], a.job)
	sync.atomic_add(&a.probe.bytes_read, tr.n)
	sync.atomic_add(&a.probe.completed, 1)
	a.probe.callback_items[a.job] = Mixed_Callback{probe = a.probe, posted_ns = deadline_now_ns(), task_ns = deadline_now_ns() - start, checksum = checksum}
	for dispatcher_post(a.probe.queue, mixed_callback, rawptr(&a.probe.callback_items[a.job])) == .Capacity {
		yield()
	}
	return .None
}

Mixed_Host :: struct { probe: ^Mixed_Probe, workers: int, result: Error, done: int }

mixed_cancel_worker :: proc(started: ^int) -> Error {
	sync.atomic_store(started, 1)
	for {
		if err := checkpoint(); err != .None { return err }
	}
	return .None
}

mixed_runtime_thread :: proc(data: rawptr) {
	h := (^Mixed_Host)(data)
	h.result = run_with_data(proc(p: ^Mixed_Probe) -> Error {
		futures: [MIXED_JOBS]Future(Error)
		for job in 0..<MIXED_JOBS {
			futures[job] = async(mixed_worker, struct { probe: ^Mixed_Probe, job: int }{p, job})
		}
		for f in futures {
			result, err := await(f)
			if err != .None { return err }
			if result != .None { return result }
		}
		cancel_started_flag := 0
		cancel_probe := async(mixed_cancel_worker, &cancel_started_flag)
		if cancel_probe.failed { return cancel_probe.ready_error }
		for sync.atomic_load(&cancel_started_flag) == 0 {
			// Fiber creation can fail after admission: the future then completes
			// without running the worker, so the flag never sets. Propagate it.
			if _, err, done := try_await(cancel_probe); done { return err }
			yield()
		}
		cancel_started := deadline_now_ns()
		_ = cancel_and_join(cancel_probe)
		p.cancel_drain_ns = deadline_now_ns() - cancel_started
		return .None
	}, h.probe, Options{workers = h.workers, max_tasks = 32})
	sync.atomic_store(&h.done, 1)
}

@(test)
test_mixed_workload_opt_in_benchmark :: proc(t: ^testing.T) {
	path := os.get_env("WEAVE_MIXED", context.temp_allocator)
	if path == "" {
		fmt.println("MIXED,skip=unset WEAVE_MIXED")
		return
	}
	// Read only the measured prefix, even if the file grows during the read.
	file, open_err := os.open(path)
	if open_err != nil {
		fmt.printfln("MIXED,skip=unsupported source path=%s", path)
		return
	}
	defer os.close(file)
	size, size_err := os.file_size(file)
	if size_err != nil || size <= 0 || size > MIXED_MAX_ASSET_BYTES {
		fmt.printfln("MIXED,skip=unsupported size=%d", size)
		return
	}
	asset := make([]byte, int(size))
	defer delete(asset)
	if n, err := os.read_at(file, asset, 0); err != nil || n != len(asset) {
		fmt.printfln("MIXED,skip=short read path=%s", path)
		return
	}

	worker_sweep := [4]int{1, 2, 4, 8}
	sync.mutex_lock(&run_lock)
	defer sync.mutex_unlock(&run_lock)
	for workers in worker_sweep {
		probe := Mixed_Probe{path = path, bytes = asset}
		queue: Dispatcher
		if err := dispatcher_init(&queue, MIXED_DISPATCH_CAPACITY); err != .None { testing.expect_value(t, err, Error.None); return }
		defer {
			_ = dispatcher_close(&queue)
			_ = dispatcher_destroy(&queue)
		}
		if err := dispatcher_attach(&queue); err != .None { testing.expect_value(t, err, Error.None); return }
		probe.queue = &queue
		// The runtime thread performs asset reads and uneven decode. The test thread
		// pumps bounded callback batches and records host callback delay.
		host := Mixed_Host{probe = &probe, workers = workers}
		started := time.tick_now()
		th := thread.create_and_start_with_data(&host, mixed_runtime_thread)
		if th == nil {
			testing.expect(t, false, "mixed benchmark thread creation")
			return
		}
		for sync.atomic_load(&host.done) == 0 {
			_, pump_err := dispatcher_pump(&queue, MIXED_PUMP_COUNT, 1_000_000)
			if pump_err != .None { break }
			thread.yield()
		}
		thread.join(th)
		thread.destroy(th)
		for {
			n, err := dispatcher_pump(&queue, MIXED_PUMP_COUNT)
			if n == 0 || err != .None { break }
		}
		elapsed := time.tick_diff(started, time.tick_now())
		elapsed_ns := time.duration_nanoseconds(elapsed)
		throughput := f64(sync.atomic_load(&probe.bytes_read)) * 1e9 / f64(max(1, elapsed_ns))
		fmt.printfln("MIXED,workers=%d,jobs=%d,bytes=%d,elapsed_ns=%d,bytes_per_s=%.0f,callbacks=%d,callback_delay_avg_ns=%d,callback_delay_max_ns=%d,cancel_drain_ns=%d,peak_buffer_bytes=%d,asset_bytes=%d,asset_metadata=size_bytes",
			workers, sync.atomic_load(&probe.completed), sync.atomic_load(&probe.bytes_read), elapsed_ns, throughput,
			sync.atomic_load(&probe.callbacks), sync.atomic_load(&probe.callback_delay_sum_ns)/i64(max(1,sync.atomic_load(&probe.callbacks))),
			sync.atomic_load(&probe.max_callback_delay_ns), sync.atomic_load(&probe.cancel_drain_ns), sync.atomic_load(&probe.peak_buffer_bytes), len(asset))
		for item, i in probe.callback_items {
			fmt.printfln("MIXED_SAMPLE,%d,%d,%d,%d,%d", workers, i, item.task_ns, item.delay_ns, item.checksum)
		}
		testing.expect_value(t, probe.callbacks, MIXED_JOBS)
		testing.expect_value(t, host.result, Error.None)
		testing.expect_value(t, sync.atomic_load(&probe.failed), 0)
	}
}
