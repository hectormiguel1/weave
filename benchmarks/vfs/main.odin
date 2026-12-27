package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import w "../.."
import vfs "../../../ff13-studio/sdk/vfs"
import asset "../../../ff13-studio/sdk/asset"

FILES :: 64
BYTES :: 4096
OPS :: 512

Wake_State :: struct { mutex: sync.Mutex, cond: sync.Cond }

Bench :: struct {
	paths: [FILES]string,
	ops: int,
	checksum: u64,
	elapsed_ns: i64,
}

Job_Data :: struct { bytes: []u8, result: u64 }
Asset_Job :: struct { path: string, result: u64 }
Dup_Bench :: struct { path: string, checksum: u64, elapsed_ns: i64 }

read_task :: proc(path: string) -> (u64, w.Error) {
	data, err := w.read_entire_file(path)
	if err != .None do return 0, err
	defer delete(data)
	return checksum(data), .None
}

fail :: proc(reason: string) {
	fmt.eprintln(reason)
	os.exit(1)
}

job_task :: proc(data: Job_Data) -> u64 {
	return checksum(data.bytes)
}

vfs_job :: proc(raw: rawptr) -> string {
	d := (^Job_Data)(raw)
	d.result = checksum(d.bytes)
	return ""
}

asset_job :: proc(path: string) -> u64 {
	blob, reason := asset.load_blob(path, .XIII)
	if reason != "" || blob == nil {
		return 0
	}
	defer asset.destroy(&blob.base)
	return checksum(blob.data)
}

vfs_asset_job :: proc(raw: rawptr) -> string {
	job := (^Asset_Job)(raw)
	job.result = asset_job(job.path)
	return ""
}

weave_asset_task :: proc(path: string) -> (u64, w.Error) {
	value, err := w.blocking(asset_job, path)
	return value, err
}

checksum :: proc(data: []u8) -> u64 {
	x: u64 = 14695981039346656037
	for byte in data {
		x = (x ~ u64(byte)) * 1099511628211
	}
	return x
}

weave_app :: proc(b: ^Bench) -> w.Error {
	start := time.tick_now()
	fs: [64]w.Future(u64)
	for base := 0; base < b.ops; base += len(fs) {
		count := min(len(fs), b.ops-base)
		for i in 0..<count do fs[i] = w.async(read_task, b.paths[(base+i) % FILES])
		for i in 0..<count {
			value, err := w.await(fs[i])
			if err != .None do return err
			b.checksum += value
		}
	}
	b.elapsed_ns = i64(time.tick_diff(start, time.tick_now()))
	return .None
}

direct :: proc(b: ^Bench) -> (u64, string) {
	total: u64
	for i in 0..<b.ops {
		data, err := os.read_entire_file(b.paths[i % FILES], context.allocator)
		if err != nil do return 0, "direct read failed"
		total += checksum(data)
		delete(data)
	}
	return total, ""
}

vfs_wake :: proc(user: rawptr) {
	s := (^Wake_State)(user)
	sync.lock(&s.mutex)
	sync.cond_broadcast(&s.cond)
	sync.unlock(&s.mutex)
}

vfs_next :: proc(loader: ^vfs.Vfs, state: ^Wake_State) -> (vfs.Completion, bool) {
	for {
		c, ok := vfs.poll(loader)
		if ok do return c, true
		sync.lock(&state.mutex)
		c, ok = vfs.poll(loader)
		if ok {
			sync.unlock(&state.mutex)
			return c, true
		}
		sync.cond_wait(&state.cond, &state.mutex)
		sync.unlock(&state.mutex)
	}
}

vfs_run :: proc(b: ^Bench) -> (u64, i64, string) {
	state: Wake_State
	loader, reason := vfs.init(vfs.Config{workers = 4, slots = 1024, cache = FILES, wake = vfs_wake, user = &state})
	if loader == nil do return 0, 0, reason
	defer vfs.destroy(loader)
	for i in 0..<FILES {
		_, err := vfs.submit(loader, vfs.Load{game = .XIII, path = b.paths[i]})
		if err != .None do return 0, 0, "vfs warm submit failed"
	}
	for _ in 0..<FILES {
		completion, _ := vfs_next(loader, &state)
		if completion.reason != "" || completion.asset == nil do return 0, 0, "vfs warm load failed"
		if !vfs.release(loader, completion.asset) do return 0, 0, "vfs release queue full"
	}
	start := time.tick_now()
	sum: u64
	base := 0
	for base < b.ops {
		end := min(base + 64, b.ops)
		for i in base..<end {
			_, err := vfs.submit(loader, vfs.Load{game = .XIII, path = b.paths[i % FILES]})
			if err != .None do return 0, 0, "vfs submit failed"
		}
		for _ in base..<end {
			completion, _ := vfs_next(loader, &state)
			if completion.reason != "" || completion.asset == nil do return 0, 0, "vfs load failed"
			sum += checksum(completion.asset.data)
			if !vfs.release(loader, completion.asset) do return 0, 0, "vfs release queue full"
		}
		base = end
	}
	return sum, i64(time.tick_diff(start, time.tick_now())), ""
}

job_run :: proc() -> (u64, u64, u64, i64, i64, i64, string) {
	bytes := make([]u8, BYTES)
	defer delete(bytes)
	for i in 0..<len(bytes) do bytes[i] = u8((i*31 + 7) & 255)

	direct_sum: u64
	start := time.tick_now()
	for _ in 0..<OPS do direct_sum += checksum(bytes)
	direct_ns := i64(time.tick_diff(start, time.tick_now()))

	state: Wake_State
	loader, reason := vfs.init(vfs.Config{workers = 4, slots = 1024, cache = FILES, wake = vfs_wake, user = &state})
	if loader == nil do return 0, 0, 0, 0, 0, 0, reason
	defer vfs.destroy(loader)
	jobs: [OPS]Job_Data
	start = time.tick_now()
	for base := 0; base < OPS; base += 64 {
		end := min(base+64, OPS)
		for i in base..<end {
			jobs[i].bytes = bytes
			_, err := vfs.submit(loader, vfs.Job{run = vfs_job, data = &jobs[i]})
			if err != .None do return 0, 0, 0, 0, 0, 0, "vfs job submit failed"
		}
		for _ in base..<end {
			completion, _ := vfs_next(loader, &state)
			if completion.reason != "" do return 0, 0, 0, 0, 0, 0, "vfs job failed"
		}
	}
	vfs_ns := i64(time.tick_diff(start, time.tick_now()))
	vfs_sum: u64
	for job in jobs do vfs_sum += job.result

	b: Bench
	b.ops = OPS
	if err := w.run_with_data(job_weave_app, &b, w.Options{workers = 4, blocking_workers = 4}); err != .None do return 0, 0, 0, 0, 0, 0, "weave job failed"
	weave_ns := b.elapsed_ns
	if direct_sum == 0 || direct_sum != vfs_sum || direct_sum != b.checksum do return 0, 0, 0, 0, 0, 0, "job checksum mismatch"
	return direct_sum, vfs_sum, b.checksum, vfs_ns, weave_ns, direct_ns, ""
}

asset_workload :: proc(b: ^Bench) -> (u64, u64, u64, i64, i64, i64, string) {
	direct_sum: u64
	start := time.tick_now()
	for i in 0..<b.ops do direct_sum += asset_job(b.paths[i % FILES])
	direct_ns := i64(time.tick_diff(start, time.tick_now()))

	state: Wake_State
	loader, reason := vfs.init(vfs.Config{workers = 4, slots = 1024, cache = FILES, wake = vfs_wake, user = &state})
	if loader == nil do return 0, 0, 0, 0, 0, 0, reason
	defer vfs.destroy(loader)
	jobs: [OPS]Asset_Job
	start = time.tick_now()
	for base := 0; base < OPS; base += 64 {
		end := min(base+64, OPS)
		for i in base..<end {
			jobs[i].path = b.paths[i % FILES]
			_, err := vfs.submit(loader, vfs.Job{run = vfs_asset_job, data = &jobs[i]})
			if err != .None do return 0, 0, 0, 0, 0, 0, "vfs asset job submit failed"
		}
		for _ in base..<end {
			completion, _ := vfs_next(loader, &state)
			if completion.reason != "" do return 0, 0, 0, 0, 0, 0, "vfs asset job failed"
		}
	}
	vfs_ns := i64(time.tick_diff(start, time.tick_now()))
	vfs_sum: u64
	for job in jobs do vfs_sum += job.result

	weave: Bench
	weave.paths = b.paths
	weave.ops = OPS
	if err := w.run_with_data(asset_weave_app, &weave, w.Options{workers = 4, blocking_workers = 4}); err != .None do return 0, 0, 0, 0, 0, 0, "weave asset run failed"
	weave_ns := weave.elapsed_ns
	if direct_sum == 0 || direct_sum != vfs_sum || direct_sum != weave.checksum do return 0, 0, 0, 0, 0, 0, "asset job checksum mismatch"
	return direct_sum, vfs_sum, weave.checksum, direct_ns, vfs_ns, weave_ns, ""
}

asset_weave_app :: proc(b: ^Bench) -> w.Error {
	start := time.tick_now()
	fs: [64]w.Future(u64)
	for base := 0; base < b.ops; base += len(fs) {
		count := min(len(fs), b.ops-base)
		for i in 0..<count do fs[i] = w.async(weave_asset_task, b.paths[(base+i) % FILES])
		for i in 0..<count {
			value, err := w.await(fs[i])
			if err != .None do return err
			b.checksum += value
		}
	}
	b.elapsed_ns = i64(time.tick_diff(start, time.tick_now()))
	return .None
}

dup_weave_app :: proc(b: ^Dup_Bench) -> w.Error {
	start := time.tick_now()
	fs: [64]w.Future(u64)
	for i in 0..<len(fs) do fs[i] = w.async(read_task, b.path)
	for i in 0..<len(fs) {
		value, err := w.await(fs[i])
		if err != .None do return err
		b.checksum += value
	}
	b.elapsed_ns = i64(time.tick_diff(start, time.tick_now()))
	return .None
}

duplicate_run :: proc(path: string) -> (u64, u64, u64, i64, i64, i64, string) {
	direct_sum: u64
	start := time.tick_now()
	for _ in 0..<64 {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil do return 0, 0, 0, 0, 0, 0, "duplicate direct read failed"
		direct_sum += checksum(data)
		delete(data)
	}
	direct_ns := i64(time.tick_diff(start, time.tick_now()))

	state: Wake_State
	loader, reason := vfs.init(vfs.Config{workers = 4, slots = 128, cache = FILES, wake = vfs_wake, user = &state})
	if loader == nil do return 0, 0, 0, 0, 0, 0, reason
	defer vfs.destroy(loader)
	start = time.tick_now()
	for _ in 0..<64 {
		_, err := vfs.submit(loader, vfs.Load{game = .XIII, path = path})
		if err != .None do return 0, 0, 0, 0, 0, 0, "duplicate vfs submit failed"
	}
	vfs_sum: u64
	for _ in 0..<64 {
		completion, _ := vfs_next(loader, &state)
		if completion.reason != "" || completion.asset == nil do return 0, 0, 0, 0, 0, 0, "duplicate vfs load failed"
		vfs_sum += checksum(completion.asset.data)
		if !vfs.release(loader, completion.asset) do return 0, 0, 0, 0, 0, 0, "duplicate release queue full"
	}
	vfs_ns := i64(time.tick_diff(start, time.tick_now()))

	weave: Dup_Bench
	weave.path = path
	if err := w.run_with_data(dup_weave_app, &weave, w.Options{workers = 4, blocking_workers = 4}); err != .None do return 0, 0, 0, 0, 0, 0, "duplicate weave run failed"
	if direct_sum == 0 || direct_sum != vfs_sum || direct_sum != weave.checksum do return 0, 0, 0, 0, 0, 0, "duplicate checksum mismatch"
	return direct_sum, vfs_sum, weave.checksum, direct_ns, vfs_ns, weave.elapsed_ns, ""
}

job_weave_app :: proc(b: ^Bench) -> w.Error {
	start := time.tick_now()
	bytes := make([]u8, BYTES, context.temp_allocator)
	for i in 0..<len(bytes) do bytes[i] = u8((i*31 + 7) & 255)
	fs: [64]w.Future(u64)
	for base := 0; base < b.ops; base += len(fs) {
		count := min(len(fs), b.ops-base)
		for i in 0..<count do fs[i] = w.async(job_task, Job_Data{bytes = bytes})
		for i in 0..<count {
			value, err := w.await(fs[i])
			if err != .None do return err
			b.checksum += value
		}
	}
	b.elapsed_ns = i64(time.tick_diff(start, time.tick_now()))
	return .None
}

main :: proc() {
	root := ".tools/perf/vfs-data"
	_ = os.make_directory(root)
	b: Bench
	for i in 0..<FILES {
		name := fmt.tprintf("%d", i)
		path, _ := strings.concatenate({root, "/f", name, ".bin"})
		b.paths[i] = path
		data := make([]u8, BYTES)
		for j in 0..<BYTES do data[j] = u8((j*31 + i*17) & 255)
		if os.write_entire_file(path, data) != nil { fail("fixture write failed") }
		delete(data)
	}
	b.ops = OPS
	start := time.tick_now()
	direct_sum, direct_err := direct(&b)
	direct_ns := i64(time.tick_diff(start, time.tick_now()))
	if direct_err != "" { fmt.eprintln(direct_err); return }
	start = time.tick_now()
	vfs_sum, vfs_ns, vfs_err := vfs_run(&b)
	if vfs_err != "" { fmt.eprintln(vfs_err); return }
	options := w.Options{workers = 4, blocking_workers = 4}
	weave_err := w.run_with_data(weave_app, &b, options)
	weave_ns := b.elapsed_ns
	if weave_err != .None { fail("weave file run failed") }
	job_direct, job_vfs, job_weave, job_vfs_ns, job_weave_ns, job_direct_ns, job_err := job_run()
	if job_err != "" { fail(job_err) }
	asset_direct, asset_vfs, asset_weave, asset_direct_ns, asset_vfs_ns, asset_weave_ns, asset_err := asset_workload(&b)
	if asset_err != "" { fail(asset_err) }
	dup_direct, dup_vfs, dup_weave, dup_direct_ns, dup_vfs_ns, dup_weave_ns, dup_err := duplicate_run(b.paths[0])
	if dup_err != "" { fail(dup_err) }
	if direct_sum == 0 || direct_sum != vfs_sum || direct_sum != b.checksum || job_direct == 0 || job_direct != job_vfs || job_direct != job_weave || asset_direct == 0 || asset_direct != asset_vfs || asset_direct != asset_weave || dup_direct == 0 || dup_direct != dup_vfs || dup_direct != dup_weave { fail("file, job, asset, or duplicate checksum mismatch") }
	fmt.printfln("file_direct_ns=%d file_vfs_warm_ns=%d file_weave_ns=%d file_direct_checksum=%d file_vfs_checksum=%d file_weave_checksum=%d job_direct_ns=%d job_vfs_ns=%d job_weave_ns=%d job_direct_checksum=%d job_vfs_checksum=%d job_weave_checksum=%d asset_direct_ns=%d asset_vfs_job_ns=%d asset_weave_blocking_ns=%d asset_direct_checksum=%d asset_vfs_checksum=%d asset_weave_checksum=%d dup_direct_ns=%d dup_vfs_cold_ns=%d dup_weave_ns=%d dup_direct_checksum=%d dup_vfs_checksum=%d dup_weave_checksum=%d", direct_ns, vfs_ns, weave_ns, direct_sum, vfs_sum, b.checksum, job_direct_ns, job_vfs_ns, job_weave_ns, job_direct, job_vfs, job_weave, asset_direct_ns, asset_vfs_ns, asset_weave_ns, asset_direct, asset_vfs, asset_weave, dup_direct_ns, dup_vfs_ns, dup_weave_ns, dup_direct, dup_vfs, dup_weave)
	for path in b.paths { _ = os.remove(path) }
	_ = os.remove(root)
}
